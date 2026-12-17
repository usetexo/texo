"""Compiler warnings of this package's own Swift/C sources, complete across builds.

A compiler only prints a warning while it compiles the file, so an incremental or
cached build log is not a complete list. This module keeps the list complete:

* It reads warnings only from builds that recompile every own module. Every own
  compile command contains the package path, so a build from a new path (the
  content-addressed input mirror) reruns all of them. When the path is unchanged
  but the inputs differ, or the previous record is missing or unfinished, the
  own modules' object files are removed first, so every own compile reruns. The
  rest of SwiftPM's cached build plan (output file maps, module maps) and all
  dependencies stay in place.
* The same inputs give the same warnings, so a build of unchanged inputs reuses
  the previous record, and a restored product carries the record it was built with.

The record lives next to the products in the binary directory, which belongs to
the caller's scratch path and is evicted with it.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

SCHEMA = 1
LEDGER = 'texo-warnings.json'
ALLOWLIST = Path(__file__).resolve().with_name('swift-warning-allowlist.txt')
VIRTUAL_PACKAGE_PREFIX = '/texo-src/app/'
SOURCE = re.compile(r'^(/[^:\n]+):(\d+):(\d+): warning: (.+)$')
LINKER = re.compile(r'^ld: warning: (.+)$')
# Opt-in type-checker timing (TEXO_SWIFT_BUILD_PROFILE). Measurements, not code findings.
TIMING = re.compile(r' took \d+ms to type-check \(limit: \d+ms\)$')
OWN = ('Sources/', 'Tests/', 'Plugins/')
SHARED_PACKAGE_INPUTS = (
    'Package.swift',
    'Package.resolved',
    'Vendor/layout/libtexo_layout.a',
    'Vendor/cef/include',
    'Vendor/cef/build/libcef_dll_wrapper/libcef_dll_wrapper.a',
)


def _prefixes(package):
    package = Path(package)
    found = []
    for candidate in (package.absolute(), Path(os.path.realpath(package))):
        text = str(candidate).rstrip('/') + '/'
        if text not in found:
            found.append(text)
    if VIRTUAL_PACKAGE_PREFIX not in found:
        found.append(VIRTUAL_PACKAGE_PREFIX)
    return found


def parse(text, package):
    """Own-source and linker warnings in a build log, deduplicated and package-relative."""
    prefixes = _prefixes(package)
    found = set()
    for line in text.splitlines():
        match = SOURCE.match(line)
        if match:
            path, row, column, message = match.groups()
            if TIMING.search(message):
                continue
            # SwiftPM may print either the given or the resolved path (/var vs /private/var).
            relative = next((c[len(p):] for c in (path, os.path.realpath(path))
                             for p in prefixes if c.startswith(p)), None)
            if relative is None or not relative.startswith(OWN):
                continue
            found.add((relative, int(row), int(column), message.strip()))
            continue
        match = LINKER.match(line)
        if match:
            message = match.group(1).strip()
            for prefix in prefixes:
                message = message.replace(prefix, '')
            found.add(('<link>', 0, 0, message))
    return [dict(file=f, line=r, column=c, message=m) for f, r, c, m in sorted(found)]


def _file_digest(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def _path_entries(base, target_path, excludes=()):
    """Deterministic file fingerprint rows relative to `base`."""
    entries = []
    if not target_path.exists():
        return entries
    excluded = {e.strip('/') for e in excludes if e}

    def is_excluded(rel_posix):
        for ex in excluded:
            if rel_posix == ex or rel_posix.startswith(ex + '/'):
                return True
        return False

    if target_path.is_file() and not target_path.is_symlink():
        rel = target_path.relative_to(base).as_posix()
        if not is_excluded(rel):
            entries.append((rel, target_path.stat().st_mode & 0o777, _file_digest(target_path)))
        return entries
    if not target_path.is_dir():
        return entries
    for root_dir, dirnames, filenames in os.walk(target_path):
        root_path = Path(root_dir)
        rel_dir = root_path.relative_to(base).as_posix()
        kept_dirs = []
        for name in sorted(dirnames):
            child_rel = name if rel_dir == '.' else f'{rel_dir}/{name}'
            if not is_excluded(child_rel):
                kept_dirs.append(name)
        dirnames[:] = kept_dirs
        for name in sorted(filenames):
            item = root_path / name
            if item.is_symlink():
                rel = item.relative_to(base).as_posix()
                if not is_excluded(rel):
                    entries.append((rel, 'link', os.readlink(item)))
            elif item.is_file():
                rel = item.relative_to(base).as_posix()
                if not is_excluded(rel):
                    entries.append((rel, item.stat().st_mode & 0o777, _file_digest(item)))
    return entries


def _target_rel_root(target):
    explicit = target.get('path')
    if explicit:
        return explicit.strip('/')
    kind = target.get('type')
    name = target['name']
    if kind == 'test':
        return f'Tests/{name}'
    if kind == 'plugin':
        return f'Plugins/{name}'
    return f'Sources/{name}'


def _own_target_deps(target, own_names):
    deps = set()
    for dep in target.get('dependencies', ()):
        if not isinstance(dep, dict):
            continue
        for key in ('byName', 'target'):
            items = dep.get(key)
            if isinstance(items, list) and items and isinstance(items[0], str) and items[0] in own_names:
                deps.add(items[0])
    return sorted(deps)


def target_metadata(package, scratch, env):
    """Return `(target_digests, target_prefixes)` for own SwiftPM targets.

    Each target's effective digest hashes shared package/vendor inputs, its own
    sources, and the effective digests of all own targets it depends on.
    """
    package = Path(package)
    output = subprocess.run(['swift', 'package', 'dump-package', '--package-path', str(package),
                             '--scratch-path', str(scratch)],
                            env=env, check=True, stdout=subprocess.PIPE, text=True).stdout
    manifest = json.loads(output)
    targets = manifest.get('targets', [])
    by_name = {t['name']: t for t in targets}
    own_names = set(by_name.keys())

    shared_rows = [('self', _file_digest(Path(__file__)))]
    for rel in SHARED_PACKAGE_INPUTS:
        path = package / rel
        shared_rows.append((rel, _path_entries(package, path) if path.exists() else None))
    shared_digest = hashlib.sha256(json.dumps(shared_rows, sort_keys=True).encode()).hexdigest()

    own_digests = {}
    prefix_rows = []
    deps_map = {}
    for name in sorted(own_names):
        target = by_name[name]
        deps_map[name] = _own_target_deps(target, own_names)
        rel_root = _target_rel_root(target)
        root_path = package / rel_root
        excludes = target.get('exclude', ())
        sources = target.get('sources')
        rows = []
        if sources:
            for src in sorted(sources):
                src_clean = src.strip('/')
                src_path = root_path / src_clean
                if root_path.exists():
                    rows.extend(_path_entries(root_path, src_path, excludes=excludes))
                prefix_rows.append((f'{rel_root}/{src_clean}', name, not src_path.is_dir()))
        else:
            if root_path.exists():
                rows.extend(_path_entries(root_path, root_path, excludes=excludes))
            prefix_rows.append((f'{rel_root}/', name, False))
        own_digests[name] = hashlib.sha256(
            json.dumps([target, rows], sort_keys=True).encode()
        ).hexdigest()

    effective = {}

    def compute(name, visiting=()):
        if name in effective:
            return effective[name]
        if name in visiting:
            return own_digests[name]
        dep_hashes = {dep: compute(dep, (*visiting, name)) for dep in deps_map[name]}
        digest = hashlib.sha256(
            json.dumps([shared_digest, own_digests[name], dep_hashes], sort_keys=True).encode()
        ).hexdigest()
        effective[name] = digest
        return digest

    for name in sorted(own_names):
        compute(name)

    # Longest prefixes first so explicit file-level sources match before directory prefixes.
    prefix_rows.sort(key=lambda item: (item[2], len(item[0])), reverse=True)
    return effective, prefix_rows


def own_targets(package, scratch, env):
    output = subprocess.run(['swift', 'package', 'dump-package', '--package-path', str(package),
                             '--scratch-path', str(scratch)],
                            env=env, check=True, stdout=subprocess.PIPE, text=True).stdout
    return sorted(target['name'] for target in json.loads(output)['targets'])


def _classify_warning(file_path, target_prefixes):
    if file_path == '<link>':
        return '<link>'
    for prefix, target_name, exact in (target_prefixes or ()):
        if exact:
            if file_path == prefix:
                return target_name
        elif file_path.startswith(prefix):
            return target_name
    return '<other>'


def _bucket_warnings(warning_list, target_prefixes, targets):
    buckets = {name: [] for name in targets}
    buckets['<link>'] = []
    buckets['<other>'] = []
    for item in warning_list:
        owner = _classify_warning(item['file'], target_prefixes)
        buckets.setdefault(owner, []).append(item)
    return buckets


def _clean_target_objects(binary_directory, target_names):
    for name in target_names:
        directory = binary_directory / f'{name}.build'
        if directory.is_dir() and not directory.is_symlink():
            for item in directory.rglob('*.o'):
                item.unlink()


def load(binary_directory):
    try:
        record = json.loads((Path(binary_directory) / LEDGER).read_text())
        return record if record.get('schema') == SCHEMA else None
    except (OSError, ValueError, AttributeError):
        return None


def _write(binary_directory, record):
    binary_directory = Path(binary_directory)
    binary_directory.mkdir(parents=True, exist_ok=True)
    temporary = binary_directory / (LEDGER + '.tmp')
    temporary.write_text(json.dumps(record, indent=1, sort_keys=True) + '\n')
    os.replace(temporary, binary_directory / LEDGER)


def prepare(binary_directory, package, inputs, targets, target_digests=None, target_prefixes=None):
    """Call before compiling. Ensures the coming build re-emits every own warning."""
    binary_directory, package = Path(binary_directory), str(package)
    previous = load(binary_directory)
    done = previous is not None and previous.get('state') == 'done'
    if done and previous['package'] == package and previous['inputs'] == inputs:
        plan = dict(
            mode='reuse',
            warnings=previous['warnings'],
            target_digests=previous.get('target_digests'),
            target_warnings=previous.get('target_warnings'),
        )
    elif (done and previous['package'] == package and target_digests
          and isinstance(previous.get('target_digests'), dict)
          and isinstance(previous.get('target_warnings'), dict)):
        prev_digests = previous['target_digests']
        prev_warnings = previous['target_warnings']
        reused = []
        rebuilt = []
        for name in targets:
            if (prev_digests.get(name) == target_digests.get(name)
                    and name in prev_warnings
                    and (binary_directory / f'{name}.build').is_dir()):
                reused.append(name)
            else:
                rebuilt.append(name)
        if reused and rebuilt:
            _clean_target_objects(binary_directory, rebuilt)
            preserved = []
            for name in reused:
                preserved.extend(prev_warnings.get(name, ()))
            plan = dict(
                mode='incremental',
                targets=list(targets),
                reused=reused,
                rebuilt=rebuilt,
                preserved_warnings=preserved,
                previous_target_warnings=prev_warnings,
                target_digests=dict(target_digests),
                target_prefixes=list(target_prefixes or ()),
            )
        else:
            _clean_target_objects(binary_directory, targets)
            plan = dict(
                mode='fresh',
                targets=list(targets),
                target_digests=dict(target_digests),
                target_prefixes=list(target_prefixes or ()),
            )
    else:
        if not (done and previous['package'] != package):
            # Only objects: SwiftPM may reuse its cached build plan, which still
            # points at the output file maps inside these directories.
            _clean_target_objects(binary_directory, targets)
        plan = dict(
            mode='fresh',
            targets=list(targets),
            target_digests=dict(target_digests) if target_digests else None,
            target_prefixes=list(target_prefixes or ()),
        )
    # A build that stops early leaves this marker, so its partial log is never trusted.
    _write(binary_directory, dict(schema=SCHEMA, state='building', package=package, inputs=inputs))
    return plan


def _dedupe_warnings(warning_list):
    seen = {}
    for item in warning_list:
        key = (item['file'], int(item['line']), int(item['column']), item['message'])
        seen[key] = dict(file=key[0], line=key[1], column=key[2], message=key[3])
    return [seen[k] for k in sorted(seen)]


def finish(binary_directory, package, inputs, log_text, plan):
    """Call after a successful compile. Returns the complete own-warning list."""
    mode = plan['mode']
    target_digests = plan.get('target_digests')
    target_warnings = None
    if mode == 'reuse':
        warnings = plan['warnings']
        target_warnings = plan.get('target_warnings')
    elif mode == 'incremental':
        fresh = parse(log_text, package)
        fresh_buckets = _bucket_warnings(fresh, plan.get('target_prefixes'), plan.get('targets', ()))
        target_warnings = {}
        for name in plan['reused']:
            target_warnings[name] = list(plan['previous_target_warnings'].get(name, ()))
        for name in plan['rebuilt']:
            target_warnings[name] = list(fresh_buckets.get(name, ()))
        target_warnings['<link>'] = list(fresh_buckets.get('<link>', ()))
        target_warnings['<other>'] = list(fresh_buckets.get('<other>', ()))
        warnings = _dedupe_warnings(list(plan['preserved_warnings']) + fresh)
    else:
        warnings = parse(log_text, package)
        if target_digests:
            target_warnings = _bucket_warnings(warnings, plan.get('target_prefixes'), plan.get('targets', ()))
    record = dict(schema=SCHEMA, state='done', package=str(package), inputs=inputs, warnings=warnings)
    if target_digests and target_warnings is not None:
        record['target_digests'] = target_digests
        record['target_warnings'] = target_warnings
    _write(binary_directory, record)
    return warnings


def allowlist(path=ALLOWLIST):
    """`file<TAB>message<TAB>reason` lines; the reason is mandatory."""
    entries = set()
    if not Path(path).exists():
        return entries
    for number, line in enumerate(Path(path).read_text().splitlines(), 1):
        if not line.strip() or line.lstrip().startswith('#'):
            continue
        parts = line.split('\t')
        if len(parts) != 3 or not all(part.strip() for part in parts):
            raise ValueError(f'{path}:{number}: expected file<TAB>warning text<TAB>reason')
        entries.add((parts[0].strip(), parts[1].strip()))
    return entries


def unexpected(warnings, allowed=None):
    allowed = allowlist() if allowed is None else allowed
    return [w for w in warnings if (w['file'], w['message']) not in allowed]


def describe(warnings, label='Swift/C'):
    lines = [f'{label} 编译警告 {len(warnings)} 条，门禁要求为 0：']
    for w in warnings:
        where = 'link' if w['file'] == '<link>' else f"app/{w['file']}:{w['line']}:{w['column']}"
        lines.append(f'  {where}: {w["message"]}')
    lines.append('请在代码里消除：先确认语义（例如被忽略的返回值确实可以忽略）再改，不要只为消警告而改名或删检查。'
                 '确实无法消除的，在 tool/swift-warning-allowlist.txt 写明文件、警告原文和理由。')
    return '\n'.join(lines)

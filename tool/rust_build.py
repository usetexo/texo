"""Content-checked Rust executables inside the managed Mac build cache."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

try:
    import tomllib
except ModuleNotFoundError:  # pragma: no cover - Python < 3.11 fallback
    tomllib = None

import build_cache as cache

BINARIES = {'core': ('texo',), 'agent': ('texo-agent',)}


def binary_name(kind):
    """The single executable packaged for a Rust component."""
    names = BINARIES[kind]
    if len(names) != 1:
        raise ValueError(f'{kind} must define exactly one packaged executable')
    return names[0]


SKILL_INPUTS = ('skills/texo',)
INPUTS = {
    'core': ('Cargo.toml', 'Cargo.lock', 'crates'),
    # Agent's build.rs also reports dirty state for its entire directory.
    'agent': ('texo-agent', 'crates/texo-agent-protocol', 'crates/texo-subscription'),
}
BUILD_INPUTS = ('.cargo', 'tool/build-app.sh', 'tool/build_cache.py', 'tool/edition.py', 'tool/rust_build.py')
# Client-only tools (Markdown editor / client domain parsers) are never linked
# into headless Core/Node binaries; keep them out of Core cache fingerprints.
EXCLUDED_CRATES = {'core': {'texo-client-tools'}}


def input_paths(root, kind):
    paths = []
    excluded = EXCLUDED_CRATES.get(kind, ())
    for relative in INPUTS[kind] + BUILD_INPUTS + SKILL_INPUTS:
        if relative == 'crates' and excluded and (root / 'crates').is_dir():
            for child in sorted((root / 'crates').iterdir()):
                if child.name not in excluded and child.name not in ('.git', 'target', '.build', '__pycache__'):
                    paths.append('crates/' + child.name)
        else:
            paths.append(relative)
    return tuple(paths)


def files(path):
    if path.is_symlink():
        if path.is_dir():
            raise ValueError('Rust cache inputs cannot contain directory symlinks: ' + str(path))
        yield path
    elif path.is_dir():
        for child in sorted(path.iterdir()):
            if child.name not in ('.git', 'target', '.build', '__pycache__'):
                yield from files(child)
    else:
        yield path


def source_snapshot(root, paths):
    records = {}
    for relative in paths:
        for path in files(root / relative):
            value = bytearray()
            if path.is_file():
                value.extend(str(path.stat().st_mode & 0o777).encode() + b'\0')
                if path.is_symlink():
                    value.extend(os.fsencode(os.readlink(path)) + b'\0')
                value.extend(bytes.fromhex(cache.digest(path)))
            else:
                value.extend(b'missing')
            records[str(path.relative_to(root))] = bytes(value)
    return records


def snapshot_digest(records):
    h = hashlib.sha256()
    for name, value in records.items():
        h.update(os.fsencode(name) + b'\0' + value + b'\0')
    return h.hexdigest()


def source_digest(root, paths):
    return snapshot_digest(source_snapshot(root, paths))


def git(root, *args):
    return subprocess.check_output(['git', '-C', str(root), *args],
        stderr=subprocess.DEVNULL, text=True).strip()


def identity(root, kind, snapshot=None):
    paths = input_paths(root, kind)
    source = snapshot_digest(source_snapshot(root, paths) if snapshot is None else snapshot)
    try:
        commit = git(root, 'log', '-1', '--format=%H', 'HEAD', '--', *paths)
        code = int(git(root, 'show', '-s', '--format=%ct', commit))
        # Dirty development copies need their own identity too: otherwise a
        # still-running broker could have the same SHA but different code.
        dirty = git(root, 'status', '--porcelain', '--untracked-files=all', '--', *paths)
        build = hashlib.sha256((commit + source).encode()).hexdigest()[:40] if dirty else commit
    except (subprocess.CalledProcessError, ValueError):
        build, code = source[:40], 0
    return dict(source=source, build=build, versionCode=code)


def check_inputs(root, kind, target, stamp, snapshot, phase):
    current = source_snapshot(root, input_paths(root, kind))
    actual = dict(schema=1, kind=kind, target=target, **identity(root, kind, current))
    if actual == stamp:
        return
    changes = []
    for name in sorted(snapshot.keys() | current.keys()):
        if snapshot.get(name) != current.get(name):
            action = 'added' if name not in snapshot else 'removed' if name not in current else 'modified'
            changes.append(f'{action} {name!r}')
    details = changes[:20]
    if len(changes) > 20:
        details.append(f'{len(changes) - 20} more files')
    fields = ', '.join(key for key in stamp if stamp[key] != actual[key])
    details.append('component identity changed: ' + fields)
    raise ValueError(f'Rust inputs changed {phase}: ' + '; '.join(details))


def settings(root, env, builder):
    # Hash values rather than putting environment variables or Cargo credentials
    # in the receipt. Configuration outside the copied repo also affects builds.
    values = {k: v for k, v in env.items() if k.startswith(('RUST', 'CARGO_',
        'CFLAGS', 'CXXFLAGS', 'CPPFLAGS', 'LDFLAGS', 'CC_', 'CXX_', 'AR_', 'ZIG_'))
        and k not in ('CARGO_TARGET_DIR', 'CARGO_MANIFEST_DIR')}
    for name in ('TEXO_EDITION', 'TEXO_SYNC_COMING_SOON', 'TEXO_BUNDLE_ID', 'TEXO_APP_BUNDLE_NAME', 'TEXO_DEFAULT_HOME_NAME', 'TEXO_DEFAULT_SYNC_SERVER', 'TEXO_CORE_UPDATE_BASE', 'TEXO_MAC_UPDATE_BASE', 'TEXO_WEB_MAC_UPDATE_BASE', 'CC', 'CXX', 'AR', 'SDKROOT', 'DEVELOPER_DIR', 'MACOSX_DEPLOYMENT_TARGET'):
        values[name] = env.get(name, '')
    configs = [p / '.cargo' / name for p in (root, *root.parents) for name in ('config', 'config.toml')]
    home = Path(env.get('CARGO_HOME', str(Path.home() / '.cargo')))
    configs += [home / name for name in ('config', 'config.toml')]
    values['configs'] = [cache.digest(p) for p in configs if p.is_file()]
    values['cargo'] = subprocess.check_output(['cargo', '--version'], env=env, text=True)
    if builder == 'zigbuild':
        values['zigbuild'] = subprocess.check_output(['cargo-zigbuild', '--version'], env=env, text=True)
    ghostty = env.get('GHOSTTY_SOURCE_DIR')
    if ghostty:
        path = Path(ghostty)
        # The default checkout is immutable. A custom/dirty Ghostty tree must
        # never share a hit with that checkout, even at the same Git commit.
        try:
            inputs = tuple(p for p in git(path, 'ls-files', '-z', '--cached', '--others', '--exclude-standard').split('\0') if p)
            values['ghostty'] = [git(path, 'rev-parse', 'HEAD'), source_digest(path, inputs)]
        except subprocess.CalledProcessError:
            values['ghostty'] = source_digest(path, ('.',))
    return cache.fingerprint(values)


def restore(directory, output, stamp, names):
    try:
        manifest = json.loads((directory / 'manifest.json').read_text())
        if manifest['component'] != stamp or set(manifest['files']) != set(names):
            return False
        for name in names:
            path = directory / name
            if path.is_symlink() or not path.is_file() or not path.stat().st_mode & 0o111:
                return False
            if manifest['files'][name] != dict(sha256=cache.digest(path), mode=path.stat().st_mode & 0o777):
                return False
        output.mkdir(parents=True, exist_ok=True)
        for name in names:
            shutil.copy2(directory / name, output / name)
        os.utime(directory, None)
        return True
    except (OSError, ValueError, KeyError, TypeError):
        return False


def store(directory, output, stamp, names):
    directory.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.rust-', dir=directory.parent) as temp:
        staged = Path(temp) / 'complete'
        staged.mkdir()
        for name in names:
            shutil.copy2(output / name, staged / name)
        manifest = dict(component=stamp, files={name: dict(sha256=cache.digest(staged / name),
            mode=(staged / name).stat().st_mode & 0o777) for name in names})
        (staged / 'manifest.json').write_text(json.dumps(manifest, sort_keys=True) + '\n')
        if directory.exists():
            shutil.rmtree(directory)
        staged.rename(directory)
    os.utime(directory, None)


def run_cargo(command, root, env):
    subprocess.run(command, cwd=root, env=env, check=True, pass_fds=cache.inherited_fds(env))
    if '--target-dir' in command:
        target = Path(command[command.index('--target-dir') + 1])
        if target.is_dir():
            target.touch()


def mac_rust_env(root, target_dir, target, env):
    """Expand checkout-specific prefixes only after computing the product key."""
    if not target.endswith('-apple-darwin') or env.get('TEXO_EDITION') != 'external':
        return env
    home = Path(env.get('HOME') or Path.home())
    prefixes = {
        home: 'home',
        Path(env.get('CARGO_HOME') or home / '.cargo'): 'cargo',
        Path(root): 'workspace',
        Path(target_dir): 'target',
    }
    # rustc applies the last matching prefix. Cover both symlinks and real paths.
    paths = {alias: label for path, label in prefixes.items()
             for alias in (path.absolute(), path.resolve()) if alias.parent != alias}
    flags = env.get('CARGO_ENCODED_RUSTFLAGS')
    if flags is None:
        target_flags = 'CARGO_TARGET_' + target.upper().replace('-', '_') + '_RUSTFLAGS'
        plain = env.get('RUSTFLAGS', env.get(target_flags, env.get('CARGO_BUILD_RUSTFLAGS', '')))
        flags = '\x1f'.join(plain.split())
    remaps = [f'--remap-path-prefix={path}={paths[path]}'
              for path in sorted(paths, key=lambda p: len(p.parts))]
    return dict(env, CARGO_ENCODED_RUSTFLAGS='\x1f'.join(([flags] if flags else []) + remaps))


def _package_name_for_dir(crate_dir):
    manifest = crate_dir / 'Cargo.toml'
    if not manifest.is_file():
        return None
    try:
        text = manifest.read_text()
        if tomllib is not None:
            name = tomllib.loads(text).get('package', {}).get('name')
            return name if isinstance(name, str) and name else None
        in_package = False
        for raw in text.splitlines():
            line = raw.strip()
            if not line or line.startswith('#'):
                continue
            section = re.match(r'^\[([^\]]+)\]', line)
            if section:
                in_package = section.group(1).strip() == 'package'
                continue
            if in_package:
                match = re.match(r'^name\s*=\s*["\']([^"\']+)["\']', line)
                if match:
                    return match.group(1)
    except (OSError, ValueError):
        return None
    return None


def _default_clean_packages(root, kind):
    if kind == 'core':
        return ['--workspace']
    packages = ['-p', 'texo-agent', '-p', 'texo-agent-protocol']
    if (root / 'crates/texo-subscription/Cargo.toml').is_file():
        packages.extend(['-p', 'texo-subscription'])
    return packages


def _snapshot_file_hashes(snapshot):
    return {rel: hashlib.sha256(val).hexdigest() for rel, val in snapshot.items()}


def _snapshot_path(target_dir, kind, target):
    return target_dir / f'.texo-rust-snapshot-{kind}-{target}.json'


def _clean_packages(root, kind, target, target_dir, stamp, snapshot, settings_hash):
    if not (target_dir / 'CACHEDIR.TAG').is_file():
        return _default_clean_packages(root, kind)
    try:
        prev = json.loads(_snapshot_path(target_dir, kind, target).read_text())
    except (OSError, ValueError):
        return _default_clean_packages(root, kind)
    if (not isinstance(prev, dict) or prev.get('schema') != 1
            or prev.get('root') != str(root.resolve())
            or prev.get('settings') != settings_hash
            or not isinstance(prev.get('files'), dict)):
        return _default_clean_packages(root, kind)
    current_files = _snapshot_file_hashes(snapshot)
    prev_files = prev['files']
    changed = {rel for rel in (prev_files.keys() | current_files.keys())
               if prev_files.get(rel) != current_files.get(rel)}
    if not changed:
        if prev.get('build') == stamp['build'] and prev.get('versionCode') == stamp['versionCode']:
            return []
        return _default_clean_packages(root, kind)
    crate_dirs = set()
    for rel in sorted(changed):
        parts = Path(rel).parts
        if parts and parts[0] == 'crates' and len(parts) >= 3:
            crate_dirs.add(root / 'crates' / parts[1])
        elif kind == 'agent' and parts and parts[0] == 'texo-agent' and len(parts) >= 2:
            crate_dirs.add(root / 'texo-agent')
        else:
            return _default_clean_packages(root, kind)
    if not crate_dirs:
        return _default_clean_packages(root, kind)
    names = set()
    for crate_dir in crate_dirs:
        pkg = _package_name_for_dir(crate_dir)
        if not pkg:
            return _default_clean_packages(root, kind)
        names.add(pkg)
    return [arg for name in sorted(names) for arg in ('-p', name)]


def _write_snapshot(target_dir, kind, target, root, stamp, snapshot, settings_hash):
    if not target_dir.is_dir():
        return
    payload = json.dumps(dict(
        schema=1,
        root=str(root.resolve()),
        build=stamp['build'],
        versionCode=stamp['versionCode'],
        settings=settings_hash,
        files=_snapshot_file_hashes(snapshot),
    ), sort_keys=True) + '\n'
    path = _snapshot_path(target_dir, kind, target)
    temp_path = None
    try:
        with tempfile.NamedTemporaryFile('w', dir=target_dir, prefix=f'.{path.name}.', delete=False) as handle:
            handle.write(payload)
            temp_path = Path(handle.name)
        temp_path.replace(path)
    except OSError:
        if temp_path is not None:
            temp_path.unlink(missing_ok=True)


def build(root, kind, builder, target, target_dir, arguments=(), env=None):
    env = dict(os.environ if env is None else env)
    root, target_dir = Path(root), Path(target_dir)
    output = root / ('target' if kind == 'core' else 'texo-agent/target') / target / 'release'
    manifest = root / ('Cargo.toml' if kind == 'core' else 'texo-agent/Cargo.toml')
    snapshot = source_snapshot(root, input_paths(root, kind))
    stamp = dict(schema=1, kind=kind, target=target, **identity(root, kind, snapshot))
    generation = cache.product_generation(root, env)
    settings_hash = settings(root, env, builder)
    key = cache.fingerprint([stamp, builder, list(arguments), settings_hash]) if generation else 'uncached'
    with cache.completed_session('artifacts', f'rust-{kind}-{key}', root, env) as directory:
        return _build(root, kind, builder, target, target_dir, arguments, env, output, manifest,
                      stamp, generation, directory, snapshot, settings_hash)


def _build(root, kind, builder, target, target_dir, arguments, env, output, manifest, stamp, generation, directory, snapshot, settings_hash):
    receipt = output / f'texo-{kind}-build.json'
    receipt.unlink(missing_ok=True)
    if directory and restore(directory, output, stamp, BINARIES[kind]):
        print(f'[build-cache] hit Rust {kind} {target} ({stamp["build"][:8]})', file=sys.stderr, flush=True)
    else:
        print(f'[build-cache] build Rust {kind} {target} ({stamp["build"][:8]})', file=sys.stderr, flush=True)
        env.update(TEXO_BUILD_SHA=stamp['build'], TEXO_BUILD_VERSION_CODE=str(stamp['versionCode']))
        common = ['--release', '--target', target, '--target-dir', str(target_dir), '--manifest-path', str(manifest)]
        # On a miss retain the clean against copied source mtimes. A newly
        # scaffolded, empty target has nothing to clean: Cargo 1.99 refuses it
        # until the first build writes CACHEDIR.TAG. Never create that ownership
        # marker ourselves or skip Cargo's checks for a nonempty directory.
        if generation and target_dir.exists():
            if any(target_dir.iterdir()):
                packages = _clean_packages(root, kind, target, target_dir, stamp, snapshot, settings_hash)
                if packages:
                    run_cargo(['cargo', 'clean', *common, *packages], root, env)
            else:
                # Let Cargo create and mark its own directory. rmdir refuses
                # to remove it if another writer has made it nonempty.
                target_dir.rmdir()
        if env.get('TEXO_BUILD_CACHE_DIR'):
            cache.disable_incremental_under_pressure(
                env, Path(env['TEXO_BUILD_CACHE_DIR']).parent, cache.limits(env)[1])
        run_cargo(['cargo', builder, *common, '--locked', *arguments], root,
                  mac_rust_env(root, target_dir, target, env))
        check_inputs(root, kind, target, stamp, snapshot, 'during compilation')
        if generation:
            _write_snapshot(target_dir, kind, target, root, stamp, snapshot, settings_hash)
        output.mkdir(parents=True, exist_ok=True)
        built = target_dir / target / 'release'
        for name in BINARIES[kind]:
            if built / name != output / name:
                shutil.copy2(built / name, output / name)
        if directory:
            store(directory, output, stamp, BINARIES[kind])
    check_inputs(root, kind, target, stamp, snapshot, 'while restoring the component')
    receipt.write_text(json.dumps(stamp, sort_keys=True) + '\n')
    return 0


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description='Query the Rust packaging contract')
    parser.add_argument('--binary-name', required=True, choices=BINARIES)
    print(binary_name(parser.parse_args().binary_name))

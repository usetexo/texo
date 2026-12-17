"""Content-checked Swift products and a stable, verified SwiftPM input mirror."""
import argparse
from contextlib import contextmanager, nullcontext
import hashlib
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

import artifact_cache
import build_cache
import build_warnings
import edition
from chat_checks import source_state

PRODUCTS = ('TexoApp', 'TexoHelper', 'TexoPackageTests.xctest', 'ProfileFenceProcessFixture')
WARNINGS = 'swift-warnings.json'
VIRTUAL_PACKAGE_PREFIX = '/texo-src/app'
INPUTS = ('app/Package.swift', 'app/Package.resolved', 'app/Sources', 'app/Tests', 'app/Plugins', 'app/Architecture',
    'app/Vendor/cef/include', 'app/Vendor/cef/build/libcef_dll_wrapper/libcef_dll_wrapper.a',
    'app/Vendor/layout/libtexo_layout.a')


def required_products(root):
    # Older source trees can lack the standalone browser host.
    if (root / 'app/Sources/TexoBrowserHost').is_dir():
        return (*PRODUCTS, 'TexoBrowserHost')
    return PRODUCTS


def input_digest(root):
    rows = []
    for name in INPUTS:
        path = root / name
        rows.append((name, artifact_cache.snapshot(path) if path.exists() else None))
    rows.append(('builder', build_cache.digest(Path(__file__))))
    # Cached products carry their warning record, so its rules are an input too.
    rows.append(('warnings', build_cache.digest(Path(build_warnings.__file__))))
    return hashlib.sha256(json.dumps(rows, sort_keys=True).encode()).hexdigest()


def sync_path(source, destination):
    """Keep untouched input mtimes; changed bytes always get a fresh timestamp."""
    if source.is_symlink():
        raise ValueError('Swift input symlinks must be resolved in the source tree: ' + str(source))
    if not source.exists():
        if destination.is_dir(): shutil.rmtree(destination)
        elif destination.exists(): destination.unlink()
        return
    if source.is_dir():
        if destination.is_symlink(): destination.unlink()
        if destination.exists() and not destination.is_dir(): destination.unlink()
        destination.mkdir(parents=True, exist_ok=True)
        destination.chmod((source.stat().st_mode & 0o777) | 0o700)
        names = {p.name for p in source.iterdir()}
        for previous in destination.iterdir():
            if previous.name not in names:
                if previous.is_dir() and not previous.is_symlink(): shutil.rmtree(previous)
                else: previous.unlink()
        for child in source.iterdir(): sync_path(child, destination / child.name)
        destination.chmod(source.stat().st_mode & 0o777)
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.is_file() and not destination.is_symlink():
        if destination.stat().st_mode & 0o777 == source.stat().st_mode & 0o777 and build_cache.digest(destination) == build_cache.digest(source):
            return
        prior = destination.stat().st_mtime_ns
        shutil.copyfile(source, destination)
    else:
        prior = 0
        if destination.is_dir() and not destination.is_symlink():
            shutil.rmtree(destination)
        elif destination.is_symlink():
            destination.unlink()
        artifact_cache.copy_or_clone(source, destination)
    destination.chmod(source.stat().st_mode & 0o777)
    timestamp = max(time.time_ns(), prior + 1)
    os.utime(destination, ns=(timestamp, timestamp))


def profile_flags(env):
    value = env.get('TEXO_SWIFT_BUILD_PROFILE', '1')
    if value not in ('0', '1'):
        raise ValueError('TEXO_SWIFT_BUILD_PROFILE must be 0 or 1')
    return [] if value == '0' else ['-Xswiftc', '-Xfrontend', '-Xswiftc', '-warn-long-function-bodies=200',
        '-Xswiftc', '-Xfrontend', '-Xswiftc', '-warn-long-expression-type-checking=200']


def optimization_flags(env, configuration='release'):
    if configuration != 'release':
        return []
    value = env.get('TEXO_SWIFT_WMO', '0')
    if value not in ('0', '1'):
        raise ValueError('TEXO_SWIFT_WMO must be 0 or 1')
    return [] if value == '1' else ['-Xswiftc', '-no-whole-module-optimization']


def compiler_cache_flags(env, configuration='release'):
    # Xcode 26 supports CAS replay with explicit Swift module builds. Earlier
    # supported Xcodes continue to use SwiftPM's object and complete-product caches.
    if not env.get('TEXO_BUILD_CACHE_DIR') or env.get('TEXO_BUILD_CACHE') == '0':
        return []
    min_free_gb = float(env.get('TEXO_SWIFT_CAS_MIN_FREE_GB', '3'))
    if min_free_gb > 0:
        probe = Path(env['TEXO_BUILD_CACHE_DIR'])
        while not probe.exists() and probe != probe.parent:
            probe = probe.parent
        try:
            free = shutil.disk_usage(probe).free
        except OSError:
            free = None
        if free is not None and free < min_free_gb * build_cache.GIB:
            print(
                f'[build-cache] low disk ({free / build_cache.GIB:.2f} GiB free < {min_free_gb:g} GiB); '
                'skipping Swift compiler CAS',
                file=sys.stderr,
            )
            return []
    version = subprocess.check_output(['swiftc', '--version'], env=env, text=True)
    match = re.search(r'Swift version (\d+)\.(\d+)', version)
    if not match or tuple(map(int, match.groups())) < (6, 2):
        return []
    flags = ['-Xswiftc', '-explicit-module-build', '-Xswiftc', '-cache-compile-job']
    if configuration == 'debug' and match.groups() == ('6', '2'):
        # Swift 6.2's CAS diagnostic processor aborts on warnings from jobs
        # with multiple primary files. Keep diagnostics and cache each file.
        flags.extend(['-Xswiftc', '-disable-batch-mode'])
    return flags


def arguments(package, scratch, arch, configuration):
    return ['-c', configuration, '--arch', arch, '--package-path', str(package),
        '--scratch-path', str(scratch), '--force-resolved-versions']


def external_path_flags(package, scratch, binary_directory, options, env):
    flags = []
    for source, destination in ((package, VIRTUAL_PACKAGE_PREFIX), (scratch / 'checkouts', '/texo-src/deps')):
        for path in dict.fromkeys((source.absolute(), source.resolve())):
            mapping = f'{path}={destination}'
            flags += ['-Xswiftc', '-file-prefix-map', '-Xswiftc', mapping,
                      '-Xcc', '-ffile-prefix-map=' + mapping, '-Xcxx', '-ffile-prefix-map=' + mapping]

    # SwiftPM emits a literal scratch path in Bundle.module. Map just the
    # generated accessor to a private copy using the app's packaged resources.
    resolved = package / 'Package.resolved'
    if not resolved.is_file() or 'libghostty-spm' not in resolved.read_text():
        return flags
    subprocess.run(['swift', 'build', '--build-tests', *options, '--print-manifest-job-graph'],
                   env=env, check=True, stdout=subprocess.DEVNULL, pass_fds=build_cache.inherited_fds(env))
    generated = binary_directory / 'GhosttyTerminal.build/DerivedSources/resource_bundle_accessor.swift'
    bundle = 'GhosttyKit_GhosttyTerminal.bundle'
    source = generated.read_text()
    literal = f'let buildPath = "{binary_directory / bundle}"'
    if source.count(literal) != 1:
        raise ValueError('Unexpected SwiftPM resource accessor: ' + str(generated))
    portable = binary_directory / 'texo-resource.swift'
    portable.write_text(source.replace(literal,
        f'let buildPath = (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("{bundle}").path'))
    overlay = binary_directory / 'texo-resources.json'
    overlay.write_text(json.dumps({'version': 0, 'use-external-names': False, 'roots': [
        {'type': 'file', 'name': str(generated), 'external-contents': str(portable)}]}))
    return flags + ['-Xswiftc', '-file-prefix-map', '-Xswiftc', f'{generated.parent}=/texo-src/generated',
                    '-Xswiftc', '-vfsoverlay', '-Xswiftc', str(overlay)]


def copy_products(source, destination, names, *, move=False):
    destination.mkdir(parents=True, exist_ok=True)
    for name in names:
        src, dst = source / name, destination / name
        if dst.is_dir() and not dst.is_symlink(): shutil.rmtree(dst)
        elif dst.exists() or dst.is_symlink(): dst.unlink()
        if move: src.rename(dst)
        elif src.is_dir(): shutil.copytree(src, dst, symlinks=True, copy_function=artifact_cache.copy_or_clone)
        else: artifact_cache.copy_or_clone(src, dst)


def prepare_inputs(root, env):
    """One stable package path for builds and standalone Core tests."""
    root = Path(root)
    inputs = input_digest(root)
    generation = env.get('TEXO_BUILD_CACHE_DIR') if env.get('TEXO_BUILD_CACHE') != '0' else None
    scratch = Path(env.get('TEXO_SWIFT_SCRATCH_PATH', str(root / 'app/.build'))).resolve()
    if generation:
        mirror = Path(generation) / 'swift-inputs'
        for parent in (mirror, mirror / 'app', mirror / 'app/Vendor', mirror / 'app/Vendor/cef',
                mirror / 'app/Vendor/cef/build', mirror / 'app/Vendor/cef/build/libcef_dll_wrapper'):
            if parent.is_symlink(): raise ValueError('Swift mirror contains a directory symlink')
        for name in INPUTS: sync_path(root / name, mirror / name)
        package = mirror / 'app'
        if input_digest(mirror) != inputs:
            # The builder file is hashed by content, so input roots can differ.
            raise ValueError('Swift mirror does not match the certified inputs')
    else:
        package = root / 'app'
    return package, scratch, inputs


@contextmanager
def product_inputs(root, env):
    if (not env.get('TEXO_BUILD_PRODUCT_CACHE_ROOT') or not env.get('TEXO_BUILD_CACHE_DIR')
            or env.get('TEXO_BUILD_CACHE') == '0'):
        yield prepare_inputs(root, env)
        return
    inputs = input_digest(root)
    # Completed Swift binaries retain source paths. A content-addressed input
    # mirror gives identical code one stable package path; PCH/object state
    # remains in the caller's own scratch directory.
    identity = dict(schema=1, inputs=inputs)
    with build_cache.completed_session('swift-sources', inputs, root, env) as slot:
        if not artifact_cache.validated(slot, identity):
            with tempfile.TemporaryDirectory(prefix='texo-swift-inputs-') as temporary:
                staged = Path(temporary)
                for name in INPUTS:
                    sync_path(root / name, staged / name)
                if input_digest(staged) != inputs:
                    raise ValueError('Swift inputs changed while caching the input mirror')
                artifact_cache.store(slot, staged, identity)
        mirror = slot / 'payload'
        if input_digest(mirror) != inputs:
            raise ValueError('Shared Swift input mirror does not match current inputs')
        scratch = Path(env.get('TEXO_SWIFT_SCRATCH_PATH', str(root / 'app/.build'))).resolve()
        yield mirror / 'app', scratch, inputs
        if not artifact_cache.validated(slot, identity):
            raise ValueError('Swift build modified its shared input mirror')
        os.utime(slot, None)


def build(root, arch, configuration='release', env=None, report_dir=None):
    root = Path(root)
    env = dict(os.environ if env is None else env)
    started = time.monotonic()
    generator = root / 'tool/sync-browser-observation.py'
    if generator.exists():
        subprocess.run([sys.executable, str(generator), '--check'], check=True)
    source = source_state(root)
    # Rust and layout outputs are staged. Reclaim their compiler state under
    # pressure before materializing the Swift mirror and linking the tests.
    build_cache.prune_before_compiler(env, 'TEXO_SWIFT_SCRATCH_PATH')
    # Debug builds (check-warnings.py) keep a stable per-task package path so
    # target-level incremental warning ledgers preserve untouched target objects.
    input_context = nullcontext(prepare_inputs(root, env)) if configuration == 'debug' else product_inputs(root, env)
    with input_context as (package, scratch, inputs):
        identity = dict(schema=3, inputs=inputs, arch=arch, configuration=configuration, flags=profile_flags(env),
            portable_paths=configuration == 'release' and edition.resolve(env)['edition'] == 'external',
            optimization=optimization_flags(env, configuration),
            compiler_cache=compiler_cache_flags(env, configuration))
        key = f'{arch}-{configuration}-' + build_cache.fingerprint(identity)
        with build_cache.completed_session('swift-products', key, root, env) as slot:
            return _build(root, arch, configuration, env, started, source, package, scratch, inputs, identity, slot,
                          report_dir or root / '.build-app')


def _build(root, arch, configuration, env, started, source, package, scratch, inputs, identity, slot, report_dir):
    generation = env.get('TEXO_BUILD_CACHE_DIR') if env.get('TEXO_BUILD_CACHE') != '0' else None
    mirror = Path(generation) / 'swift-inputs' if generation and not env.get('TEXO_BUILD_PRODUCT_CACHE_ROOT') else None
    options = arguments(package, scratch, arch, configuration)
    flags = identity['flags'] + identity.get('optimization', []) + identity['compiler_cache']
    if identity['compiler_cache']:
        # SwiftPM/PCH and the compiler CAS belong to this private scratch and
        # are evicted together. Its location is not a completed-product input.
        flags += ['-Xswiftc', '-cas-path', '-Xswiftc', str(scratch / 'compiler-cas')]
        for candidate in dict.fromkeys((str(package), os.path.realpath(package))):
            flags += ['-Xswiftc', '-scanner-prefix-map', '-Xswiftc', f'{candidate}={VIRTUAL_PACKAGE_PREFIX}']
    binary_directory = Path(subprocess.check_output(['swift', 'build', *options, '--show-bin-path'], env=env, text=True).strip())
    hit = False
    names = list(required_products(root))
    binary_directory.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.swift-restore-', dir=binary_directory.parent) as temp:
        restored = Path(temp) / 'products'
        if slot and artifact_cache.restore(slot, restored, identity):
            restored_names = [p.name for p in restored.iterdir() if p.name != WARNINGS]
            # The warning record is part of the product: same inputs, same warnings.
            if all((restored / name).exists() for name in names) and (restored / WARNINGS).is_file():
                names = restored_names
                copy_products(restored, binary_directory, names, move=True)
                warnings = json.loads((restored / WARNINGS).read_text())
                hit = True
    log = report_dir / 'swift-build.log'
    log.parent.mkdir(parents=True, exist_ok=True)
    if not hit:
        if identity['portable_paths']:
            flags += external_path_flags(package, scratch, binary_directory, options, env)
        # Preserve object files, recreate only the test bundle's resource seal.
        bundle = binary_directory / 'TexoPackageTests.xctest'
        if bundle.exists(): shutil.rmtree(bundle)
        target_digests, target_prefixes = build_warnings.target_metadata(package, scratch, env)
        plan = build_warnings.prepare(binary_directory, package, inputs, sorted(target_digests),
                                      target_digests=target_digests, target_prefixes=target_prefixes)
        if plan['mode'] == 'incremental':
            print(f'[build-warnings] incremental: kept {len(plan["reused"])}/{len(target_digests)} targets, '
                  f'rebuilding {", ".join(plan["rebuilt"])}', file=sys.stderr, flush=True)
        with log.open('w') as output:
            result = subprocess.run(['swift', 'build', '--build-tests', *options, *flags], cwd=root,
                env=env, stdout=output, stderr=subprocess.STDOUT, pass_fds=build_cache.inherited_fds(env))
        if result.returncode:
            print('\n'.join(log.read_text().splitlines()[-80:]), file=sys.stderr)
            raise subprocess.CalledProcessError(result.returncode, ['swift', 'build'])
        warnings = build_warnings.finish(binary_directory, package, inputs, log.read_text(), plan)
        names += [p.name for p in binary_directory.glob('*.bundle')]
        if input_digest(root) != inputs:
            raise ValueError('Swift inputs changed during compilation')
        if slot:
            try:
                with tempfile.TemporaryDirectory(prefix='texo-swift-store-') as temp:
                    products = Path(temp) / 'products'
                    copy_products(binary_directory, products, names)
                    (products / WARNINGS).write_text(json.dumps(warnings, sort_keys=True) + '\n')
                    artifact_cache.store(slot, products, identity)
            except OSError as error:
                print('[build-cache] product store skipped: ' + str(error), file=sys.stderr, flush=True)
    else:
        log.write_text('Reused content-checked Swift App, helper and unsigned test bundle.\n')
    # Complete own-source warnings for this input set; check-release.py enforces zero.
    (report_dir / WARNINGS).write_text(json.dumps(dict(schema=1, inputs=inputs, arch=arch,
        configuration=configuration, cache_hit=hit, warnings=warnings), indent=1, sort_keys=True) + '\n')
    print(f'[build-warnings] Swift/C own-source warnings: {len(warnings)} ({report_dir.name}/{WARNINGS})',
          file=sys.stderr, flush=True)
    if source_state(root) != source or input_digest(root) != inputs:
        raise ValueError('Source changed while preparing Swift products')
    if generation:
        scratch.touch()
    if mirror:
        mirror.touch()
    record = dict(schema=1, source=source, identity=dict(identity, package=str(package), scratch=str(scratch)),
        binary_directory=str(binary_directory),
        products={name: artifact_cache.snapshot(binary_directory / name) for name in names},
        cache_hit=hit, seconds=round(time.monotonic() - started, 3))
    (report_dir / 'swift-build.json').write_text(json.dumps(record, sort_keys=True) + '\n')
    slow = []
    for line in log.read_text().splitlines():
        match = re.match(r'(.*\.swift):(\d+):(\d+): warning: (.*?) took (\d+)ms to type-check', line)
        if match:
            path, line_number, column, description, milliseconds = match.groups()
            slow.append(dict(file=path, line=int(line_number), milliseconds=int(milliseconds), description=description))
    (report_dir / 'swift-timings.json').write_text(json.dumps(dict(seconds=record['seconds'], cache_hit=hit,
        slow_expressions=sorted(slow, key=lambda item: -item['milliseconds'])[:30]), indent=2) + '\n')
    print(f'[build-cache] {"hit" if hit else "built"} Swift {arch} App + tests ({record["seconds"]}s)', file=sys.stderr, flush=True)
    return binary_directory


def verify(root, configuration, arch):
    try:
        record = json.loads((root / '.build-app/swift-build.json').read_text())
        if (record['schema'] != 1 or record['source'] != source_state(root)
                or record['identity']['inputs'] != input_digest(root)
                or record['identity']['configuration'] != configuration or record['identity']['arch'] != arch):
            return None
        directory = Path(record['binary_directory'])
        if not all(record['products'][name] == artifact_cache.snapshot(directory / name) for name in record['products']):
            return None
        if not all(name in record['products'] for name in required_products(root)): return None
        return record
    except (OSError, ValueError, TypeError, KeyError):
        return None


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--arch', required=True, choices=('arm64', 'x86_64'))
    parser.add_argument('--configuration', default='release', choices=('debug', 'release'))
    parser.add_argument('--verify', action='store_true')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    if args.verify:
        if not verify(root, args.configuration, args.arch): raise SystemExit('Swift build receipt is missing or changed')
        print('Verified existing App and test products against current source inputs')
    else:
        print(build(root, args.arch, args.configuration))

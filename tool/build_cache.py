"""Mac build caches, isolated from source/release trees and bounded between builds."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import importlib
import json
import math
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
GIB = 1024 ** 3


class CacheBusy(ValueError):
    pass
ARTIFACTS = {
    'network': ('texo-netd', 'texo-network-licenses.tar.gz'),
}
INPUTS = {
    'network': ('network/engine.json', 'network/operator.patch', 'network/compression-LICENSES.txt',
        'tool/build-network-engine.sh', 'tool/prepare-network-overlay.py', 'tool/network-licenses.py'),
}
# These components contain independent, complete payloads. Evict one version or
# architecture at a time; deleting their parent discards unrelated cache hits.
SLOTTED_COMPONENTS = {'artifacts', 'cef', 'prepared', 'packages', 'swift-products', 'swift-sources'}
COMPACT_PRODUCT_COMPONENTS = {'artifacts', 'cef', 'swift-products'}
BULKY_PRODUCT_COMPONENTS = {'prepared', 'packages', 'swift-sources'}
COMPILER_COMPONENTS = {'core', 'agent', 'swift', 'swift-inputs'}
# Cargo target directories. Cargo creates and tags these itself (see rust_targets).
RUST_TARGETS = ('core', 'agent')
# https://bford.info/cachedir/ — Cargo 1.99 checks this prefix before cleaning.
CACHEDIR_SIGNATURE = 'Signature: 8a477f597d28d172789f06886806bc55'
PRODUCT_GENERATION = 'products-v1'


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def fingerprint(values):
    return hashlib.sha256(json.dumps(values, sort_keys=True).encode()).hexdigest()[:24]


def resolve_zig_prefix(env):
    explicit = (env.get('ZIG_PREFIX') or '').strip()
    if explicit:
        return Path(explicit)
    brew = shutil.which('brew', path=env.get('PATH'))
    if brew:
        try:
            prefix = subprocess.check_output(
                [brew, '--prefix', 'zig@0.15'],
                env=env,
                stderr=subprocess.DEVNULL,
                text=True,
            ).strip()
            if prefix and os.access(Path(prefix) / 'bin/zig', os.X_OK):
                return Path(prefix)
        except (OSError, subprocess.CalledProcessError):
            pass
    for candidate in (Path('/opt/homebrew/opt/zig@0.15'), Path('/usr/local/opt/zig@0.15')):
        if os.access(candidate / 'bin/zig', os.X_OK):
            return candidate
    return Path('/opt/homebrew/opt/zig@0.15')


def toolchain(env):
    commands = [('rustc', '-vV'), ('swift', '--version'), ('xcrun', '--show-sdk-path'),
        ('xcrun', '--show-sdk-version'), ('/usr/bin/clang', '--version')]
    return fingerprint([subprocess.check_output(c, env=env, text=True) for c in commands] +
        [subprocess.check_output([str(resolve_zig_prefix(env) / 'bin/zig'), 'version'], env=env, text=True)] +
        [{k: env.get(k, '') for k in ('TEXO_MAC_ARCH', 'SDKROOT', 'DEVELOPER_DIR', 'RUSTFLAGS',
            'CARGO_ENCODED_RUSTFLAGS', 'MACOSX_DEPLOYMENT_TARGET', 'RUSTC_WRAPPER',
            'CFLAGS', 'CXXFLAGS', 'CPPFLAGS', 'LDFLAGS', 'GOAMD64', 'GOARM64', 'GOEXPERIMENT')}])


def cache_root(root, env):
    # The public cache lives outside the workspace; .work/ copies get a task root from build.sh.
    path = Path(env.get('TEXO_BUILD_CACHE_ROOT', str(Path.home() / '.texo-build-cache/texo')))
    if not path.is_absolute() or path.is_symlink():
        raise ValueError('TEXO_BUILD_CACHE_ROOT must be an absolute, non-symlink directory')
    path.mkdir(parents=True, exist_ok=True)
    marker = path / '.ctx-build-cache-v1'
    if not marker.exists() and any(path.iterdir()):
        raise ValueError('Refusing to manage an unrecognized cache directory: ' + str(path))
    marker.touch()
    return path


def product_cache_root(root, env):
    """Completed products share a root even when compiler state is private."""
    if env.get('TEXO_BUILD_PRODUCT_CACHE_ROOT'):
        return cache_root(root, dict(env, TEXO_BUILD_CACHE_ROOT=env['TEXO_BUILD_PRODUCT_CACHE_ROOT']))
    return cache_root(root, env)


def product_generation(root, env):
    if env.get('TEXO_BUILD_CACHE') == '0':
        return None
    generation = env.get('TEXO_BUILD_CACHE_DIR')
    if not generation:
        return None
    if env.get('TEXO_BUILD_PRODUCT_CACHE_ROOT'):
        return product_cache_root(root, env) / Path(generation).name
    return Path(generation)


@contextmanager
def completed_session(component, key, root=ROOT, env=None):
    """Lease a completed component for lookup, build and atomic publication."""
    env = dict(os.environ if env is None else env)
    generation = product_generation(root, env)
    if generation is None:
        yield None
        return
    if component not in SLOTTED_COMPONENTS or not re.fullmatch(r'[a-zA-Z0-9._-]+', key) or key in ('.', '..'):
        raise ValueError('Invalid completed product slot')
    slot = generation / component / key
    # Legacy direct callers already own their compiler root. New root entries
    # explicitly select the public pool; never prune an unrecognized parent.
    managed = bool(env.get('TEXO_BUILD_PRODUCT_CACHE_ROOT'))
    path = product_cache_root(root, env) if managed else generation.parent
    path.mkdir(parents=True, exist_ok=True)
    with product_lock(path, slot) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            yield slot
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)
    if managed:
        prune_if_idle(path, env)


def size(path):
    total = 0
    for p in path.rglob('*'):
        try:
            if p.is_file() and not p.is_symlink():
                stat = p.stat()
                # LLVM's CAS reserves sparse 12/24 GiB arenas. Charge written
                # blocks, not holes, and keep the existing byte count for small files.
                total += min(stat.st_size, stat.st_blocks * 512)
        except FileNotFoundError:
            pass
    return total


def cargo_tagged(directory):
    try:
        with (directory / 'CACHEDIR.TAG').open('rb') as stream:
            return stream.read(len(CACHEDIR_SIGNATURE)) == CACHEDIR_SIGNATURE.encode()
    except OSError:
        return False


def rust_targets(path, generation):
    """Leave the Rust target directories for Cargo to create and tag."""
    # Cargo 1.99 writes CACHEDIR.TAG only into a target directory it creates and
    # refuses to clean an untagged one. Earlier sessions pre-created these, so
    # whichever Cargo command ran first (check-release's `cargo test`, the layout
    # kernel, a direct `./build.sh -- cargo ...`) left them untagged. Under the
    # exclusive lock, drop an empty one and evict an untagged one with content,
    # as budget eviction would; never write the ownership marker ourselves.
    for name in RUST_TARGETS:
        directory = generation / name
        if directory.is_symlink() or not directory.is_dir() or cargo_tagged(directory):
            continue
        if not any(directory.iterdir()):
            directory.rmdir()
            continue
        amount = size(directory)
        print(f'[build-cache] evict untagged Rust target {directory.relative_to(path)} '
              f'({amount / GIB:.2f} GiB)', file=sys.stderr)
        shutil.rmtree(directory)


def product_lock(path, slot):
    directory = path / '.product-locks'
    directory.mkdir(exist_ok=True)
    name = hashlib.sha256(str(slot.relative_to(path)).encode()).hexdigest()
    return (directory / (name + '.lock')).open('a+')


def limits(env):
    # The release root may hold both completed products and compiler state.
    # Apply the same limit at phase boundaries and during product lookups.
    limit = float(env.get('TEXO_BUILD_CACHE_MAX_GB', '16')) * GIB
    reserve = float(env.get('TEXO_BUILD_CACHE_RESERVE_GB', '8')) * GIB
    if not math.isfinite(limit) or not math.isfinite(reserve) or limit <= 0 or reserve < 0:
        raise ValueError('Cache size must be positive and disk reserve nonnegative')
    return limit, reserve


def prune_if_idle(path, env):
    # Compiler sessions still own the global mutex. Their final prune includes
    # products written meanwhile; otherwise this short opportunistic pass does.
    with (path / '.lock').open('a+') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        prune(path, *limits(env))


def disable_incremental_under_pressure(env, path, reserve):
    """Disable Cargo incremental compilation when disk space is already below reserve."""
    # After pruning, any free space still below the reserve means debug/incremental
    # will be evicted immediately after this compiler phase anyway; leaving it on
    # only inflates peak disk usage (e.g. >2 GiB of query-cache.bin writes).
    if env.get('CARGO_INCREMENTAL') is not None:
        return False
    probe = path if path.exists() else path.parent
    try:
        free = shutil.disk_usage(probe).free
    except OSError:
        return False
    if free >= reserve:
        return False
    env['CARGO_INCREMENTAL'] = '0'
    print(f'[build-cache] low disk ({free / GIB:.2f} GiB free < {reserve / GIB:g} GiB reserve); '
          'disabling Cargo incremental compilation', file=sys.stderr)
    return True


def prune_before_compiler(env, target_variable):
    """Reapply the private cache budget between sequential compiler phases."""
    directory = env.get('TEXO_BUILD_CACHE_DIR')
    lock = env.get('TEXO_BUILD_CACHE_LOCK_FD')
    if env.get('TEXO_BUILD_CACHE') == '0' or not directory or not lock:
        return
    generation = Path(directory)
    if not os.path.samefile(int(lock), generation.parent / '.lock'):
        raise ValueError('Compiler cache lock does not match ' + str(generation.parent))
    target = env.get(target_variable)
    protected = [p for p in env.get('TEXO_BUILD_PROTECTED_TARGETS', '').split(os.pathsep) if p]
    limit, reserve = limits(env)
    prune(generation.parent, limit, reserve, generation,
          next_target=Path(target) if target else None, protected=protected)
    if target_variable in ('TEXO_CORE_TARGET_DIR', 'TEXO_AGENT_TARGET_DIR'):
        disable_incremental_under_pressure(env, generation.parent, reserve)


@contextmanager
def product_session(kind, key, root=ROOT, env=None):
    """Lease one content-addressed product without holding the compiler mutex."""
    env = dict(os.environ if env is None else env)
    forwarded = inherited_fds(env)
    if env.get('TEXO_BUILD_CACHE') == '0':
        yield None, forwarded
        return
    if not re.fullmatch(r'[a-z][a-z0-9-]*', kind) or not re.fullmatch(r'[a-f0-9]{24,64}', key):
        raise ValueError('Invalid product cache key')
    limits(env)
    path = product_cache_root(root, env)
    prune_if_idle(path, env)
    slot = path / PRODUCT_GENERATION / 'artifacts' / (kind + '-' + key)
    with product_lock(path, slot) as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print('[build-cache] waiting for identical product: ' + kind, file=sys.stderr, flush=True)
            fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            yield slot, tuple(dict.fromkeys((lock.fileno(), *forwarded)))
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)
            prune_if_idle(path, env)


def prune(path, limit, reserve, active_generation=None, next_target=None, protected=()):
    # The caller holds the exclusive cache lock. Cargo/Swift working directories
    # remain indivisible; completed payloads have their own integrity manifests.
    # Evict stale generations (0), then compiler working dirs (1), then bulky
    # per-commit bundles (2), preserving compact cross-commit artifacts (3) longest.
    entries = []
    for generation in path.iterdir():
        if not generation.is_dir() or generation.is_symlink():
            continue
        for component in generation.iterdir():
            if not component.is_dir() or component.is_symlink():
                continue
            if component.name in SLOTTED_COMPONENTS:
                entries.extend(p for p in component.iterdir()
                    if p.is_dir() and not p.is_symlink() and not p.name.startswith('.'))
            else:
                entries.append(component)

    protected_set = {Path(p).resolve() for p in protected if p}
    next_resolved = Path(next_target).resolve() if next_target is not None else None

    def tier(entry):
        parts = entry.relative_to(path).parts
        stale = active_generation is not None and parts[0] not in (active_generation.name, PRODUCT_GENERATION)
        if stale:
            return 0
        if parts[1] in COMPILER_COMPONENTS:
            return 1
        if parts[1] in BULKY_PRODUCT_COMPONENTS:
            return 2
        return 3

    def priority(entry):
        is_next = next_resolved is not None and entry.resolve() == next_resolved
        try:
            modified = entry.stat().st_mtime
        except FileNotFoundError:
            modified = 0
        return (tier(entry), is_next, modified)

    entries.sort(key=priority)
    sizes = {p: size(p) for p in entries}
    total = sum(sizes.values())
    for entry in entries:
        free = shutil.disk_usage(path).free
        if total <= limit and free >= reserve:
            break
        entry_resolved = entry.resolve()
        is_next = next_resolved is not None and entry_resolved == next_resolved
        if entry_resolved in protected_set and not is_next:
            continue
        current_tier = tier(entry)
        # Do not wipe compact cross-commit artifacts (network, Rust binaries,
        # layout kernel, CEF, Swift binaries) merely to chase disk reserve when
        # cache size is within budget and >= 1 GiB remains free.
        if total <= limit and current_tier == 3 and free >= min(reserve, 1 * GIB):
            continue
        lease = product_lock(path, entry) if entry.relative_to(path).parts[1] in SLOTTED_COMPONENTS else None
        try:
            if lease:
                try:
                    fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    continue
            if entry.name in ('core', 'agent') and entry.parent == active_generation:
                # Keep the finished test binaries and dependency metadata warm
                # when dropping only rustc's incremental state meets the limit.
                incremental = entry / 'debug/incremental'
                if incremental.is_dir() and not incremental.is_symlink() and not incremental.parent.is_symlink():
                    amount = size(incremental)
                    shutil.rmtree(incremental)
                    sizes[entry] -= amount
                    total -= amount
                    print(f'[build-cache] evict {incremental.relative_to(path)} ({amount / GIB:.2f} GiB)', file=sys.stderr)
                    if total <= limit and shutil.disk_usage(path).free >= reserve:
                        break
            print(f'[build-cache] evict {entry.relative_to(path)} ({sizes[entry] / GIB:.2f} GiB)', file=sys.stderr)
            if entry.exists():
                shutil.rmtree(entry)
            total -= sizes[entry]
        finally:
            if lease:
                lease.close()
    return total


def rust_compiler_cache(root, env):
    """Use the workspace-installed local compiler cache, if provisioned."""
    shared = env.get('TEXO_BUILD_SHARED_CACHE_ROOT') or env.get('PROTON_BUILD_SHARED_CACHE_ROOT')
    if not shared or any(k.startswith('SCCACHE_') for k in env) or any(k in env for k in (
            'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER', 'CARGO_BUILD_RUSTC_WRAPPER', 'CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER')):
        return
    pool = Path(shared) / 'workspace-v1'
    tool = pool / 'tools' / f'{sys.platform}-{platform.machine()}' / 'sccache-0.20.1/sccache'
    socket = pool / 'rustc-cache.sock'
    if not os.access(tool, os.X_OK) or len(os.fsencode(socket)) >= 104:
        return
    # Keep explicitly configured Cargo wrappers (including workspace wrappers).
    cargo_home = Path(env.get('CARGO_HOME', Path.home() / '.cargo'))
    configs = [p / '.cargo' for p in (root, *root.parents)] + [cargo_home]
    if any('wrapper' in path.read_text() for directory in configs
           for path in (directory / 'config', directory / 'config.toml') if path.is_file()):
        return
    env.update(RUSTC_WRAPPER=str(tool), SCCACHE_DIR=str(pool / 'rustc-objects'),
               SCCACHE_CACHE_SIZE='2G', SCCACHE_SERVER_UDS=str(socket), SCCACHE_CONF=os.devnull,
               SCCACHE_MULTILEVEL_CHAIN='disk', SCCACHE_ALLOW_INCREMENTAL='1',
               SCCACHE_IGNORE_SERVER_IO_ERROR='1', SCCACHE_CLIENT_SIDE='1')


@contextmanager
def session(root=ROOT, env=None):
    env = dict(os.environ if env is None else env)
    if env.get('TEXO_BUILD_CACHE') == '0':
        yield env
        return
    path = cache_root(root, env)
    limit, reserve = limits(env)
    wait = float(env.get('TEXO_BUILD_CACHE_WAIT_SECONDS', '600'))
    if not math.isfinite(wait) or wait < 0:
        raise ValueError('Cache lock wait must be finite and nonnegative')
    with (path / '.lock').open('a+') as lock:
        deadline = time.monotonic() + wait
        announced = False
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise CacheBusy('Another Texo build holds the cache lock: ' + str(path))
                if not announced:
                    print('[build-cache] waiting for compiler cache lock: ' + str(path),
                          file=sys.stderr, flush=True)
                    announced = True
                time.sleep(min(0.1, max(0, deadline - time.monotonic())))
        generation = path / toolchain(env)
        rust_compiler_cache(root, env)
        prune(path, limit, reserve, generation)
        generation.mkdir(exist_ok=True)
        for component in ('swift', 'artifacts', 'swift-inputs', 'swift-products', 'cef', 'prepared', 'packages'):
            directory = generation / component
            directory.mkdir(exist_ok=True)
        rust_targets(path, generation)
        env.update(TEXO_BUILD_CACHE_DIR=str(generation), TEXO_CORE_TARGET_DIR=str(generation / 'core'),
            TEXO_AGENT_TARGET_DIR=str(generation / 'agent'), TEXO_SWIFT_SCRATCH_PATH=str(generation / 'swift'),
            TEXO_BUILD_CACHE_LOCK_FD=str(lock.fileno()))
        print(f'[build-cache] {generation} (limit {limit / GIB:g} GiB)', file=sys.stderr)
        completed = False
        try:
            yield env
            completed = True
        finally:
            if completed:
                prune(path, limit, reserve, generation)


def inherited_fds(env):
    """Keep the cache mutex alive until the last compiler child exits."""
    if env.get('TEXO_BUILD_LEASE_SOCKET'):
        try:
            lease = importlib.import_module('build_lease')
        except ImportError as error:
            raise ValueError(
                'TEXO_BUILD_LEASE_SOCKET requires optional build_lease support'
            ) from error
        return lease.recover(env)
    names = ['TEXO_BUILD_LOCK_FD', 'PROTON_BUILD_LOCK_FD']
    if env.get('TEXO_BUILD_CACHE') != '0':
        names.append('TEXO_BUILD_CACHE_LOCK_FD')
    descriptors = tuple(dict.fromkeys(int(env[name]) for name in names if env.get(name)))
    for descriptor in descriptors:
        os.fstat(descriptor)
    return descriptors


def run(command, root=ROOT, env=None):
    started = time.monotonic()
    try:
        with session(root, env) as child_env:
            # Direct development cargo commands must use the same managed tree
            # as release checks. Explicit caller target directories still win.
            if child_env.get('TEXO_BUILD_CACHE_DIR') and child_env.get('TEXO_BUILD_CACHE') != '0':
                manifest = None
                for index, arg in enumerate(command):
                    if arg == '--manifest-path' and index + 1 < len(command):
                        manifest = Path(command[index + 1]).resolve()
                    elif arg.startswith('--manifest-path='):
                        manifest = Path(arg.split('=', 1)[1]).resolve()
                agent = (manifest == (root / 'texo-agent/Cargo.toml').resolve()
                         or manifest is None and Path.cwd().is_relative_to(root / 'texo-agent'))
                child_env.setdefault('CARGO_TARGET_DIR',
                    child_env['TEXO_AGENT_TARGET_DIR' if agent else 'TEXO_CORE_TARGET_DIR'])
                if command and Path(command[0]).name in ('cargo', 'cargo-zigbuild'):
                    disable_incremental_under_pressure(
                        child_env, Path(child_env['TEXO_BUILD_CACHE_DIR']).parent, limits(child_env)[1])
            # The child keeps the lock if the wrapper is killed while it builds.
            descriptors = inherited_fds(child_env)
            return subprocess.call(command, env=child_env, pass_fds=descriptors)
    finally:
        print(f'[build-time] total: {time.monotonic() - started:.1f}s', file=sys.stderr)


def artifact_path(kind, target, root=ROOT):
    cache = product_generation(root, os.environ)
    if not cache:
        return None
    # Cache bookkeeping does not affect compiler inputs. Version the artifact
    # format explicitly so unrelated eviction/validation fixes do not rebuild Go.
    key = fingerprint([1, target, [(p, digest(root / p)) for p in INPUTS[kind]]])
    return Path(cache) / 'artifacts' / f'{kind}-{key}'


def restore(kind, target, output, root=ROOT):
    cached = artifact_path(kind, target, root)
    if cached is None:
        return False
    with completed_session('artifacts', cached.name, root) as cached:
        return _restore(kind, target, output, cached)


def _restore(kind, target, output, cached):
    try:
        manifest = json.loads((cached / 'manifest.json').read_text())
        if not isinstance(manifest, dict) or set(manifest) != set(ARTIFACTS[kind]):
            return False
        for name in ARTIFACTS[kind]:
            file = cached / name
            if file.is_symlink() or dict(sha256=digest(file), mode=file.stat().st_mode & 0o777) != manifest[name]:
                return False
        output.mkdir(parents=True, exist_ok=True)
        for name in ARTIFACTS[kind]:
            shutil.copy2(cached / name, output / name)
        os.utime(cached, None)
        print(f'[build-cache] hit {kind} {target}', file=sys.stderr)
        return True
    except (OSError, ValueError):
        return False


def store(kind, target, output, root=ROOT):
    cached = artifact_path(kind, target, root)
    if cached is None:
        return
    with completed_session('artifacts', cached.name, root) as cached:
        _store(kind, output, cached)


def _store(kind, output, cached):
    cached.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.artifact-', dir=cached.parent) as temp:
        temp = Path(temp)
        for name in ARTIFACTS[kind]:
            shutil.copy2(output / name, temp / name)
        (temp / 'manifest.json').write_text(json.dumps({n: dict(sha256=digest(temp / n),
            mode=(temp / n).stat().st_mode & 0o777) for n in ARTIFACTS[kind]}))
        if cached.exists():
            shutil.rmtree(cached)
        # Keep TemporaryDirectory's original directory alive for its cleanup.
        staged = temp / 'complete'
        staged.mkdir()
        for item in list(temp.iterdir()):
            if item != staged:
                item.rename(staged / item.name)
        staged.rename(cached)
    os.utime(cached, None)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='action', required=True)
    sub.add_parser('run').add_argument('command', nargs=argparse.REMAINDER)
    rust = sub.add_parser('rust-build')
    rust.add_argument('kind', choices=('core', 'agent'))
    rust.add_argument('builder', choices=('build', 'zigbuild'))
    rust.add_argument('target')
    rust.add_argument('target_dir', type=Path)
    rust.add_argument('arguments', nargs=argparse.REMAINDER)
    for action in ('restore', 'store'):
        p = sub.add_parser(action)
        p.add_argument('kind', choices=ARTIFACTS)
        p.add_argument('target')
        p.add_argument('output', type=Path)
    sub.add_parser('prune-before').add_argument('target_variable')
    args = parser.parse_args()
    try:
        if args.action == 'run':
            command = args.command[1:] if args.command[:1] == ['--'] else args.command
            if not command:
                parser.error('run requires a command')
            return run(command)
        if args.action == 'rust-build':
            from rust_build import build
            return build(ROOT, args.kind, args.builder, args.target, args.target_dir, args.arguments)
        if args.action == 'prune-before':
            prune_before_compiler(os.environ, args.target_variable)
            return 0
        if args.action == 'restore':
            return 0 if restore(args.kind, args.target, args.output) else 1
        store(args.kind, args.target, args.output)
        return 0
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        parser.exit(1, f'[build-cache] {error}\n')


if __name__ == '__main__':
    sys.exit(main())

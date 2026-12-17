#!/usr/bin/env python3
"""Build the common workspace kernel for a native host; no UI or account data is used."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile

import artifact_cache
import build_cache

ROOT = Path(__file__).resolve().parents[1]
CACHEDIR_SIGNATURE = build_cache.CACHEDIR_SIGNATURE
WORK_PATHS = {'CARGO_TARGET_DIR', 'CARGO_BUILD_JOBS', 'GOCACHE', 'GOMODCACHE', 'GOTMPDIR'}


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def command_output(argv, env):
    return subprocess.check_output(argv, env=env, stderr=subprocess.STDOUT, text=True).strip()


def file_digests(paths):
    return [hashlib.sha256(Path(p).read_bytes()).hexdigest() for p in paths]


def host_sdk(env):
    if platform.system() != 'Darwin':
        return []
    return [command_output(['xcrun', '--show-sdk-path'], env), command_output(['xcrun', '--show-sdk-version'], env)]


def native_inputs(root, target, env, features=()):
    root = Path(root)
    inputs = [root / 'Cargo.toml', root / 'Cargo.lock', root / 'tool/build-layout-kernel.py']
    inputs += sorted(p for p in (root / 'crates/texo-layout').rglob('*') if p.is_file())
    if (root / 'crates/texo-storage').is_dir():
        inputs += sorted(p for p in (root / 'crates/texo-storage').rglob('*') if p.is_file())
    if (root / 'crates/texo-crypto').is_dir():
        inputs += sorted(p for p in (root / 'crates/texo-crypto').rglob('*') if p.is_file())
    if (root / 'crates/texo-proto').is_dir():
        inputs += sorted(p for p in (root / 'crates/texo-proto').rglob('*') if p.is_file())
    if 'client-tools' in features and (root / 'crates/texo-client-tools').is_dir():
        inputs += sorted(p for p in (root / 'crates/texo-client-tools').rglob('*') if p.is_file())
    if 'transport' in features and (root / 'crates/texo-transport').is_dir():
        inputs += sorted(p for p in (root / 'crates/texo-transport').rglob('*') if p.is_file())
    configs = [p / '.cargo' / name for p in (root, *root.parents) for name in ('config', 'config.toml')]
    cargo_home = Path(env.get('CARGO_HOME', str(Path.home() / '.cargo')))
    configs += [cargo_home / name for name in ('config', 'config.toml')]
    inputs += [p for p in configs if p.is_file()]
    inputs += [root / name for name in ('rust-toolchain', 'rust-toolchain.toml') if (root / name).is_file()]
    if env.get('TEXO_LAYOUT_NDK'):
        inputs.append(Path(env['TEXO_LAYOUT_NDK']) / 'source.properties')
    compiler = env.get('CC_' + target.replace('-', '_'), env.get('CC', 'cc'))
    flags = {k: v for k, v in env.items() if k not in WORK_PATHS and (k.startswith(('RUST', 'CARGO_PROFILE_',
        'CARGO_ENCODED_', 'CARGO_TARGET_', 'CARGO_BUILD_', 'CFLAGS', 'CXXFLAGS', 'CPPFLAGS', 'LDFLAGS', 'CC_', 'AR_'))
        or k in ('SDKROOT', 'DEVELOPER_DIR', 'MACOSX_DEPLOYMENT_TARGET'))}
    content = [[p.relative_to(root).as_posix() if p.is_relative_to(root) else
        'external-' + str(i) + '-' + p.name, file_digests([p])[0]] for i, p in enumerate(inputs)]
    return dict(schema=1, target=target, features=list(features), inputs=content,
        rust=command_output(['rustc', '-Vv'], env), compiler=command_output([compiler, '--version'], env), flags=flags,
        sdk=host_sdk(env) if target.endswith('darwin') else [])


def run(command, **kwargs):
    subprocess.run(command, check=True, **kwargs)


def let_cargo_create(target_dir):
    # Cargo writes CACHEDIR.TAG only into a target directory it creates, and
    # 1.99 refuses to clean an untagged one. A caller may pass a pre-created
    # directory; as in rust_build.py, remove one that is still empty. rmdir
    # refuses if another writer has already filled it.
    if target_dir.is_dir() and not any(target_dir.iterdir()):
        target_dir.rmdir()


def mark_built_target(target_dir, target):
    # A directory outside the managed cache (build_cache.rust_targets evicts
    # untagged ones there) may predate let_cargo_create, so Cargo never tagged
    # it. Only the receipt this script writes after a successful `cargo build`
    # here, with that build's output tree present, is taken as proof; any other
    # untagged directory keeps Cargo's guard (see rust_build.py).
    if not (target_dir / target / 'release').is_dir():
        return
    try:
        with (target_dir / 'CACHEDIR.TAG').open('x') as stream:
            stream.write(CACHEDIR_SIGNATURE + '\n# Cargo target directory; tagged by tool/build-layout-kernel.py'
                         ' after a recorded build here.\n# For information about cache directory tags see'
                         ' https://bford.info/cachedir/\n')
    except FileExistsError:
        pass  # Cargo still validates an existing tag.


def archive_inputs(target, env, features):
    record = native_inputs(ROOT, target, env, features=features)
    if target.endswith('-apple-darwin'):
        # Bind the Mac archive to the edition and remap policy, not local paths.
        record['edition'] = env.get('TEXO_EDITION', '')
        record['rust_build'] = build_cache.digest(Path(__file__).with_name('rust_build.py'))
    return record


def build(target, output, target_dir, env=None, features=()):
    env = dict(os.environ if env is None else env)
    record = archive_inputs(target, env, features)
    key = fingerprint(record)
    identity = dict(schema=1, inputs=key)
    with build_cache.product_session('layout-static', key, ROOT, env) as (slot, fds):
        if slot and artifact_cache.restore(slot, output, identity):
            try:
                with (output / 'libtexo_layout.a').open('rb') as archive:
                    if archive.read(8) == b'!<arch>\n':
                        print('[build-cache] hit layout static library ' + target, flush=True)
                        return
            except OSError:
                pass
        compile_archive(target, output, target_dir, env, key,
            tuple(set(fds + build_cache.inherited_fds(env))), features=features)
        if archive_inputs(target, env, features) != record:
            raise ValueError('Layout source or compiler changed while building')
        with tempfile.TemporaryDirectory(prefix='texo-layout-product-') as temporary:
            payload = Path(temporary)
            shutil.copy2(output / 'libtexo_layout.a', payload / 'libtexo_layout.a')
            artifact_cache.store_product(slot, payload, identity)


def compile_archive(target, output, target_dir, env, digest, fds, features=()):
    # Task copies preserve mtimes; source contents, flags and compiler identify
    # this package. Invalidate local workspace crates in this build, retaining third-party dependencies.
    receipt = target_dir/('.texo-layout-'+target+'.sha256')
    let_cargo_create(target_dir)
    if receipt.exists() and receipt.read_text() != digest:
        packages = ['texo-layout']
        if (ROOT / 'crates/texo-crypto').is_dir():
            packages.append('texo-crypto')
        if (ROOT / 'crates/texo-proto').is_dir():
            packages.append('texo-proto')
        if (ROOT / 'crates/texo-storage').is_dir():
            packages.append('texo-storage')
        if 'client-tools' in features and (ROOT / 'crates/texo-client-tools').is_dir():
            packages.append('texo-client-tools')
        if 'transport' in features and (ROOT / 'crates/texo-transport').is_dir():
            packages.append('texo-transport')
        clean = ['cargo', 'clean', '--release']
        for pkg in packages:
            clean += ['-p', pkg]
        clean += ['--target', target, '--manifest-path', str(ROOT/'Cargo.toml'), '--target-dir', str(target_dir)]
        mark_built_target(target_dir, target)
        run(clean, env=env, pass_fds=fds)
    cmd = ['cargo', 'build', '--locked', '--release', '--manifest-path', str(ROOT/'Cargo.toml'),
           '-p', 'texo-layout', '--target', target, '--target-dir', str(target_dir)]
    if features:
        cmd += ['--features', ','.join(features)]
    if target.endswith('-apple-darwin'):
        from rust_build import mac_rust_env
        env = mac_rust_env(ROOT, target_dir, target, env)
    run(cmd, env=env, pass_fds=fds)
    receipt.write_text(digest)
    output.mkdir(parents=True, exist_ok=True)
    shutil.copy2(target_dir/target/'release/libtexo_layout.a', output/'libtexo_layout.a')


def jvm_bridge_source(root=ROOT):
    path = Path(root) / 'android' / 'app' / 'src' / 'main' / 'cpp' / 'layout_kernel.c'
    return path if path.is_file() else None


def jvm(target, output, target_dir):
    env = dict(os.environ)
    features = ('client-tools', 'transport')
    source = jvm_bridge_source(ROOT)
    if source is None:
        raise ValueError(
            'JVM layout JNI bridge source is unavailable in this checkout; '
            '--platform jvm requires a checkout containing the Android JNI bridge'
        )
    java = Path(env.get('TEXO_JNI_JAVA_HOME') or env.get('JAVA_HOME', ''))
    if not (java/'include/jni.h').is_file() and platform.system() == 'Darwin':
        candidates = list(Path('/Library/Java/JavaVirtualMachines').glob('*/Contents/Home'))
        candidates += list(Path('/opt/homebrew/opt').glob('openjdk*/libexec/openjdk.jdk/Contents/Home'))
        java = next((p for p in candidates if (p/'include/jni.h').is_file()), java)
    if not (java/'include/jni.h').is_file():
        raise ValueError('JNI development headers are required; set TEXO_JNI_JAVA_HOME to a full JDK')
    suffix = 'dylib' if platform.system() == 'Darwin' else 'so'
    include = java / 'include' / ('darwin' if suffix == 'dylib' else 'linux')
    record = dict(library='libtexo_engine.' + suffix,
        native=native_inputs(ROOT, target, env, features=features),
        bridge=file_digests([source, java/'include/jni.h', include/'jni_md.h']),
        cc=command_output(['cc', '--version'], env))
    identity = dict(schema=1, inputs=fingerprint(record))
    with build_cache.product_session('layout-jvm', identity['inputs'], ROOT, env) as (slot, fds):
        if slot and artifact_cache.restore(slot, output, identity):
            library = output / ('libtexo_engine.' + suffix)
            if (library.is_file() and library.stat().st_size
                    and (output / 'libtexo_layout.a').is_file()):
                print('[build-cache] hit JVM layout JNI ' + target, flush=True)
                return
        build(target, output, target_dir, env, features=features)
        run(['cc', '-shared', '-fPIC', '-I'+str(java/'include'), '-I'+str(include),
             str(source), str(output/'libtexo_layout.a'), '-o', str(output/('libtexo_engine.'+suffix))],
            env=env, pass_fds=tuple(set(fds + build_cache.inherited_fds(env))))
        current = dict(library='libtexo_engine.' + suffix,
            native=native_inputs(ROOT, target, env, features=features),
            bridge=file_digests([source, java/'include/jni.h', include/'jni_md.h']),
            cc=command_output(['cc', '--version'], env))
        if current != record:
            raise ValueError('Layout JNI inputs changed while building')
        artifact_cache.store_product(slot, output, identity)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--platform', choices=['macos', 'android', 'jvm'], required=True)
    parser.add_argument('--arch', default=platform.machine())
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--target-dir', type=Path, default=ROOT/'.build-layout')
    parser.add_argument('--ndk', type=Path)
    args = parser.parse_args()
    target_dir = args.target_dir.resolve()
    output = args.output.resolve()
    if args.platform in ('macos', 'jvm'):
        arch = {'arm64':'aarch64', 'aarch64':'aarch64', 'x86_64':'x86_64'}[args.arch]
        target = arch + ('-apple-darwin' if platform.system() == 'Darwin' else '-unknown-linux-gnu')
        if args.platform == 'jvm':
            jvm(target, output, target_dir)
            return
        env = dict(os.environ)
        if args.platform == 'macos':
            # Same minimum as app/Package.swift and tool/build-app.sh; otherwise a manual
            # run builds C objects for the SDK version and the app link warns.
            env.setdefault('MACOSX_DEPLOYMENT_TARGET', '14.4')
        build(target, output, target_dir, env=env, features=('client-tools',))
        if args.platform == 'macos':
            digest = hashlib.sha256((output/'libtexo_layout.a').read_bytes()).hexdigest()
            header = ROOT/'app/Sources/CTexoLayout/kernel_build.h'
            text = '#define TEXO_LAYOUT_ARCHIVE_SHA256 "'+digest+'"\n'
            if not header.exists() or header.read_text() != text:
                header.write_text(text)
    else:
        if not args.ndk: parser.error('--ndk is required for Android')
        host = 'darwin-x86_64' if platform.system() == 'Darwin' else 'linux-x86_64'
        clang = args.ndk/'toolchains/llvm/prebuilt'/host/'bin'
        for abi, target, compiler in [
            ('arm64-v8a','aarch64-linux-android','aarch64-linux-android29-clang'),
            ('armeabi-v7a','armv7-linux-androideabi','armv7a-linux-androideabi29-clang'),
            ('x86_64','x86_64-linux-android','x86_64-linux-android29-clang'),
            ('x86','i686-linux-android','i686-linux-android29-clang'),
        ]:
            env = dict(os.environ)
            env['TEXO_LAYOUT_NDK'] = str(args.ndk)
            env['CARGO_TARGET_'+target.upper().replace('-','_')+'_LINKER'] = str(clang/compiler)
            env['CC_'+target.replace('-', '_')] = str(clang/compiler)
            env['AR_'+target.replace('-', '_')] = str(clang/'llvm-ar')
            build(target, output/abi, target_dir, env, features=('client-tools', 'transport'))


if __name__ == '__main__': main()

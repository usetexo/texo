"""Cache the checked CEF headers, wrapper and runtime consumed by Mac builds."""
import ctypes
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

import artifact_cache
import build_cache
import edition

RELEASE = '156.0.31-25'
VERSION = '156.0.31+ge603d97+chromium-156.0.8078.152'
ARCHIVES = {
    'arm64': '1dc9507ee9e242738a335ba0fa9316f71b574048b2c309cd3178c76e49c3cc6a',
    'x86_64': '926f391c088415c7803a4545e13d4d6b7b8c9994bfc731e3e948b766660709e3',
}
FRAMEWORK = 'Chromium Embedded Framework.framework'
NOTICE = 'Magnetite-NOTICES.txt'
WRAPPER = 'build/libcef_dll_wrapper/libcef_dll_wrapper.a'
FILES = ('include', WRAPPER, 'Release/' + FRAMEWORK, 'cef-version.txt', 'cef-arch.txt',
    'cef-runtime.txt', 'cef-wrapper.txt', 'LICENSE.txt', 'CREDITS.html')


def electron_option(env, arch):
    internal = edition.resolve(env)['edition'] == 'internal'
    if internal:
        return env.get('TEXO_WITH_ELECTRON') or ('1' if arch == 'x86_64' else '0')
    if (arch not in ARCHIVES or env.get('TEXO_WITH_ELECTRON', '0') != '0'
            or env.get('TEXO_WITH_CHROMIUM', '1') != '1'
            or 'TEXO_ELECTRON_APP' in env or 'TEXO_CHROMIUM_FRAMEWORKS' in env):
        raise ValueError('External Mac builds require the bundled Magnetite CEF only')
    return '0'


def browser_checks(env, profile):
    if edition.resolve(env)['edition'] == 'external':
        if profile != 'full':
            raise ValueError('External Mac releases require full CEF checks')
        return ('cef',)
    return ('electron', 'cef') if profile == 'full' else ()


def check_binary(path, arch):
    if (not path.is_file() or path.resolve() != path
            or subprocess.check_output(['lipo', '-archs', str(path)], text=True).split() != [arch]):
        raise ValueError(f'Expected a bundled {arch} binary: {path}')


def check_runtime(directory, resources, arch):
    for name, expected in (('cef-version.txt', VERSION), ('cef-runtime.txt', 'codecs-' + ARCHIVES[arch])):
        path = resources / name
        if path.is_symlink() or path.read_text().strip() != expected:
            raise ValueError(f'Unexpected Magnetite {name} for {arch}')
    check_framework(directory, arch)


def check_framework(directory, arch):
    framework = directory / FRAMEWORK
    check_binary(framework / 'Chromium Embedded Framework', arch)
    for name in ('libcef_sandbox.dylib', 'libvk_swiftshader.dylib', 'libvulkan.dylib'):
        check_binary(framework / 'Libraries' / name, arch)
    info = plistlib.loads((framework / 'Resources/Info.plist').read_bytes())
    if info['CFBundleShortVersionString'] != VERSION.split('+')[0] + '.0':
        raise ValueError('Unexpected CEF framework version')


def check_sdk_files(vendor):
    for name in ('LICENSE.txt', 'CREDITS.html', 'include/cef_app.h', 'include/cef_version.h'):
        path = vendor / name
        if not path.is_file() or path.resolve() != path or not path.stat().st_size:
            raise ValueError(f'Missing CEF SDK file: {name}')
    if f'#define CEF_VERSION "{VERSION}"' not in (vendor / 'include/cef_version.h').read_text().splitlines():
        raise ValueError('Unexpected CEF SDK')


def install_sdk(staged, destination):
    # Darwin renamex_np exchanges nonempty directories atomically on the same volume.
    # Never fall back to deleting a working SDK on a failed exchange.
    if destination.is_symlink() or (destination.exists() and not destination.is_dir()):
        raise ValueError(f'Unexpected CEF destination: {destination}')
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    flags = 2 if destination.exists() else 4  # RENAME_SWAP or RENAME_EXCL (sys/stdio.h)
    if rename(os.fsencode(staged), os.fsencode(destination), flags):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))


def check_bundle(app, arch, root):
    contents = app.resolve() / 'Contents'
    resources = contents / 'Resources'
    frameworks = contents / 'Frameworks'
    for path in contents.rglob('*'):
        name = path.name.lower()
        if (name in ('texo browser.app', 'context browser.app', 'electron.app', 'electron framework.framework',
                     'electron', 'surface.node', 'electron-licenses') or name.startswith('electron helper')):
            raise ValueError(f'Unexpected Electron component: {path}')
    check_runtime(frameworks, resources, arch)
    check_binary(contents / 'MacOS/TexoApp', arch)
    for suffix in ('', ' (GPU)', ' (Renderer)', ' (Plugin)', ' (Alerts)'):
        name = 'Texo Helper' + suffix
        check_binary(frameworks / (name + '.app') / 'Contents/MacOS' / name, arch)
    for name in ('CEF-LICENSE.txt', 'CEF-CREDITS.html', NOTICE):
        path = resources / name
        if not path.is_file() or path.resolve() != path or not path.stat().st_size:
            raise ValueError(f'Missing CEF notice: {name}')
    notice = root / 'app/Resources' / NOTICE
    if not notice.read_text(encoding='utf-8').strip() or notice.read_bytes() != (resources / NOTICE).read_bytes():
        raise ValueError('Invalid Magnetite notices')


def transfer(action, arch, version, flavor, vendor, root):
    generation = build_cache.product_generation(root, os.environ)
    if not generation or os.environ.get('TEXO_BUILD_CACHE') == '0':
        return False
    identity = dict(schema=2, arch=arch, version=version, flavor=flavor,
        edition=os.environ.get('TEXO_EDITION') or 'external',
        builder=build_cache.digest(root / 'tool/fetch-cef.sh'))
    key = arch + '-' + build_cache.fingerprint(identity)
    with build_cache.completed_session('cef', key, root) as slot:
        return _transfer(action, arch, vendor, identity, slot)


def _transfer(action, arch, vendor, identity, slot):
    if action == 'restore':
        hit = artifact_cache.restore(slot, vendor, identity)
        if hit: print(f'[build-cache] hit CEF SDK + runtime {arch}', file=sys.stderr)
        return hit
    if slot and artifact_cache.validated(slot, identity):
        os.utime(slot, None)
        return True
    try:
        with tempfile.TemporaryDirectory(prefix='cef-store-') as temp:
            payload = Path(temp)
            for name in FILES:
                source, target = vendor / name, payload / name
                target.parent.mkdir(parents=True, exist_ok=True)
                if source.is_dir(): shutil.copytree(source, target, symlinks=True, copy_function=artifact_cache.copy_or_clone)
                else: artifact_cache.copy_or_clone(source, target)
            artifact_cache.store(slot, payload, identity)
        return True
    except OSError as error:
        print('[build-cache] product store skipped: ' + str(error), file=sys.stderr, flush=True)
        return False


if __name__ == '__main__':
    root = Path(__file__).resolve().parents[1]
    if sys.argv[1] == 'electron-option':
        print(electron_option(os.environ, sys.argv[2]))
        sys.exit(0)
    if sys.argv[1] == 'magnetite':
        print(RELEASE, VERSION, ARCHIVES[sys.argv[2]])
        sys.exit(0)
    if sys.argv[1] == 'check-bundle':
        check_bundle(Path(sys.argv[3]), sys.argv[2], root)
        sys.exit(0)
    if sys.argv[1] in ('check-inputs', 'check-sdk', 'install-sdk'):
        vendor = Path(sys.argv[3]).resolve()
        arch = sys.argv[2]
        check_sdk_files(vendor)
        if sys.argv[1] == 'check-inputs':
            check_framework(vendor / 'Release', arch)
            sys.exit(0)
        check_runtime(vendor / 'Release', vendor, arch)
        if (vendor / 'cef-arch.txt').read_text().strip() != arch:
            raise ValueError('Unexpected CEF SDK')
        check_binary(vendor / WRAPPER, arch)
        if sys.argv[1] == 'install-sdk':
            destination = root / 'app/Vendor/cef'
            if (vendor.parent.parent != destination.parent or not vendor.parent.name.startswith('cef.tmp.')
                    or vendor.name != 'cef' or (vendor / 'cef-wrapper.txt').read_text().strip()
                    != 'external:' + build_cache.digest(root / 'tool/fetch-cef.sh')):
                raise ValueError('Unexpected staged CEF SDK or wrapper')
            install_sdk(vendor, destination)
        sys.exit(0)
    action, arch, version, flavor, vendor = sys.argv[1:]
    raise SystemExit(0 if transfer(action, arch, version, flavor, Path(vendor), root) or action == 'store' else 1)

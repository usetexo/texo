#!/usr/bin/env python3
"""Reject mixed-CPU bundles and dependencies requiring a newer macOS than advertised."""
from concurrent.futures import ThreadPoolExecutor
import os
import pathlib
import plistlib
import re
import subprocess
import sys
import tempfile


def load_commands(path, arch):
    # otool-classic parses a trailing '(GPU)' / '(Renderer)' as archive(member),
    # even when passed as one argv value. CEF helper executables use these names.
    # Inspect the same bytes through a neutral symlink; keep every check intact.
    with tempfile.TemporaryDirectory(prefix='texo-macho-') as tmp:
        alias = pathlib.Path(tmp) / 'binary'
        alias.symlink_to(path.resolve())
        return subprocess.check_output(['otool', '-arch', arch, '-l', str(alias)], text=True)


def _inspect_macho(app, path, arch, minimum, advertised):
    arches = subprocess.check_output(['lipo', '-archs', str(path)], text=True).split()
    if arch not in arches:
        raise ValueError(f'{path.relative_to(app)} lacks {arch}: {arches}')
    commands = load_commands(path, arch)
    # LC_BUILD_VERSION or the older LC_VERSION_MIN_MACOSX.
    versions = re.findall(r'\bminos (\d+(?:\.\d+){0,2})', commands)
    versions += re.findall(r'cmd LC_VERSION_MIN_MACOSX\s+cmdsize \d+\s+version (\d+(?:\.\d+){0,2})', commands)
    for value in versions:
        version = tuple(map(int, value.split('.')))
        if version + (0,) * (3 - len(version)) > minimum:
            raise ValueError(f'{path.relative_to(app)} requires macOS {value}, advertised {advertised}')


def check(app, arch):
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    advertised = info['LSMinimumSystemVersion']
    minimum = tuple(map(int, advertised.split('.')))
    minimum = minimum + (0,) * (3 - len(minimum))
    magic = {bytes.fromhex(x) for x in ['feedface', 'feedfacf', 'cefaedfe', 'cffaedfe', 'cafebabe', 'bebafeca', 'cafebabf', 'bfbafeca']}
    paths = []
    for path in sorted(app.rglob('*')):
        if not path.is_file():
            continue
        with path.open('rb') as f:
            if f.read(4) in magic:
                paths.append(path)
    if paths:
        workers = min(8, max(1, os.cpu_count() or 4), len(paths))
        with ThreadPoolExecutor(max_workers=workers) as executor:
            futures = [executor.submit(_inspect_macho, app, path, arch, minimum, advertised) for path in paths]
            for future in futures:
                future.result()
    count = len(paths)
    for name in ['TexoApp', 'texo', 'texo-agent', 'texo-netd']:
        path = app / 'Contents/MacOS' / name
        subprocess.run(['lipo', str(path), '-verify_arch', arch], check=True)
    print(f'Verified {count} Mach-O files: {arch}, macOS {advertised}')


if __name__ == '__main__':
    check(pathlib.Path(sys.argv[1]), sys.argv[2])

"""Complete, content-checked payloads; callers hold the managed cache lock."""
import ctypes
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile

from build_cache import digest

_CLONEFILE = None
if sys.platform == 'darwin':
    try:
        _libc = ctypes.CDLL(None)
        _clone = _libc.clonefile
        _clone.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32)
        _clone.restype = ctypes.c_int
        _CLONEFILE = _clone
    except (OSError, AttributeError):
        _CLONEFILE = None


def copy_or_clone(source, destination, *, follow_symlinks=True):
    """Use APFS copy-on-write clonefile on macOS when possible, falling back to shutil.copy2."""
    src_path = os.fspath(source)
    dst_path = os.fspath(destination)
    if _CLONEFILE is not None and not os.path.islink(src_path):
        try:
            if _CLONEFILE(os.fsencode(src_path), os.fsencode(dst_path), 0) == 0:
                return destination
        except OSError:
            pass
    return shutil.copy2(source, destination, follow_symlinks=follow_symlinks)


def snapshot(root):
    root = Path(root)
    result = {}
    for path in sorted([root, *root.rglob('*')]):
        relative = path.relative_to(root).as_posix()
        if path.is_symlink():
            target = os.readlink(path)
            if os.path.isabs(target) or not path.resolve().is_relative_to(root.resolve()):
                raise ValueError('Cache payload link escapes its root: ' + relative)
            result[relative] = dict(kind='link', target=target)
        elif path.is_dir():
            result[relative] = dict(kind='directory', mode=path.stat().st_mode & 0o777)
        elif path.is_file():
            result[relative] = dict(kind='file', mode=path.stat().st_mode & 0o777, sha256=digest(path))
        else:
            raise ValueError('Unsupported cache payload: ' + str(path))
    return result


def validated(slot, identity):
    slot = Path(slot)
    try:
        record = json.loads((slot / 'manifest.json').read_text())
        if record['schema'] != 1 or record['identity'] != identity or record['files'] != snapshot(slot / 'payload'):
            return None
    except (OSError, ValueError, TypeError, KeyError):
        return None
    return record


def restore(slot, destination, identity):
    slot, destination = Path(slot), Path(destination)
    record = validated(slot, identity)
    if record is None:
        return False
    # Stage and re-hash before touching the destination. This also fails closed
    # if an older in-flight cache manager (without product leases) evicts a slot.
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.restore-', dir=destination.parent) as temporary:
        staged = Path(temporary) / 'payload'
        try:
            shutil.copytree(slot / 'payload', staged, symlinks=True, copy_function=copy_or_clone)
            if snapshot(staged) != record['files']:
                return False
        except (OSError, ValueError):
            return False
        if destination.exists():
            shutil.rmtree(destination)
        staged.rename(destination)
    try:
        os.utime(slot, None)
    except FileNotFoundError:
        pass
    return True


def store(slot, source, identity):
    slot, source = Path(slot), Path(source)
    slot.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.payload-', dir=slot.parent) as temp:
        complete = Path(temp) / 'complete'
        complete.mkdir()
        shutil.copytree(source, complete / 'payload', symlinks=True, copy_function=copy_or_clone)
        record = dict(schema=1, identity=identity, files=snapshot(complete / 'payload'))
        (complete / 'manifest.json').write_text(json.dumps(record, sort_keys=True) + '\n')
        if slot.exists():
            shutil.rmtree(slot)
        complete.rename(slot)
    os.utime(slot, None)


def store_product(slot, source, identity):
    """A completed build remains usable if an older manager evicts its cache."""
    if slot is None:
        return False
    try:
        store(slot, source, identity)
        return True
    except OSError as error:
        print('[build-cache] product store skipped: ' + str(error), file=sys.stderr, flush=True)
        return False

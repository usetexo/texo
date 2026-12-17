#!/usr/bin/env python3
"""Write the distribution's optional HTTPS endpoints and feature flags before signing."""
import os
from pathlib import Path
import plistlib
import sys


STRING_KEYS = ('TEXO_DEFAULT_SYNC_SERVER', 'TEXO_TELEMETRY_ENDPOINT')
BOOL_KEYS = ('TEXO_SYNC_COMING_SOON', 'TEXO_AUTO_UPDATE_ENABLED')


def _parse_bool(raw):
    value = raw.strip().lower()
    if value in ('1', 'true', 'yes', 'on'):
        return True
    if value in ('0', 'false', 'no', 'off'):
        return False
    raise ValueError(f'expected boolean flag (0/1/true/false), got {raw!r}')


def configure(path, env):
    info = plistlib.loads(path.read_bytes())
    for key in STRING_KEYS:
        value = env.get(key, '').strip()
        if value:
            info[key] = value
        else:
            info.pop(key, None)
    for key in BOOL_KEYS:
        raw = env.get(key, '').strip()
        if raw:
            info[key] = _parse_bool(raw)
        else:
            info.pop(key, None)
    path.write_bytes(plistlib.dumps(info, sort_keys=False))


if __name__ == '__main__':
    configure(Path(sys.argv[1]), os.environ)

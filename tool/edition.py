#!/usr/bin/env python3
"""Edition configuration single source of truth (external vs internal)."""
import argparse
import json
import os
import re
import shlex
from pathlib import Path
import sys

EDITIONS = {
    'external': {
        'edition': 'external',
        'app_name': 'Texo',
        'app_display_name': 'Texo',
        'bundle_id': 'com.usetexo.app',
        'default_home_name': '.texo',
        'android_app_id': 'com.usetexo.android',
        'android_app_label': 'Texo',
        'oss_mac_prefix': 'texo/macos/',
        'oss_android_prefix': 'texo/android/',
        'oss_core_prefix': 'core/',
        'oss_core_installer': 'install.sh',
        'lock_prefix': 'texo',
        'require_notarized': True,
    },
    'internal': {
        'edition': 'internal',
        'app_name': 'Texo-Dev',
        'app_display_name': 'Texo Dev',
        'bundle_id': 'com.usetexo.app.dev',
        'default_home_name': '.texo-dev',
        'android_app_id': 'com.usetexo.android.dev',
        'android_app_label': 'Texo Dev',
        'oss_mac_prefix': 'texo-internal/macos/',
        'oss_android_prefix': 'texo-internal/android/',
        'oss_core_prefix': 'texo-internal/core/',
        'oss_core_installer': 'texo-internal/install.sh',
        'lock_prefix': 'texo-internal',
        'require_notarized': False,
    },
}


def _nonempty(env, key, default):
    raw = env.get(key, '')
    value = raw.strip() if isinstance(raw, str) else ''
    return value if value else default


def resolve(env=None):
    env = os.environ if env is None else env
    name = _nonempty(env, 'TEXO_EDITION', 'external')
    if name not in EDITIONS:
        raise ValueError(f'Unsupported TEXO_EDITION={name!r}; expected external or internal')
    base = dict(EDITIONS[name])
    app_name = _nonempty(env, 'TEXO_APP_NAME', base['app_name'])
    app_bundle = _nonempty(env, 'TEXO_APP_BUNDLE_NAME', f'{app_name}.app')
    notarize_override = _nonempty(env, 'TEXO_REQUIRE_NOTARIZED', '')
    if notarize_override not in ('', '0', '1'):
        raise ValueError('TEXO_REQUIRE_NOTARIZED must be 0 or 1')
    require_notarized = base['require_notarized'] if notarize_override == '' else (notarize_override == '1')
    origin = _nonempty(env, 'TEXO_OSS_ORIGIN', 'https://dl.usetexo.com').rstrip('/')
    mac_base = _nonempty(env, 'TEXO_MAC_UPDATE_BASE', f"{origin}/{base['oss_mac_prefix']}").rstrip('/') + '/'
    android_base = _nonempty(env, 'TEXO_ANDROID_UPDATE_BASE', f"{origin}/{base['oss_android_prefix']}").rstrip('/') + '/'
    core_base = _nonempty(env, 'TEXO_CORE_UPDATE_BASE', f"{origin}/{base['oss_core_prefix']}").rstrip('/') + '/'
    return {
        'edition': name,
        'app_name': app_name,
        'app_bundle': app_bundle,
        'app_display_name': _nonempty(env, 'TEXO_APP_DISPLAY_NAME', base['app_display_name']),
        'bundle_id': _nonempty(env, 'TEXO_BUNDLE_ID', base['bundle_id']),
        'default_home_name': _nonempty(env, 'TEXO_DEFAULT_HOME_NAME', base['default_home_name']),
        'android_app_id': _nonempty(env, 'TEXO_ANDROID_APP_ID', base['android_app_id']),
        'android_app_label': _nonempty(env, 'TEXO_ANDROID_APP_LABEL', base['android_app_label']),
        'oss_origin': origin,
        'oss_mac_prefix': base['oss_mac_prefix'],
        'oss_android_prefix': base['oss_android_prefix'],
        'oss_core_prefix': base['oss_core_prefix'],
        'oss_core_installer': base['oss_core_installer'],
        'mac_update_base': mac_base,
        'android_update_base': android_base,
        'core_update_base': core_base,
        'lock_prefix': base['lock_prefix'],
        'require_notarized': require_notarized,
    }


def apply_env(env=None):
    """Return a copy of env with derived edition variables explicitly populated."""
    result = dict(os.environ if env is None else env)
    cfg = resolve(result)
    # Source builds also resolve to external. Carry the empty flag through
    # repeated normalization so only an explicit external build opts in.
    explicit_external = result.get('TEXO_EDITION', '').strip() == 'external'
    result.setdefault('TEXO_AUTO_UPDATE_ENABLED', '1' if explicit_external else '')
    result['TEXO_EDITION'] = cfg['edition']
    result['TEXO_APP_NAME'] = cfg['app_name']
    result['TEXO_APP_BUNDLE_NAME'] = cfg['app_bundle']
    result['TEXO_APP_DISPLAY_NAME'] = cfg['app_display_name']
    result['TEXO_BUNDLE_ID'] = cfg['bundle_id']
    result['TEXO_DEFAULT_HOME_NAME'] = cfg['default_home_name']
    result['TEXO_ANDROID_APP_ID'] = cfg['android_app_id']
    result['TEXO_ANDROID_APP_LABEL'] = cfg['android_app_label']
    result['TEXO_MAC_UPDATE_BASE'] = cfg['mac_update_base']
    result['TEXO_ANDROID_UPDATE_BASE'] = cfg['android_update_base']
    result['TEXO_CORE_UPDATE_BASE'] = cfg['core_update_base']
    return result


def mac_version(root, tag=None):
    """texo-cli inherits [workspace.package].version. Keep Git tags out of the plist."""
    data = (root / 'Cargo.toml').read_text(encoding='utf-8')
    section = re.search(r'(?ms)^\[workspace\.package\]\s*$(.*?)(?=^\[|\Z)', data)
    match = section and re.search(r'(?m)^version\s*=\s*"(\d+\.\d+\.\d+)"\s*(?:#.*)?$', section[1])
    if not match:
        raise ValueError('expected a numeric workspace.package.version in Cargo.toml')
    version = match[1]
    if tag is not None and tag != f'v{version}':
        raise ValueError(f'expected external release tag v{version}, got {tag!r}')
    return version


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--json', action='store_true', help='Print resolved configuration as JSON')
    parser.add_argument('--shell', action='store_true', help='Print shell export statements')
    parser.add_argument('--field', help='Print a single resolved field')
    parser.add_argument('--mac-version', action='store_true')
    args = parser.parse_args(argv)
    if args.mac_version:
        print(mac_version(Path(__file__).resolve().parents[1], os.environ.get('TEXO_EXTERNAL_VERSION')))
        return 0
    cfg = resolve()
    if args.field:
        if args.field not in cfg:
            raise SystemExit(f'unknown edition field: {args.field}')
        value = cfg[args.field]
        print('1' if value is True else '0' if value is False else value)
        return 0
    if args.shell:
        exported = apply_env()
        keys = (
            'TEXO_EDITION',
            'TEXO_AUTO_UPDATE_ENABLED',
            'TEXO_APP_NAME',
            'TEXO_APP_BUNDLE_NAME',
            'TEXO_APP_DISPLAY_NAME',
            'TEXO_BUNDLE_ID',
            'TEXO_DEFAULT_HOME_NAME',
            'TEXO_ANDROID_APP_ID',
            'TEXO_ANDROID_APP_LABEL',
            'TEXO_MAC_UPDATE_BASE',
            'TEXO_ANDROID_UPDATE_BASE',
            'TEXO_CORE_UPDATE_BASE',
        )
        for key in keys:
            print(f'export {key}={shlex.quote(exported[key])}')
        return 0
    print(json.dumps(cfg, indent=2, ensure_ascii=False))
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except ValueError as error:
        sys.exit(str(error))

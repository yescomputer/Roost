#!/usr/bin/env python3
"""Build the AltStore / SideStore source for a release IPA.

The source is published as a Release asset and read through
releases/latest/download/, so each release carries the previous versions forward.
Permissions come from the IPA itself: AltStore refuses installs whose entitlements
or usage descriptions differ from the source.
"""
import argparse
import json
import plistlib
import subprocess
import tempfile
import zipfile
from datetime import datetime, timezone
from pathlib import Path

SOURCE_ASSET = 'altstore-source.json'
IMPLICIT_ENTITLEMENTS = {'application-identifier', 'com.apple.developer.team-identifier'}
SCREENSHOTS = ['zh-home.jpg', 'zh-home-dark.jpg', 'zh-detail.jpg', 'zh-poll.jpg',
               'zh-composer.jpg', 'zh-appearance-menu.jpg', 'zh-filters.jpg']
SCREENSHOT_SIZE = {'width': 593, 'height': 1290}
DESCRIPTION = (
    '安静、原生、没有广告的 X 客户端，给 iPhone 和 iPad。纯 SwiftUI 打造；'
    '登录会话只存放在本机钥匙串，没有统计 SDK，也没有中转服务器。\n\n'
    'A quiet, native, ad-free X client for iPhone and iPad, built with SwiftUI. '
    'Sessions stay in the device keychain; no analytics SDK and no relay server.\n\n'
    'Roost 是社区独立维护的非官方客户端，与 X Corp. 没有任何隶属、合作或背书关系。'
    'Roost is an independent, unofficial client and is not affiliated with or endorsed by X Corp.'
)


def read_ipa(ipa):
    """Returns (Info.plist of the app, usage descriptions, entitlement keys) of an IPA."""
    with tempfile.TemporaryDirectory(prefix='roost-altstore-') as temporary:
        with zipfile.ZipFile(ipa) as archive:
            archive.extractall(temporary)
        apps = list(Path(temporary, 'Payload').glob('*.app'))
        if len(apps) != 1:
            raise ValueError('IPA must contain exactly one application bundle')
        bundles = [apps[0], *sorted(apps[0].glob('PlugIns/*.appex'))]
        info = plistlib.loads((apps[0] / 'Info.plist').read_bytes())
        privacy, entitlements = {}, set()
        for bundle in bundles:
            bundle_info = plistlib.loads((bundle / 'Info.plist').read_bytes())
            privacy.update({key: value for key, value in bundle_info.items()
                            if key.endswith('UsageDescription')})
            signed = subprocess.run(['codesign', '-d', '--entitlements', '-', '--xml', str(bundle)],
                                    check=True, capture_output=True).stdout
            entitlements.update(plistlib.loads(signed) if signed.strip() else {})
    return info, privacy, entitlements - IMPLICIT_ENTITLEMENTS


def build(info, privacy, entitlements, *, tag, repository, ipa_name, size, date, previous=None):
    version, build_version = info['CFBundleShortVersionString'], info['CFBundleVersion']
    bundle_id = info['CFBundleIdentifier']
    if tag.removeprefix('v') != version:
        raise ValueError(f'Tag {tag} does not match CFBundleShortVersionString {version}')
    older = []
    if previous is not None:
        apps = [app for app in previous.get('apps', []) if app.get('bundleIdentifier') == bundle_id]
        if len(apps) != 1:
            raise ValueError(f'Previous source does not list {bundle_id} exactly once')
        older = [entry for entry in apps[0].get('versions', []) if entry.get('version') != version]
    raw = f'https://raw.githubusercontent.com/{repository}/main/.github/screenshots'
    release = f'https://github.com/{repository}/releases'
    notes = f'{release}/tag/{tag}'
    current = {
        'version': version, 'buildVersion': build_version, 'date': date,
        'localizedDescription': f'更新说明 / Release notes: {notes}',
        'downloadURL': f'{release}/download/{tag}/{ipa_name}',
        'size': size, 'minOSVersion': info['MinimumOSVersion'],
    }
    return {
        'name': 'Roost',
        'identifier': f'{bundle_id}.source',
        'sourceURL': f'{release}/latest/download/{SOURCE_ASSET}',
        'subtitle': '安静、原生、没有广告的 X 客户端',
        'description': DESCRIPTION,
        'iconURL': f'{raw}/icon.png',
        'website': f'https://github.com/{repository}',
        'tintColor': '007AFF',
        'apps': [{
            'name': 'Roost',
            'bundleIdentifier': bundle_id,
            'developerName': 'Roost contributors',
            'subtitle': '安静、原生、没有广告的 X 客户端',
            'localizedDescription': DESCRIPTION,
            'iconURL': f'{raw}/icon.png',
            'tintColor': '007AFF',
            'category': 'social',
            'screenshots': [{'imageURL': f'{raw}/{name}', **SCREENSHOT_SIZE} for name in SCREENSHOTS],
            'versions': [current, *older],
            # Classic AltStore and older SideStore builds read the newest version here.
            'version': version, 'buildVersion': build_version, 'versionDate': date,
            'versionDescription': current['localizedDescription'],
            'downloadURL': current['downloadURL'], 'size': size,
            'appPermissions': {'entitlements': sorted(entitlements),
                               'privacy': dict(sorted(privacy.items()))},
        }],
        'news': [],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--ipa', type=Path, required=True)
    parser.add_argument('--tag', required=True)
    parser.add_argument('--repository', required=True, help='owner/name on GitHub')
    parser.add_argument('--previous', type=Path, help='Source from the latest published release')
    parser.add_argument('--date', help='ISO 8601 release time; defaults to now')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    try:
        previous = json.loads(args.previous.read_text(encoding='utf-8')) if args.previous else None
        info, privacy, entitlements = read_ipa(args.ipa)
        date = args.date or datetime.now(timezone.utc).replace(microsecond=0).isoformat()
        source = build(info, privacy, entitlements, tag=args.tag, repository=args.repository,
                       ipa_name=args.ipa.name, size=args.ipa.stat().st_size, date=date,
                       previous=previous)
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        print(f'FAIL: AltStore source: {error}')
        return 1
    args.output.write_text(json.dumps(source, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    versions = [entry['version'] for entry in source['apps'][0]['versions']]
    print(f'PASS: AltStore source lists {", ".join(versions)}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())

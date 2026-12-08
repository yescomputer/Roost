#!/usr/bin/env python3
"""Read-only validation and resolution of the active Xcode toolchain and an existing Simulator.

The project does not pin an Xcode version or a single developer's Simulator UDID. Evidence summaries
record the actual toolchain and Simulator, and a changed environment never inherits earlier results.
"""
import argparse
import json
import os
import platform
import re
import subprocess
from pathlib import Path

from verification import ROOT

VERSION = r'\d+\.\d+(?:\.\d+)?'
UUID_RE = re.compile(r'^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$')
RUNTIME_VERSION_RE = re.compile(r'iOS[- ](\d+)(?:[-.](\d+))?(?:[-.](\d+))?')
MIN_IOS_RUNTIME = (18, 0, 0)


def configured_destination(root=ROOT, env=None):
    env = os.environ if env is None else env
    override = env.get('ROOST_SIMULATOR_DESTINATION', '').strip()
    if override:
        return override
    local = root / '.ci-destination.local'
    if local.is_file():
        value = local.read_text(encoding='utf-8').strip()
        if value:
            return value
    ci_file = root / '.ci-destination'
    if ci_file.is_file():
        value = ci_file.read_text(encoding='utf-8').strip()
        if value:
            return value
    return 'auto'


def valid_destination_spec(value):
    value = value.strip()
    if value == 'auto':
        return True
    if value.startswith('platform=iOS Simulator,id='):
        return bool(UUID_RE.fullmatch(value.split('id=', 1)[1]))
    if value.startswith('platform=iOS Simulator,name='):
        name = value.split('name=', 1)[1]
        return bool(name) and ',' not in name
    return False


def _runtime_key(runtime):
    match = RUNTIME_VERSION_RE.search(runtime)
    if not match:
        return (0, 0, 0)
    return tuple(int(part or 0) for part in match.groups())


def _device_rank(runtime, device):
    name = device.get('name', '')
    booted = 1 if device.get('state') == 'Booted' else 0
    iphone = 1 if 'iPhone' in name else 0
    pro_max = 1 if 'Pro Max' in name else 0
    pro = 1 if 'Pro' in name else 0
    return (booted, iphone, _runtime_key(runtime), pro_max, pro, name)


def resolve_simulator(destination, inventory):
    destination = destination.strip()
    if not valid_destination_spec(destination):
        raise ValueError('Simulator destination must be auto, an existing id=<UUID>, or name=<Device>')
    available = [
        (runtime, device)
        for runtime, group in inventory.get('devices', {}).items()
        for device in group
        if device.get('isAvailable') is True and 'iOS' in runtime and _runtime_key(runtime) >= MIN_IOS_RUNTIME
    ]
    if destination == 'auto':
        iphones = [(r, d) for r, d in available if 'iPhone' in d.get('name', '')]
        candidates = iphones or available
        if not candidates:
            raise ValueError('No available iOS 18+ Simulator found; install or create one in Xcode')
        runtime, device = max(candidates, key=lambda item: _device_rank(*item))
        return runtime, device, f'platform=iOS Simulator,id={device["udid"]}'
    if destination.startswith('platform=iOS Simulator,id='):
        udid = destination.split('id=', 1)[1]
        matches = [
            (runtime, device)
            for runtime, group in inventory.get('devices', {}).items()
            for device in group
            if device.get('udid') == udid and device.get('isAvailable') is True
        ]
        if len(matches) != 1:
            raise ValueError('Configured Simulator UDID is missing or unavailable; no replacement will be created')
        runtime, device = matches[0]
        if 'iOS' not in runtime or _runtime_key(runtime) < MIN_IOS_RUNTIME:
            raise ValueError('Configured Simulator runtime must be iOS 18.0 or later')
        return runtime, device, destination
    name = destination.split('name=', 1)[1]
    matches = [(r, d) for r, d in available if d.get('name') == name]
    if not matches:
        raise ValueError(f'Configured Simulator "{name}" is missing or unavailable')
    runtime, device = max(matches, key=lambda item: _device_rank(*item))
    return runtime, device, f'platform=iOS Simulator,id={device["udid"]}'


def validate(xcode, sdks, destination, inventory):
    match = re.fullmatch(r'Xcode (' + VERSION + r')\nBuild version ([A-Za-z0-9]+)', xcode.strip())
    if not match:
        raise ValueError('Active Xcode version could not be read')
    if set(sdks) != {'iphoneos', 'iphonesimulator'} or len(set(sdks.values())) != 1 or any(
            not re.fullmatch(VERSION, value) for value in sdks.values()):
        raise ValueError('Active iOS device and Simulator SDKs are missing or differ')
    runtime, device, resolved = resolve_simulator(destination, inventory)
    return {'xcodeVersion': match[1], 'xcodeBuild': match[2], 'sdks': sdks,
            'destination': resolved, 'udid': device['udid'], 'runtime': runtime,
            'simulatorName': device.get('name', ''), 'simulatorState': device['state']}


def inspect(root=ROOT, env=None):
    if platform.system() != 'Darwin':
        raise ValueError('Apple checks require macOS with Xcode')

    def read(command):
        return subprocess.check_output(command, text=True, stderr=subprocess.PIPE).strip()

    return validate(read(['xcodebuild', '-version']),
                    {sdk: read(['xcrun', '--sdk', sdk, '--show-sdk-version'])
                     for sdk in ['iphoneos', 'iphonesimulator']},
                    configured_destination(root=root, env=env),
                    json.loads(read(['xcrun', 'simctl', 'list', 'devices', '-j'])))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--destination', action='store_true',
                        help='print only the resolved xcodebuild -destination string')
    parser.add_argument('--udid', action='store_true',
                        help='print only the resolved Simulator UDID')
    args = parser.parse_args()
    try:
        result = inspect()
        if args.destination:
            print(result['destination'])
        elif args.udid:
            print(result['udid'])
        else:
            print('PASS: Xcode ' + result['xcodeVersion'] + ' (' + result['xcodeBuild'] + '), iOS SDK '
                  + result['sdks']['iphoneos'] + ' and Simulator ' + result['simulatorName']
                  + ' (' + result['simulatorState'] + ')')
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit('BLOCKED: ' + (str(error) if isinstance(error, ValueError) else type(error).__name__))

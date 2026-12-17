#!/usr/bin/env python3
"""Validate local Release archives/exports before use; no upload or device launch."""
import argparse
import hashlib
import json
import plistlib
import shlex
import struct
import subprocess
import tempfile
import zipfile
from pathlib import Path

from verification import ROOT, atomic_json, fingerprint, timestamp

SENTINELS = [b'SyntheticTimelineDataSource',
             b'RoostDevelopment', b'RoostSynthetic', b'DevelopmentBootstrap', b'DevelopmentRuntime',
             b'SyntheticSearchLists',
             b'DebugTransportDispatch',
             b'SyntheticNotificationFilters',
             b'keyword-source', b'keyword-fields', b'debugReadFlights', b'DebugLeaseGeneration',
             b'DebugResponseDecision', b'debugResponseValidation',
             b'SyntheticExplore', b'SyntheticTrendFeedback',
             b'explore-restore-empty', b'trend-audit', b'trend-roundtrip', b'TimelineProjectionWork',
             b'ProbeReport', b'ReadingRequestObservations', b'DebugProbeSink',
             b'CompositionDebugLoginHooks', b'CompositionDebugLoginConfiguration',
             b'PipelineDebugHooks']
DEVELOPMENT_MODULES = ['RoostDevelopment', 'RoostSynthetic']
TARGETS = {'Roost', 'RoostShareExtension', 'RoostActionExtension'}
MAXIMUM_BUNDLE_BYTES = 1 << 30
# Uncompressed archive bundle byte budgets (decimal MB, see D23 / sqlite-cache-plan.md).
MAXIMUM_APP_BUNDLE_BYTES = 48_000_000
MAXIMUM_EXTENSION_BUNDLE_BYTES = {
    'PlugIns/RoostShareExtension.appex': 500_000,
    'PlugIns/RoostActionExtension.appex': 300_000,
}
EXTENSION_FORBIDDEN_MARKERS = [b'GRDB']
MACHO_MAGICS = [b'\xcf\xfa\xed\xfe', b'\xfe\xed\xfa\xcf',
                b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca',
                b'\xca\xfe\xba\xbf', b'\xbf\xba\xfe\xca',
                b'\xce\xfa\xed\xfe', b'\xfe\xed\xfa\xce']


def release_settings(rows):
    selected = []
    for row in rows:
        if row.get('target') not in TARGETS:
            continue
        values = row['buildSettings']
        flags = shlex.split(values.get('OTHER_SWIFT_FLAGS', ''))
        debug_flag = any(flag == '-DDEBUG' or flag == '-D' and index + 1 < len(flags)
                         and flags[index + 1] == 'DEBUG' for index, flag in enumerate(flags))
        development_link = any(module in values.get('OTHER_LDFLAGS', '')
                               for module in DEVELOPMENT_MODULES)
        if values.get('CONFIGURATION') != 'Release' \
                or 'DEBUG' in values.get('SWIFT_ACTIVE_COMPILATION_CONDITIONS', '').split() \
                or values.get('SWIFT_OPTIMIZATION_LEVEL') not in {'-O', '-Osize'} \
                or not values.get('SDK_NAME', '').startswith('iphoneos') or debug_flag or development_link:
            raise ValueError('Release device settings contain Debug or unsupported configuration')
        selected.append({'target': row['target'], **{key: values.get(key, '') for key in
                         ['CONFIGURATION', 'SWIFT_OPTIMIZATION_LEVEL', 'SDK_NAME']},
                         'hasDebugCondition': False, 'hasDebugOtherSwiftFlag': False,
                         'hasDevelopmentLinkerFlag': False})
    if {row['target'] for row in selected} != TARGETS or len(selected) != len(TARGETS):
        raise ValueError('Application and both extension settings must be present once')
    return selected


def begin(directory):
    digest = fingerprint()
    output = subprocess.check_output([
        'xcodebuild', '-showBuildSettings', '-json', '-project', 'Roost.xcodeproj',
        '-target', 'Roost', '-target', 'RoostShareExtension', '-target', 'RoostActionExtension',
        '-configuration', 'Release', '-sdk', 'iphoneos',
    ], cwd=ROOT)
    settings = release_settings(json.loads(output))
    if fingerprint() != digest:
        raise ValueError('Source changed while collecting Release settings')
    atomic_json(directory / 'release-source.json', {
        'schemaVersion': 1, 'kind': 'release-source', 'sourceDigest': digest,
        'startedAt': timestamp(), 'settings': settings,
    })


def macho(data):
    # Constants and command layout follow the current SDK mach-o/loader.h. Device
    # archives for the iOS 26 minimum are thin arm64; reject unknown representations.
    if len(data) < 32 or data[:4] != MACHO_MAGICS[0]:
        raise ValueError('Expected a thin little-endian arm64 Mach-O')
    _, cpu, _, kind, count, command_bytes, _, _ = struct.unpack_from('<IiiIIIII', data)
    if cpu != 0x0100000C or kind not in {2, 6, 8} or command_bytes > len(data) - 32:
        raise ValueError('Unsupported Mach-O architecture/type or malformed command range')
    end, offset, platforms, symbols = 32 + command_bytes, 32, [], None
    if count > command_bytes // 8:
        raise ValueError('Malformed Mach-O command count')
    for _ in range(count):
        if end - offset < 8:
            raise ValueError('Truncated Mach-O load command')
        command, size = struct.unpack_from('<II', data, offset)
        if size < 8 or size % 8 or size > end - offset:
            raise ValueError('Invalid Mach-O load command size')
        if command == 0x32:  # LC_BUILD_VERSION
            if size < 24:
                raise ValueError('Truncated platform command')
            platforms.append(struct.unpack_from('<I', data, offset + 8)[0])
        if command == 2:  # LC_SYMTAB; each nlist_64 is 16 bytes.
            if size != 24 or symbols is not None:
                raise ValueError('Invalid symbol table command')
            symoff, nsyms, stroff, strsize = struct.unpack_from('<IIII', data, offset + 8)
            if symoff > len(data) or nsyms > (len(data) - symoff) // 16 \
                    or stroff > len(data) or strsize > len(data) - stroff:
                raise ValueError('Symbol table extends outside the binary')
            symbols = nsyms
        offset += size
    if offset != end or platforms != [2]:  # PLATFORM_IOS, not IOS_SIMULATOR.
        raise ValueError('Expected one iOS device build platform')
    return {'bytes': len(data), 'symbols': symbols, 'kind': kind, 'architecture': 'arm64',
            'sha256': hashlib.sha256(data).hexdigest()}


def safe_file(path, root):
    if path.is_symlink() or not path.is_file() or not path.resolve().is_relative_to(root.resolve()):
        raise ValueError('Bundle contains an unsafe file')
    return path


def _contains_marker(data, markers):
    return any(encoded in data for marker in markers for encoded in
               [marker, marker.decode('ascii').encode('utf-16-le'), marker.decode('ascii').encode('utf-16-be')])


def debug_marker(data):
    return _contains_marker(data, SENTINELS)


def extension_forbidden_marker(data):
    return _contains_marker(data, EXTENSION_FORBIDDEN_MARKERS)


def bundle(app):
    if app.is_symlink() or not app.is_dir():
        raise ValueError('Application bundle is missing or unsafe')
    files = list(app.rglob('*'))
    if any(path.is_symlink() for path in files):
        raise ValueError('Bundle contains a symbolic link')
    regular = [safe_file(path, app) for path in files if path.is_file()]
    total = sum(path.stat().st_size for path in regular)
    if total > MAXIMUM_BUNDLE_BYTES:
        raise ValueError('Bundle exceeds the validation byte budget')
    if total > MAXIMUM_APP_BUNDLE_BYTES:
        raise ValueError(f'Application bundle exceeds {MAXIMUM_APP_BUNDLE_BYTES} byte budget ({total} bytes)')
    extension_bytes = {rel: 0 for rel in MAXIMUM_EXTENSION_BUNDLE_BYTES}
    binaries, digests = {}, {}
    for path in regular:
        rel_posix = path.relative_to(app).as_posix()
        rel_parts = path.relative_to(app).parts
        if path.suffix == '.dylib' or any(part.endswith('.framework') for part in rel_parts):
            raise ValueError('Bundle contains a dynamic library or embedded framework')
        data = path.read_bytes()
        digests[rel_posix] = hashlib.sha256(data).hexdigest()
        if debug_marker(data):
            # Never print the matched string, binary content or environment values.
            raise ValueError('Bundle contains a Debug harness sentinel')
        for ext_rel in MAXIMUM_EXTENSION_BUNDLE_BYTES:
            if rel_posix.startswith(ext_rel + '/'):
                extension_bytes[ext_rel] += len(data)
                if extension_forbidden_marker(data):
                    raise ValueError('Extension contains a forbidden third-party dependency marker')
        if data[:4] in MACHO_MAGICS:
            info = macho(data)
            if info['kind'] == 6:
                raise ValueError('Bundle contains a dynamic library or embedded framework')
            binaries[rel_posix] = info
    for ext_rel, limit in MAXIMUM_EXTENSION_BUNDLE_BYTES.items():
        actual = extension_bytes[ext_rel]
        if actual > limit:
            raise ValueError(f'{ext_rel} exceeds {limit} byte budget ({actual} bytes)')
    expected_executables = set()
    for directory in [app, app / 'PlugIns/RoostShareExtension.appex', app / 'PlugIns/RoostActionExtension.appex']:
        info = plistlib.loads(safe_file(directory / 'Info.plist', app).read_bytes())
        name = info.get('CFBundleExecutable')
        if not isinstance(name, str) or not name or Path(name).name != name:
            raise ValueError('Executable name is invalid')
        binary = (directory / name).relative_to(app).as_posix()
        if binary not in binaries or binaries[binary]['kind'] != 2:
            raise ValueError('Application or extension executable is absent or not an executable')
        expected_executables.add(binary)
    unexpected = sorted(set(binaries.keys()) - expected_executables)
    if unexpected:
        raise ValueError(f'Bundle contains unexpected Mach-O binary: {unexpected}')
    return {'bundleBytes': total,
            'shareExtensionBytes': extension_bytes['PlugIns/RoostShareExtension.appex'],
            'actionExtensionBytes': extension_bytes['PlugIns/RoostActionExtension.appex'],
            'checkedFiles': len(regular), 'binaries': binaries,
            'bundleDigest': hashlib.sha256(json.dumps(digests, sort_keys=True).encode()).hexdigest()}


def debug_artifacts(archive):
    """Debug-only symbols and strings must also be absent from archive dSYMs, and extensions must stay clean."""
    files = list(archive.rglob('*'))
    if archive.is_symlink() or any(path.is_symlink() for path in files):
        raise ValueError('Archive contains a symbolic link')
    regular = [safe_file(path, archive) for path in files if path.is_file()]
    if sum(path.stat().st_size for path in regular) > MAXIMUM_BUNDLE_BYTES:
        raise ValueError('Archive exceeds the validation byte budget')
    for path in regular:
        rel_posix = path.relative_to(archive).as_posix()
        data = path.read_bytes()
        if debug_marker(data):
            raise ValueError('Archive or dSYM contains a Debug harness sentinel')
        if ('RoostShareExtension.appex' in rel_posix or 'RoostActionExtension.appex' in rel_posix) \
                and extension_forbidden_marker(data):
            raise ValueError('Extension archive artifact or dSYM contains a forbidden third-party marker')
    return len(regular)


def unpack_export(ipa, destination):
    with zipfile.ZipFile(ipa) as archive:
        rows = archive.infolist()
        if sum(row.file_size for row in rows) > MAXIMUM_BUNDLE_BYTES or len(rows) > 100_000:
            raise ValueError('Export exceeds the validation budget')
        names = set()
        for row in rows:
            path = Path(row.filename)
            target = destination / path
            if path.is_absolute() or '..' in path.parts or '\\' in row.filename \
                    or row.filename in names or (row.external_attr >> 16) & 0o170000 == 0o120000:
                raise ValueError('Export contains an unsafe or duplicate path')
            names.add(row.filename)
            if row.is_dir():
                target.mkdir(parents=True, exist_ok=True)
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(row) as source, target.open('xb') as output:
                    while chunk := source.read(1 << 20):
                        output.write(chunk)
    apps = list((destination / 'Payload').glob('*.app'))
    if len(apps) != 1 or apps[0].name != 'Roost.app':
        raise ValueError('Export must contain the Roost application exactly once')
    return apps[0]


def validate_source(record):
    value = json.loads(record.read_text())
    if value.get('schemaVersion') != 1 or value.get('kind') != 'release-source' \
            or value.get('sourceDigest') != fingerprint():
        raise ValueError('Release source provenance is missing or changed')
    if any(row.get('hasDebugCondition') is not False or row.get('hasDebugOtherSwiftFlag') is not False
           or row.get('hasDevelopmentLinkerFlag') is not False
           for row in value['settings']):
        raise ValueError('Release provenance contains Debug conditions')
    rows = [{'target': row['target'], 'buildSettings': row} for row in value['settings']]
    if release_settings(rows) != value['settings']:
        raise ValueError('Release settings provenance contains unsupported fields')
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path, nargs='?')
    parser.add_argument('--begin', type=Path)
    parser.add_argument('--export-directory', type=Path)
    parser.add_argument('--source-record', type=Path)
    args = parser.parse_args()
    try:
        if args.begin is not None:
            if args.archive is not None or args.export_directory is not None or args.source_record is not None:
                parser.error('--begin cannot be combined with artifact validation')
            begin(args.begin)
            print('PASS: Release device settings and source captured')
            return 0
        if (args.archive is None) == (args.export_directory is None):
            parser.error('Choose an archive or export directory')
        directory = args.archive.parent if args.archive is not None else args.export_directory.parent
        record = args.source_record or directory / 'release-source.json'
        source = validate_source(record)
        if args.archive is not None:
            checked_debug_files = debug_artifacts(args.archive)
            result = bundle(args.archive / 'Products/Applications/Roost.app')
            result['archiveDebugFiles'] = checked_debug_files
            name = 'release-validation.json'
        else:
            exports = list(args.export_directory.glob('*.ipa'))
            if not exports:
                raise ValueError('Local export contains no IPA')
            result = []
            for ipa in exports:
                with tempfile.TemporaryDirectory(prefix='roost-export-', dir=directory) as temporary:
                    checked = bundle(unpack_export(ipa, Path(temporary)))
                    checked['ipaSHA256'] = hashlib.sha256(ipa.read_bytes()).hexdigest()
                    result.append(checked)
            name = 'release-export-validation.json'
        validate_source(record)
        atomic_json(directory / name, {
            'schemaVersion': 1, 'kind': 'release-artifact-check', 'sourceDigest': source['sourceDigest'],
            'recordedAt': timestamp(), 'status': 'passed', 'artifact': result,
            'notRun': ['Release runtime smoke', 'signature/distribution acceptance', 'live requests'],
        })
        print('PASS: Release bundle/Debug sentinels/device binaries; runtime/signing not verified')
        return 0
    except (OSError, ValueError, KeyError, TypeError, struct.error, zipfile.BadZipFile,
            subprocess.CalledProcessError) as error:
        print('FAIL: Release validation: ' + str(error))
        return 1


if __name__ == '__main__':
    raise SystemExit(main())

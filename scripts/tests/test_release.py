import importlib.util
import json
import plistlib
import struct
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
spec = importlib.util.spec_from_file_location('release', SCRIPTS / 'check-release.py')
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


def binary(platform=2, cpu=0x0100000C):
    return struct.pack('<IiiIIIII', 0xFEEDFACF, cpu, 0, 2, 1, 24, 0, 0) \
        + struct.pack('<IIIIII', 0x32, 24, platform, 0x120000, 0x1B0000, 0)


def settings():
    return [{'target': target, 'buildSettings': {
        'CONFIGURATION': 'Release', 'SWIFT_ACTIVE_COMPILATION_CONDITIONS': '',
        'SWIFT_OPTIMIZATION_LEVEL': '-O', 'SDK_NAME': 'iphoneos27.0',
        'PRIVATE_ENVIRONMENT_VALUE': 'synthetic-only-secret',
    }} for target in sorted(release.TARGETS)]


def app(root):
    value = root / 'Roost.app'
    for directory, name in [(value, 'Roost'),
                            (value / 'PlugIns/RoostShareExtension.appex', 'RoostShareExtension'),
                            (value / 'PlugIns/RoostActionExtension.appex', 'RoostActionExtension')]:
        directory.mkdir(parents=True)
        (directory / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': name}))
        (directory / name).write_bytes(binary())
    return value


class ReleaseValidationTests(unittest.TestCase):
    def test_archive_validation_rejects_probe_symbols_in_dsym_even_with_a_clean_app(self):
        import contextlib
        import io
        with tempfile.TemporaryDirectory() as temporary:
            archive = Path(temporary) / 'Roost.xcarchive'
            app(archive / 'Products/Applications')
            dwarf = archive / 'dSYMs/Roost.app.dSYM/Contents/Resources/DWARF/Roost'
            dwarf.parent.mkdir(parents=True)
            dwarf.write_bytes(binary() + b'DebugTransportDispatch.onTransportDispatch')
            with patch.object(release, 'validate_source', return_value={'sourceDigest': 'synthetic'}), \
                 patch.object(release, 'atomic_json'), \
                 patch.object(sys, 'argv', ['check-release.py', str(archive)]), \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(release.main(), 1)

    def test_both_effective_release_settings_are_required_and_only_public_fields_retained(self):
        rows = settings()
        self.assertEqual({row['target'] for row in release.release_settings(rows)}, release.TARGETS)
        self.assertNotIn('synthetic-only-secret', json.dumps(release.release_settings(rows)))
        for name, value in [('CONFIGURATION', 'Debug'),
                            ('SWIFT_ACTIVE_COMPILATION_CONDITIONS', 'OTHER DEBUG'),
                            ('SWIFT_OPTIMIZATION_LEVEL', '-Onone'), ('SDK_NAME', 'iphonesimulator27.0'),
                            ('OTHER_SWIFT_FLAGS', '-DDEBUG'), ('OTHER_SWIFT_FLAGS', '-D DEBUG')]:
            with self.subTest(name=name):
                changed = settings()
                changed[1]['buildSettings'][name] = value
                with self.assertRaises(ValueError):
                    release.release_settings(changed)
        for flags in ['-lRoostDevelopment', '/build/libRoostDevelopment.a',
                      '-force_load /build/RoostSynthetic.o', '-framework RoostSynthetic']:
            with self.subTest(flags=flags):
                changed = settings()
                changed[0]['buildSettings']['OTHER_LDFLAGS'] = flags
                with self.assertRaises(ValueError):
                    release.release_settings(changed)
        for changed in [rows[:1], rows + rows[:1]]:
            with self.assertRaises(ValueError):
                release.release_settings(changed)

    def test_actual_device_platform_is_required_and_malformed_commands_cannot_pass(self):
        self.assertEqual(release.macho(binary())['architecture'], 'arm64')
        malformed = [binary(platform=7), binary(cpu=0x01000007), binary()[:40],
                     b'not-a-binary', binary()[:32] + struct.pack('<II', 0x32, 0),
                     binary()[:32] + struct.pack('<II', 0x32, 0xFFFFFFF8)]
        for value in malformed:
            with self.subTest(value=value[:4]), self.assertRaises(ValueError):
                release.macho(value)

    def test_clean_app_and_share_extension_are_checked_and_content_hashes_change(self):
        with tempfile.TemporaryDirectory() as directory:
            value = app(Path(directory))
            first = release.bundle(value)
            self.assertEqual(len(first['binaries']), 3)
            self.assertEqual(first['checkedFiles'], 6)
            (value / 'resource.txt').write_text('ordinary resource')
            second = release.bundle(value)
            self.assertNotEqual(first['bundleDigest'], second['bundleDigest'])
            (value / 'PlugIns/RoostShareExtension.appex/RoostShareExtension').unlink()
            with self.assertRaises(ValueError):
                release.bundle(value)

    def test_debug_markers_in_either_executable_or_a_resource_are_rejected_without_printing_values(self):
        with tempfile.TemporaryDirectory() as directory:
            value = app(Path(directory))
            paths = [value / 'Roost', value / 'PlugIns/RoostShareExtension.appex/RoostShareExtension',
                     value / 'PlugIns/RoostActionExtension.appex/RoostActionExtension',
                     value / 'harness.js']
            for path in paths:
                for marker in [encoded for value in release.SENTINELS for encoded in
                               [value, value.decode().encode('utf-16-le'), value.decode().encode('utf-16-be')]]:
                    with self.subTest(path=path.name, marker=marker):
                        original = path.read_bytes() if path.exists() else None
                        path.write_bytes((original or b'') + marker + b'synthetic-only-secret')
                        with self.assertRaisesRegex(ValueError, '^Bundle contains a Debug harness sentinel$'):
                            release.bundle(value)
                        if original is None:
                            path.unlink()
                        else:
                            path.write_bytes(original)

    def test_bundle_symlinks_simulator_executables_and_unknown_macho_formats_fail(self):
        with tempfile.TemporaryDirectory() as directory:
            value = app(Path(directory))
            (value / 'escape').symlink_to(Path(directory) / 'outside')
            with self.assertRaises(ValueError):
                release.bundle(value)
            (value / 'escape').unlink()
            for data in [binary(platform=7), b'\xca\xfe\xba\xbf' + b'other representation']:
                (value / 'Roost').write_bytes(data)
                with self.assertRaises(ValueError):
                    release.bundle(value)

    def test_export_uses_the_same_bundle_validation_and_rejects_path_escape(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            value = app(root)
            ipa = root / 'app.ipa'
            with zipfile.ZipFile(ipa, 'w') as archive:
                for path in value.rglob('*'):
                    if path.is_file():
                        archive.write(path, 'Payload/' + path.relative_to(root).as_posix())
            restored = release.unpack_export(ipa, root / 'extracted')
            self.assertEqual(release.bundle(restored)['bundleDigest'], release.bundle(value)['bundleDigest'])
            for name in ['../outside', '/absolute', 'Payload\\escape']:
                with zipfile.ZipFile(ipa, 'w') as archive:
                    archive.writestr(name, 'synthetic')
                with self.assertRaises(ValueError):
                    release.unpack_export(ipa, root / 'bad')
                self.assertFalse((root / 'outside').exists())

    def test_changed_source_and_a_missing_settings_target_reject_old_provenance(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / 'release-source.json'
            selected = release.release_settings(settings())
            record.write_text(json.dumps({'schemaVersion': 1, 'kind': 'release-source',
                                         'sourceDigest': 'old', 'settings': selected}))
            with patch.object(release, 'fingerprint', return_value='new'), self.assertRaises(ValueError):
                release.validate_source(record)
            with patch.object(release, 'fingerprint', return_value='old'):
                release.validate_source(record)
                selected.pop()
                record.write_text(json.dumps({'schemaVersion': 1, 'kind': 'release-source',
                                             'sourceDigest': 'old', 'settings': selected}))
                with self.assertRaises(ValueError):
                    release.validate_source(record)


    def test_new_probe_and_hook_sentinels_are_registered(self):
        required = {
            b'ProbeReport', b'ReadingRequestObservations', b'DebugProbeSink',
            b'CompositionDebugLoginHooks', b'CompositionDebugLoginConfiguration',
            b'PipelineDebugHooks',
        }
        self.assertTrue(required.issubset(set(release.SENTINELS)))

    def test_bundle_rejects_dynamic_frameworks_extension_markers_and_size_budgets(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            value = app(root)
            # Dynamic library rejected
            fw = value / 'Frameworks/Foo.framework'
            fw.mkdir(parents=True)
            (fw / 'Foo').write_bytes(b'data')
            with self.assertRaisesRegex(ValueError, 'dynamic library or embedded framework'):
                release.bundle(value)
            (fw / 'Foo').unlink()
            fw.rmdir()
            fw.parent.rmdir()

            # Extension GRDB marker rejected
            share_bin = value / 'PlugIns/RoostShareExtension.appex/RoostShareExtension'
            orig = share_bin.read_bytes()
            share_bin.write_bytes(orig + b'GRDB.DatabasePool')
            with self.assertRaisesRegex(ValueError, 'forbidden third-party dependency marker'):
                release.bundle(value)
            share_bin.write_bytes(orig)

            # Extension byte budget enforced
            action_res = value / 'PlugIns/RoostActionExtension.appex/big.bin'
            action_res.write_bytes(b'x' * (release.MAXIMUM_EXTENSION_BUNDLE_BYTES['PlugIns/RoostActionExtension.appex'] + 1))
            with self.assertRaisesRegex(ValueError, 'exceeds .* byte budget'):
                release.bundle(value)
            action_res.unlink()


if __name__ == '__main__':
    unittest.main()

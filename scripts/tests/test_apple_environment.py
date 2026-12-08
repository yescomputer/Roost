import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import apple_environment as environment

SAMPLE_UDID = '11111111-2222-4333-8444-555555555555'
OTHER_UDID = '22222222-3333-4444-8555-666666666666'


class AppleEnvironmentTests(unittest.TestCase):
    def inventory(self, **changes):
        return {'devices': {'com.apple.CoreSimulator.SimRuntime.iOS-18-5': [
            dict(udid=SAMPLE_UDID, name='iPhone 16 Pro', isAvailable=True, state='Shutdown', **changes),
        ]}}

    def validate(self, **changes):
        inputs = dict(xcode='Xcode 27.2\nBuild version 27C5a',
                      sdks={'iphoneos': '27.2', 'iphonesimulator': '27.2'},
                      destination='auto', inventory=self.inventory())
        inputs.update(changes)
        return environment.validate(**inputs)

    def test_auto_destination_picks_existing_available_iphone_without_booting(self):
        result = self.validate()
        self.assertEqual(result['simulatorState'], 'Shutdown')
        self.assertEqual(result['destination'], f'platform=iOS Simulator,id={SAMPLE_UDID}')
        self.assertEqual(result['xcodeVersion'], '27.2')
        self.assertEqual(result['xcodeBuild'], '27C5a')

    def test_auto_prefers_booted_device_and_explicit_id_or_name_resolves(self):
        inventory = {'devices': {'com.apple.CoreSimulator.SimRuntime.iOS-18-5': [
            dict(udid=SAMPLE_UDID, name='iPhone 16 Pro', isAvailable=True, state='Shutdown'),
            dict(udid=OTHER_UDID, name='iPhone 16', isAvailable=True, state='Booted'),
        ]}}
        self.assertEqual(self.validate(destination='auto', inventory=inventory)['udid'], OTHER_UDID)
        self.assertEqual(
            self.validate(destination=f'platform=iOS Simulator,id={SAMPLE_UDID}', inventory=inventory)['udid'],
            SAMPLE_UDID)
        self.assertEqual(
            self.validate(destination='platform=iOS Simulator,name=iPhone 16 Pro', inventory=inventory)['udid'],
            SAMPLE_UDID)

    def test_auto_skips_booted_runtime_below_ios_18_deployment_target(self):
        inventory = {'devices': {
            'com.apple.CoreSimulator.SimRuntime.iOS-17-5': [
                dict(udid=OTHER_UDID, name='iPhone 15 Pro', isAvailable=True, state='Booted'),
            ],
            'com.apple.CoreSimulator.SimRuntime.tvOS-18-5': [
                dict(udid='33333333-4444-4555-8666-777777777777', name='Apple TV 4K', isAvailable=True, state='Booted'),
            ],
            'com.apple.CoreSimulator.SimRuntime.iOS-18-5': [
                dict(udid=SAMPLE_UDID, name='iPhone 16 Pro', isAvailable=True, state='Shutdown'),
            ],
        }}
        self.assertEqual(self.validate(destination='auto', inventory=inventory)['udid'], SAMPLE_UDID)
        with self.assertRaises(ValueError):
            self.validate(destination=f'platform=iOS Simulator,id={OTHER_UDID}', inventory=inventory)
        with self.assertRaises(ValueError):
            self.validate(destination='platform=iOS Simulator,id=33333333-4444-4555-8666-777777777777', inventory=inventory)

    def test_configured_destination_respects_env_and_local_override(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / '.ci-destination').write_text('auto\n')
            self.assertEqual(environment.configured_destination(root=root, env={}), 'auto')
            (root / '.ci-destination.local').write_text(f'platform=iOS Simulator,id={SAMPLE_UDID}\n')
            self.assertEqual(
                environment.configured_destination(root=root, env={}),
                f'platform=iOS Simulator,id={SAMPLE_UDID}')
            self.assertEqual(
                environment.configured_destination(
                    root=root, env={'ROOST_SIMULATOR_DESTINATION': f'platform=iOS Simulator,id={OTHER_UDID}'}),
                f'platform=iOS Simulator,id={OTHER_UDID}')

    def test_any_readable_xcode_is_accepted_without_a_pinned_version(self):
        for xcode, sdk in [('Xcode 27.1\nBuild version 27B74', '27.1'),
                           ('Xcode 28.0\nBuild version 28A1', '28.0'),
                           ('Xcode 27.2.1\nBuild version 27C9', '27.2')]:
            with self.subTest(xcode=xcode):
                result = self.validate(xcode=xcode, sdks={'iphoneos': sdk, 'iphonesimulator': sdk})
                self.assertEqual(result['xcodeVersion'], xcode.split()[1])

    def test_unreadable_toolchain_or_mismatched_sdks_are_rejected(self):
        for changes in [{'xcode': 'Xcode 27.2'}, {'xcode': 'Xcode beta\nBuild version 27C5a'},
                        {'sdks': {'iphoneos': '27.2'}},
                        {'sdks': {'iphoneos': '27.2', 'iphonesimulator': '27.1'}},
                        {'sdks': {'iphoneos': 'unknown', 'iphonesimulator': 'unknown'}}]:
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.validate(**changes)

    def test_missing_unavailable_or_malformed_destination_is_rejected(self):
        base = self.inventory()
        for inventory in [{'devices': {}},
                          {'devices': {'com.apple.CoreSimulator.SimRuntime.iOS-18-5': [
                              dict(base['devices']['com.apple.CoreSimulator.SimRuntime.iOS-18-5'][0], isAvailable=False)]}}]:
            with self.subTest(inventory=inventory), self.assertRaises(ValueError):
                self.validate(inventory=inventory)
        for bad in ['', 'generic/platform=iOS Simulator', 'platform=iOS Simulator,id=not-a-uuid',
                    'platform=iOS Simulator,name=Missing Phone']:
            with self.subTest(destination=bad), self.assertRaises(ValueError):
                self.validate(destination=bad)


if __name__ == '__main__':
    unittest.main()

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import altstore_source

INFO = {'CFBundleIdentifier': 'yes.computer.roost', 'CFBundleShortVersionString': '1.2.0',
        'CFBundleVersion': '4', 'MinimumOSVersion': '26.0'}


def build(previous=None, tag='v1.2.0', info=INFO):
    return altstore_source.build(
        info, {'NSFaceIDUsageDescription': 'Face ID'}, {'com.apple.security.application-groups'},
        tag=tag, repository='owner/Roost', ipa_name=f'Roost-{tag}-unsigned.ipa', size=42,
        date='2026-12-14T00:00:00+00:00', previous=previous)


class AltStoreSourceTests(unittest.TestCase):
    def test_new_version_comes_first_and_replaces_a_republished_one(self):
        older = build(tag='v1.1.1', info={**INFO, 'CFBundleShortVersionString': '1.1.1', 'CFBundleVersion': '3'})
        twice = build(previous=build(previous=older))
        app = twice['apps'][0]
        self.assertEqual([entry['version'] for entry in app['versions']], ['1.2.0', '1.1.1'])
        self.assertEqual(app['versions'][0]['downloadURL'],
                         'https://github.com/owner/Roost/releases/download/v1.2.0/Roost-v1.2.0-unsigned.ipa')
        self.assertEqual((app['version'], app['buildVersion'], app['size']), ('1.2.0', '4', 42))
        self.assertEqual(twice['sourceURL'],
                         'https://github.com/owner/Roost/releases/latest/download/altstore-source.json')

    def test_permissions_come_from_the_ipa(self):
        permissions = build()['apps'][0]['appPermissions']
        self.assertEqual(permissions, {'entitlements': ['com.apple.security.application-groups'],
                                       'privacy': {'NSFaceIDUsageDescription': 'Face ID'}})

    def test_rejects_tag_and_bundle_mismatches(self):
        with self.assertRaisesRegex(ValueError, 'does not match'):
            build(tag='v1.2.1')
        other = build()
        other['apps'][0]['bundleIdentifier'] = 'example.other'
        with self.assertRaisesRegex(ValueError, 'exactly once'):
            build(previous=other)


if __name__ == '__main__':
    unittest.main()

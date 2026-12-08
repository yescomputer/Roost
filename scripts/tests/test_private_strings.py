import importlib.util
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('private_strings', SCRIPTS / 'check-private-strings.py')
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)

# Built at runtime so this file never contains a value the rules would flag.
SECRET = 'maintainer-' + 'only-' + 'marker'
ADDRESS = '.'.join(['192', '168', '7', '20'])
GIT_ENV = {'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': os.devnull,
           'GIT_AUTHOR_NAME': 'Roost', 'GIT_AUTHOR_EMAIL': 'roost@example.invalid',
           'GIT_COMMITTER_NAME': 'Roost', 'GIT_COMMITTER_EMAIL': 'roost@example.invalid'}


class PrivateStringTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name) / 'repo'
        self.root.mkdir()
        self.env = patch.dict(os.environ, GIT_ENV)
        self.env.start()
        self.git('init', '-q', '--initial-branch=main')
        self.listing = Path(self.directory.name) / 'private-strings.txt'
        self.listing.write_text('# comment\n\n' + SECRET.upper() + '\nre:case-[0-9]{4}\n')

    def tearDown(self):
        self.env.stop()
        self.directory.cleanup()

    def git(self, *args):
        return subprocess.run(['git', *args], cwd=self.root, check=True, capture_output=True, text=True)

    def commit(self, name, text, message='change'):
        (self.root / name).write_text(text)
        self.git('add', name)
        self.git('commit', '-q', '-m', message)
        return self.git('rev-parse', 'HEAD').stdout.strip()

    def rules(self):
        return checker.load_private_rules(self.listing, self.root)[0]

    def test_tree_reports_private_and_builtin_hits_by_label_only(self):
        self.commit('notes.md', f'clean\nsee {SECRET}\nmirror http://{ADDRESS}:3000\ncase-2048\n')
        hits = list(checker.scan_tree(self.rules(), self.root))
        self.assertEqual(hits, [('notes.md:2', 'private list line 3'),
                                ('notes.md:3', 'private-ipv4'),
                                ('notes.md:4', 'private list line 4')])
        self.assertNotIn(SECRET, repr(hits))

    def test_synthetic_credentials_versions_and_missing_list_pass(self):
        self.commit('Source.swift', 'let header = "Bearer AAAAAAAAAAAAAAAAAAAAASYNTHETIC%3DSyntheticWebClientToken0123"\n'
                    'let version = "110.192.168.1.4"\nlet cookie = "auth_token=[redacted]"\n')
        self.assertEqual(list(checker.scan_tree([], self.root)), [])
        self.assertEqual(checker.load_private_rules(Path(self.directory.name) / 'missing', self.root), ([], False))

    def test_ignored_env_file_values_become_private_rules(self):
        (self.root / '.env.local-test').write_text('ACCOUNT_EMAIL="person@example.org"\nSHORT=abc\n')
        (self.root / '.env.example').write_text('ACCOUNT_EMAIL=placeholder@example.org\n')
        rules, found = checker.load_private_rules(Path(self.directory.name) / 'missing', self.root)
        self.assertTrue(found)
        self.assertEqual([label for label, _ in rules], ['.env.local-test line 1'])
        self.commit('README.md', 'contact person@example.org\n')
        self.assertEqual(list(checker.scan_tree(rules, self.root)), [('README.md:1', '.env.local-test line 1')])

    def test_commit_scan_catches_values_removed_before_the_push_and_messages(self):
        base = self.commit('a.txt', 'clean\n')
        self.commit('a.txt', f'clean\n{SECRET}\n')
        self.commit('a.txt', 'clean\n', message=f'Verified on {SECRET}')
        self.assertEqual(list(checker.scan_tree(self.rules(), self.root)), [])
        hits = [label for _, label in checker.scan_commits([f'{base}..HEAD'], self.rules(), self.root)]
        self.assertEqual(hits, ['private list line 3', 'private list line 3'])
        locations = [location for location, _ in checker.scan_commits([f'{base}..HEAD'], self.rules(), self.root)]
        self.assertTrue(locations[0].endswith(' message') and locations[1].endswith(' a.txt'))

    def test_pre_push_rejects_a_private_value_in_any_pushed_commit(self):
        scripts = self.root / 'scripts'
        scripts.mkdir()
        for name in ['pre-push', 'check-private-strings.py']:
            shutil.copy2(SCRIPTS / name, scripts / name)
        self.git('add', 'scripts')
        self.git('commit', '-q', '-m', 'scripts')
        self.commit('a.txt', f'{SECRET}\n')
        head = self.commit('a.txt', 'clean\n')
        result = subprocess.run(['bash', str(scripts / 'pre-push'), 'origin', 'https://example.invalid/r.git'],
                                input=f'refs/heads/main {head} refs/heads/main {"0" * 40}\n', cwd=self.root,
                                capture_output=True, text=True,
                                env={**os.environ, 'ROOST_PRIVATE_STRINGS': str(self.listing)})
        self.assertEqual(result.returncode, 1)
        self.assertIn('private list line 3', result.stderr)
        self.assertNotIn(SECRET, result.stdout + result.stderr)


    def test_commit_msg_hook_rejects_private_values_in_the_message_or_staged_changes(self):
        scripts = self.root / 'scripts'
        scripts.mkdir()
        for name in ['commit-msg', 'check-private-strings.py']:
            shutil.copy2(SCRIPTS / name, scripts / name)
        message = self.root / '.git' / 'COMMIT_EDITMSG'

        def hook(text):
            message.write_text(text)
            return subprocess.run(['bash', str(scripts / 'commit-msg'), '.git/COMMIT_EDITMSG'], cwd=self.root,
                                  capture_output=True, text=True,
                                  env={**os.environ, 'ROOST_PRIVATE_STRINGS': str(self.listing)})

        self.git('add', 'scripts')
        self.assertEqual(hook('Add scripts\n# ' + SECRET + ' in a comment line is ignored\n').returncode, 0)
        rejected = hook(f'Verified on {SECRET}\n')
        self.assertEqual(rejected.returncode, 1)
        self.assertIn('commit message line 1: private list line 3', rejected.stderr)
        (self.root / 'b.txt').write_text(f'mirror {ADDRESS}\n')
        self.git('add', 'b.txt')
        staged = hook('Add notes\n')
        self.assertEqual(staged.returncode, 1)
        self.assertIn('staged b.txt: private-ipv4', staged.stderr)
        self.assertNotIn(SECRET, rejected.stdout + rejected.stderr + staged.stdout + staged.stderr)

if __name__ == '__main__':
    unittest.main()

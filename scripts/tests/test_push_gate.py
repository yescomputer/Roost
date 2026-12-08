import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('install_hooks', SCRIPTS / 'install-hooks.py')
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)

ORIGIN = 'https://example.invalid/owner/Roost.git'
OID = 'a' * 40


class PushGateTests(unittest.TestCase):
    def push(self, remote, url, update):
        # Only rejections are exercised: an accepted push would run the portable checks recursively.
        return subprocess.run(['bash', str(SCRIPTS / 'pre-push'), remote, url], input=update + '\n',
                              cwd=SCRIPTS.parent, capture_output=True, text=True)

    def test_deleting_main_is_rejected(self):
        result = self.push('origin', ORIGIN, f'(delete) {"0" * 40} refs/heads/main {OID}')
        self.assertEqual(result.returncode, 1)
        self.assertIn('FAIL', result.stderr)

    def test_installation_is_idempotent_and_preserves_existing_user_hooks(self):
        with tempfile.TemporaryDirectory() as directory, \
                patch.dict(os.environ, {'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': os.devnull}):
            root = Path(directory)
            subprocess.run(['git', 'init', '-q', '--initial-branch=main', str(root)], check=True)
            (root / 'scripts').mkdir()
            for name in installer.HOOKS:
                target = root / 'scripts' / name
                target.write_text('#!/bin/bash\nexit 0\n')
                target.chmod(0o755)
            hook = root / '.git/hooks/pre-push'
            hook.write_text('existing user hook')
            with self.assertRaises(ValueError):
                installer.install(root)
            self.assertEqual(hook.read_text(), 'existing user hook')
            self.assertFalse((root / '.git/hooks/commit-msg').is_symlink())
            hook.unlink()
            self.assertEqual(installer.install(root), 'installed')
            self.assertEqual(installer.install(root), 'already installed')
            for name in installer.HOOKS:
                self.assertEqual((root / '.git/hooks' / name).resolve(), (root / 'scripts' / name).resolve())
            subprocess.run(['git', 'config', 'core.hooksPath', 'user-hooks'], cwd=root, check=True)
            with self.assertRaises(ValueError):
                installer.install(root)
            self.assertFalse((root / 'user-hooks').exists())


if __name__ == '__main__':
    unittest.main()

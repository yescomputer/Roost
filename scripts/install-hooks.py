#!/usr/bin/env python3
"""Install this checkout's commit and push gates without replacing user/global hooks."""
import subprocess
from pathlib import Path

from verification import ROOT

HOOKS = ('commit-msg', 'pre-push')


def install(root=ROOT):
    configured = subprocess.run(['git', 'config', '--get', 'core.hooksPath'], cwd=root,
                                capture_output=True, text=True)
    if configured.returncode not in {0, 1} or configured.stdout.strip():
        raise ValueError('Existing core.hooksPath is preserved; invoke scripts/' + ' and scripts/'.join(HOOKS)
                         + ' from those hooks')
    path = Path(subprocess.check_output(['git', 'rev-parse', '--git-path', 'hooks'],
                                      cwd=root, text=True).strip())
    hooks = path if path.is_absolute() else root / path
    if hooks.is_symlink():
        raise ValueError('Existing linked hooks directory is preserved')
    missing = []
    for name in HOOKS:
        hook, target = hooks / name, root / 'scripts' / name
        if not target.is_file() or not target.stat().st_mode & 0o111:
            raise ValueError(f'The repository {name} gate must exist and be executable')
        if hook.is_symlink() and hook.resolve() == target.resolve():
            continue
        if hook.exists() or hook.is_symlink():
            raise ValueError(f'Existing {name} hook is preserved; add scripts/{name} to it explicitly')
        missing.append((hook, target))
    if not missing:
        return 'already installed'
    hooks.mkdir(parents=True, exist_ok=True)
    for hook, target in missing:
        hook.symlink_to(target.resolve())
    return 'installed'


if __name__ == '__main__':
    try:
        print('PASS: local commit and push gates ' + install())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit('BLOCKED: ' + str(error))

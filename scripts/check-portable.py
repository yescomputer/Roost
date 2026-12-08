#!/usr/bin/env python3
"""Run the offline checks that need no Xcode. Swift compilation and tests are not covered."""
from concurrent.futures import ThreadPoolExecutor
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

sys.dont_write_bytecode = True

from verification import ROOT

PYTHON = sys.executable
ZERO_SHA = '0' * 40


def _git_has_budget(ref: str, root=ROOT) -> bool:
    result = subprocess.run(
        ['git', 'cat-file', '-e', f'{ref}:scripts/architecture-budget.json'],
        cwd=root,
        capture_output=True,
    )
    return result.returncode == 0


def _budget_differs_from_head(root=ROOT) -> bool:
    result = subprocess.run(
        ['git', 'diff', '--quiet', 'HEAD', '--', 'scripts/architecture-budget.json'],
        cwd=root,
        capture_output=True,
    )
    return result.returncode == 1


def _github_event_before(source: dict[str, str]) -> tuple[str | None, bool]:
    """Returns (non_zero_before_sha, saw_zero_sha) from GITHUB_EVENT_PATH."""
    event_path = source.get('GITHUB_EVENT_PATH', '').strip()
    if not event_path or not Path(event_path).is_file():
        return None, False
    try:
        payload = json.loads(Path(event_path).read_text(encoding='utf-8'))
    except Exception:
        return None, False
    before = str(payload.get('before') or '').strip()
    if not before:
        return None, False
    if before == ZERO_SHA:
        return None, True
    return before, False


def resolve_budget_baseline(
    cli_baseline: str | None = None,
    env: dict[str, str] | None = None,
    root=ROOT,
) -> str | None:
    if cli_baseline:
        return cli_baseline
    source = env if env is not None else os.environ
    explicit = source.get('ROOST_BUDGET_BASELINE', '').strip()
    if explicit:
        return explicit

    in_ci = source.get('GITHUB_ACTIONS', '').strip().lower() == 'true'
    event_name = source.get('GITHUB_EVENT_NAME', '').strip()
    gh_base = source.get('GITHUB_BASE_REF', '').strip()

    if gh_base:
        candidate = f'origin/{gh_base}'
        if not in_ci or _git_has_budget(candidate, root):
            return candidate
        raise RuntimeError(
            f'CI pull_request baseline {candidate!r} is missing scripts/architecture-budget.json '
            '(check fetch-depth)'
        )

    if event_name == 'push':
        before, saw_zero = _github_event_before(source)
        if before is not None:
            if _git_has_budget(before, root):
                return before
            raise RuntimeError(
                f'CI push before commit {before!r} is unreachable or missing '
                'scripts/architecture-budget.json (ensure fetch-depth: 0)'
            )
        if saw_zero:
            # Brand-new tag or branch push (e.g. release.yml): compare against origin/main
            # rather than only HEAD~1 so multi-commit branches cannot smuggle budget loosening.
            if _git_has_budget('origin/main', root):
                return 'origin/main'
            if in_ci:
                raise RuntimeError(
                    'CI new-ref push could not resolve trusted origin/main baseline for '
                    'scripts/architecture-budget.json (ensure fetch-depth: 0)'
                )
        if in_ci:
            raise RuntimeError(
                'CI push event is missing a usable before commit in GITHUB_EVENT_PATH'
            )

    if event_name == 'workflow_dispatch' and in_ci:
        if _git_has_budget('origin/main', root):
            return 'origin/main'
        raise RuntimeError(
            'CI workflow_dispatch could not resolve trusted origin/main baseline for '
            'scripts/architecture-budget.json (set ROOST_BUDGET_BASELINE or fetch-depth: 0)'
        )

    if _budget_differs_from_head(root) and _git_has_budget('HEAD', root):
        return 'HEAD'
    if _git_has_budget('HEAD~1', root):
        return 'HEAD~1'
    if in_ci:
        if _git_has_budget('origin/main', root):
            return 'origin/main'
        raise RuntimeError(
            'CI workflow could not resolve a trusted baseline commit for '
            'scripts/architecture-budget.json (set ROOST_BUDGET_BASELINE or fetch-depth: 0)'
        )
    return None


def build_checks(baseline: str | None = None):
    test_files = sorted((ROOT / 'scripts/tests').glob('test_*.py'))
    script_test_checks = [
        [PYTHON, '-m', 'unittest', 'discover', '-s', 'scripts/tests', '-p', path.name]
        for path in test_files
    ]
    boundaries_cmd = [PYTHON, 'scripts/check-source-boundaries.py']
    if baseline:
        boundaries_cmd.extend(['--baseline', baseline])
    return [
        [PYTHON, 'scripts/local_artifacts.py', '--check-layout'],
        [PYTHON, 'scripts/check-docs.py'],
        [PYTHON, 'scripts/gen-contract-inventory.py', '--check'],
        [PYTHON, 'scripts/check-project.py'],
        [PYTHON, 'scripts/check-ui-test-isolation.py'],
        [PYTHON, 'scripts/acceptance-coverage.py', '--check'],
        [PYTHON, 'scripts/gen-contracts.py', '--check-inputs'],
        *script_test_checks,
        boundaries_cmd,
        [PYTHON, 'scripts/check-localization.py'],
        [PYTHON, 'scripts/fixtures-redact.py', 'check', '--tracked'],
        [PYTHON, 'scripts/check-private-strings.py'],
        ['git', 'diff', '--check'],
        ['git', 'diff', '--cached', '--check'],
    ]


def main(argv: list[str] | None = None):
    parser = argparse.ArgumentParser(description='Run Roost portable checks.')
    parser.add_argument(
        '--baseline',
        default=None,
        help='Optional git ref whose scripts/architecture-budget.json ceilings cannot be loosened.',
    )
    args = parser.parse_args(argv)
    baseline = resolve_budget_baseline(args.baseline)
    checks = build_checks(baseline=baseline)
    scripts_dir = str(ROOT / 'scripts')
    existing_pythonpath = os.environ.get('PYTHONPATH')
    pythonpath = scripts_dir if not existing_pythonpath else scripts_dir + os.pathsep + existing_pythonpath
    environment = {**os.environ, 'PYTHONDONTWRITEBYTECODE': '1', 'PYTHONPATH': pythonpath}

    def run_check(command):
        result = subprocess.run(command, cwd=ROOT, env=environment, capture_output=True, text=True)
        return command, result

    workers = min(len(checks), max(4, os.cpu_count() or 4))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(run_check, checks))

    failed = []
    for command, result in results:
        if result.stdout:
            sys.stdout.write(result.stdout)
        if result.stderr:
            if result.returncode != 0 or '-m' not in command:
                sys.stderr.write(result.stderr)
        if result.returncode:
            failed.append(' '.join(command[1:]))
    for name in failed:
        print('FAIL: ' + name, file=sys.stderr)
    print(('FAIL' if failed else 'PASS') + f': {len(checks) - len(failed)}/{len(checks)} portable checks')
    return 1 if failed else 0


if __name__ == '__main__':
    raise SystemExit(main())

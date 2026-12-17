#!/usr/bin/env python3
"""Run the approved Simulator serially and preserve actual xcresult evidence, including failures."""
import argparse
import json
import os
import re
import subprocess
from pathlib import Path
import local_artifacts as artifacts
from string_catalogs import normalize_catalogs
from verification import (
    EVIDENCE, ROOT, atomic_json, capture, execution_environment, format_failure_details, input_digests, test_cases,
    timestamp,
)

from ui_test_plan import SMOKE_TESTS, selected_methods


def test_runner_environment(environment):
    """Xcode forwards TEST_RUNNER_ values to XCTest after removing that prefix."""
    result = dict(environment)
    flags = [
        'ROOST_CHOICE_IMAGE_FILES', 'ROOST_COMMUNITY_MEDIA_FILES', 'ROOST_THREAD_MEDIA_FILES',
        'ROOST_SCROLL_BENCH',
    ]
    for key in [*flags, 'ROOST_TLS_TEST_PORT']:
        if key not in environment:
            continue
        value = environment[key]
        valid = (value == '1' if key in flags else
                 value.isascii() and value.isdigit() and 1 <= int(value) <= 65535)
        if not valid:
            raise ValueError('Invalid value for test prerequisite ' + key)
        result['TEST_RUNNER_' + key] = value
    return result


def declared_package_targets(root=ROOT):
    manifest = (root / 'Packages/RoostKit/Package.swift').read_text(encoding='utf-8')
    targets = re.findall(r'\.testTarget\(\s*name:\s*"(\w+)"', manifest)
    if not targets or len(set(targets)) != len(targets):
        raise ValueError('The package manifest must declare every test target uniquely')
    return sorted(targets)


def app_selection(plan, only_tests=None, root=ROOT):
    if only_tests:
        requested = [name.removesuffix('()') for name in only_tests]
        if len(requested) != len(set(requested)) or any(not name for name in requested):
            raise ValueError('Select unique non-empty test identifiers')
        if plan == 'Roost-Unit':
            allowed_targets = {'RoostTests', *declared_package_targets(root)}
            for name in requested:
                parts = name.split('/')
                if not (1 <= len(parts) <= 3) or any(not part for part in parts) or parts[0] not in allowed_targets:
                    raise ValueError('Select valid unit test targets, suites or methods from Roost-Unit')
        elif plan in {'Roost-UI', 'Roost-Perf'}:
            allowed = {'RoostUITests/' + name.removesuffix('()') for name in selected_methods(root, plan)}
            if not set(requested) <= allowed:
                raise ValueError('Select unique complete case names from the requested ordinary plan')
        else:
            raise ValueError('Selected ordinary cases require Unit, UI or Perf, not Smoke')
    selection = ['-workspace', 'Roost.xcworkspace', '-scheme', 'Roost', '-testPlan',
                 'Roost-UI' if plan == 'Roost-Smoke' else plan]
    if only_tests:
        selection += ['-only-testing:' + name.removesuffix('()') for name in only_tests]
    if plan == 'Roost-Smoke':
        selection += ['-only-testing:' + test for test in SMOKE_TESTS]
    return selection


def package_test_targets(document):
    targets = [row.get('name') for row in document.get('targets', []) if row.get('type') == 'test']
    if not targets or any(not isinstance(name, str) or not name for name in targets) \
            or len(set(targets)) != len(targets):
        raise ValueError('The package manifest must identify every test target exactly once')
    return sorted(targets)


def verify_target_scope(row, expected):
    coverage = {}
    valid = bool(expected) and len(set(expected)) == len(expected)
    for test in row.get('tests', []):
        identifier, result = test.get('id'), test.get('result')
        if not isinstance(identifier, str) or '/' not in identifier or result not in {'Passed', 'Failed', 'Skipped'}:
            valid = False
            continue
        target = identifier.split('/', 1)[0]
        counts = coverage.setdefault(target, {'Passed': 0, 'Failed': 0, 'Skipped': 0})
        counts[result] += 1
    counts = row.get('counts', {})
    valid &= (row.get('exitCode') == 0 and row.get('result') == 'Passed'
              and counts.get('passedTests', 0) > 0 and counts.get('failedTests', 0) == 0
              and set(coverage) == set(expected)
              and all(value['Passed'] > 0 and value['Failed'] == 0 for value in coverage.values()))
    return {'expectedTargets': sorted(expected), 'targetCoverage': coverage, 'scopeVerified': valid}


def arguments():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('plan', choices=['Roost-Unit', 'Roost-UI', 'Roost-Perf', 'Roost-Smoke'])
    parser.add_argument('--only-testing', action='append', metavar='TARGET[/SUITE[/METHOD]]')
    parser.add_argument('--result-root', type=Path,
                        help='Directory for result bundles and logs; defaults to .build/results; each purpose replaces its previous output')
    parser.add_argument('--diagnostics', choices=['on-failure', 'never'], default='on-failure',
                        help='Verbose system diagnostics; XCTest results and attachments are always kept')
    parser.add_argument('--enable-code-coverage', action='store_true',
                        help='Enable Xcode code coverage instrumentation (off by default)')
    args = parser.parse_args()
    try:
        selection = app_selection(args.plan, args.only_testing)
        environment = test_runner_environment(os.environ)
        import apple_environment
        destination = apple_environment.inspect(root=ROOT)['destination']
    except ValueError as error:
        parser.error(str(error))
    return args, selection, environment, destination


def run(args, selection, environment, destination):
    (ROOT / '.build').mkdir(exist_ok=True)
    normalize_catalogs()
    inputs = input_digests()
    actual_environment = execution_environment('iOS Simulator')
    evidence = {'schemaVersion': 1, 'startedAt': timestamp(), **inputs,
                'baseCommit': capture(['git', 'rev-parse', 'HEAD']), 'testPlan': args.plan,
                'verificationScope': 'offline',
                'environment': actual_environment, 'inputsUnchanged': False,
                'verboseDiagnostics': args.diagnostics,
                'codeCoverageEnabled': bool(getattr(args, 'enable_code_coverage', False)),
                'toolchain': actual_environment['toolchain'], 'destination': destination, 'runs': []}
    purpose = args.plan + ('-selected' if args.only_testing else '')
    def invalidate():
        atomic_json(EVIDENCE / f'{purpose}.json', {**evidence, 'passed': False, 'state': 'running'})
    artifacts.prepare(root=ROOT)
    directory = artifacts.output_slot(
        purpose, root=ROOT, output_root=args.result_root.expanduser() if args.result_root else None,
        before_replace=invalidate)
    shared_derived = ROOT / '.build/DerivedData'
    if args.plan == 'Roost-Unit':
        if args.only_testing:
            expected_targets = sorted({name.split('/', 1)[0] for name in args.only_testing})
        else:
            manifest = json.loads(capture([
                'xcrun', 'swift', 'package', '--package-path', 'Packages/RoostKit', 'dump-package']))
            expected_targets = ['RoostTests', *package_test_targets(manifest)]
    else:
        expected_targets = ['RoostUITests']
    runs = [('app', ROOT, selection, shared_derived,
             ['CODE_SIGNING_ALLOWED=YES', 'CODE_SIGN_IDENTITY=-'], expected_targets)]
    kinds = ['summary', 'tests'] + (['metrics'] if args.plan == 'Roost-Perf' else [])
    for name, cwd, run_selection, derived, signing, targets in runs:
        result = directory / f'{name}.xcresult'
        command = ['xcodebuild', 'test', *run_selection, '-configuration', 'Debug',
                   '-disableAutomaticPackageResolution', '-destination', destination,
                   '-parallel-testing-enabled', 'NO', '-collect-test-diagnostics', args.diagnostics,
                   '-derivedDataPath', str(derived)]
        if getattr(args, 'enable_code_coverage', False):
            command += ['-enableCodeCoverage', 'YES']
        command += ['-resultBundlePath', str(result), *signing]
        log = directory / f'{name}.log'
        try:
            with log.open('w') as stream:
                completed = subprocess.run(command, cwd=cwd, env=environment,
                                           stdout=stream, stderr=subprocess.STDOUT)
        finally:
            normalize_catalogs()
        row = {'name': name, 'command': command, 'exitCode': completed.returncode, 'result': 'Failed', 'tests': [],
               'artifact': (result.relative_to(ROOT) if result.is_relative_to(ROOT) else result).as_posix(),
               'log': (log.relative_to(ROOT) if log.is_relative_to(ROOT) else log).as_posix()}
        if result.exists():
            try:
                for kind in kinds:
                    data = json.loads(capture(['xcrun', 'xcresulttool', 'get', 'test-results', kind, '--path', str(result)]))
                    atomic_json(directory / f'{name}-{kind}.json', data)
                    if kind == 'summary':
                        row['result'] = data['result']
                        row['counts'] = {key: data.get(key, 0) for key in ['totalTestCount', 'passedTests', 'failedTests', 'skippedTests']}
                    elif kind == 'tests':
                        row['tests'] = test_cases(data)
            except (subprocess.CalledProcessError, KeyError, json.JSONDecodeError):
                row['result'] = 'EvidenceUnavailable'
        row.update(verify_target_scope(row, targets))
        evidence['runs'].append(row)
        print(f'{name}: {row["result"]}; {row.get("counts", {})}; {row["log"]}', flush=True)
    evidence['finishedAt'] = timestamp()
    evidence['state'] = 'finished'
    evidence['inputsUnchanged'] = inputs == input_digests() and actual_environment == execution_environment('iOS Simulator')
    evidence['passed'] = evidence['inputsUnchanged'] and all(r['scopeVerified'] for r in evidence['runs'])
    if args.plan == 'Roost-Smoke':
        observed = {t['id'].removesuffix('()'): t['result'] for r in evidence['runs'] for t in r['tests']}
        evidence['passed'] &= (set(observed) == set(SMOKE_TESTS)
                               and all(value == 'Passed' for value in observed.values()))
    if args.only_testing:
        requested = {name.removesuffix('()') for name in args.only_testing}
        evidence['requestedCases'] = sorted(requested)
        if args.plan in {'Roost-UI', 'Roost-Perf'}:
            observed = {t['id'].removesuffix('()'): t['result'] for r in evidence['runs'] for t in r['tests']}
            evidence['passed'] &= set(observed) == requested and all(v == 'Passed' for v in observed.values())
        else:
            observed = {}
            for r in evidence['runs']:
                for t in r['tests']:
                    observed.setdefault(t['id'].removesuffix('()'), []).append(t['result'])
            for item in requested:
                parts = item.split('/')
                if len(parts) == 3:
                    outcomes = observed.get(item, [])
                    evidence['passed'] &= bool(outcomes) and all(v == 'Passed' for v in outcomes)
                elif len(parts) == 2:
                    prefix = item + '/'
                    matched = [v for k, vs in observed.items() if k.startswith(prefix) for v in vs]
                    evidence['passed'] &= bool(matched) and all(v == 'Passed' for v in matched)
    # Selected cases retain their own current scope and never overwrite the full-plan summary.
    atomic_json(EVIDENCE / f'{purpose}.json', evidence)
    if not evidence['passed']:
        log_paths = [
            Path(r['log']) if Path(r['log']).is_absolute() else ROOT / r['log']
            for r in evidence['runs'] if r.get('log')
        ]
        for line in format_failure_details(evidence, log_paths):
            print(line, flush=True)
        raise SystemExit('FAIL: test failure or missing evidence; see recorded artifacts')


def main():
    settings = arguments()
    succeeded = False
    with artifacts.project_lock(root=ROOT):
        try:
            run(*settings)
            succeeded = True
        finally:
            finished = False
            for path in artifacts.result_paths(root=ROOT):
                record = artifacts.read_json(path / 'artifact-run.json')
                if record.get('pid') == os.getpid() and record.get('state') == 'running':
                    artifacts.finish_output(path, 0 if succeeded else 1, root=ROOT)
                    summary_path = EVIDENCE / f'{path.name}.json'
                    summary = artifacts.read_json(summary_path)
                    if summary.get('state') == 'running':
                        summary.update(state='finished', finishedAt=timestamp(), passed=False)
                        atomic_json(summary_path, summary)
                    finished = True
            if finished:
                artifacts.assert_idle()
                artifacts.clean(artifacts.simulator_candidates(), apply=True)
                artifacts.check_budget(root=ROOT)


if __name__ == '__main__':
    main()

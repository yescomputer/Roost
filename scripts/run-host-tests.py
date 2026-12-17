#!/usr/bin/env python3
"""Run macOS Package tests and replace one bounded, provenance-bound verification summary."""
import argparse
import os
import signal
import subprocess
import xml.etree.ElementTree as ET

import local_artifacts as artifacts
from verification import (
    ROOT, EVIDENCE, atomic_json, capture, execution_environment, format_failure_details, input_digests, timestamp,
)

DEFAULT_TIMEOUT_SECONDS = 900


def _terminate_process_group(process, grace_seconds=5):
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        process.wait(timeout=grace_seconds)
        return
    except subprocess.TimeoutExpired:
        pass
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        return
    process.wait()


def run_command_with_timeout(command, cwd, log_path, timeout_seconds):
    with log_path.open('w') as stream:
        process = subprocess.Popen(
            command, cwd=cwd, stdout=stream, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            returncode = process.wait(timeout=timeout_seconds)
            return returncode, False
        except subprocess.TimeoutExpired:
            _terminate_process_group(process)
            return 124, True
        except BaseException:
            if process.poll() is None:
                _terminate_process_group(process)
            raise


def test_cases(path):
    rows = []
    for case in ET.parse(path).iter('testcase'):
        suite = case.attrib['classname']
        name = case.attrib['name']
        if '.' not in suite or not name:
            raise ValueError('xUnit case lacks a complete target and suite')
        target, suite = suite.split('.', 1)
        outcome = ('Failed' if case.find('failure') is not None or case.find('error') is not None else
                   'Skipped' if case.find('skipped') is not None else 'Passed')
        rows.append({'id': f'{target}/{suite}/{name}', 'result': outcome})
    return rows


def arguments():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--filter', action='append', default=[])
    parser.add_argument('--skip', action='append', default=[])
    parser.add_argument('-c', '--configuration', choices=['debug', 'release'], default='debug')
    parser.add_argument('-j', '--jobs', type=int)
    parser.add_argument('--timeout', type=int, default=DEFAULT_TIMEOUT_SECONDS,
                        help=f'Maximum seconds for swift test before terminating its process group (default: {DEFAULT_TIMEOUT_SECONDS})')
    parser.add_argument('--enable-code-coverage', action='store_true')
    args = parser.parse_args()
    if args.jobs is not None and args.jobs <= 0:
        parser.error('jobs must be positive')
    if args.timeout <= 0:
        parser.error('timeout must be positive')
    return args


def run(args):
    inputs = input_digests()
    environment = execution_environment('macOS host', args.configuration.capitalize())
    selected = bool(args.filter or args.skip)
    purpose = 'Roost-Host-selected' if selected else 'Roost-Host'
    evidence = {'schemaVersion': 1, 'startedAt': timestamp(), **inputs,
                'baseCommit': capture(['git', 'rev-parse', 'HEAD']), 'testPlan': 'Roost-Host',
                'verificationScope': 'offline', 'environment': environment,
                'state': 'running', 'passed': False, 'inputsUnchanged': False, 'runs': []}
    if selected:
        evidence['selection'] = {'filter': list(args.filter), 'skip': list(args.skip)}
    output = EVIDENCE / f'{purpose}.json'
    artifacts.prepare(root=ROOT)
    directory = artifacts.output_slot(purpose, root=ROOT,
                                     before_replace=lambda: atomic_json(output, evidence))
    succeeded = False
    try:
        command = ['swift', 'test', '--package-path', 'Packages/RoostKit',
                   '--force-resolved-versions',
                   '--configuration', args.configuration, '--xunit-output', str(directory / 'tests.xml')]
        for name in ['filter', 'skip']:
            for value in getattr(args, name):
                command += ['--' + name, value]
        if args.jobs:
            command += ['--jobs', str(args.jobs)]
        if args.enable_code_coverage:
            command.append('--enable-code-coverage')
        timeout_seconds = getattr(args, 'timeout', DEFAULT_TIMEOUT_SECONDS)
        returncode, timed_out = run_command_with_timeout(
            command, cwd=ROOT, log_path=directory / 'host.log', timeout_seconds=timeout_seconds)
        row = {'name': 'package', 'command': command, 'exitCode': returncode,
               'result': 'TimedOut' if timed_out else 'EvidenceUnavailable', 'tests': []}
        if timed_out:
            row['timedOut'] = True
            row['timeoutSeconds'] = timeout_seconds
        evidence['runs'].append(row)
        reports = [directory / name for name in ['tests.xml', 'tests-swift-testing.xml']
                   if (directory / name).exists()]
        if reports:
            row['tests'] = [case for report in reports for case in test_cases(report)]
            outcomes = {t['result'] for t in row['tests']}
            if not timed_out:
                row['result'] = ('Passed' if returncode == 0
                                 and 'Passed' in outcomes and 'Failed' not in outcomes else 'Failed')
        evidence['inputsUnchanged'] = inputs == input_digests() and environment == execution_environment(
            'macOS host', args.configuration.capitalize())
        succeeded = row['result'] == 'Passed' and evidence['inputsUnchanged']
    finally:
        evidence.update(state='finished', finishedAt=timestamp(), passed=succeeded)
        atomic_json(output, evidence)
        artifacts.finish_output(directory, 0 if succeeded else 1, root=ROOT)
        artifacts.check_budget(root=ROOT)
    print(f'{purpose}: {evidence["passed"]}; {len(evidence["runs"][0]["tests"])} recorded cases; {output.relative_to(ROOT)}')
    if not succeeded:
        if evidence['runs'] and evidence['runs'][0].get('timedOut'):
            print(
                f'Timed out after {evidence["runs"][0]["timeoutSeconds"]}s; terminated swift test process group.',
                flush=True)
        for line in format_failure_details(evidence, [directory / 'host.log']):
            print(line, flush=True)
        raise SystemExit(f'FAIL: tests failed, inputs changed or evidence is incomplete; see .build/results/{purpose}/host.log')


def main():
    args = arguments()
    with artifacts.project_lock(root=ROOT):
        run(args)


if __name__ == '__main__':
    main()

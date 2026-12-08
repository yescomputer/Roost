import importlib.util
import contextlib
import io
import json
import shutil
import tempfile
from unittest.mock import patch
import sys
import unittest
from types import SimpleNamespace
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))


def module(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), SCRIPTS / (name + '.py'))
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


coverage = module('acceptance-coverage')
redactor = module('fixtures-redact')
performance = module('perf-report')
ios_tests = module('run-ios-tests')
import verification
from verification import test_cases
host_tests = module('run-host-tests')


class VerificationTests(unittest.TestCase):
    inputs = {'sourceDigest': 'current', 'specDigest': 'spec', 'mappingDigest': 'mapping'}

    def evidence(self, cases, **changes):
        return {**self.inputs, 'state': 'finished', 'inputsUnchanged': True,
                'environment': {'platform': 'synthetic'},
                'runs': [{'exitCode': 0, 'result': 'Passed', 'tests': cases}], **changes}

    def test_ui_prerequisites_reach_xctest_without_forwarding_arbitrary_variables(self):
        source = {'PATH': '/synthetic/bin', 'ROOST_CHOICE_IMAGE_FILES': '1',
                  'ROOST_TLS_TEST_PORT': '12345', 'SYNTHETIC_PRIVATE': 'not-forwarded'}
        result = ios_tests.test_runner_environment(source)
        self.assertEqual(result['TEST_RUNNER_ROOST_CHOICE_IMAGE_FILES'], '1')
        self.assertEqual(result['TEST_RUNNER_ROOST_TLS_TEST_PORT'], '12345')
        self.assertNotIn('TEST_RUNNER_SYNTHETIC_PRIVATE', result)
        self.assertNotIn('TEST_RUNNER_PATH', result)
        self.assertNotIn('TEST_RUNNER_ROOST_CHOICE_IMAGE_FILES', source)

    def test_ui_prerequisite_values_are_bounded(self):
        for source in [{'ROOST_THREAD_MEDIA_FILES': '0'}, {'ROOST_TLS_TEST_PORT': '0'},
                       {'ROOST_TLS_TEST_PORT': '65536'}, {'ROOST_TLS_TEST_PORT': 'abc'}]:
            with self.subTest(source=source), self.assertRaises(ValueError):
                ios_tests.test_runner_environment(source)

    def test_package_scope_comes_from_test_targets_not_library_products(self):
        manifest = {'targets': [{'name': 'FirstTests', 'type': 'test'},
                                {'name': 'SecondTests', 'type': 'test'},
                                {'name': 'Library', 'type': 'regular'}]}
        self.assertEqual(ios_tests.package_test_targets(manifest), ['FirstTests', 'SecondTests'])
        for rows in [[], [{'name': 'FirstTests', 'type': 'regular'}],
                     [{'name': 'FirstTests', 'type': 'test'}] * 2,
                     [{'type': 'test'}]]:
            with self.assertRaises(ValueError):
                ios_tests.package_test_targets({'targets': rows})

    def test_successful_exit_and_a_passing_subset_cannot_prove_package_scope(self):
        row = {'exitCode': 0, 'result': 'Passed', 'counts': {'passedTests': 2, 'failedTests': 0},
               'tests': [{'id': 'FirstTests/Suite/one()', 'result': 'Passed'},
                         {'id': 'SecondTests/Suite/two()', 'result': 'Passed'}]}
        targets = ['FirstTests', 'SecondTests']
        self.assertTrue(ios_tests.verify_target_scope(row, targets)['scopeVerified'])
        for changes in [{'tests': row['tests'][:1]}, {'exitCode': 65}, {'result': 'EvidenceUnavailable'},
                        {'counts': {'passedTests': 0, 'failedTests': 0}},
                        {'tests': [row['tests'][0], dict(row['tests'][1], result='Skipped')]},
                        {'tests': [row['tests'][0], dict(row['tests'][1], result='Failed')]},
                        {'tests': [dict(row['tests'][0], id='FirstTests'), row['tests'][1]]}]:
            with self.subTest(changes=changes):
                self.assertFalse(ios_tests.verify_target_scope(dict(row, **changes), targets)['scopeVerified'])

    def test_selected_unit_and_ui_cases_are_validated_and_do_not_expand_scope(self):
        case = ios_tests.SMOKE_TESTS[0]
        selected = ios_tests.app_selection('Roost-UI', [case])
        self.assertEqual([x for x in selected if x.startswith('-only-testing:')],
                         ['-only-testing:' + case])
        unit_selected = ios_tests.app_selection('Roost-Unit', ['RoostTests', 'RoostDomainTests/Suite/testCase()'])
        self.assertEqual([x for x in unit_selected if x.startswith('-only-testing:')],
                         ['-only-testing:RoostTests', '-only-testing:RoostDomainTests/Suite/testCase'])
        for plan, names in [('Roost-UI', [case, case]), ('Roost-Smoke', [case]),
                            ('Roost-UI', ['RoostUITests']),
                            ('Roost-Perf', [case]),
                            ('Roost-UI', ['RoostUITests/RoostUITests/testMissing']),
                            ('Roost-Unit', ['UnknownTarget/Suite']),
                            ('Roost-Unit', ['RoostTests/Suite/Method/Extra'])]:
            with self.subTest(plan=plan, names=names), self.assertRaises(ValueError):
                ios_tests.app_selection(plan, names)

    def test_build_evidence_is_not_a_test_run(self):
        mapping = {'coverage': 'full', 'tests': ['Suite/test()'], 'remaining': ''}
        build = self.evidence([], runs=[{'exitCode': 0}])
        self.assertEqual(coverage.state(mapping, [build], self.inputs)[0], 'not_run')
        test = self.evidence([{'id': 'Suite/test()', 'result': 'Passed'}])
        self.assertEqual(coverage.state(mapping, [build, test], self.inputs)[0], 'passed')

    def test_smoke_selection_cannot_expand_to_the_full_ui_or_live_suite(self):
        selected = ios_tests.app_selection('Roost-Smoke')
        only = [value.removeprefix('-only-testing:') for value in selected
                if value.startswith('-only-testing:')]
        self.assertEqual(set(only), set(ios_tests.SMOKE_TESTS))
        self.assertEqual(len(only), 3)
        self.assertTrue(all('Live' not in value for value in only))
        self.assertEqual(selected[selected.index('-testPlan') + 1], 'Roost-UI')
        self.assertFalse(any(value.startswith('-only-testing:')
                             for value in ios_tests.app_selection('Roost-UI')))

    def test_excluded_scope_never_becomes_passed_or_a_missing_test(self):
        mapping = {'scope': 'excluded', 'coverage': 'partial', 'tests': [],
                   'remaining': '该功能不在当前产品范围'}
        evidence = {'sourceDigest': 'current', 'runs': [{'tests': []}]}
        for runs, digest in [([], 'current'), ([evidence], 'current'), ([evidence], 'changed')]:
            self.assertEqual(coverage.state(mapping, runs, digest),
                             ('out_of_scope', mapping['remaining']))

    def test_performance_baseline_requires_matching_metrics_and_finite_samples(self):
        row = {'test': 'launch', 'device': 'fixed-device', 'metric': 'duration', 'unit': 's', 'mean': 1}
        self.assertTrue(performance.compare([dict(row, mean=1.05)], [row], 10))
        self.assertFalse(performance.compare([dict(row, mean=1.2)], [row], 10))
        self.assertFalse(performance.compare([dict(row, device='other')], [row], 10))
        self.assertFalse(performance.compare([], [row], 10))
        bad = [{'testIdentifier': 'launch', 'testRuns': [{'device': {'deviceId': 'fixed-device'},
                'metrics': [{'displayName': 'duration', 'unitOfMeasurement': 's', 'measurements': [float('nan')]}]}]}]
        with self.assertRaises(ValueError):
            performance.measurements(bad)

    def test_names_alone_and_stale_or_skipped_results_do_not_pass(self):
        mapping = {'coverage': 'full', 'tests': ['Suite/test()'], 'remaining': ''}
        evidence = self.evidence([{'id': 'Suite/test()', 'result': 'Passed'}])
        self.assertEqual(coverage.state(mapping, [], self.inputs)[0], 'not_run')
        self.assertEqual(coverage.state(mapping, [evidence], dict(self.inputs, sourceDigest='changed'))[0], 'not_run')
        self.assertEqual(coverage.state(mapping, [evidence], self.inputs)[0], 'passed')
        evidence['runs'][0]['tests'][0]['result'] = 'Skipped'
        self.assertEqual(coverage.state(mapping, [evidence], self.inputs)[0], 'not_run')
        evidence['runs'][0]['tests'][0]['result'] = 'Failed'
        self.assertEqual(coverage.state(mapping, [evidence], self.inputs)[0], 'failed')

    def test_passing_subset_does_not_complete_a_scenario(self):
        mapping = {'coverage': 'partial', 'tests': ['Suite/test()'], 'remaining': 'wire integration'}
        evidence = self.evidence([{'id': 'Suite/test()', 'result': 'Passed'}])
        self.assertEqual(coverage.state(mapping, [evidence], self.inputs), ('partial', 'wire integration'))
        mapping['tests'].append('Suite/unrun()')
        self.assertEqual(coverage.state(mapping, [evidence], self.inputs)[0], 'not_run')

    def test_spec_mapping_changes_and_interrupted_or_changing_runs_cannot_reuse_a_pass(self):
        mapping = {'coverage': 'full', 'tests': ['Suite/test()'], 'remaining': ''}
        passed = self.evidence([{'id': 'Suite/test()', 'result': 'Passed'}])
        for changes in [{'specDigest': 'changed'}, {'mappingDigest': 'changed'},
                        {'inputsUnchanged': False}, {'state': 'running'}]:
            with self.subTest(changes=changes):
                self.assertEqual(coverage.state(mapping, [dict(passed, **changes)], self.inputs)[0], 'not_run')
        passed['runs'][0]['exitCode'] = 65
        self.assertEqual(coverage.state(mapping, [passed], self.inputs)[0], 'not_run')
        passed['runs'][0]['tests'][0]['result'] = 'Failed'
        self.assertEqual(coverage.state(mapping, [passed], self.inputs)[0], 'failed')

    def test_conflicting_results_cannot_erase_a_failure_or_skipped_parameter(self):
        mapping = {'coverage': 'full', 'tests': ['Suite/test()'], 'remaining': ''}
        for earlier in ['Failed', 'Skipped']:
            run = self.evidence([{'id': 'Suite/test()', 'result': earlier},
                                 {'id': 'Suite/test()', 'result': 'Passed'}])
            self.assertEqual(coverage.state(mapping, [run], self.inputs)[0],
                             'failed' if earlier == 'Failed' else 'not_run')

    def test_platforms_cannot_be_combined_to_complete_a_scenario(self):
        mapping = {'coverage': 'full', 'tests': ['Suite/first()', 'Suite/second()'], 'remaining': ''}
        host = self.evidence([{'id': 'Suite/first()', 'result': 'Passed'}], environment={'platform': 'host'})
        ios = self.evidence([{'id': 'Suite/second()', 'result': 'Passed'}], environment={'platform': 'ios'})
        self.assertEqual(coverage.state(mapping, [host, ios], self.inputs)[0], 'not_run')

    def test_actual_environment_changes_and_live_results_are_excluded(self):
        environment = {'platform': 'macOS host', 'configuration': 'Debug', 'sdk': 'current'}
        current = self.evidence([], environment=environment, verificationScope='offline')
        with patch.object(coverage, 'execution_environment', return_value=environment):
            groups = coverage.current_environments([
                current, dict(current, verificationScope='live'),
                dict(current, environment=dict(environment, sdk='older'))])
        self.assertEqual([r for g in groups.values() for r in g['summaries']], [current])
        with patch.object(coverage, 'execution_environment', side_effect=OSError('missing tools')):
            self.assertEqual(coverage.current_environments([current]), {})

    def test_xcresult_bundle_identity_is_preserved(self):
        report = {'testNodes': [{'name': 'FirstTests', 'nodeType': 'Unit test bundle', 'children': [
            {'name': 'Suite', 'nodeType': 'Test Suite', 'children': [
                {'name': 'test()', 'nodeIdentifier': 'Suite/test()', 'nodeType': 'Test Case', 'result': 'Passed'}]}]}]}
        self.assertEqual(test_cases(report)[0]['id'], 'FirstTests/Suite/test()')

    def test_redaction_preserves_shape_and_correlations_without_secrets(self):
        raw = {'id': 'private-id', 'other': [{'id': 'private-id', 'text': 'private message'}],
               'Authorization': 'Bearer private', '__typename': 'Tweet', 'count': 3}
        result = redactor.redact(raw, b'synthetic-test-salt')
        self.assertEqual(result['id'], result['other'][0]['id'])
        self.assertEqual(result['count'], 3)
        self.assertEqual(result['__typename'], 'Tweet')
        self.assertNotIn('private', str(result))
        self.assertEqual(redactor.violations(result), [])
        self.assertTrue(redactor.violations({'Cookie': 'not-a-fixture'}, synthetic=True))
        self.assertTrue(redactor.violations({'text': 'private message'}))
        self.assertFalse(redactor.violations({'text': 'authored fixture', 'Cookie': 'SYNTHETIC'}, synthetic=True))

    def test_timeline_delta_references_keep_their_entry_identity(self):
        raw = {'entryId': 'cursor-private', 'entry_id_to_replace': 'cursor-private',
               'moduleEntryId': 'cursor-private', 'entryIds': ['cursor-private']}
        result = redactor.redact(raw, b'synthetic-salt')
        self.assertEqual(result['entryId'], result['entry_id_to_replace'])
        self.assertEqual(result['entryId'], result['moduleEntryId'])
        self.assertEqual(result['entryIds'], [result['entryId']])
        self.assertNotIn('cursor-private', str(result))
        self.assertEqual(redactor.violations(result), [])

    def test_timeline_control_enums_survive_redaction(self):
        raw = {'direction': 'Bottom', 'contentType': 'TimelineTileContentCallToAction', 'text': 'private content'}
        result = redactor.redact(raw, b'synthetic-salt')
        self.assertEqual(result['direction'], 'Bottom')
        self.assertEqual(result['contentType'], 'TimelineTileContentCallToAction')
        self.assertEqual(result['text'], '[redacted]')

    def test_post_write_status_survives_redaction(self):
        raw = {'favorite_tweet': 'Done', 'tweet_bookmark_put': 'Done',
               'create_retweet': {'retweet_results': {'result': {'rest_id': '1790000000000000001'}}}}
        result = redactor.redact(raw, b'synthetic-salt')
        self.assertEqual(result['favorite_tweet'], 'Done')
        self.assertEqual(result['tweet_bookmark_put'], 'Done')
        self.assertTrue(result['create_retweet']['retweet_results']['result']['rest_id'].startswith('synthetic-'))

    def test_media_identifiers_are_hashed_consistently(self):
        raw = {'media_id': 9000000000000000001, 'media_id_string': '9000000000000000001',
               'media_key': '3_9000000000000000001', 'size': 42444}
        result = redactor.redact(raw, b'synthetic-salt')
        self.assertEqual(result['media_id'], result['media_id_string'])
        self.assertTrue(result['media_key'].startswith('synthetic-'))
        self.assertEqual(result['size'], 42444)
        self.assertEqual(redactor.violations(result), [])
        self.assertTrue(redactor.violations({'id': 9000000000000000001}))

    def test_community_role_and_join_policy_survive_redaction(self):
        result = redactor.redact({'role': 'Member', 'join_policy': 'Open', 'name': 'Swift'}, b'salt')
        self.assertEqual(result, {'role': 'Member', 'join_policy': 'Open', 'name': '[redacted]'})

    def test_list_mode_survives_redaction(self):
        result = redactor.redact({'mode': 'Public', 'name': 'Private name'}, b'synthetic-salt')
        self.assertEqual(result, {'mode': 'Public', 'name': '[redacted]'})
        self.assertEqual(redactor.violations(result), [])

    def test_error_paths_keep_field_names_only(self):
        raw = {'errors': [{'code': 214, 'message': 'private detail', 'name': 'BadRequestError',
                           'path': ['update_pinned_timelines', 'pinned_timelines', 0, 'list',
                                    'Private Name', 'default_banner_media_results']}]}
        result = redactor.redact(raw, b'synthetic-salt')
        error = result['errors'][0]
        self.assertEqual(error['code'], 214)
        self.assertEqual(error['message'], '[redacted]')
        self.assertEqual(error['path'], ['update_pinned_timelines', 'pinned_timelines', 0, 'list',
                                         '[redacted]', 'default_banner_media_results'])
        self.assertEqual(redactor.violations(result), [])
        self.assertTrue(redactor.violations({'errors': [{'path': ['Private Name']}]}))
        versioned = redactor.redact({'errors': [{'path': ['list_subscribe_v3', 'name']}]}, b'salt')
        self.assertEqual(versioned['errors'][0]['path'], ['list_subscribe_v3', 'name'])
        self.assertTrue(redactor.violations({'path': ['private_value']}))


class CurrentIOSResultsTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.commands = []

    def invoke(self, plan='Roost-Unit', selected=None, interrupted=False, coverage_enabled=False):
        args = SimpleNamespace(plan=plan, only_testing=selected, result_root=None, diagnostics='never',
                               enable_code_coverage=coverage_enabled)
        target = 'RoostTests' if plan == 'Roost-Unit' else 'RoostUITests'
        subprocess_run = ios_tests.subprocess.run
        def capture(command):
            if command[:2] == ['git', 'rev-parse']:
                return 'synthetic-commit'
            if command == ['xcodebuild', '-version']:
                return 'Synthetic Xcode'
            if command[:3] == ['xcrun', 'swift', 'package']:
                return json.dumps({'targets': [{'name': 'SyntheticPackageTests', 'type': 'test'}]})
            kind = command[command.index('test-results') + 1]
            if kind == 'summary':
                return json.dumps({'result': 'Passed', 'totalTestCount': 2 if plan == 'Roost-Unit' and not selected else 1,
                                   'passedTests': 2 if plan == 'Roost-Unit' and not selected else 1})
            if kind == 'metrics':
                return '[]'
            if plan == 'Roost-Unit' and not selected:
                nodes = [
                    {'nodeType': 'Unit test bundle', 'name': 'RoostTests',
                     'children': [{'nodeType': 'Test Case', 'name': 'Suite/test()', 'nodeIdentifier': 'Suite/test()', 'result': 'Passed'}]},
                    {'nodeType': 'Unit test bundle', 'name': 'SyntheticPackageTests',
                     'children': [{'nodeType': 'Test Case', 'name': 'Suite/test()', 'nodeIdentifier': 'Suite/test()', 'result': 'Passed'}]},
                ]
                return json.dumps({'testNodes': nodes})
            if selected:
                parts = selected[0].split('/', 1)
                bundle = parts[0]
                method = parts[1] if len(parts) > 1 else 'Suite/test()'
            else:
                bundle, method = target, 'Suite/test()'
            return json.dumps({'testNodes': [{'nodeType': 'Unit test bundle', 'name': bundle,
                    'children': [{'nodeType': 'Test Case', 'name': method, 'nodeIdentifier': method,
                                  'result': 'Passed'}]}]})
        def compiler(command, **kwargs):
            if command[0] == '/bin/rm':
                self.assertTrue(Path(command[-1]).is_relative_to(self.root))
                return subprocess_run(command, **kwargs)
            self.commands.append(command)
            self.assertEqual(command[command.index('-parallel-testing-enabled') + 1], 'NO')
            self.assertEqual(command[command.index('-destination') + 1], 'fixed-destination')
            if coverage_enabled:
                self.assertIn('-enableCodeCoverage', command)
            else:
                self.assertNotIn('-enableCodeCoverage', command)
            if interrupted:
                raise RuntimeError('synthetic interruption')
            Path(command[command.index('-resultBundlePath') + 1]).mkdir()
            return SimpleNamespace(returncode=0)
        with patch.object(ios_tests, 'ROOT', self.root), \
                patch.object(ios_tests, 'EVIDENCE', self.root / '.build/evidence'), \
                patch.object(ios_tests, 'arguments', return_value=(args, [], {}, 'fixed-destination')), \
                patch.object(ios_tests, 'capture', side_effect=capture), \
                patch.object(ios_tests, 'input_digests', return_value={'sourceDigest': 'synthetic-source', 'specDigest': 'spec', 'mappingDigest': 'map'}), \
                patch.object(ios_tests, 'execution_environment', return_value={'platform': 'iOS Simulator', 'configuration': 'Debug', 'toolchain': 'Synthetic Xcode'}), \
                patch.object(ios_tests, 'normalize_catalogs'), \
                patch.object(ios_tests.subprocess, 'run', side_effect=compiler), \
                patch.object(ios_tests.artifacts, 'assert_idle'), \
                patch.object(ios_tests.artifacts, 'check_budget'), \
                patch.object(ios_tests.artifacts, 'simulator_candidates', return_value=[]), \
                contextlib.redirect_stdout(io.StringIO()):
            ios_tests.main()

    def test_repeated_full_run_reuses_bundles_and_keeps_only_current_results(self):
        self.invoke()
        first = self.commands[0][self.commands[0].index('-resultBundlePath') + 1]
        self.invoke(coverage_enabled=True)
        second = self.commands[1][self.commands[1].index('-resultBundlePath') + 1]
        self.assertEqual(first, second)
        self.assertEqual([p.name for p in (self.root / '.build/results').iterdir()], ['Roost-Unit'])
        current = json.loads((self.root / '.build/evidence/Roost-Unit.json').read_text())
        self.assertTrue(current['passed'])
        self.assertEqual(len(current['runs']), 1)
        self.assertEqual(current['runs'][0]['expectedTargets'], ['RoostTests', 'SyntheticPackageTests'])

    def test_interrupted_replacement_invalidates_previous_pass_before_running(self):
        self.invoke()
        with self.assertRaisesRegex(RuntimeError, 'interruption'):
            self.invoke(interrupted=True)
        current = json.loads((self.root / '.build/evidence/Roost-Unit.json').read_text())
        self.assertFalse(current['passed'])
        self.assertEqual(current['state'], 'finished')
        self.assertEqual(current['runs'], [])
        record = json.loads((self.root / '.build/results/Roost-Unit/artifact-run.json').read_text())
        self.assertFalse(record['passed'])

    def test_selected_run_never_replaces_full_suite_evidence(self):
        self.invoke('Roost-Unit')
        unit_summary = self.root / '.build/evidence/Roost-Unit.json'
        unit_before = unit_summary.read_bytes()
        self.invoke('Roost-Unit', ['RoostTests'])
        self.assertEqual(unit_summary.read_bytes(), unit_before)
        unit_selected = self.root / '.build/evidence/Roost-Unit-selected.json'
        self.assertTrue(json.loads(unit_selected.read_text())['passed'])
        self.invoke('Roost-UI')
        summary = self.root / '.build/evidence/Roost-UI.json'
        before = summary.read_bytes()
        self.invoke('Roost-UI', ['RoostUITests/Suite/selected'])
        self.assertEqual(summary.read_bytes(), before)
        selected = self.root / '.build/evidence/Roost-UI-selected.json'
        self.assertTrue(json.loads(selected.read_text())['passed'])


class CurrentHostResultsTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()

    def invoke(self, outcome='passed', interrupted=False, changed=False, filters=None, skips=None):
        args = SimpleNamespace(configuration='debug', filter=list(filters or []), skip=list(skips or []), jobs=None,
                               timeout=900, enable_code_coverage=False)
        inputs = {'sourceDigest': 'source', 'specDigest': 'spec', 'mappingDigest': 'map'}
        after = dict(inputs, specDigest='changed') if changed else inputs
        commands = []

        def compiler(command, cwd, log_path, timeout_seconds):
            commands.append(command)
            log_path.write_text('◇ Test check() started.\n', encoding='utf-8')
            if interrupted:
                raise RuntimeError('synthetic interruption')
            if outcome == 'timeout':
                return 124, True
            report = Path(command[command.index('--xunit-output') + 1]).with_name('tests-swift-testing.xml')
            body = '<failure />' if outcome == 'failed' else ''
            case = f'<testcase classname="Target.Suite" name="check()">{body}</testcase>'
            report.write_text('<testsuites>' + (case if outcome != 'empty' else '') + '</testsuites>')
            return (1 if outcome == 'failed' else 0), False

        with patch.object(host_tests, 'ROOT', self.root), \
                patch.object(host_tests, 'EVIDENCE', self.root / '.build/evidence'), \
                patch.object(host_tests, 'input_digests', side_effect=[inputs, after]), \
                patch.object(host_tests, 'capture', return_value='synthetic-base'), \
                patch.object(host_tests, 'execution_environment', return_value={'platform': 'synthetic'}), \
                patch.object(host_tests, 'run_command_with_timeout', side_effect=compiler), \
                patch.object(host_tests.artifacts, 'prepare'), \
                patch.object(host_tests.artifacts, 'assert_idle'), \
                patch.object(host_tests.artifacts, 'remove', side_effect=lambda path, boundary: shutil.rmtree(path)), \
                patch.object(host_tests.artifacts, 'check_budget'), \
                contextlib.redirect_stdout(io.StringIO()):
            host_tests.run(args)
        return commands

    def test_actual_swift_testing_report_replaces_the_same_current_scope(self):
        first = self.invoke()[0]
        second = self.invoke()[0]
        self.assertEqual(first, second)
        summary_path = self.root / '.build/evidence/Roost-Host.json'
        before = summary_path.read_bytes()
        summary = json.loads(before.decode())
        self.assertTrue(summary['passed'])
        self.assertTrue(summary['inputsUnchanged'])
        self.assertEqual(summary['runs'][0]['tests'], [{'id': 'Target/Suite/check()', 'result': 'Passed'}])
        self.assertEqual([p.name for p in (self.root / '.build/results').iterdir()], ['Roost-Host'])
        self.invoke(filters=['check'])
        self.assertEqual(summary_path.read_bytes(), before)
        selected = json.loads((self.root / '.build/evidence/Roost-Host-selected.json').read_text())
        self.assertTrue(selected['passed'])
        self.assertEqual(selected['selection'], {'filter': ['check'], 'skip': []})
        self.assertEqual(sorted(p.name for p in (self.root / '.build/results').iterdir()),
                         ['Roost-Host', 'Roost-Host-selected'])

    def test_failure_empty_report_changed_inputs_and_interruption_replace_previous_pass(self):
        for options in [{'outcome': 'failed'}, {'outcome': 'empty'}, {'outcome': 'timeout'},
                        {'changed': True}, {'interrupted': True}]:
            with self.subTest(options=options):
                self.invoke()
                with self.assertRaises((SystemExit, RuntimeError)):
                    self.invoke(**options)
                summary = json.loads((self.root / '.build/evidence/Roost-Host.json').read_text())
                self.assertFalse(summary['passed'])
                self.assertEqual(summary['state'], 'finished')
                if options.get('outcome') == 'timeout':
                    self.assertTrue(summary['runs'][0]['timedOut'])
                    self.assertEqual(summary['runs'][0]['result'], 'TimedOut')


class AcceptanceInputsTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        for name in ['Packages/RoostKit/Package.swift', 'Roost.xcodeproj/project.pbxproj',
                     '.ci-destination', 'Roost/Source.swift']:
            self.write(name, 'synthetic')
        self.write('Packages/RoostKit/Package.swift', '.testTarget(name: "SampleTests")')
        self.write('docs/spec/data/acceptance-scenarios.json', '[{"id":"CASE","requirement":"first"}]')
        self.write('docs/status/acceptance-map.json', json.dumps({'scenarios': {
            'CASE': {'coverage': 'full', 'tests': ['SampleTests/Correct/check()'], 'remaining': ''}}}))
        for plan in ['Roost-UI', 'Roost-Perf']:
            self.write(f'TestPlans/{plan}.xctestplan', json.dumps({'testTargets': [
                {'target': {'name': 'RoostUITests'}, 'parallelizable': False,
                 'selectedTests': ['Screen/' + ('testCheck()' if plan == 'Roost-UI' else 'testPerf()')]}]}))
        self.write('TestPlans/Roost-Unit.xctestplan', '{"testTargets":[{"target":{"name":"RoostTests"}}]}')
        self.write('Packages/RoostKit/Tests/SampleTests/Cases.swift', '''
// struct Fake { @Test func fake() {} }
struct Correct {
  let text = #"struct Fake { @Test func fake() {} }"#
  @Test func check() {}
  func helper() {}
  @Test(arguments: [1]) func parameter(_ value: Int, named second: Int) {}
}
struct Other { @Test func check() {} }
extension Correct { @Test func extended() {} }
''')
        self.write('RoostUITestSupport/Base.swift', 'class Base: XCTestCase {}')
        self.write('RoostUITests/Screen.swift', 'class Screen: Base { func testCheck() {} }')

    def write(self, name, content):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)

    def test_spec_and_mapping_edits_invalidate_results_but_explanatory_prose_does_not(self):
        before = verification.input_digests(self.root)
        self.write('docs/plan/why.md', 'explain intent')
        self.write('docs/guides/development.md', 'explain constraints')
        self.write('docs/spec/README.md', 'an index')
        self.assertEqual(before, verification.input_digests(self.root))
        self.write('docs/spec/data/acceptance-scenarios.json', '[{"id":"CASE","requirement":"different"}]')
        self.assertNotEqual(before['specDigest'], verification.input_digests(self.root)['specDigest'])
        mapping = self.root / 'docs/status/acceptance-map.json'
        data = json.loads(mapping.read_text())
        data['scenarios']['CASE']['tests'] = ['SampleTests/Other/check()']
        mapping.write_text(json.dumps(data))
        self.assertNotEqual(before['mappingDigest'], verification.input_digests(self.root)['mappingDigest'])
        self.write('Roost/Source.swift', 'changed implementation')
        self.assertNotEqual(before['sourceDigest'], verification.input_digests(self.root)['sourceDigest'])

    def test_input_digests_work_when_docs_directory_is_absent(self):
        shutil.rmtree(self.root / 'docs')
        with patch.dict('os.environ', {'ROOST_DOCS_DIR': ''}):
            before = verification.input_digests(self.root)
            self.assertIsNone(before['specDigest'])
            self.assertIsNone(before['mappingDigest'])
            self.write('Roost/Source.swift', 'changed implementation')
            after = verification.input_digests(self.root)
            self.assertNotEqual(before['sourceDigest'], after['sourceDigest'])
            self.write('Config/Local.xcconfig', 'ROOST_BUNDLE_ID_PREFIX = com.example.roost\n')
            with_local = verification.input_digests(self.root)
            self.assertNotEqual(after['sourceDigest'], with_local['sourceDigest'])

    def test_exact_target_suite_parameter_labels_and_discoverable_methods(self):
        declared = coverage.declared_tests(self.root)
        self.assertIn('SampleTests/Correct/check()', declared)
        self.assertIn('SampleTests/Other/check()', declared)
        self.assertIn('SampleTests/Correct/parameter(_:named:)', declared)
        self.assertIn('SampleTests/Correct/extended()', declared)
        self.assertIn('RoostUITests/Screen/testCheck()', declared)
        for identifier in ['SampleTests/Correct/helper()', 'SampleTests/Fake/fake()',
                           'WrongTests/Correct/check()', 'SampleTests/Missing/check()']:
            with self.subTest(identifier=identifier):
                self.assertNotIn(identifier, declared)
                mapping = {'CASE': {'coverage': 'full', 'tests': [identifier], 'remaining': ''}}
                with self.assertRaisesRegex(AssertionError, 'test target, suite or method missing'):
                    coverage.validate_mapping([{'id': 'CASE'}], mapping, self.root)

    def test_ui_method_must_belong_to_a_plan_and_app_target_must_be_enabled(self):
        mapping = {'CASE': {'coverage': 'full', 'tests': ['RoostUITests/Screen/testCheck()'], 'remaining': ''}}
        coverage.validate_mapping([{'id': 'CASE'}], mapping, self.root)
        self.write('RoostUITests/Screen.swift', 'class Screen: Base { func testUnplanned() {} }')
        mapping['CASE']['tests'] = ['RoostUITests/Screen/testUnplanned()']
        with self.assertRaisesRegex(AssertionError, 'absent from its plan'):
            coverage.validate_mapping([{'id': 'CASE'}], mapping, self.root)
        self.write('TestPlans/Roost-Unit.xctestplan', '{"testTargets":[]}')
        with self.assertRaisesRegex(AssertionError, 'App unit target excluded'):
            coverage.validate_mapping([{'id': 'CASE'}], mapping, self.root)

    def test_host_report_preserves_identity_failures_and_skips_and_rejects_ambiguous_names(self):
        path = self.root / 'tests.xml'
        path.write_text('''<testsuites><testsuite>
<testcase classname="SampleTests.Correct" name="check()" />
<testcase classname="SampleTests.Correct" name="failed()"><failure /></testcase>
<testcase classname="SampleTests.Correct" name="skipped()"><skipped /></testcase>
</testsuite></testsuites>''')
        self.assertEqual(host_tests.test_cases(path), [
            {'id': 'SampleTests/Correct/check()', 'result': 'Passed'},
            {'id': 'SampleTests/Correct/failed()', 'result': 'Failed'},
            {'id': 'SampleTests/Correct/skipped()', 'result': 'Skipped'}])
        path.write_text('<testsuites><testcase classname="Correct" name="check()" /></testsuites>')
        with self.assertRaises(ValueError):
            host_tests.test_cases(path)
        path.write_text('<testsuites />')
        self.assertEqual(host_tests.test_cases(path), [])

    def test_failure_summary_reports_failed_cases_scope_mismatch_and_log_excerpt(self):
        log = self.root / 'host.log'
        log.write_text('\n'.join([
            'Building for debugging...',
            '◇ Test "ok()" started.',
            '✔ Test "ok()" passed after 0.001 seconds.',
            '◇ Test "check()" started.',
            '✘ Test "check()" recorded an issue at Suite.swift:12: Expectation failed: (1) == (2)',
            '✘ Test "check()" failed after 0.002 seconds with 1 issue.',
            'Done.',
        ]))
        evidence = {
            'inputsUnchanged': False,
            'runs': [{
                'name': 'app',
                'result': 'Failed',
                'exitCode': 65,
                'scopeVerified': False,
                'expectedTargets': ['RoostTests', 'RoostDomainTests'],
                'targetCoverage': {'RoostTests': {'Passed': 1, 'Failed': 1, 'Skipped': 0}},
                'tests': [
                    {'id': 'RoostTests/Suite/check()', 'result': 'Failed'},
                    {'id': 'RoostTests/Suite/ok()', 'result': 'Passed'},
                ],
            }],
        }
        details = '\n'.join(verification.format_failure_details(evidence, [log]))
        self.assertIn('inputs or execution environment changed', details)
        self.assertIn("missing=['RoostDomainTests']", details)
        self.assertIn('  - RoostTests/Suite/check()', details)
        self.assertNotIn('RoostTests/Suite/ok()', details)
        self.assertIn('Expectation failed: (1) == (2)', details)
        self.assertNotIn('Test "ok()" started.', details)

        tail_only = self.root / 'plain.log'
        tail_only.write_text('\n'.join(f'line-{i}' for i in range(100)))
        excerpt = verification.failure_log_excerpt(tail_only, tail_lines=5)
        self.assertEqual(excerpt, [f'line-{i}' for i in range(95, 100)])

    def test_host_runner_timeout_terminates_process_group_and_preserves_log(self):
        import os
        import time

        log = self.root / 'timeout.log'
        pid_file = self.root / 'child.pid'
        script = (
            'import os, subprocess, sys, time\n'
            'child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])\n'
            f'open({str(pid_file)!r}, "w").write(str(child.pid))\n'
            'print("◇ Test hungCase() started.", flush=True)\n'
            'time.sleep(60)\n'
        )
        code, timed_out = host_tests.run_command_with_timeout(
            [sys.executable, '-c', script], cwd=self.root, log_path=log, timeout_seconds=1)
        self.assertTrue(timed_out)
        self.assertEqual(code, 124)
        self.assertIn('Test hungCase() started.', log.read_text(encoding='utf-8'))
        child_pid = int(pid_file.read_text(encoding='utf-8').strip())
        deadline = time.monotonic() + 3.0
        alive = True
        while time.monotonic() < deadline:
            try:
                os.kill(child_pid, 0)
            except ProcessLookupError:
                alive = False
                break
            time.sleep(0.05)
        self.assertFalse(alive, 'grandchild process must be terminated with the session process group')


if __name__ == '__main__':
    unittest.main()

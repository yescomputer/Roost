"""Exercise destructive cleanup against isolated trees, including provenance and ownership."""
import importlib.util
import contextlib
import io
import json
import os
import plistlib
import sqlite3
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import local_artifacts as artifacts


class ArtifactTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        # These temporary trees have no compilers of their own.
        processes = patch.object(artifacts, 'processes', return_value=())
        processes.start()
        self.addCleanup(processes.stop)
        (self.root / '.build/evidence').mkdir(parents=True)
        (self.root / 'Config').mkdir()
        shutil.copyfile(SCRIPTS.parent / 'Config/Signing.xcconfig', self.root / 'Config/Signing.xcconfig')

    def directory(self, name, age=0):
        path = self.root / name
        path.mkdir(parents=True)
        (path / 'data').write_text('rebuildable')
        at = time.time() - age * 86400
        os.utime(path, (at, at))
        return path

    def test_same_purpose_replaces_its_current_output_without_accumulating_runs(self):
        path = artifacts.output_slot('Roost-Unit', self.root)
        (path / 'old.log').write_text('old result')
        artifacts.finish_output(path, 1, self.root)
        again = artifacts.output_slot('Roost-Unit', self.root)
        self.assertEqual(again, path)
        self.assertFalse((again / 'old.log').exists())
        self.assertEqual(artifacts.result_paths(self.root), [path])

    def test_active_foreign_and_unmarked_outputs_are_not_replaced(self):
        active = artifacts.output_slot('Roost-Unit', self.root)
        with self.assertRaises(ValueError):
            artifacts.output_slot('Roost-Unit', self.root)
        artifacts.finish_output(active, 0, self.root)
        record = active / 'artifact-run.json'
        value = json.loads(record.read_text())
        value['project'] = 'another-project'
        record.write_text(json.dumps(value))
        with self.assertRaises(ValueError):
            artifacts.output_slot('Roost-Unit', self.root)
        record.unlink()
        (active / 'unknown.txt').write_text('preserve')
        with self.assertRaises(ValueError):
            artifacts.output_slot('Roost-Unit', self.root)
        self.assertTrue((active / 'unknown.txt').exists())

    def test_selected_results_and_output_root_changes_keep_one_slot_per_purpose(self):
        full = artifacts.output_slot('Roost-UI', self.root)
        artifacts.finish_output(full, 0, self.root)
        selected = artifacts.output_slot('Roost-UI-selected', self.root)
        artifacts.finish_output(selected, 1, self.root)
        external = self.root / 'external'
        moved = artifacts.output_slot('Roost-UI-selected', self.root, external)
        self.assertTrue(full.exists())
        self.assertFalse(selected.exists())
        self.assertEqual(moved.parent, external)
        self.assertEqual(set(artifacts.result_paths(self.root)), {full, moved})

    def test_old_summary_is_invalidated_before_current_artifacts_are_replaced(self):
        path = artifacts.output_slot('Roost-Unit', self.root)
        artifacts.finish_output(path, 0, self.root)
        (path / 'old.log').write_text('old')
        order = []
        def invalidate():
            self.assertTrue((path / 'old.log').exists())
            order.append('invalidated')
        artifacts.output_slot('Roost-Unit', self.root, before_replace=invalidate)
        self.assertEqual(order, ['invalidated'])
        self.assertFalse((path / 'old.log').exists())

    def test_active_run_and_latest_reference_survive_age_and_size_limits(self):
        active = self.directory('.build/ios-tests.active', age=10)
        (active / 'artifact-run.json').write_text(json.dumps({'state': 'running', 'pid': os.getpid()}))
        with patch.object(artifacts, 'size', return_value=100):
            self.assertEqual(artifacts.choose_expired([active], count=0, budget=0), [])

    def test_dry_run_does_not_remove_and_symlinks_cannot_escape(self):
        outside = self.directory('outside')
        owned = self.directory('.build/owned')
        (owned / 'link').symlink_to(outside, target_is_directory=True)
        artifacts.clean([(owned, self.root / '.build', 'cache')])
        self.assertTrue(owned.exists())
        artifacts.remove(owned, self.root / '.build')
        self.assertTrue((outside / 'data').exists())
        link = self.root / '.build/link'
        link.symlink_to(outside, target_is_directory=True)
        for target in [link, outside, self.root / '.build']:
            with self.subTest(target=target), self.assertRaises(ValueError):
                artifacts.remove(target, self.root / '.build')

    def archive(self, name, identity='', team='', exported=False, bundle_id='yes.computer.roost'):
        path = self.directory('.build/' + name)
        (path / 'Roost.xcarchive').mkdir()
        (path / 'Roost.xcarchive/Info.plist').write_bytes(plistlib.dumps({'ApplicationProperties': {
            'CFBundleIdentifier': bundle_id, 'SigningIdentity': identity, 'Team': team}}))
        (path / 'release-source.json').write_text('{"sourceDigest":"synthetic-source"}')
        (path / 'release-validation.json').write_text(
            '{"status":"passed","sourceDigest":"synthetic-source"}')
        if name == 'results/release':
            (path / 'artifact-run.json').write_text(json.dumps({
                'project': str(self.root), 'purpose': 'release', 'state': 'finished'}))
        if exported:
            (path / 'export').mkdir()
        return path

    def test_legacy_cleanup_preserves_sources_latest_results_exports_and_canonical_caches(self):
        cache = self.directory('.build/task/round/RoostKit/.build')
        source = cache.parent / 'Package.swift'
        source.write_text('synthetic source')
        canonical = self.directory('.build/DerivedData/Build/Products')
        unsigned = self.archive('archive.unsigned')
        signed = self.archive('archive.signed', identity='Apple Distribution')
        team = self.archive('archive.team', team='SYNTHETIC')
        exported = self.archive('archive.exported', exported=True)
        result = self.directory('.build/task/latest.xcresult')
        (self.root / '.build/evidence/Roost-Unit.json').write_text(json.dumps({
            'runs': [{'artifact': str(result)}]}))
        candidates = artifacts.legacy_candidates(self.root)
        self.assertEqual({row[0] for row in candidates}, {cache, unsigned})
        artifacts.clean(candidates, apply=True)
        for path in [source, canonical, signed, team, exported, result]:
            self.assertTrue(path.exists(), str(path))

    def test_unsigned_success_keeps_validation_summary_then_removes_binary(self):
        archive = self.archive('results/release')
        artifacts.finish_archive(archive, 0, self.root)
        self.assertTrue(archive.exists())
        self.assertFalse((archive / 'Roost.xcarchive').exists())
        self.assertEqual(json.loads((self.root / '.build/evidence/release-validation.json').read_text()),
                         {'status': 'passed', 'sourceDigest': 'synthetic-source'})

    def test_unsigned_archive_accepts_custom_fork_bundle_identifier(self):
        (self.root / 'Config/Local.xcconfig').write_text('ROOST_BUNDLE_ID_PREFIX = com.example.fork.roost\n')
        archive = self.archive('results/release', bundle_id='com.example.fork.roost')
        self.assertTrue(artifacts.unsigned_archive(archive, self.root))
        artifacts.finish_archive(archive, 0, self.root)
        self.assertFalse((archive / 'Roost.xcarchive').exists())

    def test_unsigned_archive_rejects_unrelated_foreign_bundle_identifier(self):
        foreign = self.archive('archive.foreign', bundle_id='com.unrelated.other')
        self.assertFalse(artifacts.unsigned_archive(foreign, self.root))
        self.assertEqual(artifacts.legacy_candidates(self.root), [])

    def test_simulator_candidates_resolves_configured_bundle_id_without_error(self):
        udid = '11111111-2222-4333-8444-555555555555'
        home = self.root / 'home'
        app_container = home / f'Library/Developer/CoreSimulator/Devices/{udid}/data/Containers/Data/Application/APP1'
        app_container.mkdir(parents=True)
        (app_container / '.com.apple.mobile_container_manager.metadata.plist').write_bytes(
            plistlib.dumps({'MCMMetadataIdentifier': 'yes.computer.roost'}))
        with patch.object(artifacts.subprocess, 'check_output', return_value=''):
            self.assertEqual(artifacts.simulator_candidates(home=home, udid=udid, root=self.root), [])

    def test_legacy_compiler_outputs_are_identified_by_header_and_archives_stay_protected(self):
        task = self.directory('.build/validation')
        binary = task / 'harness'
        binary.write_bytes(b'\xcf\xfa\xed\xfe' + b'synthetic executable')
        binary.chmod(0o700)
        module = task / 'Foundation.pcm'
        module.write_bytes(b'CPCH' + b'synthetic compiler module')
        source = task / 'main.swift'
        source.write_text('print("Synthetic")')
        signed = self.archive('archive.signed', team='SYNTHETIC')
        (signed / 'Roost.xcarchive/harness').write_bytes(binary.read_bytes())
        (signed / 'Roost.xcarchive/harness').chmod(0o700)
        candidates = artifacts.legacy_candidates(self.root)
        self.assertEqual({row[0] for row in candidates}, {binary, module})
        artifacts.clean(candidates, apply=True)
        self.assertTrue(source.exists())
        self.assertTrue((signed / 'Roost.xcarchive/harness').exists())

    def test_custom_swiftpm_build_directories_require_the_actual_cache_marker(self):
        cache = self.directory('.build/old-verification/swift-build')
        (cache / 'workspace-state.json').write_text('{}')
        self.assertEqual(artifacts.legacy_candidates(self.root), [])
        (cache / 'CACHEDIR.TAG').write_text(
            'Signature: 8a477f597d28d172789f06886806bc55\n'
            '# This file is a cache directory tag created by (Swift Package Manager).\n')
        self.assertEqual([row[0] for row in artifacts.legacy_candidates(self.root)], [cache])

    def test_cleanup_cli_does_not_turn_old_archive_results_into_new_evidence(self):
        scripts = self.root / 'scripts'
        scripts.mkdir()
        for name in ['local_artifacts.py', 'verification.py']:
            shutil.copyfile(SCRIPTS / name, scripts / name)
        binary = self.root / 'bin'
        binary.mkdir()
        (binary / 'ps').write_text('#!/bin/sh\nexit 0\n')
        (binary / 'ps').chmod(0o755)
        environment = {**os.environ, 'PATH': str(binary) + os.pathsep + os.environ['PATH']}
        archive = self.archive('archive.cli')
        command = [sys.executable, str(scripts / 'local_artifacts.py'), '--legacy']
        subprocess.run(command, env=environment, check=True, capture_output=True)
        self.assertTrue(archive.exists())
        subprocess.run([*command, '--apply'], env=environment, check=True, capture_output=True)
        self.assertFalse(archive.exists())
        self.assertEqual(list((self.root / '.build/evidence').iterdir()), [])

    def test_missing_validation_and_signed_archives_are_never_removed(self):
        archive = self.archive('results/release')
        (archive / 'release-validation.json').unlink()
        with self.assertRaises(ValueError):
            artifacts.finish_archive(archive, 0, self.root)
        self.assertTrue(archive.exists())
        signed = self.archive('archive.signed', team='SYNTHETIC')
        for code in [0, 1]:
            with self.subTest(code=code), self.assertRaises(ValueError):
                artifacts.finish_archive(signed, code, self.root)
        self.assertTrue(signed.exists())

    def test_failed_archive_is_replaced_by_the_next_release_at_the_same_path(self):
        path = artifacts.output_slot('release', self.root)
        (path / 'compiler.log').write_text('failure')
        artifacts.finish_archive(path, 7, self.root)
        self.assertEqual(artifacts.read_json(path / 'artifact-run.json')['exitCode'], 7)
        self.assertEqual(artifacts.read_json(self.root / '.build/evidence/release-validation.json')['status'], 'failed')
        replacement = artifacts.output_slot('release', self.root)
        self.assertEqual(replacement, path)
        self.assertFalse((replacement / 'compiler.log').exists())

    def store(self, name=None, rows=None):
        path = self.directory('sim/' + (name or str(uuid.uuid4())))
        with contextlib.closing(sqlite3.connect(path / 'roost.store')) as db:
            db.execute('CREATE TABLE ZACCOUNTRECORD (ZPROVIDER,ZUSERID,ZUSERNAME,ZDISPLAYNAME)')
            db.executemany('INSERT INTO ZACCOUNTRECORD VALUES (?,?,?,?)',
                           rows if rows is not None else list(artifacts.SYNTHETIC_ACCOUNTS))
            db.commit()
        return path

    def test_only_proven_synthetic_databases_qualify_for_simulator_cleanup(self):
        self.assertTrue(artifacts.synthetic_store(self.store()))
        for rows in [[], [('x', '123456', 'real-account', 'Real Account')],
                     [*artifacts.SYNTHETIC_ACCOUNTS, ('x', '123456', 'unknown', 'Unknown')]]:
            self.assertFalse(artifacts.synthetic_store(self.store(rows=rows)))
        logged_out = self.store(rows=[])
        (logged_out / 'synthetic-run-v1.json').write_text(
            json.dumps({'kind': 'synthetic-ui-test', 'runID': logged_out.name}))
        self.assertTrue(artifacts.synthetic_store(logged_out))
        wrong_id = self.store(rows=[])
        (wrong_id / 'synthetic-run-v1.json').write_text(
            json.dumps({'kind': 'synthetic-ui-test', 'runID': str(uuid.uuid4())}))
        self.assertFalse(artifacts.synthetic_store(wrong_id))
        real_with_marker = self.store(rows=[('x', '123456', 'real-account', 'Real Account')])
        (real_with_marker / 'synthetic-run-v1.json').write_text(
            json.dumps({'kind': 'synthetic-ui-test', 'runID': real_with_marker.name}))
        self.assertFalse(artifacts.synthetic_store(real_with_marker))
        unknown = self.store()
        (unknown / 'roost.store').write_text('corrupt')
        self.assertFalse(artifacts.synthetic_store(unknown))

    def test_budget_guard_rejects_full_disk_and_excessive_artifacts(self):
        with patch.object(artifacts, 'size', return_value=0), \
                patch.object(artifacts.shutil, 'disk_usage', return_value=shutil_usage(0)):
            with self.assertRaises(ValueError):
                artifacts.check_budget(self.root)
        with patch.object(artifacts, 'size', return_value=artifacts.MAX_BUILD_BYTES):
            with self.assertRaises(ValueError):
                artifacts.check_budget(self.root)

    def test_layout_check_rejects_work_layers_and_unowned_results_without_deleting(self):
        for name in ['.build/review-2026-10-25/round1/report.md', '.build/source-records/snapshot.json',
                     '.build/results/Roost-UI/round1/result.json', '.build/logs/build-round2.log',
                     '.build/evidence/cleanup-latest.json', 'Packages/.build/state.json',
                     'evidence-archives.noindex/source.json', 'Fixtures/duplicate.json']:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('old process record')
            with self.subTest(name=name), self.assertRaises(ValueError):
                artifacts.check_layout(self.root)
            self.assertTrue(path.exists())
            # Each case starts with a clean layout; the checker itself never removes records.
            shutil.rmtree(self.root / name.split('/')[0])
            (self.root / '.build/evidence').mkdir(parents=True, exist_ok=True)

    def test_new_output_purposes_must_use_the_fixed_project_slots(self):
        with self.assertRaises(ValueError):
            artifacts.output_slot('Roost-UI-round2', self.root)
        self.assertEqual(list((self.root / '.build/evidence').iterdir()), [])

    def test_task_finish_removes_records_and_compiler_logs_but_keeps_cache_exports_and_other_projects(self):
        slot = artifacts.output_slot('Roost-Unit', self.root)
        artifacts.finish_output(slot, 0, self.root)
        external = self.root / 'external'
        selected = artifacts.output_slot('Roost-UI-selected', self.root, external)
        artifacts.finish_output(selected, 1, self.root)
        (external / 'another-project.txt').write_text('keep')
        export = artifacts.output_slot('release-export', self.root)
        artifacts.finish_output(export, 0, self.root)
        (export / 'export').mkdir()
        (export / 'export/signed.ipa').write_text('keep distribution')
        cache = self.directory('.build/DerivedData')
        (cache / 'Logs').mkdir()
        (cache / 'Logs/old.log').write_text('build history')
        summary = self.root / '.build/evidence/Roost-Unit.json'
        summary.write_text('{"sourceDigest":"current","passed":true}')
        expected_summary = summary.read_bytes()
        scripts = self.root / 'scripts'
        scripts.mkdir()
        (scripts / 'current.py').write_text('')
        bytecode = scripts / '__pycache__'
        bytecode.mkdir()
        (bytecode / 'removed.cpython-314.pyc').write_bytes(b'cached code')
        artifacts.check_layout(self.root)
        artifacts.finish_task(self.root)
        self.assertTrue(slot.exists())
        self.assertTrue((cache / 'Logs/old.log').exists())
        self.assertTrue(bytecode.exists())
        artifacts.finish_task(self.root, apply=True)
        self.assertFalse(slot.exists())
        self.assertFalse(selected.exists())
        self.assertFalse((cache / 'Logs').exists())
        self.assertEqual(summary.read_bytes(), expected_summary)
        self.assertTrue((cache / 'data').exists())
        self.assertTrue((export / 'export/signed.ipa').exists())
        self.assertTrue((external / 'another-project.txt').exists())
        self.assertFalse(bytecode.exists())
        self.assertTrue((scripts / 'current.py').exists())
        artifacts.check_layout(self.root)

    def test_verification_summary_budget_rejects_unbounded_or_non_object_results(self):
        path = self.root / '.build/evidence/Roost-Host.json'
        for content in ['[]', '{"unbounded":"' + 'x' * artifacts.MAX_SUMMARY_BYTES + '"}']:
            path.write_text(content)
            with self.assertRaises(ValueError):
                artifacts.check_layout(self.root)

    def test_owned_slot_cannot_hide_an_extra_round_or_source_copy(self):
        slot = artifacts.output_slot('Roost-UI', self.root)
        artifacts.finish_output(slot, 0, self.root)
        for name in ['round1/report.md', 'snapshot.swift', 'app-round2.log']:
            path = slot / name
            path.parent.mkdir(exist_ok=True)
            path.write_text('retain nothing')
            with self.subTest(name=name), self.assertRaises(ValueError):
                artifacts.check_layout(self.root)
            self.assertTrue(path.exists())
            path.unlink()
            if path.parent != slot:
                path.parent.rmdir()
        artifacts.check_layout(self.root)

    def test_task_finish_refuses_active_runs_or_unknown_records_before_any_deletion(self):
        slot = artifacts.output_slot('Roost-Unit', self.root)
        with self.assertRaises(ValueError):
            artifacts.finish_task(self.root, apply=True)
        self.assertTrue(slot.exists())
        artifacts.finish_output(slot, 0, self.root)
        unknown = self.directory('.build/unreviewed')
        with self.assertRaises(ValueError):
            artifacts.finish_task(self.root, apply=True)
        self.assertTrue(slot.exists())
        self.assertTrue((unknown / 'data').exists())

    def test_task_finish_refuses_a_running_compiler(self):
        build_log = self.root / '.build/logs/build.log'
        build_log.parent.mkdir()
        build_log.write_text('build in progress')
        with patch.object(artifacts, 'processes', return_value=[['/usr/bin/xcodebuild', 'build']]):
            with self.assertRaisesRegex(ValueError, 'build/test process is active'):
                artifacts.finish_task(self.root, apply=True)
        self.assertTrue(build_log.is_file())

    def test_layout_check_is_read_only_and_rejects_symlinked_slots(self):
        outside = self.directory('outside')
        (self.root / '.build/logs').symlink_to(outside, target_is_directory=True)
        with self.assertRaises(ValueError):
            artifacts.check_layout(self.root)
        self.assertTrue((outside / 'data').exists())

    def test_layout_check_ignores_finder_ds_store_files_in_artifact_slots(self):
        slot = artifacts.output_slot('Roost-Unit', self.root)
        artifacts.finish_output(slot, 0, self.root)
        (self.root / '.build/logs').mkdir(parents=True, exist_ok=True)
        for directory in [self.root / '.build', self.root / '.build/evidence', self.root / '.build/logs',
                          self.root / '.build/results', slot]:
            (directory / '.DS_Store').write_bytes(b'finder')
        artifacts.check_layout(self.root)

    def test_ios_help_does_not_start_cleanup_or_create_a_run(self):
        spec = importlib.util.spec_from_file_location('artifact_test_runner', SCRIPTS / 'run-ios-tests.py')
        runner = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(runner)
        with patch.object(sys, 'argv', ['run-ios-tests.py', '--help']), \
                patch.object(artifacts, 'project_lock', side_effect=AssertionError('No cleanup on help')), \
                contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(SystemExit) as result:
                runner.main()
        self.assertEqual(result.exception.code, 0)


class ArchiveRunnerTests(unittest.TestCase):
    """Run the real shell wrapper with a fake compiler; never invoke Apple tools."""

    directory = ArtifactTests.directory

    def setUp(self):
        ArtifactTests.setUp(self)
        scripts = self.root / 'scripts'
        scripts.mkdir()
        for name in ['local_artifacts.py', 'verification.py', 'archive.sh', 'test-core.sh']:
            shutil.copyfile(SCRIPTS / name, scripts / name)
        (scripts / 'string_catalogs.py').write_text('')
        (scripts / 'check-release.py').write_text('''
import json, sys
from pathlib import Path
if '--begin' in sys.argv:
    target = Path(sys.argv[sys.argv.index('--begin') + 1]) / 'release-source.json'
else:
    target = Path(sys.argv[1]).parent / 'release-validation.json'
    if '--export-directory' in sys.argv:
        target = Path(sys.argv[sys.argv.index('--export-directory') + 1]).parent / 'release-export-validation.json'
target.write_text(json.dumps({'status':'passed','sourceDigest':'synthetic-source'}))
''')
        binary = self.root / 'bin'
        binary.mkdir()
        (binary / 'ps').write_text('#!/bin/sh\nexit 0\n')
        (binary / 'ps').chmod(0o755)
        (binary / 'python3').symlink_to(sys.executable)
        compiler = binary / 'xcodebuild'
        compiler.write_text('#!' + sys.executable + '''
import json, os, plistlib, sys
from pathlib import Path
args = sys.argv[1:]
if args[0] == 'archive':
    archive = Path(args[args.index('-archivePath') + 1])
    print(json.dumps(args))
    archive.mkdir(parents=True)
    props = {'CFBundleIdentifier':'yes.computer.roost'}
    if 'CODE_SIGNING_ALLOWED=NO' not in args:
        props['Team'] = 'SYNTHETIC'
    (archive/'Info.plist').write_bytes(plistlib.dumps({'ApplicationProperties':props}))
elif '-exportPath' in args:
    target = Path(args[args.index('-exportPath') + 1])
    target.mkdir()
    (target/'Roost.ipa').write_bytes(b'synthetic export')
raise SystemExit(int(os.environ.get('FAKE_XCODE_EXIT','0')))
''')
        compiler.chmod(0o755)
        self.environment = {**os.environ, 'PATH': str(binary) + os.pathsep + os.environ['PATH'],
                            'FAKE_XCODE_EXIT': '0'}

    def invoke(self, *args, failure=0):
        return subprocess.run(['bash', str(self.root / 'scripts/archive.sh'), *args],
                              env={**self.environment, 'FAKE_XCODE_EXIT': str(failure)},
                              capture_output=True, text=True)

    def test_unsigned_wrapper_reuses_cache_and_removes_successful_binary(self):
        result = self.invoke('--unsigned')
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertEqual(list((self.root / '.build').glob('archive.*')), [])
        self.assertTrue((self.root / '.build/evidence/release-validation.json').exists())
        args = json.loads((self.root / '.build/results/release/archive.log').read_text())
        self.assertEqual(args[args.index('-derivedDataPath') + 1], '.build/ReleaseDerivedData')

    def test_failed_wrapper_preserves_failure_status_and_one_bounded_scene(self):
        result = self.invoke('--unsigned', failure=7)
        self.assertEqual(result.returncode, 7, result.stderr + result.stdout)
        archives = list((self.root / '.build/results').glob('release'))
        self.assertEqual(len(archives), 1)
        self.assertEqual(artifacts.read_json(archives[0] / 'artifact-run.json')['passed'], False)
        self.assertEqual(artifacts.read_json(self.root / '.build/evidence/release-validation.json')['status'], 'failed')

    def test_explicit_export_is_preserved(self):
        options = self.root / 'options.plist'
        options.write_bytes(plistlib.dumps({'destination': 'export', 'method': 'debugging'}))
        result = self.invoke('--export', 'SYNTHETIC', str(options))
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        exports = list((self.root / '.build/exports').glob('release-export'))
        self.assertEqual(len(exports), 1)
        self.assertTrue((exports[0] / 'export/Roost.ipa').exists())
        again = self.invoke('--export', 'SYNTHETIC', str(options))
        self.assertEqual(again.returncode, 0, again.stderr + again.stdout)
        self.assertEqual(list((self.root / '.build/exports').iterdir()), exports)
        self.assertEqual(artifacts.legacy_candidates(self.root), [])

    def test_host_wrapper_rejects_per_run_build_paths_before_starting_swift(self):
        for option in ['--scratch-path', '--build-path', '--package-path']:
            result = subprocess.run(['bash', str(self.root / 'scripts/test-core.sh'), option, 'unused'],
                                    env=self.environment, capture_output=True)
            self.assertEqual(result.returncode, 2)


def shutil_usage(free):
    from collections import namedtuple
    return namedtuple('usage', 'total used free')(100, 100 - free, free)


if __name__ == '__main__':
    unittest.main()

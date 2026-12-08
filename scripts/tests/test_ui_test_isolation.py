import importlib.util
import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from xcode_project import parse_project

spec = importlib.util.spec_from_file_location('ui_isolation', SCRIPTS / 'check-ui-test-isolation.py')
isolation = importlib.util.module_from_spec(spec)
spec.loader.exec_module(isolation)


def openstep(value):
    if isinstance(value, dict):
        return '{' + ''.join(json.dumps(k) + '=' + openstep(v) + ';' for k, v in value.items()) + '}'
    if isinstance(value, list):
        return '(' + ','.join(openstep(v) for v in value) + ')'
    return json.dumps(value)


class UITestIsolationTests(unittest.TestCase):
    def fixture(self, root):
        for directory in ['Roost.xcodeproj', 'TestPlans', 'RoostUITests', 'RoostUITestSupport']:
            shutil.copytree(SCRIPTS.parent / directory, root / directory)
        package_swift = root / 'Packages/RoostKit/Package.swift'
        package_swift.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(SCRIPTS.parent / 'Packages/RoostKit/Package.swift', package_swift)

    def test_project_parser_preserves_comments_strings_and_nested_arrays(self):
        source = '// comment\n{objects={ID={isa=PBXNativeTarget; path="a b"; children=(one, /* c */ two,);};};}'
        self.assertEqual(parse_project(source), {
            'objects': {'ID': {'isa': 'PBXNativeTarget', 'path': 'a b', 'children': ['one', 'two']}}})
        for invalid in ['{a=1;a=2;}', '{a=(one two);}', '{a="unterminated;}', '{} trailing', '{a=1']:
            with self.subTest(source=invalid), self.assertRaises(ValueError):
                parse_project(invalid)

    def test_actual_project_has_only_offline_ui_targets(self):
        result = isolation.validate(SCRIPTS.parent)
        self.assertIn('ordinaryTarget', result)

    def test_live_test_directory_or_plan_is_rejected(self):
        for rel in ['RoostLiveTests/Probe.swift', 'TestPlans/Roost-Live.xctestplan',
                    'Roost.xcodeproj/xcshareddata/xcschemes/Roost-Live.xcscheme']:
            with self.subTest(rel=rel), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.fixture(root)
                path = root / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('synthetic')
                with self.assertRaises(ValueError):
                    isolation.validate(root)

    def test_residual_live_launch_code_and_inherited_shared_tests_are_rejected(self):
        for directory, code in [
            ('RoostUITests', 'let launch = "--roost-live-login"'),
            ('RoostUITestSupport', 'class Bad { func testUnexpectedNetwork() {} }'),
        ]:
            with self.subTest(directory=directory), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                self.fixture(root)
                (root / directory / 'Bad.swift').write_text(code)
                with self.assertRaises(ValueError):
                    isolation.validate(root)

    def test_explicit_source_injection_cannot_bypass_ui_isolation(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            self.fixture(root)
            identity = isolation.validate(root)
            path = root / 'Roost.xcodeproj/project.pbxproj'
            project = parse_project(path.read_text())
            objects = project['objects']
            ui = objects[identity['ordinaryTarget']]
            phase = next(objects[i] for i in ui['buildPhases'] if objects[i]['isa'] == 'PBXSourcesBuildPhase')
            phase['files'] = ['extra-build-file']
            path.write_text(openstep(project))
            with self.assertRaises(ValueError):
                isolation.validate(root)

    def test_ui_inventory_rejects_missing_stale_duplicate_and_cross_plan_methods(self):
        for mutation in ['missing', 'stale_skip', 'duplicate_skip', 'performance_overlap', 'unmapped_conditional']:
            with self.subTest(mutation=mutation), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                self.fixture(root)
                path = root / 'TestPlans/Roost-UI.xctestplan'
                plan = json.loads(path.read_text())
                skipped = plan['testTargets'][0].setdefault('skippedTests', [])
                if mutation == 'missing':
                    skipped.append('RoostTimelinePostUITests')
                elif mutation == 'stale_skip':
                    skipped.append('MissingUITests/testDeletedMethod()')
                elif mutation == 'duplicate_skip':
                    skipped.append(skipped[0])
                elif mutation == 'performance_overlap':
                    skipped.clear()
                else:
                    source = root / 'RoostUITests/NewTests.swift'
                    source.write_text('final class NewTests: RoostUITestCase { func testNew() throws { throw XCTSkip("need") } }')
                path.write_text(json.dumps(plan))
                with self.assertRaises(ValueError):
                    isolation.validate(root)

    def test_synchronization_sources_cannot_be_included_in_production_or_ui_targets(self):
        for target_name in ['Roost', 'RoostSynthetic', 'RoostUITests']:
            with self.subTest(target=target_name), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                self.fixture(root)
                path = root / 'Roost.xcodeproj/project.pbxproj'
                project = parse_project(path.read_text())
                objects = project['objects']
                group = next(i for i, row in objects.items()
                             if row.get('path') == 'Packages/RoostKit/Tests/RoostTestSupport')
                target = next(row for row in objects.values()
                              if row.get('isa') == 'PBXNativeTarget' and row.get('name') == target_name)
                target.setdefault('fileSystemSynchronizedGroups', []).append(group)
                path.write_text(openstep(project))
                with self.assertRaises(ValueError):
                    isolation.validate(root)

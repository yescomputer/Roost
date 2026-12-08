import copy
import importlib.util
import json
import plistlib
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('check_project', SCRIPTS / 'check-project.py')
project = importlib.util.module_from_spec(spec)
spec.loader.exec_module(project)


class ProjectChecksTests(unittest.TestCase):
    def test_safari_action_cannot_expand_its_single_page_input(self):
        document = plistlib.loads((SCRIPTS.parent / 'RoostActionExtension/Info.plist').read_bytes())
        project.action_extension(document)
        for name, value in [('WebPageWithMaxCount', 6), ('WebURLWithMaxCount', True),
                            ('SupportsText', True)]:
            changed = copy.deepcopy(document)
            key = ('NSExtensionActivation' + name if name == 'SupportsText'
                   else 'NSExtensionActivationSupports' + name)
            changed['NSExtension']['NSExtensionAttributes']['NSExtensionActivationRule'][key] = value
            with self.assertRaises(ValueError):
                project.action_extension(changed)
    def test_valid_structures_parse_without_an_apple_toolchain(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / 'Roost').mkdir()
            (root / 'Roost/Info.plist').write_bytes(plistlib.dumps({'key': 'value'}))
            (root / 'Roost/catalog.xcstrings').write_text('{"strings":{}}')
            (root / 'Roost/shared.xcscheme').write_text('<Scheme/>')
            self.assertEqual(project.parse_files(root),
                             {'json': 1, 'plist': 1, 'xml': 1})

    def test_malformed_json_fails(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / 'Contracts').mkdir()
            (root / 'Contracts/bad.json').write_text('{')
            with self.assertRaises(json.JSONDecodeError):
                project.parse_files(root)

    def test_malformed_plist_and_xml_fail(self):
        for extension in ['plist', 'xcscheme']:
            with self.subTest(extension=extension), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                (root / 'Roost').mkdir()
                (root / ('Roost/bad.' + extension)).write_text('not a structured document')
                with self.assertRaises(Exception):
                    project.parse_files(root)

    def test_portable_workflow_requires_main_pushes_and_rejects_write_permissions(self):
        value = json.loads((SCRIPTS.parent / '.github/workflows/portable.yml').read_text())
        project.workflow(value)
        for change in [dict(on={'workflow_dispatch': {}}),
                       dict(on={'push': {}, 'workflow_dispatch': {}}),
                       dict(on={'push': {'branches': ['other']}, 'workflow_dispatch': {}}),
                       dict(on={'push': {'branches': ['main']}, 'workflow_dispatch': {}}),
                       dict(permissions={'contents': 'write'}), dict(env={'TOKEN': 'synthetic'})]:
            modified = copy.deepcopy(value)
            modified.update(change)
            with self.assertRaises(ValueError):
                project.workflow(modified)

    def test_auxiliary_workflows_require_pinned_actions_and_explicit_permissions(self):
        project.auxiliary_workflows(SCRIPTS.parent)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            wf = root / '.github/workflows'
            wf.mkdir(parents=True)
            # Missing required ios-ci.yml / release.yml must fail.
            with self.assertRaises(ValueError):
                project.auxiliary_workflows(root)
            valid = 'name: Ok\npermissions:\n  contents: read\njobs:\n  a:\n    steps:\n      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1\n        with:\n          persist-credentials: false\n'
            (wf / 'ios-ci.yml').write_text(valid)
            (wf / 'release.yml').write_text(valid)
            project.auxiliary_workflows(root)
            (wf / 'bad.yaml').write_text('name: Bad\npermissions:\n  contents: read\njobs:\n  a:\n    steps:\n      - uses: actions/checkout@v4\n        with:\n          persist-credentials: false\n')
            with self.assertRaises(ValueError):
                project.auxiliary_workflows(root)

    def test_manual_workflow_rejects_extra_work_or_credentials(self):
        value = json.loads((SCRIPTS.parent / '.github/workflows/portable.yml').read_text())
        for key, changed in [('uses', 'actions/checkout@main'),
                             ('with', {'persist-credentials': True, 'fetch-depth': 0}),
                             ('env', {'TOKEN': 'synthetic'})]:
            modified = copy.deepcopy(value)
            modified['jobs']['portable']['steps'][0][key] = changed
            with self.assertRaises(ValueError):
                project.workflow(modified)
        modified = copy.deepcopy(value)
        modified['jobs']['portable']['steps'].append({'uses': 'actions/upload-artifact@main'})
        with self.assertRaises(ValueError):
            project.workflow(modified)
        modified = copy.deepcopy(value)
        modified['jobs']['other'] = copy.deepcopy(modified['jobs']['portable'])
        with self.assertRaises(ValueError):
            project.workflow(modified)

    def test_mapped_ui_case_cannot_be_omitted_from_the_selected_plans(self):
        mappings = {'ACTION-06': {'tests': [
            'RoostUITests/RoostUITests/nativeUndo()', 'RoostPresentationTests/Model/core()']}}
        empty = {'testTargets': [{'selectedTests': []}]}
        with self.assertRaisesRegex(ValueError, 'nativeUndo'):
            project.mapped_ui_tests(mappings, [empty])
        ui = {'testTargets': [{'selectedTests': ['RoostUITests/nativeUndo()']}]}
        project.mapped_ui_tests(mappings, [ui])
        # Performance mappings may be covered by their separate plan.
        mappings['PERF'] = {'tests': ['RoostUITests/RoostPerfTests/measuredLaunch()']}
        perf = {'testTargets': [{'selectedTests': ['RoostPerfTests/measuredLaunch()']}]}
        project.mapped_ui_tests(mappings, [ui, perf])
        # Exclusion-based UI plans resolve against declared UI methods.
        exclusion_ui = {'testTargets': [{'skippedTests': ['RoostPerfTests']}]}
        declared = {'RoostUITests/nativeUndo()', 'RoostPerfTests/measuredLaunch()'}
        project.mapped_ui_tests(mappings, [exclusion_ui, perf], declared=declared)

    def test_app_groups_must_match_and_be_present(self):
        key = 'com.apple.security.application-groups'
        project.app_groups({key: ['group.test']}, {key: ['group.test']})
        project.app_groups(
            {key: ['$(ROOST_APP_GROUP)']},
            {key: ['$(ROOST_APP_GROUP)']},
            signing_config={'ROOST_BUNDLE_ID_PREFIX': 'com.example.roost', 'ROOST_APP_GROUP': 'group.$(ROOST_BUNDLE_ID_PREFIX)'},
        )
        with self.assertRaises(ValueError):
            project.app_groups({key: ['$(ROOST_APP_GROUP)']}, {key: ['$(ROOST_APP_GROUP)']}, signing_config={})
        for other in [{}, {key: []}, {key: ['group.other']}]:
            with self.assertRaises(ValueError):
                project.app_groups({key: ['group.test']}, other)

    def test_strict_memory_safety_cannot_be_dropped_or_overridden(self):
        source = (SCRIPTS.parent / 'Roost.xcodeproj/project.pbxproj').read_text()
        package = (SCRIPTS.parent / 'Packages/RoostKit/Package.swift').read_text()
        document = project.parse_project(source)
        project.strict_memory_safety(document, package)
        with self.assertRaisesRegex(ValueError, 'Package.swift'):
            project.strict_memory_safety(document, package.replace('.strictMemorySafety(),', ''))
        objects = document['objects']
        root = objects[document['rootObject']]
        project_configs = objects[root['buildConfigurationList']]['buildConfigurations']
        for identifier in project_configs:
            changed = copy.deepcopy(document)
            del changed['objects'][identifier]['buildSettings']['SWIFT_STRICT_MEMORY_SAFETY']
            with self.assertRaisesRegex(ValueError, 'Project'):
                project.strict_memory_safety(changed, package)
        for target in root['targets']:
            for identifier in objects[objects[target]['buildConfigurationList']]['buildConfigurations']:
                changed = copy.deepcopy(document)
                changed['objects'][identifier]['buildSettings']['SWIFT_STRICT_MEMORY_SAFETY'] = 'NO'
                with self.assertRaisesRegex(ValueError, objects[target]['name']):
                    project.strict_memory_safety(changed, package)

    def test_destination_accepts_auto_and_valid_simulator_specifiers_only(self):
        for valid in ['auto\n', 'platform=iOS Simulator,name=iPhone 16 Pro\n',
                      'platform=iOS Simulator,id=11111111-2222-4333-8444-555555555555\n']:
            project.destination(valid)
        for value in ['generic/platform=iOS Simulator', 'platform=iOS Simulator,id=not-a-uuid',
                      'platform=iOS Simulator,name=', '']:
            with self.assertRaises(ValueError):
                project.destination(value)

#!/usr/bin/env python3
"""Ensure UI test targets stay offline/synthetic and no live-account targets enter the project."""
import json
import re
import xml.etree.ElementTree as ET
from pathlib import Path

from verification import ROOT
from ui_test_plan import validate as validate_ui_plan
from xcode_project import parse_project

DEFAULT_PLANS = ('Roost-Unit', 'Roost-UI', 'Roost-Perf')
FORBIDDEN_LIVE_TARGET = 'RoostLiveTests'
LIVE_MARKERS = re.compile(r'\btestLive\w*\b|ROOST_LIVE_|--roost-live-|\bliveRunID\b')


def target_sources(target, objects):
    paths = []
    for identifier in target.get('fileSystemSynchronizedGroups', []):
        group = objects[identifier]
        if group.get('isa') != 'PBXFileSystemSynchronizedRootGroup' or group.get('sourceTree') != '<group>':
            raise ValueError('Test source groups must be explicit workspace folders')
        paths.append(group['path'])
    if target.get('buildRules'):
        raise ValueError('Test targets cannot inject extra source through build rules')
    for identifier in target.get('buildPhases', []):
        phase = objects[identifier]
        if phase['isa'] == 'PBXSourcesBuildPhase' and phase.get('files'):
            raise ValueError('Extra explicit test sources require isolation policy review')
        if phase['isa'] not in {'PBXSourcesBuildPhase', 'PBXFrameworksBuildPhase', 'PBXResourcesBuildPhase'}:
            raise ValueError('Test targets cannot inject generated source phases')
    return paths


def validate(root=ROOT):
    project = parse_project((root / 'Roost.xcodeproj/project.pbxproj').read_text())
    objects = project['objects']
    pairs = [(identifier, row) for identifier, row in objects.items() if row.get('isa') == 'PBXNativeTarget']
    targets = {row['name']: (identifier, row) for identifier, row in pairs}
    if len(targets) != len(pairs):
        raise ValueError('Duplicate native target names')
    if FORBIDDEN_LIVE_TARGET in targets \
            or (root / 'RoostLiveTests').exists() \
            or (root / 'TestPlans/Roost-Live.xctestplan').exists() \
            or (root / 'Roost.xcodeproj/xcshareddata/xcschemes/Roost-Live.xcscheme').exists():
        raise ValueError('Real-account live test targets or plans do not belong in this repository')
    # The shared event/clock source is compiled only by the native Unit test bundle.
    test_support = 'Packages/RoostKit/Tests/RoostTestSupport'
    owners = [row['name'] for _, row in pairs
              if any(objects[i].get('path') == test_support
                     for i in row.get('fileSystemSynchronizedGroups', []))]
    if owners != ['RoostTests']:
        raise ValueError('Synchronization helpers must belong only to RoostTests')
    ui_id, ui = targets['RoostUITests']
    if ui.get('productType') != 'com.apple.product-type.bundle.ui-testing':
        raise ValueError('RoostUITests must remain a UI testing bundle')
    if set(target_sources(ui, objects)) != {'RoostUITests', 'RoostUITestSupport'}:
        raise ValueError('UI test sources must stay restricted to RoostUITests and RoostUITestSupport')
    for directory in ['RoostUITests', 'RoostUITestSupport']:
        for path in (root / directory).rglob('*.swift'):
            source = path.read_text()
            if LIVE_MARKERS.search(source):
                raise ValueError('Live launch/test code is present in ordinary UI sources')
            if directory == 'RoostUITestSupport' and re.search(r'\bfunc\s+test\w*\s*\(', source):
                raise ValueError('Shared UI support cannot contain inherited test methods')
    manifest_path = root / 'Packages/RoostKit/Package.swift'
    package_test_targets = (
        set(re.findall(r'\.testTarget\(\s*name:\s*"(\w+)"', manifest_path.read_text()))
        if manifest_path.is_file() else set()
    )
    for name in DEFAULT_PLANS:
        plan = json.loads((root / f'TestPlans/{name}.xctestplan').read_text())
        for target in plan['testTargets']:
            reference = target['target']
            if reference['name'] == FORBIDDEN_LIVE_TARGET \
                    or any('testLive' in case for case in target.get('selectedTests', [])):
                raise ValueError('A test plan references an invalid or live-account target')
            if reference.get('containerPath') == 'container:Packages/RoostKit':
                if name != 'Roost-Unit' or reference['identifier'] != reference['name'] \
                        or reference['name'] not in package_test_targets:
                    raise ValueError('A test plan references an invalid package test target')
            elif reference['identifier'] not in objects \
                    or objects[reference['identifier']]['name'] != reference['name']:
                raise ValueError('A test plan references an invalid or live-account target')
    main = ET.parse(root / 'Roost.xcodeproj/xcshareddata/xcschemes/Roost.xcscheme')
    references = [row.attrib['reference'] for row in main.findall('.//TestPlanReference')]
    if set(references) != {f'container:TestPlans/{name}.xctestplan' for name in DEFAULT_PLANS}:
        raise ValueError('The ordinary scheme must select only the offline test plans')
    return {'ordinaryTarget': ui_id, **validate_ui_plan(root)}


if __name__ == '__main__':
    print('PASS: UI test isolation ' + json.dumps(validate()))

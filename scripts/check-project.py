#!/usr/bin/env python3
"""Portable configuration/catalog syntax checks; not SDK, privacy compliance or signing proof."""
import json
import plistlib
import re
import subprocess
import xml.etree.ElementTree as ET
from pathlib import Path


from apple_environment import valid_destination_spec
from ui_test_plan import declared_methods, resolve_target_methods
from verification import docs_root
from xcode_project import parse_project


ROOT = Path(__file__).resolve().parents[1]


CHECKOUT = 'actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1'
PORTABLE_CONDITION = "${{ github.event_name == 'pull_request' || ((github.event_name == 'push' || github.event_name == 'workflow_dispatch') && github.ref == 'refs/heads/main') }}"
PINNED_ACTION_RE = re.compile(r'^\s*-?\s*uses:\s*([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)@([0-9a-f]{40})\s*$')
ANY_USES_RE = re.compile(r'^\s*-?\s*uses:\s*(.+?)\s*$')


def workflow(document):
    # JSON is a YAML subset, so this security-sensitive definition has no parser dependency.
    if set(document) != {'name', 'on', 'permissions', 'concurrency', 'jobs'} \
            or document['concurrency'] != {'group': 'roost-portable-${{ github.ref }}', 'cancel-in-progress': True}:
        raise ValueError('Portable workflow must not add global environment or other settings')
    if document.get('on') != {'workflow_dispatch': {}, 'push': {'branches': ['main']}, 'pull_request': {'branches': ['main']}} \
            or document.get('permissions') != {'contents': 'read'}:
        raise ValueError('Portable workflow must check main pushes and pull requests with read-only permissions')
    if set(document.get('jobs', {})) != {'portable'}:
        raise ValueError('Portable workflow must not create extra jobs or runners')
    job = document['jobs']['portable']
    if set(job) != {'name', 'if', 'runs-on', 'timeout-minutes', 'steps'} \
            or job['if'] != PORTABLE_CONDITION or job['runs-on'] != 'ubuntu-latest' \
            or type(job['timeout-minutes']) is not int or job['timeout-minutes'] != 5:
        raise ValueError('Portable workflow job policy changed')
    steps = job['steps']
    if not isinstance(steps, list) or len(steps) != 2:
        raise ValueError('Portable workflow must contain only checkout and static checks')
    checkout, checks = steps
    if set(checkout) != {'name', 'uses', 'with'} or checkout['uses'] != CHECKOUT \
            or checkout['with'].get('persist-credentials') is not False \
            or type(checkout['with'].get('fetch-depth')) is not int \
            or checkout['with'] != {'persist-credentials': False, 'fetch-depth': 0}:
        raise ValueError('Checkout must be pinned without persisted credentials')
    if set(checks) != {'name', 'shell', 'run'} or checks['shell'] != 'bash' \
            or checks['run'] != 'python3 scripts/check-portable.py':
        raise ValueError('Portable workflow must not execute extra commands or upload artifacts')


REQUIRED_AUXILIARY_WORKFLOWS = {'ios-ci.yml', 'release.yml'}


def auxiliary_workflows(root):
    workflows_dir = root / '.github/workflows'
    found = sorted(list(workflows_dir.glob('*.yml')) + list(workflows_dir.glob('*.yaml')))
    names = {path.name for path in found if path.name != 'portable.yml'}
    missing = REQUIRED_AUXILIARY_WORKFLOWS - names
    if missing:
        raise ValueError('Required workflows missing: ' + ', '.join(sorted(missing)))
    for path in found:
        if path.name == 'portable.yml':
            continue
        text = path.read_text(encoding='utf-8')
        lines = text.splitlines()
        if not any(re.match(r'^permissions:\s*$', line) for line in lines):
            raise ValueError(f'Workflow {path.name} must declare explicit permissions')
        uses_lines = [line for line in lines if ANY_USES_RE.match(line)]
        if not uses_lines:
            raise ValueError(f'Workflow {path.name} must pin actions/checkout')
        for line in uses_lines:
            if not PINNED_ACTION_RE.match(line):
                raise ValueError(f'Workflow {path.name} contains an unpinned action reference: {line.strip()}')
        if 'persist-credentials: false' not in text:
            raise ValueError(f'Workflow {path.name} must disable checkout credential persistence')


def mapped_ui_tests(mappings, plans, declared=None):
    required = {test.split('/', 1)[1] for row in mappings.values() for test in row['tests']
                if test.startswith('RoostUITests/')}
    selected = set()
    for plan in plans:
        for target in plan['testTargets']:
            if 'selectedTests' in target:
                selected.update(target.get('selectedTests', []))
            elif declared is not None:
                selected.update(resolve_target_methods(target, declared))
    missing = required - selected
    if missing:
        raise ValueError('Mapped UI cases missing from UI / Perf plans: ' + ', '.join(sorted(missing)))


def parse_files(root):
    counts = {'json': 0, 'plist': 0, 'xml': 0}
    for directory in ['Roost', 'RoostShareExtension', 'RoostActionExtension', 'TestPlans',
                      'Roost.xcodeproj', 'Roost.xcworkspace', 'Contracts']:
        for path in sorted((root / directory).rglob('*')):
            if not path.is_file():
                continue
            if path.suffix in {'.json', '.xcstrings', '.xctestplan'}:
                json.loads(path.read_text())
                counts['json'] += 1
            elif path.suffix in {'.plist', '.entitlements', '.xcprivacy'}:
                plistlib.loads(path.read_bytes())
                counts['plist'] += 1
            elif path.suffix in {'.xcscheme', '.xcworkspacedata'}:
                ET.parse(path)
                counts['xml'] += 1
    return counts


def signing_settings(path):
    values = {}
    for line in path.read_text(encoding='utf-8').splitlines():
        stripped = line.split('//', 1)[0].strip()
        if not stripped or stripped.startswith('#') or '=' not in stripped:
            continue
        key, value = (part.strip() for part in stripped.split('=', 1))
        values[key] = value
    return values


def app_groups(app, extension, signing_config=None):
    key = 'com.apple.security.application-groups'
    first, second = app.get(key), extension.get(key)
    if not isinstance(first, list) or not first or first != second:
        raise ValueError('App and share extension App Group declarations differ')
    resolved_group = None
    if signing_config is not None:
        prefix = signing_config.get('ROOST_BUNDLE_ID_PREFIX', '')
        raw_group = signing_config.get('ROOST_APP_GROUP', '')
        resolved_group = raw_group.replace('$(ROOST_BUNDLE_ID_PREFIX)', prefix)
    for value in first:
        if not isinstance(value, str):
            raise ValueError('App and share extension App Group declarations differ')
        if value == '$(ROOST_APP_GROUP)':
            if not (resolved_group and resolved_group.startswith('group.') and '$(' not in resolved_group):
                raise ValueError('ROOST_APP_GROUP in Config/Signing.xcconfig must resolve to a valid group.* identifier')
        elif not value.startswith('group.'):
            raise ValueError('App and share extension App Group declarations differ')


def action_extension(document):
    extension = document.get('NSExtension', {})
    attributes = extension.get('NSExtensionAttributes', {})
    rules = attributes.get('NSExtensionActivationRule', {})
    if extension.get('NSExtensionPointIdentifier') != 'com.apple.services' \
            or extension.get('NSExtensionPrincipalClass') != '$(PRODUCT_MODULE_NAME).ActionRequestHandler' \
            or attributes.get('NSExtensionJavaScriptPreprocessingFile') != 'Action':
        raise ValueError('Safari action must retain its no-interface service and JavaScript entry')
    for name in ['WebURL', 'WebPage']:
        value = rules.get('NSExtensionActivationSupports' + name + 'WithMaxCount')
        if type(value) is not int or value != 1:
            raise ValueError('Safari action must accept exactly one webpage or URL')
    for name in ['File', 'Image', 'Movie']:
        if rules.get('NSExtensionActivationSupports' + name + 'WithMaxCount') != 0:
            raise ValueError('Opening action cannot import attachments')
    if rules.get('NSExtensionActivationSupportsText') is not False:
        raise ValueError('Opening action cannot import arbitrary text')


def destination(value):
    if not valid_destination_spec(value):
        raise ValueError('Simulator destination must be auto or a valid iOS Simulator specifier')


def synthetic_concurrency_parity(root):
    pbx = (root / 'Roost.xcodeproj/project.pbxproj').read_text(encoding='utf-8')
    pkg = (root / 'Packages/RoostKit/Package.swift').read_text(encoding='utf-8')
    if 'RoostDevelopment' in pbx:
        raise ValueError('Xcode project still references legacy RoostDevelopment target name')
    required_pkg = [
        'MemberImportVisibility',
        'ExistentialAny',
        'InternalImportsByDefault',
        'NonisolatedNonsendingByDefault',
        'InferIsolatedConformances',
    ]
    for flag in required_pkg:
        if f'.enableUpcomingFeature("{flag}")' not in pkg:
            raise ValueError(f'Package.swift missing required Swift 6 feature {flag}')
    for cfg in ('Debug', 'Release'):
        m = re.search(
            rf'/\* {cfg} configuration for PBXNativeTarget "RoostSynthetic" \*/ = \{{(.*?)\n\t\t\}};',
            pbx,
            re.DOTALL,
        )
        if not m:
            raise ValueError(f'Missing {cfg} configuration for Xcode target RoostSynthetic')
        block = m.group(1)
        for setting in (
            'SWIFT_APPROACHABLE_CONCURRENCY = YES;',
            'SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor;',
            'SWIFT_STRICT_CONCURRENCY = complete;',
            'SWIFT_TREAT_WARNINGS_AS_ERRORS = YES;',
            'SWIFT_UPCOMING_FEATURE_EXISTENTIAL_ANY = YES;',
            'SWIFT_UPCOMING_FEATURE_INTERNAL_IMPORTS_BY_DEFAULT = YES;',
            'SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY = YES;',
        ):
            if setting not in block:
                raise ValueError(f'RoostSynthetic {cfg} config missing {setting}')
    # Verify RoostSyntheticStatic is linked only in Roost Debug and absent from Release & extensions.
    roost_debug = re.search(
        r'/\* Debug configuration for PBXNativeTarget "Roost" \*/ = \{(.*?)\n\t\t\};',
        pbx, re.DOTALL,
    )
    roost_release = re.search(
        r'/\* Release configuration for PBXNativeTarget "Roost" \*/ = \{(.*?)\n\t\t\};',
        pbx, re.DOTALL,
    )
    if not roost_debug or 'RoostSyntheticStatic/libRoostSynthetic.a' not in roost_debug.group(1):
        raise ValueError('Roost Debug config must link RoostSyntheticStatic/libRoostSynthetic.a')
    if not roost_release or 'RoostSynthetic' in roost_release.group(1):
        raise ValueError('Roost Release config must not reference RoostSynthetic')
    for ext in ('RoostShareExtension', 'RoostActionExtension'):
        for cfg in ('Debug', 'Release'):
            em = re.search(
                rf'/\* {cfg} configuration for PBXNativeTarget "{ext}" \*/ = \{{(.*?)\n\t\t\}};',
                pbx, re.DOTALL,
            )
            if em and 'RoostSynthetic' in em.group(1):
                raise ValueError(f'{ext} {cfg} config must not reference RoostSynthetic')


def strict_memory_safety(project, package):
    """Pointer and C API use stays explicit: every RoostKit target and every Xcode target compile
    with strict memory safety, the Xcode targets inheriting it from the project level."""
    if '.strictMemorySafety()' not in package:
        raise ValueError('Package.swift core settings must enable .strictMemorySafety()')
    objects = project['objects']
    root = objects[project['rootObject']]

    def configurations(list_id):
        return {objects[i]['name']: objects[i].get('buildSettings', {})
                for i in objects[list_id]['buildConfigurations']}

    for name, values in configurations(root['buildConfigurationList']).items():
        if values.get('SWIFT_STRICT_MEMORY_SAFETY') != 'YES':
            raise ValueError(f'Project {name} configuration must set SWIFT_STRICT_MEMORY_SAFETY = YES')
    for identifier in root['targets']:
        target = objects[identifier]
        for name, values in configurations(target['buildConfigurationList']).items():
            if values.get('SWIFT_STRICT_MEMORY_SAFETY', 'YES') != 'YES':
                raise ValueError(f'{target["name"]} {name} must not turn off strict memory safety')


def validate(root=ROOT):
    counts = parse_files(root)
    workflow(json.loads((root / '.github/workflows/portable.yml').read_text()))
    auxiliary_workflows(root)
    synthetic_concurrency_parity(root)
    strict_memory_safety(
        parse_project((root / 'Roost.xcodeproj/project.pbxproj').read_text(encoding='utf-8')),
        (root / 'Packages/RoostKit/Package.swift').read_text(encoding='utf-8'))
    docs = docs_root(root)
    if docs is not None:
        declared, _ = declared_methods(root)
        mapped_ui_tests(json.loads((docs / 'status/acceptance-map.json').read_text())['scenarios'],
                        [json.loads((root / f'TestPlans/{name}.xctestplan').read_text())
                         for name in ['Roost-UI', 'Roost-Perf']],
                        declared=declared)
    signing_path = root / 'Config/Signing.xcconfig'
    signing = signing_settings(signing_path) if signing_path.is_file() else None
    app_groups(plistlib.loads((root / 'Roost/Roost.entitlements').read_bytes()),
               plistlib.loads((root / 'RoostShareExtension/RoostShareExtension.entitlements').read_bytes()),
               signing_config=signing)
    action_extension(plistlib.loads((root / 'RoostActionExtension/Info.plist').read_bytes()))
    destination((root / '.ci-destination').read_text())
    shells = sorted((root / 'scripts').glob('*.sh'))
    for path in shells:
        subprocess.run(['bash', '-n', str(path)], check=True, cwd=root)
    print('PASS: portable project structure ' + json.dumps(counts) + f'; {len(shells)} shell syntax checks')
    print('SDK validity, effective build settings, signing and privacy compliance NOT checked.')


if __name__ == '__main__':
    validate()

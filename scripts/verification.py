"""Shared provenance helpers for local verification. No credentials or environment dump."""
import hashlib
import json
import os
import platform
import re
import subprocess
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# One current summary per verification scope; never committed or archived by run.
EVIDENCE = ROOT / '.build/evidence'


def _is_spec_docs_dir(candidate):
    return candidate.is_dir() and (
        (candidate / 'spec/data/graphql-operations.json').is_file()
        or (candidate / 'status/implementation-status.md').is_file()
        or (candidate / 'status/acceptance-map.json').is_file()
    )


def docs_root(root=ROOT):
    """Locate docs/ inside root, via ROOST_DOCS_DIR, or in sibling ../Roost-docs/docs.

    Setting ROOST_DOCS_DIR="" disables external lookup so standalone CI behavior can be tested.
    """
    local = root / 'docs'
    if _is_spec_docs_dir(local):
        return local
    override = os.environ.get('ROOST_DOCS_DIR')
    if override is not None:
        if not override.strip():
            return None
        candidate = Path(override).expanduser()
        if not candidate.is_absolute():
            candidate = (root / candidate).resolve()
        if (candidate / 'docs').is_dir() and not (candidate / 'spec').is_dir():
            candidate = candidate / 'docs'
        return candidate if candidate.is_dir() else None
    sibling = root.parent / 'Roost-docs' / 'docs'
    if _is_spec_docs_dir(sibling):
        return sibling
    return None


def digest_files(paths, root):
    files = {p.relative_to(root).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
             for p in sorted(set(paths))}
    return hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


def fingerprint(root=None):
    root = root or ROOT
    paths = []
    for directory in ['Roost', 'RoostShareExtension', 'RoostActionExtension', 'RoostTests', 'RoostUITests',
                      'RoostUITestSupport', 'TestPlans',
                      'Packages/RoostKit/Sources', 'Packages/RoostKit/Tests',
                      'Roost.xcodeproj/xcshareddata']:
        for path in (root / directory).rglob('*'):
            if path.is_file() and '__pycache__' not in path.parts and path.name != '.DS_Store':
                paths.append(path)
    paths += [root / p for p in ['Packages/RoostKit/Package.swift', 'Roost.xcodeproj/project.pbxproj',
                                '.ci-destination']]
    for relative in ('Config/Signing.xcconfig', 'Config/Local.xcconfig',
                     'Roost.xcworkspace/contents.xcworkspacedata',
                     'Packages/RoostKit/Package.resolved',
                     'Roost.xcworkspace/xcshareddata/swiftpm/Package.resolved',
                     'Roost.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved'):
        config = root / relative
        if config.is_file():
            paths.append(config)
    paths += list((root / 'Contracts').glob('*.json'))
    paths += [p for p in (root / 'scripts').glob('*') if p.suffix in {'.py', '.sh'}]
    return digest_files(paths, root)


def input_digests(root=None):
    root = root or ROOT
    docs = docs_root(root)
    if docs is None:
        return {'sourceDigest': fingerprint(root), 'specDigest': None, 'mappingDigest': None}
    spec = docs / 'spec'
    # Indexes and verification instructions explain the requirements; they do not define them.
    explanations = {'README.md', 'validation.md', 'topics.md', 'pitfalls.md', 'contract-inventory.md'}
    paths = [p for p in spec.rglob('*') if p.is_file() and p.suffix in {'.json', '.graphql', '.md'}
             and p.relative_to(spec).as_posix() not in explanations]
    mapping = json.loads((docs / 'status/acceptance-map.json').read_text())['scenarios']
    relationships = {key: {'scope': row.get('scope', 'included'), 'coverage': row['coverage'],
                           'tests': sorted(row['tests'])} for key, row in mapping.items()}
    return {'sourceDigest': fingerprint(root), 'specDigest': digest_files(paths, docs.parent),
            'mappingDigest': hashlib.sha256(json.dumps(relationships, sort_keys=True).encode()).hexdigest()}


def execution_environment(kind, configuration='Debug', root=None):
    """Read actual versions without booting, stopping or changing any device."""
    root = root or ROOT
    value = {'platform': kind, 'configuration': configuration,
             'toolchain': capture(['xcodebuild', '-version']),
             'swift': capture(['xcrun', 'swift', '--version']),
             'prerequisites': {key: os.environ[key] for key in [
                 'ROOST_CHOICE_IMAGE_FILES', 'ROOST_COMMUNITY_MEDIA_FILES', 'ROOST_THREAD_MEDIA_FILES',
                 'ROOST_TLS_TEST_PORT'] if key in os.environ}}
    if kind == 'macOS host':
        value.update(sdk=capture(['xcrun', '--sdk', 'macosx', '--show-sdk-version']),
                     runtime=capture(['sw_vers', '-productVersion']) + '/' + capture(['sw_vers', '-buildVersion']),
                     architecture=platform.machine())
    elif kind == 'iOS Simulator':
        import apple_environment
        configured = apple_environment.configured_destination(root=root)
        inventory = json.loads(capture(['xcrun', 'simctl', 'list', 'devices', '--json']))
        runtime, _device, destination = apple_environment.resolve_simulator(configured, inventory)
        value.update(sdk=capture(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-version']),
                     runtime=runtime, destination=destination, architecture=platform.machine())
    else:
        raise ValueError('Unknown verification platform: ' + kind)
    return value


def matching_inputs(summary, inputs):
    return all(summary.get(key) == value for key, value in inputs.items())


def timestamp():
    return datetime.now(timezone.utc).isoformat(timespec='seconds')


def capture(command):
    return subprocess.check_output(command, cwd=ROOT, text=True, stderr=subprocess.PIPE).strip()


def atomic_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + '.tmp')
    temporary.write_text(json.dumps(value, indent=2, ensure_ascii=False) + '\n')
    temporary.replace(path)


def test_cases(report):
    rows = []

    def walk(node, bundle=None, suite=None):
        if node.get('nodeType') == 'Unit test bundle' or node.get('nodeType') == 'UI test bundle':
            bundle = node['name']
        if node.get('nodeType') == 'Test Suite':
            suite = node['name']
        if node.get('nodeType') == 'Test Case':
            identifier = node.get('nodeIdentifier', node['name'])
            if suite and '/' not in identifier:
                identifier = suite + '/' + identifier
            rows.append({'id': (bundle + '/' if bundle else '') + identifier,
                         'result': node.get('result', 'Unknown'),
                         'durationSeconds': node.get('durationInSeconds')})
        for child in node.get('children', []):
            walk(child, bundle, suite)

    for root in report.get('testNodes', []):
        walk(root)
    return rows


_FAILURE_LINE_RE = re.compile(
    r'(?:✘|Expectation failed|Issue recorded|recorded an issue|'
    r"Test Case '.*' failed|:\d+:\s*error:|XCTAssert|\bfatal error:|"
    r'Executed \d+ tests?, with [1-9]\d* failures?|'
    r'\*\* TEST FAILED \*\*|\*\* BUILD FAILED \*\*)'
)


def failure_log_excerpt(log_path, max_lines=80, tail_lines=60):
    path = Path(log_path)
    if not path.is_file():
        return []
    lines = path.read_text(encoding='utf-8', errors='replace').splitlines()
    if not lines:
        return []
    matched_indices = set()
    for index, line in enumerate(lines):
        if _FAILURE_LINE_RE.search(line):
            for offset in range(max(0, index - 1), min(len(lines), index + 3)):
                matched_indices.add(offset)
    if matched_indices:
        excerpt = []
        previous = None
        for index in sorted(matched_indices):
            if previous is not None and index > previous + 1:
                excerpt.append('...')
            excerpt.append(lines[index])
            previous = index
            if len(excerpt) >= max_lines:
                excerpt.append('... (truncated)')
                break
        return excerpt
    return lines[-tail_lines:]


def format_failure_details(evidence, log_paths=(), max_cases=30, max_lines=80):
    lines = []
    if not evidence.get('inputsUnchanged', True):
        lines.append('Failure reason: inputs or execution environment changed during the run')
    failed_cases = []
    for run in evidence.get('runs', []):
        name = run.get('name', 'run')
        result = run.get('result', 'Unknown')
        exit_code = run.get('exitCode')
        if result != 'Passed' or exit_code != 0 or run.get('scopeVerified') is False:
            lines.append(
                f'Run {name}: result={result}, exitCode={exit_code}, scopeVerified={run.get("scopeVerified")}'
            )
            expected = set(run.get('expectedTargets', []))
            observed = set(run.get('targetCoverage', {}))
            if expected and expected != observed:
                missing = sorted(expected - observed)
                extra = sorted(observed - expected)
                lines.append(f'Target scope mismatch: missing={missing}, extra={extra}')
        for case in run.get('tests', []):
            if case.get('result') == 'Failed':
                failed_cases.append(case.get('id', '<unknown>'))
    if failed_cases:
        shown = failed_cases[:max_cases]
        lines.append(f'Failed test cases ({len(failed_cases)}):')
        lines.extend(f'  - {case_id}' for case_id in shown)
        if len(failed_cases) > max_cases:
            lines.append(f'  ... (+{len(failed_cases) - max_cases} more)')
    for log_path in log_paths:
        excerpt = failure_log_excerpt(log_path, max_lines=max_lines)
        if excerpt:
            lines.append(f'--- Failure excerpt from {log_path} ---')
            lines.extend(excerpt)
    return lines

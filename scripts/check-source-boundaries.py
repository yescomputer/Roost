#!/usr/bin/env python3
"""Portable source policy and architectural boundary checks; not a Swift compiler or formatter."""
from pathlib import Path
import argparse
import json
import re
import subprocess

from verification import docs_root

# Matches standard, attributed (@_exported, @_implementationOnly, @preconcurrency, @testable),
# access-controlled (public/internal/private/fileprivate/package), and scoped
# (import struct/class/enum/protocol/func/var/let/typealias/actor Module.Symbol) Swift imports.
IMPORT_RE = re.compile(
    r'^\s*'
    r'(?:@(?:testable|preconcurrency|_exported|_implementationOnly)\s+)*'
    r'(?:(?:public|internal|private|fileprivate|package)\s+)?'
    r'import\s+'
    r'(?:(?:typealias|struct|class|enum|protocol|let|var|func|actor)\s+)?'
    r'([A-Za-z_][A-Za-z0-9_]*)',
    re.MULTILINE,
)

# Apple framework ownership boundaries across RoostKit source targets.
FRAMEWORK_OWNERS = {
    'SwiftData': {'RoostPersistence'},
    'WebKit': {'RoostAppleBridges', 'RoostSynthetic'},
    'LocalAuthentication': {'RoostAppleBridges', 'RoostSynthetic'},
    'Photos': {'RoostAppleBridges', 'RoostSynthetic'},
    'SwiftUI': {'RoostUI', 'RoostComposition', 'RoostShare', 'RoostSynthetic'},
    'UIKit': {'RoostUI', 'RoostComposition', 'RoostAppleBridges', 'RoostSynthetic'},
    'Security': {'RoostCredentials', 'RoostAppleBridges', 'RoostSynthetic'},
}

# Non-production targets excluded from the production layered allowlist.
NON_PRODUCTION_TARGETS = {'RoostSynthetic', 'RoostTestSupport'}

# Explicit layered dependency allowlist for every production target in RoostKit.
ALLOWED_TARGET_DEPENDENCIES = {
    'RoostIdentity': set(),
    'RoostLinks': set(),
    'RoostShare': {'RoostLinks'},
    'RoostText': {'RoostLinks'},
    'RoostCredentials': {'RoostIdentity'},
    'RoostDiagnostics': {'RoostIdentity'},
    'RoostContracts': {'RoostIdentity'},
    'RoostDomain': {'RoostIdentity', 'RoostLinks', 'RoostText'},
    'RoostProtocol': {'RoostDomain', 'RoostIdentity', 'RoostLinks', 'RoostText'},
    'RoostNetworking': {'RoostIdentity', 'RoostContracts', 'RoostCredentials', 'RoostDiagnostics'},
    'RoostMedia': {'RoostIdentity', 'RoostNetworking', 'RoostDomain'},
    'RoostPersistence': {'RoostIdentity', 'RoostDomain', 'RoostMedia', 'RoostShare', 'RoostDiagnostics'},
    'RoostPlatform': {
        'RoostCredentials', 'RoostDiagnostics', 'RoostDomain', 'RoostIdentity',
        'RoostMedia', 'RoostNetworking', 'RoostPersistence',
    },
    'RoostApplication': {
        'RoostDiagnostics', 'RoostDomain', 'RoostIdentity', 'RoostMedia',
        'RoostPersistence', 'RoostPlatform', 'RoostText',
    },
    'RoostLive': {
        'RoostContracts', 'RoostDomain', 'RoostIdentity', 'RoostMedia',
        'RoostNetworking', 'RoostPersistence', 'RoostPlatform', 'RoostProtocol', 'RoostText',
    },
    'RoostAppleBridges': {
        'RoostCredentials', 'RoostDiagnostics', 'RoostDomain', 'RoostIdentity',
        'RoostMedia', 'RoostNetworking', 'RoostPlatform',
    },
    'RoostUI': {
        'RoostApplication', 'RoostIdentity', 'RoostLinks', 'RoostDomain',
        'RoostPlatform', 'RoostAppleBridges', 'RoostMedia', 'RoostText', 'RoostDiagnostics',
    },
    'RoostComposition': {
        'RoostApplication', 'RoostAppleBridges', 'RoostCredentials', 'RoostDiagnostics',
        'RoostDomain', 'RoostIdentity', 'RoostLive', 'RoostMedia', 'RoostNetworking',
        'RoostPersistence', 'RoostPlatform', 'RoostShare', 'RoostUI',
    },
}

# App extensions must remain decoupled from account, credential, persistence, and network code.
ALLOWED_EXTENSION_ROOST_IMPORTS = {
    'RoostShareExtension': {'RoostShare', 'RoostLinks'},
    'RoostActionExtension': {'RoostLinks'},
}

# Only dedicated system-bridge tests may open a fixed UserDefaults suite (never dynamic/UUID suites).
ALLOWED_FIXED_SUITE_TESTS = {
    'Packages/RoostKit/Tests/RoostPersistenceTests/PersistenceTests.swift',
    'RoostTests/TabCustomizationTests.swift',
}

# Only the production active-account pointer adapter and Debug startup log flags may reference
# UserDefaults.standard directly.
ALLOWED_STANDARD_DEFAULTS_FILES = {
    'Packages/RoostKit/Sources/RoostPersistence/ActiveAccountPointer.swift',
    'Roost/RoostApp.swift',
}

BARE_ENDPOINT_ID_RE = re.compile(
    r'"(?:RWEB|XGQL|X-CARD|X-MEDIA|X-REST|X-WEB|RAPI|RMOB|RCHAT)-\d+\.web\.\d+"'
)
CFPREFERENCES_CALL_RE = re.compile(
    r'\bCFPreferences(?:Set|Copy|AppSynchronize|Synchronize)\w*\s*\('
)
USER_DEFAULTS_INIT_RE = re.compile(r'\b(?:NS)?UserDefaults\s*\(')
USER_DEFAULTS_STANDARD_RE = re.compile(r'\b(?:NS)?UserDefaults\s*\.\s*standard\b')
REMOVE_PERSISTENT_DOMAIN_RE = re.compile(r'\bremovePersistentDomain\s*\(')
APP_STORAGE_CALL_RE = re.compile(r'(?:@AppStorage|\bAppStorage)\s*\(')
STATIC_STRING_LITERAL_RE = re.compile(r'^"[^"\\]*"$')


def _split_top_level_args(body: str) -> list[str]:
    """Split a Swift call argument list on commas at nesting depth 0, respecting strings."""
    args: list[str] = []
    current: list[str] = []
    depth = 0
    in_string = False
    escaped = False
    for ch in body:
        if in_string:
            current.append(ch)
            if escaped:
                escaped = False
            elif ch == '\\':
                escaped = True
            elif ch == '"':
                in_string = False
            continue
        if ch == '"':
            in_string = True
            current.append(ch)
        elif ch in '([{':
            depth += 1
            current.append(ch)
        elif ch in ')]}':
            depth -= 1
            current.append(ch)
        elif ch == ',' and depth == 0:
            args.append(''.join(current).strip())
            current = []
        else:
            current.append(ch)
    tail = ''.join(current).strip()
    if tail:
        args.append(tail)
    return args


def _strip_swift_comments(text: str) -> str:
    """Strip // and /* ... */ comments outside Swift string literals."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_string = False
    escaped = False
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == '\\':
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
        elif ch == '"':
            in_string = True
            out.append(ch)
            i += 1
        elif ch == '/' and i + 1 < n and text[i + 1] == '/':
            i += 2
            while i < n and text[i] != '\n':
                i += 1
        elif ch == '/' and i + 1 < n and text[i + 1] == '*':
            depth = 1
            i += 2
            while i < n and depth > 0:
                if text[i] == '/' and i + 1 < n and text[i + 1] == '*':
                    depth += 1
                    i += 2
                elif text[i] == '*' and i + 1 < n and text[i + 1] == '/':
                    depth -= 1
                    i += 2
                else:
                    i += 1
            out.append(' ')
        else:
            out.append(ch)
            i += 1
    return ''.join(out)


def _extract_balanced(text: str, open_index: int, open_ch: str, close_ch: str) -> tuple[str, int]:
    """Return (inner_body, end_index_after_close) for balanced open_ch..close_ch respecting strings."""
    assert text[open_index] == open_ch
    depth = 1
    index = open_index + 1
    in_string = False
    escaped = False
    while index < len(text) and depth > 0:
        ch = text[index]
        if in_string:
            if escaped:
                escaped = False
            elif ch == '\\':
                escaped = True
            elif ch == '"':
                in_string = False
        elif ch == '"':
            in_string = True
        elif ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
        index += 1
    assert depth == 0, f'Package.swift: unbalanced {open_ch}...{close_ch}'
    return text[open_index + 1:index - 1], index


def _extract_package_target_elements(package_swift_text: str) -> list[str]:
    """Extract ONLY the direct elements of the Package(..., targets: [ ... ]) array."""
    clean = _strip_swift_comments(package_swift_text)
    pkg_match = re.search(r'\bPackage\s*\(', clean)
    assert pkg_match, 'Package.swift: missing Package(...) initializer'
    pkg_body, _ = _extract_balanced(clean, pkg_match.end() - 1, '(', ')')
    pkg_args = _split_top_level_args(pkg_body)
    targets_arg = next((arg for arg in pkg_args if re.match(r'^targets\s*:', arg)), None)
    assert targets_arg is not None, 'Package.swift: missing top-level targets: [...] argument'
    rhs = re.sub(r'^targets\s*:', '', targets_arg, count=1).strip()
    assert rhs.startswith('['), (
        f'Package.swift: targets argument must be a single array literal [...], got {rhs[:60]!r}'
    )
    targets_body, end_idx = _extract_balanced(rhs, 0, '[', ']')
    trailing = rhs[end_idx:].strip()
    assert trailing == '', (
        f'Package.swift: unsupported trailing expression after targets array literal: {trailing[:60]!r}'
    )
    return [elem for elem in _split_top_level_args(targets_body) if elem]


def parse_package_targets(package_swift_text: str) -> dict[str, dict]:
    """Extract target name, path, kind, and direct Roost* dependencies from Package.swift."""
    targets = {}
    decl_re = re.compile(
        r'^\.(target|testTarget|executableTarget|macro|plugin|binaryTarget|systemLibrary)\s*\(',
        re.DOTALL,
    )
    for elem in _extract_package_target_elements(package_swift_text):
        match = decl_re.match(elem)
        assert match, f'Package.swift: unsupported target element {elem[:60]!r}'
        kind = match.group(1)
        body, end_idx = _extract_balanced(elem, match.end() - 1, '(', ')')
        assert elem[end_idx:].strip() == '', (
            f'Package.swift: unexpected trailing tokens in .{kind}(...) declaration'
        )
        top_args = _split_top_level_args(body)
        name_arg = next((arg for arg in top_args if re.match(r'^name\s*:', arg)), None)
        name_match = re.match(r'^name\s*:\s*"([^"]+)"$', name_arg) if name_arg else None
        assert name_match, (
            f'Package.swift: .{kind}(...) target declaration must use a top-level string literal name'
        )
        name = name_match.group(1)
        assert name not in targets, f'Package.swift: duplicate target declaration {name!r}'
        path_arg = next((arg for arg in top_args if re.match(r'^path\s*:', arg)), None)
        path_match = re.match(r'^path\s*:\s*"([^"]+)"$', path_arg) if path_arg else None
        if kind == 'testTarget':
            default_dir = 'Tests'
        elif kind == 'plugin':
            default_dir = 'Plugins'
        else:
            default_dir = 'Sources'
        rel_path = path_match.group(1) if path_match else f'{default_dir}/{name}'
        deps_arg = next((arg for arg in top_args if re.match(r'^dependencies\s*:', arg)), None)
        deps: set[str] = set()
        if deps_arg is not None:
            dep_rhs = re.sub(r'^dependencies\s*:', '', deps_arg, count=1).strip()
            assert dep_rhs.startswith('['), (
                f'Package.swift: dependencies for {name!r} must be an array literal [...], got {dep_rhs[:60]!r}'
            )
            deps_body, dep_end = _extract_balanced(dep_rhs, 0, '[', ']')
            dep_trailing = dep_rhs[dep_end:].strip()
            assert dep_trailing == '', (
                f'Package.swift: unsupported trailing expression in dependencies for {name!r}: {dep_trailing[:60]!r}'
            )
            for dep_elem in _split_top_level_args(deps_body):
                literal = re.match(r'^"([^"]+)"$', dep_elem)
                if literal:
                    deps.add(literal.group(1))
                    continue
                explicit = re.match(r'^\.(?:target|byName)\s*\(', dep_elem)
                if explicit:
                    inner, _ = _extract_balanced(dep_elem, explicit.end() - 1, '(', ')')
                    dep_top = _split_top_level_args(inner)
                    dep_name_arg = next(
                        (a for a in dep_top if re.match(r'^name\s*:', a)), None
                    )
                    dep_name_match = (
                        re.match(r'^name\s*:\s*"([^"]+)"$', dep_name_arg)
                        if dep_name_arg
                        else None
                    )
                    if dep_name_match:
                        deps.add(dep_name_match.group(1))
        targets[name] = {'kind': kind, 'path': rel_path, 'dependencies': deps}
    return targets


def direct_imports(directory: Path) -> set[str]:
    found = set()
    if not directory.is_dir():
        return found
    for path in directory.rglob('*.swift'):
        found.update(IMPORT_RE.findall(path.read_text()))
    return found


def measure_architecture_metrics(root: Path) -> dict[str, int]:
    pkg_root = root / 'Packages/RoostKit'
    ui_dir = pkg_root / 'Sources/RoostUI'
    live_dir = pkg_root / 'Sources/RoostLive'
    ui_files = list(ui_dir.rglob('*.swift')) if ui_dir.is_dir() else []
    live_files = list(live_dir.rglob('*.swift')) if live_dir.is_dir() else []
    prod_files = [
        f for f in (pkg_root / 'Sources').rglob('*.swift')
        if 'RoostDevelopment' not in f.parts and 'RoostSynthetic' not in f.parts
    ] if (pkg_root / 'Sources').is_dir() else []
    test_files = list((pkg_root / 'Tests').rglob('*.swift')) if (pkg_root / 'Tests').is_dir() else []

    def count_import(files, mod):
        return sum(1 for f in files if mod in IMPORT_RE.findall(f.read_text()))

    cfg_path = pkg_root / 'Sources/RoostComposition/ReadingConfiguration.swift'
    cfg_slots = (
        len(re.findall(r'^\s*public\s+var\s+\w+', cfg_path.read_text(), re.MULTILINE))
        if cfg_path.is_file() else 0
    )

    return {
        'ui_imports_live': count_import(ui_files, 'RoostLive'),
        'ui_imports_protocol': count_import(ui_files, 'RoostProtocol'),
        'ui_imports_persistence': count_import(ui_files, 'RoostPersistence'),
        'ui_imports_networking': count_import(ui_files, 'RoostNetworking'),
        'ui_imports_contracts': count_import(ui_files, 'RoostContracts'),
        'ui_imports_credentials': count_import(ui_files, 'RoostCredentials'),
        'ui_task_detached': sum(len(re.findall(r'\bTask\.detached\b', f.read_text())) for f in ui_files),
        'unchecked_sendable': sum(len(re.findall(r'@unchecked\s+Sendable', f.read_text())) for f in prod_files),
        'nonisolated_unsafe': sum(len(re.findall(r'nonisolated\s*\(\s*unsafe\s*\)', f.read_text())) for f in prod_files),
        'force_cast_as_bang': sum(len(re.findall(r'\bas!\s', f.read_text())) for f in prod_files),
        'max_file_lines_ui': max((len(f.read_text().splitlines()) for f in ui_files), default=0),
        'max_file_lines_live': max((len(f.read_text().splitlines()) for f in live_files), default=0),
        'max_file_lines_test': max((len(f.read_text().splitlines()) for f in test_files), default=0),
        'bare_endpoint_ids': sum(
            len(BARE_ENDPOINT_ID_RE.findall(f.read_text()))
            for f in live_files if 'Generated' not in f.parts
        ),
        'config_override_slots': cfg_slots,
        'ui_mutable_owners': sum(len(re.findall(r'\bvar\s+owner:\s*AccountRef\?', f.read_text())) for f in ui_files),
        'ui_activate_funcs': sum(len(re.findall(r'\bfunc\s+activate\s*\(', f.read_text())) for f in ui_files),
        'ui_env_entries': sum(
            len(re.findall(r'@Entry\s+(?:package\s+|public\s+|internal\s+)?var\b', f.read_text()))
            for f in ui_files
        ),
        'debug_blocks': sum(len(re.findall(r'^\s*#if\s+DEBUG\b', f.read_text(), re.MULTILINE)) for f in prod_files),
    }


def _suite_expression_is_fixed_literal(expr: str, code: str) -> bool:
    expr = expr.strip()
    if STATIC_STRING_LITERAL_RE.match(expr):
        return True
    match = re.match(r'^(?:Self\.)?([A-Za-z_][A-Za-z0-9_]*)$', expr)
    if not match:
        return False
    name = match.group(1)
    decls = re.findall(
        rf'\b(?:let|var)\s+{re.escape(name)}\s*(?::\s*String\s*)?=\s*([^\n]+)',
        code,
    )
    return bool(decls) and all(STATIC_STRING_LITERAL_RE.match(rhs.strip()) for rhs in decls)


def check_preference_persistence_boundaries(root: Path) -> None:
    """Prevent test or synthetic code from creating dynamic UserDefaults suites or polluting .standard."""
    source_dirs = [
        root / 'Packages/RoostKit/Sources',
        root / 'Roost',
        root / 'RoostShareExtension',
        root / 'RoostActionExtension',
    ]
    test_dirs = [
        root / 'Packages/RoostKit/Tests',
        root / 'RoostTests',
        root / 'RoostUITests',
        root / 'RoostUITestSupport',
    ]
    all_files = [
        (path, False) for d in source_dirs if d.is_dir() for path in sorted(d.rglob('*.swift'))
    ] + [
        (path, True) for d in test_dirs if d.is_dir() for path in sorted(d.rglob('*.swift'))
    ]

    for path, is_test in all_files:
        rel = path.relative_to(root).as_posix()
        code = _strip_swift_comments(path.read_text())

        assert not CFPREFERENCES_CALL_RE.search(code), (
            f'{rel}: direct CFPreferences calls are forbidden; use ActiveAccountPointer or file storage'
        )
        assert not REMOVE_PERSISTENT_DOMAIN_RE.search(code), (
            f'{rel}: removePersistentDomain leaves empty plist files on macOS; '
            'use in-memory/file storage or fixed-key cleanup'
        )

        if USER_DEFAULTS_STANDARD_RE.search(code):
            assert rel in ALLOWED_STANDARD_DEFAULTS_FILES, (
                f'{rel}: UserDefaults.standard is forbidden outside production defaults adapters'
            )

        for match in USER_DEFAULTS_INIT_RE.finditer(code):
            open_paren = match.end() - 1
            args_text, _ = _extract_balanced(code, open_paren, '(', ')')
            args = [arg.strip() for arg in _split_top_level_args(args_text) if arg.strip()]
            if not args:
                assert rel in ALLOWED_STANDARD_DEFAULTS_FILES, (
                    f'{rel}: UserDefaults() targets the standard domain and is forbidden here'
                )
                continue
            suite_arg = next((arg for arg in args if re.match(r'^suiteName\s*:', arg)), None)
            if suite_arg is not None:
                assert rel in ALLOWED_FIXED_SUITE_TESTS, (
                    f'{rel}: UserDefaults(suiteName:) is forbidden; use ActiveAccountPointer.inMemory() '
                    'or ActiveAccountPointer.file(at:) instead'
                )
                suite_expr = suite_arg.split(':', 1)[1].strip()
                assert _suite_expression_is_fixed_literal(suite_expr, code), (
                    f'{rel}: UserDefaults(suiteName:) must use a fixed static string literal '
                    f'(got {suite_expr!r})'
                )

        if is_test or 'RoostSynthetic' in path.parts or 'RoostDevelopment' in path.parts:
            for match in APP_STORAGE_CALL_RE.finditer(code):
                open_paren = match.end() - 1
                args_text, _ = _extract_balanced(code, open_paren, '(', ')')
                args = [arg.strip() for arg in _split_top_level_args(args_text) if arg.strip()]
                assert any(re.match(r'^store\s*:', arg) for arg in args), (
                    f'{rel}: AppStorage in tests/synthetic code must specify an explicit store:'
                )


def check_repository(
    root: Path,
    docs: Path | None = None,
    check_budget: bool = True,
    baseline_ceilings: dict[str, int] | None = None,
) -> dict[str, int]:
    operation_ids = (
        {row['operation_id'] for row in json.loads((docs / 'spec/data/graphql-operations.json').read_text())}
        if docs is not None else set()
    )
    reviewed_path = root / 'Contracts/reviewed.json'
    if reviewed_path.is_file():
        operation_ids |= {
            row['operationID']
            for row in json.loads(reviewed_path.read_text())['endpoints']
            if row['operationID']
        }

    source_dirs = [
        root / 'Packages/RoostKit/Sources',
        root / 'Roost',
        root / 'RoostShareExtension',
        root / 'RoostActionExtension',
    ]
    sources = [p for d in source_dirs if d.is_dir() for p in d.rglob('*.swift')]
    for path in sources:
        source = path.read_text()
        rel = path.relative_to(root)
        assert not re.search(r'\bimport\s+RoostTestSupport\b', source), \
            f'{rel}: production source depends on test support'
        assert not re.search(r'\b(?:print|debugPrint|dump)\s*\(', source), \
            f'{rel}: use structured diagnostics'
        if 'Generated' not in rel.parts:
            assert not any(f'"{value}"' in source for value in operation_ids), \
                f'{rel}: hardcoded operation ID'
        is_debug_target = 'RoostDevelopment' in rel.parts or 'RoostSynthetic' in rel.parts
        if is_debug_target:
            assert source.lstrip().startswith('#if DEBUG'), \
                f'{rel}: development source requires Debug guard'
            assert source.rstrip().endswith('#endif'), \
                f'{rel}: development source requires closing guard'
        elif 'Packages' in rel.parts:
            assert not re.search(r'\bimport\s+Roost(?:Development|Synthetic)\b', source), \
                f'{rel}: production module depends on development support'
            assert 'ProcessInfo.processInfo.arguments' not in source and '--roost-' not in source, \
                f'{rel}: launch parsing belongs to development support'
            assert 'isolatedForTesting' not in source, \
                f'{rel}: isolatedForTesting is forbidden in production source'

    # 1. RoostUI feature-subdirectory organization: no loose .swift files at Sources/RoostUI/*.swift.
    ui_root = root / 'Packages/RoostKit/Sources/RoostUI'
    if ui_root.is_dir():
        loose_ui = sorted(p.name for p in ui_root.glob('*.swift'))
        assert not loose_ui, f'RoostUI: loose top-level Swift files belong in feature subdirectories: {loose_ui}'

    # 2. Package.swift manifest == direct imports, layered allowlist, and framework ownership.
    pkg_file = root / 'Packages/RoostKit/Package.swift'
    targets = parse_package_targets(pkg_file.read_text())
    known_roost_modules = set(targets.keys())
    for name, info in sorted(targets.items()):
        target_dir = root / 'Packages/RoostKit' / info['path']
        imports = direct_imports(target_dir)
        actual_roost = (imports & known_roost_modules) - {name}
        declared_roost = info['dependencies'] & known_roost_modules
        undeclared = sorted(actual_roost - declared_roost)
        unused = sorted(declared_roost - actual_roost)
        assert not undeclared, f'{name}: undeclared direct Roost imports: {undeclared}'
        assert not unused, f'{name}: unused Package.swift dependencies: {unused}'
        if info['kind'] != 'testTarget' and name not in NON_PRODUCTION_TARGETS:
            assert name in ALLOWED_TARGET_DEPENDENCIES, (
                f'{name}: unregistered production target ({info["kind"]}) missing from ALLOWED_TARGET_DEPENDENCIES'
            )
            disallowed = sorted(declared_roost - ALLOWED_TARGET_DEPENDENCIES[name])
            assert not disallowed, (
                f'{name}: forbidden layered dependency edge(s): {disallowed} '
                f'(allowed: {sorted(ALLOWED_TARGET_DEPENDENCIES[name])})'
            )
        if info['kind'] != 'testTarget' and name != 'RoostTestSupport':
            for framework, allowed_targets in FRAMEWORK_OWNERS.items():
                if framework in imports:
                    assert name in allowed_targets, \
                        f'{name}: forbidden Apple framework import {framework} (allowed: {sorted(allowed_targets)})'

    # 3. App extension closure: only declared lightweight modules allowed.
    for ext_name, allowed in ALLOWED_EXTENSION_ROOST_IMPORTS.items():
        ext_dir = root / ext_name
        if not ext_dir.is_dir():
            continue
        ext_roost = {m for m in direct_imports(ext_dir) if m.startswith('Roost')}
        forbidden = sorted(ext_roost - allowed)
        assert not forbidden, f'{ext_name}: forbidden Roost imports in extension: {forbidden}'

    # 3b. Persistent UserDefaults / AppStorage hygiene across production, synthetic, and test targets.
    check_preference_persistence_boundaries(root)

    # 4. Monotonic architecture budget ratchet (complete key parity + optional trusted baseline).
    metrics = measure_architecture_metrics(root)
    if check_budget:
        budget_path = root / 'scripts/architecture-budget.json'
        ceilings = json.loads(budget_path.read_text())['ceilings']
        missing_keys = sorted(set(metrics.keys()) - set(ceilings.keys()))
        extra_keys = sorted(set(ceilings.keys()) - set(metrics.keys()))
        assert not missing_keys and not extra_keys, (
            f'architecture budget keys out of sync: missing={missing_keys} extra={extra_keys}'
        )
        if baseline_ceilings is not None:
            dropped_keys = sorted(set(baseline_ceilings.keys()) - set(ceilings.keys()))
            assert not dropped_keys, (
                f'architecture budget dropped baseline key(s): {dropped_keys}'
            )
            for key, base_ceiling in sorted(baseline_ceilings.items()):
                current_ceiling = ceilings[key]
                assert current_ceiling <= base_ceiling, (
                    f'architecture budget ceiling regressed for {key}: '
                    f'current {current_ceiling} > baseline {base_ceiling}'
                )
        for key, ceiling in ceilings.items():
            actual = metrics[key]
            assert actual <= ceiling, \
                f'architecture budget exceeded for {key}: actual {actual} > ceiling {ceiling}'
    return metrics


def load_baseline_ceilings(root: Path, git_ref: str) -> dict[str, int]:
    raw = subprocess.check_output(
        ['git', 'show', f'{git_ref}:scripts/architecture-budget.json'],
        cwd=root,
        text=True,
    )
    return json.loads(raw)['ceilings']


def main():
    parser = argparse.ArgumentParser(description='Check Roost source boundaries and budgets.')
    parser.add_argument(
        '--baseline',
        default=None,
        help='Optional git ref whose scripts/architecture-budget.json ceilings cannot be loosened.',
    )
    args = parser.parse_args()
    root = Path.cwd()
    docs = docs_root(root)
    baseline = load_baseline_ceilings(root, args.baseline) if args.baseline else None
    metrics = check_repository(root, docs=docs, check_budget=True, baseline_ceilings=baseline)
    print(
        'PASS: source boundaries, manifest/import parity, layered allowlist, framework ownership, extension closure & budget '
        f'(ui->live={metrics["ui_imports_live"]}, ui->protocol={metrics["ui_imports_protocol"]}, '
        f'bare_ep={metrics["bare_endpoint_ids"]}, cfg_slots={metrics["config_override_slots"]}, '
        f'escape_hatches={metrics["unchecked_sendable"] + metrics["nonisolated_unsafe"] + metrics["force_cast_as_bang"]})'
    )


if __name__ == '__main__':
    main()

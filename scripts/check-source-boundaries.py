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

IMPORT_DETAIL_RE = re.compile(
    r'^\s*'
    r'(?P<attrs>(?:@(?:testable|preconcurrency|_exported|_implementationOnly)\s+)*)'
    r'(?:(?P<access>public|internal|private|fileprivate|package)\s+)?'
    r'import\s+'
    r'(?:(?:typealias|struct|class|enum|protocol|let|var|func|actor)\s+)?'
    r'(?P<module>[A-Za-z_][A-Za-z0-9_]*)',
    re.MULTILINE,
)

# Default-deny registry of approved external SwiftPM packages, pinned to exact versions.
ALLOWED_EXTERNAL_PACKAGES = {
    'GRDB.swift': {
        'identity': 'grdb.swift',
        'url': 'https://github.com/groue/GRDB.swift.git',
        'exact': '7.12.1',
        'products': {'GRDB'},
        'notice_markers': ('GRDB.swift', 'MIT'),
    },
}

# Default-deny ownership map for external SwiftPM products/modules (test targets included).
THIRD_PARTY_OWNERS = {
    'GRDB': {'RoostPersistence'},
}

# Explicit allowlist of Apple SDK / standard modules allowed in production targets.
ALLOWED_APPLE_MODULES = {
    'AVFoundation', 'AVKit', 'AppIntents', 'AppKit', 'AudioToolbox', 'Combine',
    'CoreGraphics', 'CoreImage', 'CoreMedia', 'CoreTransferable', 'CryptoKit', 'Darwin',
    'Dispatch', 'Foundation', 'ImageIO', 'LocalAuthentication', 'MetricKit',
    'NaturalLanguage', 'Network', 'OSLog', 'Observation', 'Photos', 'PhotosUI',
    'QuartzCore', 'SafariServices', 'Security', 'SwiftData', 'SwiftUI', 'Symbols', 'Translation',
    'Synchronization', 'UIKit', 'UniformTypeIdentifiers', 'Vision', 'WebKit', 'os',
}

ALLOWED_TEST_ONLY_APPLE_MODULES = {'Testing', 'XCTest'}

PACKAGE_RESOLVED_PATHS = (
    'Packages/RoostKit/Package.resolved',
    'Roost.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved',
)
OPTIONAL_WORKSPACE_RESOLVED_PATH = 'Roost.xcworkspace/xcshareddata/swiftpm/Package.resolved'

FORBIDDEN_VALIDATION_FLAGS = ('-skipMacroValidation', '-skipPackagePluginValidation')
FORBIDDEN_PRODUCTION_MACRO_TOKENS = ('swift-syntax', 'SwiftSyntax')

# Apple framework ownership boundaries across RoostKit source targets.
FRAMEWORK_OWNERS = {
    'SwiftData': {'RoostPersistence'},
    'Translation': {'RoostLive'},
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
    # Mirrors the shown appearance so a launch's first frame is drawn in it.
    'Packages/RoostKit/Sources/RoostComposition/LaunchAppearance.swift',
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


def _extract_package_init_args(package_swift_text: str) -> list[str]:
    clean = _strip_swift_comments(package_swift_text)
    pkg_match = re.search(r'\bPackage\s*\(', clean)
    assert pkg_match, 'Package.swift: missing Package(...) initializer'
    pkg_body, _ = _extract_balanced(clean, pkg_match.end() - 1, '(', ')')
    return _split_top_level_args(pkg_body)


def _extract_array_arg(pkg_args: list[str], label: str, *, required: bool) -> list[str]:
    arg = next((item for item in pkg_args if re.match(rf'^{label}\s*:', item)), None)
    if arg is None:
        assert not required, f'Package.swift: missing top-level {label}: [...] argument'
        return []
    rhs = re.sub(rf'^{label}\s*:', '', arg, count=1).strip()
    assert rhs.startswith('['), (
        f'Package.swift: {label} argument must be a single array literal [...], got {rhs[:60]!r}'
    )
    body, end_idx = _extract_balanced(rhs, 0, '[', ']')
    trailing = rhs[end_idx:].strip()
    assert trailing == '', (
        f'Package.swift: unsupported trailing expression after {label} array literal: {trailing[:60]!r}'
    )
    return [elem for elem in _split_top_level_args(body) if elem]


def parse_package_dependencies(package_swift_text: str) -> dict[str, dict[str, str]]:
    """Parse and strictly validate top-level Package(..., dependencies: [...])."""
    pkg_args = _extract_package_init_args(package_swift_text)
    elements = _extract_array_arg(pkg_args, 'dependencies', required=False)
    deps: dict[str, dict[str, str]] = {}
    for elem in elements:
        match = re.match(r'^\.package\s*\(', elem)
        assert match, f'Package.swift: unsupported package dependency declaration {elem[:80]!r}'
        body, end_idx = _extract_balanced(elem, match.end() - 1, '(', ')')
        assert elem[end_idx:].strip() == '', (
            f'Package.swift: unexpected trailing tokens in .package(...): {elem[:80]!r}'
        )
        args = _split_top_level_args(body)
        kv: dict[str, str] = {}
        for arg in args:
            pair = re.match(r'^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+)$', arg, re.DOTALL)
            assert pair, f'Package.swift: unsupported .package argument {arg[:60]!r}'
            kv[pair.group(1)] = pair.group(2).strip()
        assert set(kv.keys()) == {'url', 'exact'}, (
            f'Package.swift: external package must pin exact version via (url:, exact:), '
            f'got keys {sorted(kv.keys())} in {elem[:80]!r}'
        )
        url_match = re.match(r'^"([^"]+)"$', kv['url'])
        exact_match = re.match(r'^"([^"]+)"$', kv['exact'])
        assert url_match and exact_match, (
            f'Package.swift: .package(url:, exact:) must use string literals in {elem[:80]!r}'
        )
        url = url_match.group(1)
        exact = exact_match.group(1)
        assert not any(tok in url.lower() for tok in ('swift-syntax',)), (
            f'Package.swift: forbidden macro package {url!r}'
        )
        matched_name = next(
            (name for name, spec in ALLOWED_EXTERNAL_PACKAGES.items() if spec['url'] == url),
            None,
        )
        assert matched_name is not None, (
            f'Package.swift: unregistered external package URL {url!r} '
            f'(allowed: {sorted(s["url"] for s in ALLOWED_EXTERNAL_PACKAGES.values())})'
        )
        expected_exact = ALLOWED_EXTERNAL_PACKAGES[matched_name]['exact']
        assert exact == expected_exact, (
            f'Package.swift: external package {matched_name!r} version {exact!r} != allowed {expected_exact!r}'
        )
        assert matched_name not in deps, f'Package.swift: duplicate external package {matched_name!r}'
        deps[matched_name] = {'url': url, 'exact': exact}
    return deps


def parse_package_products(package_swift_text: str) -> dict[str, set[str]]:
    """Parse library product name -> direct target names from Package.swift."""
    pkg_args = _extract_package_init_args(package_swift_text)
    elements = _extract_array_arg(pkg_args, 'products', required=False)
    products: dict[str, set[str]] = {}
    for elem in elements:
        match = re.match(r'^\.library\s*\(', elem)
        if not match:
            continue
        body, end_idx = _extract_balanced(elem, match.end() - 1, '(', ')')
        assert elem[end_idx:].strip() == '', (
            f'Package.swift: unexpected trailing tokens in .library(...): {elem[:80]!r}'
        )
        args = _split_top_level_args(body)
        name_arg = next((a for a in args if re.match(r'^name\s*:', a)), None)
        name_match = re.match(r'^name\s*:\s*"([^"]+)"$', name_arg) if name_arg else None
        targets_arg = next((a for a in args if re.match(r'^targets\s*:', a)), None)
        if not name_match or not targets_arg:
            continue
        rhs = re.sub(r'^targets\s*:', '', targets_arg, count=1).strip()
        assert rhs.startswith('['), f'Package.swift: product targets must be an array literal: {rhs[:60]!r}'
        inner, _ = _extract_balanced(rhs, 0, '[', ']')
        tset = set()
        for item in _split_top_level_args(inner):
            lit = re.match(r'^"([^"]+)"$', item)
            if lit:
                tset.add(lit.group(1))
        products[name_match.group(1)] = tset
    return products


def _extract_package_target_elements(package_swift_text: str) -> list[str]:
    """Extract ONLY the direct elements of the Package(..., targets: [ ... ]) array."""
    pkg_args = _extract_package_init_args(package_swift_text)
    return _extract_array_arg(pkg_args, 'targets', required=True)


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
        plugins_arg = next((arg for arg in top_args if re.match(r'^plugins\s*:', arg)), None)
        assert plugins_arg is None, (
            f'Package.swift: build plugins are forbidden on target {name!r}'
        )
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
        external_deps: dict[str, str] = {}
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
                    inner, end_dep = _extract_balanced(dep_elem, explicit.end() - 1, '(', ')')
                    assert dep_elem[end_dep:].strip() == '', (
                        f'Package.swift: unexpected trailing tokens in dependency {dep_elem[:60]!r} for {name!r}'
                    )
                    dep_top = _split_top_level_args(inner)
                    dep_name_arg = next(
                        (a for a in dep_top if re.match(r'^name\s*:', a)), None
                    )
                    dep_name_match = (
                        re.match(r'^name\s*:\s*"([^"]+)"$', dep_name_arg)
                        if dep_name_arg
                        else None
                    )
                    assert dep_name_match, (
                        f'Package.swift: target dependency for {name!r} must use literal name: {dep_elem[:60]!r}'
                    )
                    deps.add(dep_name_match.group(1))
                    continue
                product = re.match(r'^\.product\s*\(', dep_elem)
                if product:
                    inner, end_dep = _extract_balanced(dep_elem, product.end() - 1, '(', ')')
                    assert dep_elem[end_dep:].strip() == '', (
                        f'Package.swift: unexpected trailing tokens in .product(...) {dep_elem[:60]!r} for {name!r}'
                    )
                    dep_top = _split_top_level_args(inner)
                    kv: dict[str, str] = {}
                    for a in dep_top:
                        pair = re.match(r'^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+)$', a, re.DOTALL)
                        assert pair, f'Package.swift: unsupported .product arg {a[:60]!r} for {name!r}'
                        kv[pair.group(1)] = pair.group(2).strip()
                    assert set(kv.keys()) <= {'name', 'package'} and {'name', 'package'} <= set(kv.keys()), (
                        f'Package.swift: .product for {name!r} must specify (name:, package:) only: {dep_elem[:80]!r}'
                    )
                    prod_name_m = re.match(r'^"([^"]+)"$', kv['name'])
                    prod_pkg_m = re.match(r'^"([^"]+)"$', kv['package'])
                    assert prod_name_m and prod_pkg_m, (
                        f'Package.swift: .product(name:, package:) for {name!r} must use string literals'
                    )
                    prod_name = prod_name_m.group(1)
                    prod_pkg = prod_pkg_m.group(1)
                    assert prod_name not in external_deps, (
                        f'Package.swift: duplicate external product {prod_name!r} in {name!r}'
                    )
                    external_deps[prod_name] = prod_pkg
                    continue
                raise AssertionError(
                    f'Package.swift: unrecognized dependency syntax for {name!r}: {dep_elem[:80]!r}'
                )
        targets[name] = {
            'kind': kind,
            'path': rel_path,
            'dependencies': deps,
            'external_dependencies': external_deps,
        }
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
        'preconcurrency_imports': sum(
            len(re.findall(r'@preconcurrency\b', _strip_swift_comments(f.read_text())))
            for f in prod_files
        ),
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


def _normalized_resolved_pins(path: Path) -> list[dict]:
    data = json.loads(path.read_text(encoding='utf-8'))
    assert isinstance(data, dict) and isinstance(data.get('pins'), list), (
        f'{path}: invalid Package.resolved structure'
    )
    pins = []
    for pin in data['pins']:
        assert isinstance(pin, dict), f'{path}: invalid pin entry in Package.resolved'
        state = pin.get('state', {})
        pins.append({
            'identity': pin.get('identity'),
            'kind': pin.get('kind'),
            'location': pin.get('location'),
            'state': {k: state[k] for k in sorted(state)} if isinstance(state, dict) else state,
        })
    return sorted(pins, key=lambda p: (str(p['identity']), str(p['location'])))


def check_lockfiles_and_notice(root: Path, external_packages: dict[str, dict[str, str]]) -> None:
    all_resolved_paths = (*PACKAGE_RESOLVED_PATHS, OPTIONAL_WORKSPACE_RESOLVED_PATH)
    if not external_packages:
        existing = [rel for rel in all_resolved_paths if (root / rel).is_file()]
        assert not existing, (
            f'Package.resolved must not exist when Package.swift has no external dependencies: {existing}'
        )
        return
    required_files = [(rel, root / rel) for rel in PACKAGE_RESOLVED_PATHS]
    missing = [rel for rel, p in required_files if not p.is_file()]
    assert not missing, (
        f'Missing Package.resolved lockfile(s) for external dependencies: {missing}'
    )
    checked_files = list(required_files)
    opt_path = root / OPTIONAL_WORKSPACE_RESOLVED_PATH
    if opt_path.is_file():
        checked_files.append((OPTIONAL_WORKSPACE_RESOLVED_PATH, opt_path))
    pin_lists = {rel: _normalized_resolved_pins(p) for rel, p in checked_files}
    reference_rel = PACKAGE_RESOLVED_PATHS[0]
    reference_pins = pin_lists[reference_rel]
    for rel, pins in pin_lists.items():
        assert pins == reference_pins, (
            f'{rel}: Package.resolved pins differ from {reference_rel}'
        )
    expected_by_identity = {
        ALLOWED_EXTERNAL_PACKAGES[name]['identity']: ALLOWED_EXTERNAL_PACKAGES[name]
        for name in external_packages
    }
    actual_identities = set()
    for pin in reference_pins:
        ident = str(pin['identity'] or '').lower()
        assert ident in expected_by_identity, (
            f'{reference_rel}: unapproved pin identity {ident!r} '
            f'(allowed: {sorted(expected_by_identity)})'
        )
        spec = expected_by_identity[ident]
        assert pin['location'] == spec['url'], (
            f'{reference_rel}: pin {ident!r} location {pin["location"]!r} != {spec["url"]!r}'
        )
        state = pin['state']
        assert isinstance(state, dict) and state.get('version') == spec['exact'] and state.get('revision'), (
            f'{reference_rel}: pin {ident!r} must pin exact version {spec["exact"]!r} with a revision'
        )
        assert 'branch' not in state, f'{reference_rel}: pin {ident!r} must not track a branch'
        actual_identities.add(ident)
    assert actual_identities == set(expected_by_identity.keys()), (
        f'{reference_rel}: pins do not cover all declared external packages '
        f'(missing: {sorted(set(expected_by_identity) - actual_identities)})'
    )
    notice_path = root / 'NOTICE'
    assert notice_path.is_file(), 'NOTICE file is required when external dependencies are declared'
    notice_text = notice_path.read_text(encoding='utf-8')
    for name in sorted(external_packages):
        for marker in ALLOWED_EXTERNAL_PACKAGES[name]['notice_markers']:
            assert marker in notice_text, (
                f'NOTICE: missing required license entry {marker!r} for external package {name!r}'
            )


def check_script_validation_flags(root: Path) -> None:
    scan_dirs = [root / 'scripts', root / '.github/workflows']
    for directory in scan_dirs:
        if not directory.is_dir():
            continue
        for path in sorted(directory.rglob('*')):
            if not path.is_file() or path.suffix not in {'.py', '.sh', '.yml', '.yaml'}:
                continue
            rel = path.relative_to(root).as_posix()
            if rel == 'scripts/check-source-boundaries.py' or rel.startswith('scripts/tests/'):
                continue
            text = path.read_text(encoding='utf-8', errors='replace')
            for flag in FORBIDDEN_VALIDATION_FLAGS:
                assert flag not in text, f'{rel}: forbidden flag {flag}'


def _check_third_party_import_visibility(path: Path, rel: str, third_party_modules: set[str]) -> None:
    code = _strip_swift_comments(path.read_text(encoding='utf-8'))
    for match in IMPORT_DETAIL_RE.finditer(code):
        mod = match.group('module')
        if mod not in third_party_modules:
            continue
        attrs = match.group('attrs') or ''
        access = match.group('access') or ''
        assert '@_exported' not in attrs, (
            f'{rel}: @_exported import of third-party module {mod!r} is forbidden'
        )
        assert access not in {'public', 'package'}, (
            f'{rel}: {access} import of third-party module {mod!r} is forbidden; use internal or narrower'
        )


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


# Motion and haptics (decision D34): two shared motion tokens and one haptic vocabulary.
MOTION_TOKEN_FILE = 'Packages/RoostKit/Sources/RoostUI/Shared/ReadingStyle.swift'
HAPTIC_VOCABULARY_FILE = 'Packages/RoostKit/Sources/RoostUI/Shared/ReadingHaptics.swift'
_ANIMATION_CURVES = (
    r'(?:default|easeIn|easeOut|easeInOut|linear|spring|interpolatingSpring|interactiveSpring'
    r'|smooth|snappy|bouncy|timingCurve)\b'
)
MOTION_RULES = (
    (
        re.compile(
            r'\bUIView\s*\.\s*(?:animate|transition|animateKeyframes)\s*\(\s*'
            r'(?:withDuration|with|springDuration|from)\s*:'
        ),
        'a bare UIKit duration; use UIView.animate(ReadingStyle.motion/fade/press) '
        'or UIView.crossfadeNextDraw()',
    ),
    (re.compile(r'\busingSpringWithDamping\b'), 'a bare UIKit spring; use UIView.animate(ReadingStyle.motion)'),
    (re.compile(r'\bUIViewPropertyAnimator\s*\(\s*duration\s*:'), 'a bare UIKit duration; use ReadingStyle'),
    (re.compile(r'\.duration\s*=\s*\d'), 'a bare Core Animation duration; use ReadingStyle.fadeDuration'),
    (
        re.compile(r'(?:\bwithAnimation|\.animation)\s*\(\s*(?:Animation\s*)?\.' + _ANIMATION_CURVES),
        'an animation outside ReadingStyle; use ReadingStyle.motion(reduced:), fade, press or scroll(reduced:)',
    ),
    (
        re.compile(r'\bwithAnimation\s*(?:\{|\(\s*\))'),
        'withAnimation with the system default; use ReadingStyle.motion(reduced:), fade, press or scroll(reduced:)',
    ),
    (
        re.compile(r'\bAnimation\s*\.\s*' + _ANIMATION_CURVES),
        'an animation outside ReadingStyle; use ReadingStyle.motion(reduced:), fade, press or scroll(reduced:)',
    ),
    (
        re.compile(r'(?:\bwithAnimation|\.animation)\s*\(\s*ReadingStyle\.motion\s*[,)]'),
        'ReadingStyle.motion without Reduce Motion; use ReadingStyle.motion(reduced:)',
    ),
    (re.compile(r'\.animation\s*\(\s*nil\b'), '.animation(nil); leave a change unanimated by not animating it'),
    (
        re.compile(r'\breduce\w*\s*\?\s*(?:nil|\.identity)\b'),
        'Reduce Motion switching an animation off; use ReadingStyle.motion(reduced:) '
        '(a fade is kept) or ReadingStyle.scroll(reduced:)',
    ),
)
HAPTIC_RULES = (
    (re.compile(r'\.sensoryFeedback\s*\('), 'a haptic outside ReadingHaptic; use readingHaptic(_:trigger:) or ReadingHaptic.play'),
    (re.compile(r'\b\w*FeedbackGenerator\s*\('), 'a haptic outside ReadingHaptic; use ReadingHapticGenerator'),
)


def check_motion_and_haptics(root: Path) -> None:
    """Production code animates only with ReadingStyle's tokens and taps only through ReadingHaptic."""
    source_dirs = [
        root / 'Packages/RoostKit/Sources',
        root / 'Roost',
        root / 'RoostShareExtension',
        root / 'RoostActionExtension',
    ]
    for directory in source_dirs:
        if not directory.is_dir():
            continue
        for path in sorted(directory.rglob('*.swift')):
            rel = path.relative_to(root).as_posix()
            code = _strip_swift_comments(path.read_text())
            if rel != MOTION_TOKEN_FILE:
                for pattern, reason in MOTION_RULES:
                    match = pattern.search(code)
                    assert not match, (
                        f'{rel}: {reason} (D34): {match.group(0)!r}' if match else ''
                    )
            if rel != HAPTIC_VOCABULARY_FILE:
                for pattern, reason in HAPTIC_RULES:
                    match = pattern.search(code)
                    assert not match, (
                        f'{rel}: {reason} (D34): {match.group(0)!r}' if match else ''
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

    # 2. Package.swift manifest == direct imports, layered allowlist, external dependency policy,
    #    and framework ownership.
    pkg_file = root / 'Packages/RoostKit/Package.swift'
    pkg_text = pkg_file.read_text()
    external_packages = parse_package_dependencies(pkg_text)
    products = parse_package_products(pkg_text)
    targets = parse_package_targets(pkg_text)
    known_roost_modules = set(targets.keys())
    known_third_party = set(THIRD_PARTY_OWNERS.keys())
    for name, info in sorted(targets.items()):
        target_dir = root / 'Packages/RoostKit' / info['path']
        imports = direct_imports(target_dir)
        actual_roost = (imports & known_roost_modules) - {name}
        declared_roost = info['dependencies'] & known_roost_modules
        undeclared = sorted(actual_roost - declared_roost)
        unused = sorted(declared_roost - actual_roost)
        assert not undeclared, f'{name}: undeclared direct Roost imports: {undeclared}'
        assert not unused, f'{name}: unused Package.swift dependencies: {unused}'
        unknown_string_deps = sorted(info['dependencies'] - known_roost_modules)
        assert not unknown_string_deps, (
            f'{name}: unknown string/target dependency (external products must use .product): {unknown_string_deps}'
        )
        # Validate declared external .product(name:package:) dependencies against default-deny policy.
        for prod_name, prod_pkg in sorted(info['external_dependencies'].items()):
            assert prod_pkg in external_packages, (
                f'{name}: .product({prod_name!r}, package: {prod_pkg!r}) references undeclared package'
            )
            assert prod_name in ALLOWED_EXTERNAL_PACKAGES[prod_pkg]['products'], (
                f'{name}: forbidden external product {prod_name!r} from {prod_pkg!r}'
            )
            assert prod_name in THIRD_PARTY_OWNERS and name in THIRD_PARTY_OWNERS[prod_name], (
                f'{name}: forbidden external product {prod_name!r} '
                f'(allowed targets: {sorted(THIRD_PARTY_OWNERS.get(prod_name, set()))})'
            )
        declared_external = set(info['external_dependencies'].keys())
        unused_external = sorted(declared_external - imports)
        assert not unused_external, f'{name}: unused external .product dependencies: {unused_external}'
        allowed_apple = (
            ALLOWED_APPLE_MODULES | ALLOWED_TEST_ONLY_APPLE_MODULES
            if info['kind'] == 'testTarget' else ALLOWED_APPLE_MODULES
        )
        if info['kind'] != 'testTarget' and name != 'RoostTestSupport':
            for framework, allowed_targets in FRAMEWORK_OWNERS.items():
                if framework in imports:
                    assert name in allowed_targets, \
                        f'{name}: forbidden Apple framework import {framework} (allowed: {sorted(allowed_targets)})'
        for mod in sorted(imports):
            if mod in known_roost_modules or mod in allowed_apple:
                continue
            if mod in known_third_party:
                assert name in THIRD_PARTY_OWNERS[mod], (
                    f'{name}: forbidden third-party import {mod!r} '
                    f'(allowed targets: {sorted(THIRD_PARTY_OWNERS[mod])})'
                )
                assert mod in declared_external, (
                    f'{name}: undeclared direct third-party import {mod!r}'
                )
            else:
                raise AssertionError(
                    f'{name}: unregistered external/non-Apple import {mod!r}'
                )
        if target_dir.is_dir():
            for swift_file in sorted(target_dir.rglob('*.swift')):
                _check_third_party_import_visibility(
                    swift_file, swift_file.relative_to(root).as_posix(), known_third_party
                )
        if info['kind'] != 'testTarget' and name not in NON_PRODUCTION_TARGETS:
            assert name in ALLOWED_TARGET_DEPENDENCIES, (
                f'{name}: unregistered production target ({info["kind"]}) missing from ALLOWED_TARGET_DEPENDENCIES'
            )
            assert info['kind'] not in {'macro', 'plugin', 'binaryTarget'}, (
                f'Package.swift: forbidden target kind .{info["kind"]}(...) for {name!r}'
            )
            disallowed = sorted(declared_roost - ALLOWED_TARGET_DEPENDENCIES[name])
            assert not disallowed, (
                f'{name}: forbidden layered dependency edge(s): {disallowed} '
                f'(allowed: {sorted(ALLOWED_TARGET_DEPENDENCIES[name])})'
            )

    # Check Roost app shell direct imports (must not import third-party modules directly).
    roost_app_dir = root / 'Roost'
    if roost_app_dir.is_dir():
        for swift_file in sorted(roost_app_dir.rglob('*.swift')):
            _check_third_party_import_visibility(
                swift_file, swift_file.relative_to(root).as_posix(), known_third_party
            )
        for mod in sorted(direct_imports(roost_app_dir)):
            if mod.startswith('Roost') or mod in ALLOWED_APPLE_MODULES:
                continue
            raise AssertionError(f'Roost: forbidden third-party import {mod!r}')

    # 3. App extension closure: direct imports AND full transitive dependency closure.
    for ext_name, allowed in ALLOWED_EXTENSION_ROOST_IMPORTS.items():
        ext_dir = root / ext_name
        if ext_dir.is_dir():
            ext_imports = direct_imports(ext_dir)
            ext_roost = {m for m in ext_imports if m.startswith('Roost')}
            forbidden_roost = sorted(ext_roost - allowed)
            assert not forbidden_roost, f'{ext_name}: forbidden Roost imports in extension: {forbidden_roost}'
            forbidden_other = sorted(
                m for m in ext_imports if not m.startswith('Roost') and m not in ALLOWED_APPLE_MODULES
            )
            assert not forbidden_other, (
                f'{ext_name}: forbidden non-Apple imports in extension: {forbidden_other}'
            )
        # Compute full transitive target closure from the extension's linked library products.
        frontier: list[str] = []
        for prod in sorted(allowed):
            if prod in products:
                frontier.extend(sorted(products[prod]))
            elif prod in targets:
                frontier.append(prod)
        visited: set[str] = set()
        while frontier:
            current = frontier.pop()
            if current in visited or current not in targets:
                continue
            visited.add(current)
            ext_deps = targets[current]['external_dependencies']
            assert not ext_deps, (
                f'{ext_name}: transitive dependency {current!r} links forbidden external product(s): '
                f'{sorted(ext_deps.keys())}'
            )
            frontier.extend(targets[current]['dependencies'] - visited)

    check_lockfiles_and_notice(root, external_packages)
    check_script_validation_flags(root)

    # 3b. Persistent UserDefaults / AppStorage hygiene across production, synthetic, and test targets.
    check_preference_persistence_boundaries(root)
    check_motion_and_haptics(root)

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

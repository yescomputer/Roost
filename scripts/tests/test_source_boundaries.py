import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    'check_source_boundaries', ROOT / 'scripts/check-source-boundaries.py'
)
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


def write_minimal_repo(base: Path, *, package_swift: str, sources: dict[str, str], budget: dict[str, int]):
    (base / 'Contracts').mkdir(parents=True, exist_ok=True)
    (base / 'Contracts/reviewed.json').write_text(json.dumps({'endpoints': []}))
    (base / 'scripts').mkdir(parents=True, exist_ok=True)
    (base / 'scripts/architecture-budget.json').write_text(
        json.dumps({'schemaVersion': 2, 'ceilings': budget})
    )
    pkg = base / 'Packages/RoostKit'
    pkg.mkdir(parents=True, exist_ok=True)
    (pkg / 'Package.swift').write_text(package_swift)
    for rel, content in sources.items():
        target = base / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content)


DEFAULT_BUDGET = {
    'ui_imports_live': 0,
    'ui_imports_protocol': 0,
    'ui_imports_persistence': 0,
    'ui_imports_networking': 0,
    'ui_imports_contracts': 0,
    'ui_imports_credentials': 0,
    'ui_task_detached': 0,
    'unchecked_sendable': 0,
    'nonisolated_unsafe': 0,
    'force_cast_as_bang': 0,
    'preconcurrency_imports': 0,
    'max_file_lines_ui': 50,
    'max_file_lines_live': 50,
    'max_file_lines_test': 50,
    'bare_endpoint_ids': 0,
    'config_override_slots': 0,
    'ui_mutable_owners': 0,
    'ui_activate_funcs': 0,
    'ui_env_entries': 0,
    'debug_blocks': 0,
}

BASE_PACKAGE = '''
let package = Package(
  name: "RoostKit",
  targets: [
    .target(name: "RoostIdentity", dependencies: []),
    .target(name: "RoostDomain", dependencies: ["RoostIdentity"]),
    .target(name: "RoostUI", dependencies: ["RoostDomain"]),
  ]
)
'''


class SourceBoundariesTests(unittest.TestCase):
    def test_valid_minimal_repository_passes(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(
                base,
                package_swift=BASE_PACKAGE,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\nimport SwiftUI\n',
                    'RoostActionExtension/Ext.swift': 'import RoostLinks\n',
                },
                budget=DEFAULT_BUDGET,
            )
            MOD.check_repository(base)

    def test_undeclared_direct_import_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(
                base,
                package_swift=BASE_PACKAGE,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\nimport RoostIdentity\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'undeclared direct Roost imports'):
                MOD.check_repository(base)

    def test_attributed_and_scoped_imports_are_detected(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(
                base,
                package_swift=BASE_PACKAGE,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': (
                        '@_exported import RoostIdentity\n'
                        '@preconcurrency import struct UIKit.UIImage\n'
                    ),
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'forbidden Apple framework import UIKit'):
                MOD.check_repository(base)

    def test_unused_declared_dependency_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(
                base,
                package_swift=BASE_PACKAGE,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'unused Package.swift dependencies'):
                MOD.check_repository(base)

    def test_forbidden_layered_dependency_edge_fails(self):
        bad_package = '''
let package = Package(
  name: "RoostKit",
  targets: [
    .target(name: "RoostIdentity", dependencies: ["RoostDomain"]),
    .target(name: "RoostDomain", dependencies: []),
  ]
)
'''
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(
                base,
                package_swift=bad_package,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import RoostDomain\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import Foundation\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'forbidden layered dependency edge'):
                MOD.check_repository(base)

    def test_forbidden_framework_import_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(
                base,
                package_swift=BASE_PACKAGE,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\nimport SwiftData\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'forbidden Apple framework import SwiftData'):
                MOD.check_repository(base)

    def test_action_extension_rejects_roost_share_and_credentials(self):
        for bad_import in ('RoostShare', 'RoostCredentials'):
            with self.subTest(bad_import=bad_import), tempfile.TemporaryDirectory() as td:
                base = Path(td)
                write_minimal_repo(
                    base,
                    package_swift=BASE_PACKAGE,
                    sources={
                        'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                        'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                        'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                        'RoostActionExtension/Ext.swift': f'import {bad_import}\n',
                    },
                    budget=DEFAULT_BUDGET,
                )
                with self.assertRaisesRegex(AssertionError, 'forbidden Roost imports in extension'):
                    MOD.check_repository(base)

    def test_loose_roost_ui_file_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(
                base,
                package_swift=BASE_PACKAGE,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Loose.swift': 'import RoostDomain\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'loose top-level Swift files'):
                MOD.check_repository(base)

    def test_production_isolated_for_testing_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(
                base,
                package_swift=BASE_PACKAGE,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'let x = isolatedForTesting\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'isolatedForTesting is forbidden'):
                MOD.check_repository(base)

    def test_budget_ratchet_rejects_escape_hatch_regression_and_missing_keys(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(
                base,
                package_swift=BASE_PACKAGE,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'struct Box: @unchecked Sendable {}\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'architecture budget exceeded for unchecked_sendable'):
                MOD.check_repository(base)

        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            incomplete = dict(DEFAULT_BUDGET)
            incomplete.pop('bare_endpoint_ids')
            write_minimal_repo(
                base,
                package_swift=BASE_PACKAGE,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                },
                budget=incomplete,
            )
            with self.assertRaisesRegex(AssertionError, 'architecture budget keys out of sync'):
                MOD.check_repository(base)

    def test_unregistered_production_target_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            pkg = BASE_PACKAGE.replace(
                '.target(name: "RoostUI", dependencies: ["RoostDomain"]),',
                '.target(name: "RoostUI", dependencies: ["RoostDomain"]),\n'
                '    .target(name: "RoostRogue", dependencies: ["RoostIdentity"]),',
            )
            write_minimal_repo(
                base,
                package_swift=pkg,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                    'Packages/RoostKit/Sources/RoostRogue/Rogue.swift': 'import RoostIdentity\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'unregistered production target'):
                MOD.check_repository(base)

    def test_budget_ceiling_creep_against_baseline_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            loosened = dict(DEFAULT_BUDGET)
            loosened['debug_blocks'] = DEFAULT_BUDGET['debug_blocks'] + 1
            write_minimal_repo(
                base,
                package_swift=BASE_PACKAGE,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': '#if DEBUG\nlet a = 1\n#endif\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                },
                budget=loosened,
            )
            # Without baseline, raising ceiling alongside code would pass; with trusted baseline it fails.
            with self.assertRaisesRegex(AssertionError, 'architecture budget ceiling regressed for debug_blocks'):
                MOD.check_repository(base, baseline_ceilings=DEFAULT_BUDGET)

            # Dropping a baseline key also fails.
            dropped_baseline = dict(DEFAULT_BUDGET)
            dropped_baseline['legacy_metric'] = 0
            with self.assertRaisesRegex(AssertionError, 'architecture budget dropped baseline key'):
                MOD.check_repository(base, baseline_ceilings=dropped_baseline)

    def test_unregistered_executable_and_macro_targets_fail(self):
        for decl, label in [
            ('.executableTarget(name: "RoostCLI", dependencies: ["RoostIdentity"])', 'executableTarget'),
            ('.macro(name: "RoostMacro", dependencies: ["RoostIdentity"])', 'macro'),
        ]:
            with self.subTest(kind=label), tempfile.TemporaryDirectory() as td:
                base = Path(td)
                pkg = BASE_PACKAGE.replace(
                    '.target(name: "RoostUI", dependencies: ["RoostDomain"]),',
                    f'.target(name: "RoostUI", dependencies: ["RoostDomain"]),\n    {decl},',
                )
                target_name = 'RoostCLI' if label == 'executableTarget' else 'RoostMacro'
                write_minimal_repo(
                    base,
                    package_swift=pkg,
                    sources={
                        'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                        'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                        'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                        f'Packages/RoostKit/Sources/{target_name}/Main.swift': 'import RoostIdentity\n',
                    },
                    budget=DEFAULT_BUDGET,
                )
                with self.assertRaisesRegex(AssertionError, 'unregistered production target'):
                    MOD.check_repository(base)

    def test_check_portable_resolves_and_forwards_baseline(self):
        portable_spec = importlib.util.spec_from_file_location(
            'check_portable', ROOT / 'scripts/check-portable.py'
        )
        portable = importlib.util.module_from_spec(portable_spec)
        portable_spec.loader.exec_module(portable)
        self.assertEqual(
            portable.resolve_budget_baseline(None, {'ROOST_BUDGET_BASELINE': 'budget-base'}),
            'budget-base',
        )
        self.assertEqual(
            portable.resolve_budget_baseline(None, {'GITHUB_BASE_REF': 'main'}),
            'origin/main',
        )
        self.assertEqual(
            portable.resolve_budget_baseline('HEAD~1', {'ROOST_BUDGET_BASELINE': 'budget-base'}),
            'HEAD~1',
        )
        checks = portable.build_checks(baseline='budget-base')
        boundary_cmds = [c for c in checks if 'scripts/check-source-boundaries.py' in c]
        self.assertEqual(len(boundary_cmds), 1)
        self.assertIn('--baseline', boundary_cmds[0])
        self.assertIn('budget-base', boundary_cmds[0])

    def test_non_literal_target_name_in_package_swift_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            pkg = BASE_PACKAGE.replace(
                '.target(name: "RoostUI", dependencies: ["RoostDomain"]),',
                '.target(name: "RoostUI", dependencies: ["RoostDomain"]),\n'
                '    .target(name: dynamicTargetName, dependencies: []),',
            )
            write_minimal_repo(
                base,
                package_swift=pkg,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'must use a top-level string literal name'):
                MOD.check_repository(base)

    def test_check_portable_resolves_push_event_before_and_fails_ci_without_baseline(self):
        portable_spec = importlib.util.spec_from_file_location(
            'check_portable', ROOT / 'scripts/check-portable.py'
        )
        portable = importlib.util.module_from_spec(portable_spec)
        portable_spec.loader.exec_module(portable)
        # Git hooks can export a worktree or index belonging to the invoking repository.
        fixture_env = {name: value for name, value in os.environ.items() if not name.startswith('GIT_')}
        fixture_env.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull)
        with tempfile.TemporaryDirectory() as td, patch.dict(os.environ, fixture_env, clear=True):
            repo = Path(td) / 'repository'
            budget = repo / 'scripts/architecture-budget.json'
            budget.parent.mkdir(parents=True)
            budget.write_text('{}')
            subprocess.run(['git', 'init', '-q', str(repo)], check=True)
            subprocess.run(['git', 'add', 'scripts/architecture-budget.json'], cwd=repo, check=True)
            subprocess.run(['git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                            'commit', '-qm', 'Initial budget'], cwd=repo, check=True)
            before = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, text=True).strip()
            event_file = Path(td) / 'event.json'
            event_file.write_text(json.dumps({'before': before}))
            resolved = portable.resolve_budget_baseline(
                None,
                {
                    'GITHUB_ACTIONS': 'true',
                    'GITHUB_EVENT_NAME': 'push',
                    'GITHUB_EVENT_PATH': str(event_file),
                },
                root=repo,
            )
            self.assertEqual(resolved, before)

            # Shallow / non-git CI directory without a resolvable baseline must fail explicitly.
            with self.assertRaisesRegex(RuntimeError, 'could not resolve trusted .*baseline'):
                portable.resolve_budget_baseline(
                    None,
                    {'GITHUB_ACTIONS': 'true', 'GITHUB_EVENT_NAME': 'workflow_dispatch'},
                    root=Path(td),
                )

            # CI push with an unreachable non-zero `before` must fail explicitly (never HEAD~1).
            bad_event = Path(td) / 'bad_event.json'
            bad_event.write_text(json.dumps({'before': 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef'}))
            with self.assertRaisesRegex(RuntimeError, 'is unreachable or missing'):
                portable.resolve_budget_baseline(
                    None,
                    {
                        'GITHUB_ACTIONS': 'true',
                        'GITHUB_EVENT_NAME': 'push',
                        'GITHUB_EVENT_PATH': str(bad_event),
                    },
                    root=repo,
                )

    def test_nested_product_name_and_duplicate_target_name_fail(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            pkg = BASE_PACKAGE.replace(
                '.target(name: "RoostUI", dependencies: ["RoostDomain"]),',
                '.target(name: "RoostUI", dependencies: ["RoostDomain"]),\n'
                '    .target(name: computedName, dependencies: [.product(name: "RoostDomain", package: "Pkg")]),',
            )
            write_minimal_repo(
                base,
                package_swift=pkg,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'must use a top-level string literal name'):
                MOD.check_repository(base)

        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            dup_pkg = BASE_PACKAGE.replace(
                '.target(name: "RoostUI", dependencies: ["RoostDomain"]),',
                '.target(name: "RoostUI", dependencies: ["RoostDomain"]),\n'
                '    .target(name: "RoostIdentity", dependencies: []),',
            )
            write_minimal_repo(
                base,
                package_swift=dup_pkg,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(AssertionError, 'duplicate target declaration'):
                MOD.check_repository(base)

        # R11 P2: Valid SwiftPM explicit `.target(name: "RoostIdentity")` dependency MUST pass.
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            explicit_dep_pkg = '''
let package = Package(
  name: "RoostKit",
  targets: [
    .target(name: "RoostIdentity", dependencies: []),
    .target(name: "RoostDomain", dependencies: [.target(name: "RoostIdentity")]),
    .target(name: "RoostUI", dependencies: [.byName(name: "RoostDomain")]),
  ]
)
'''
            write_minimal_repo(
                base,
                package_swift=explicit_dep_pkg,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                    'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                },
                budget=DEFAULT_BUDGET,
            )
            MOD.check_repository(base)

        # P2-8: Concatenated `targets: [...] + [...]` MUST be explicitly rejected (never silently dropped).
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            concat_pkg = '''
let package = Package(
  name: "RoostKit",
  targets: [
    .target(name: "RoostIdentity", dependencies: []),
  ] + [
    .target(name: "RoostDomain", dependencies: ["RoostIdentity"]),
  ]
)
'''
            write_minimal_repo(
                base,
                package_swift=concat_pkg,
                sources={
                    'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                },
                budget=DEFAULT_BUDGET,
            )
            with self.assertRaisesRegex(
                AssertionError, 'unsupported trailing expression after targets array literal'
            ):
                MOD.check_repository(base)

    def test_preference_persistence_boundaries_reject_dynamic_suites_and_standard_pollution(self):
        base_sources = {
            'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
            'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
            'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
        }
        cases = [
            (
                'Packages/RoostKit/Tests/RoostPlatformTests/LeakTests.swift',
                'let d = UserDefaults(suiteName: "yes.computer.roost.tests.\\(UUID().uuidString)")\n',
                r'UserDefaults\(suiteName:\) is forbidden',
            ),
            (
                'Packages/RoostKit/Tests/RoostPresentationTests/BareUUIDTests.swift',
                'let d = UserDefaults(suiteName: UUID().uuidString)!\n',
                r'UserDefaults\(suiteName:\) is forbidden',
            ),
            (
                'Packages/RoostKit/Tests/RoostPersistenceTests/PersistenceTests.swift',
                'let suite = "yes.computer.roost.tests.\\(UUID().uuidString)"\n'
                'let d = UserDefaults(suiteName: suite)\n',
                r'must use a fixed static string literal',
            ),
            (
                'Packages/RoostKit/Sources/RoostSynthetic/SyntheticWrites.swift',
                '#if DEBUG\nlet v = UserDefaults.standard.data(forKey: "k")\n#endif\n',
                r'UserDefaults\.standard is forbidden',
            ),
            (
                'RoostTests/AppStorageLeakTests.swift',
                'let stored = AppStorage(wrappedValue: false, "implicit-standard")\n',
                r'AppStorage in tests/synthetic code must specify an explicit store:',
            ),
            (
                'Packages/RoostKit/Tests/RoostPlatformTests/RemoveDomainTests.swift',
                'defaults.removePersistentDomain(forName: "suite")\n',
                r'removePersistentDomain leaves empty plist files',
            ),
        ]
        for rel, content, pattern in cases:
            with self.subTest(rel=rel), tempfile.TemporaryDirectory() as td:
                base = Path(td)
                write_minimal_repo(
                    base,
                    package_swift=BASE_PACKAGE,
                    sources={**base_sources, rel: content},
                    budget=DEFAULT_BUDGET,
                )
                with self.assertRaisesRegex(AssertionError, pattern):
                    MOD.check_repository(base)

        # Fixed static suite in allowed bridge test with explicit store passes.
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(
                base,
                package_swift=BASE_PACKAGE,
                sources={
                    **base_sources,
                    'RoostTests/TabCustomizationTests.swift': (
                        'private static let suiteName = "yes.computer.roost.tests.tab-customization"\n'
                        'let defaults = UserDefaults(suiteName: Self.suiteName)!\n'
                        'let stored = AppStorage(wrappedValue: false, "k", store: defaults)\n'
                    ),
                },
                budget=DEFAULT_BUDGET,
            )
            MOD.check_repository(base)

    def test_motion_and_haptics_use_the_shared_tokens(self):
        base_sources = {
            'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
            'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
        }
        view = 'Packages/RoostKit/Sources/RoostUI/Shared/View.swift'
        cases = [
            ('UIView.animate(withDuration: 0.18) { v.alpha = 1 }\n', r'bare UIKit duration'),
            ('UIView.transition(with: v, duration: 0.15, options: []) {}\n', r'bare UIKit duration'),
            ('UIView.animate(ReadingStyle.motion) {}; usingSpringWithDamping: 1\n', r'bare UIKit spring'),
            ('transition.duration = 0.2\n', r'bare Core Animation duration'),
            ('withAnimation(.default) { x = 1 }\n', r'animation outside ReadingStyle'),
            ('withAnimation { x = 1 }\n', r'system default'),
            ('let a = Animation.easeInOut(duration: 0.2)\n', r'animation outside ReadingStyle'),
            ('v.animation(nil, value: x)\n', r'\.animation\(nil\)'),
            ('withAnimation(ReadingStyle.motion) { x = 1 }\n', r'without Reduce Motion'),
            ('v.animation(reduceMotion ? nil : ReadingStyle.motion, value: x)\n', r'Reduce Motion switching'),
            ('v.transition(reduceMotion ? .identity : .opacity)\n', r'Reduce Motion switching'),
            ('v.sensoryFeedback(.success, trigger: x)\n', r'haptic outside ReadingHaptic'),
            ('let g = UIImpactFeedbackGenerator(style: .light)\n', r'haptic outside ReadingHaptic'),
        ]
        for content, pattern in cases:
            with self.subTest(content=content), tempfile.TemporaryDirectory() as td:
                base = Path(td)
                write_minimal_repo(
                    base, package_swift=BASE_PACKAGE,
                    sources={**base_sources, view: 'import RoostDomain\n' + content},
                    budget=DEFAULT_BUDGET,
                )
                with self.assertRaisesRegex(AssertionError, pattern):
                    MOD.check_repository(base)

        # The tokens themselves, the vocabulary, token calls and comments pass.
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(
                base, package_swift=BASE_PACKAGE,
                sources={
                    **base_sources,
                    MOD.MOTION_TOKEN_FILE: 'import RoostDomain\nstatic let motion = Animation.snappy(duration: 0.25)\n',
                    MOD.HAPTIC_VOCABULARY_FILE: (
                        'import RoostDomain\nlet g = UIImpactFeedbackGenerator(style: .light)\n'
                        'v.sensoryFeedback(trigger: t) { _, _ in nil }\n'
                    ),
                    view: (
                        'import RoostDomain\n'
                        '// UIView.animate(withDuration: 0.2) is gone.\n'
                        'UIView.animate(ReadingStyle.fade) { v.alpha = 1 }\n'
                        'v.animation(ReadingStyle.motion(reduced: reduceMotion), value: x)\n'
                        'v.animation(source == .network ? ReadingStyle.fade : nil, value: x)\n'
                        'v.transform = pressed ? CGAffineTransform(scaleX: 0.9, y: 0.9) : .identity\n'
                        'v.readingHaptic(.press, trigger: x)\n'
                    ),
                },
                budget=DEFAULT_BUDGET,
            )
            MOD.check_repository(base)

    def _grdb_resolved(self, *, version='7.12.1', revision='ba709ef3c497', origin_hash='aaa', extra_pins=()):
        pins = [
            {
                'identity': 'grdb.swift',
                'kind': 'remoteSourceControl',
                'location': 'https://github.com/groue/GRDB.swift.git',
                'state': {'revision': revision, 'version': version},
            },
            *extra_pins,
        ]
        return json.dumps({'originHash': origin_hash, 'pins': pins, 'version': 3})

    def _write_grdb_repo(self, base: Path, *, package_swift=None, sources=None, notice='GRDB.swift - MIT License\n'):
        pkg = package_swift or '''
let package = Package(
  name: "RoostKit",
  products: [
    .library(name: "RoostLinks", targets: ["RoostLinks"]),
    .library(name: "RoostShare", targets: ["RoostShare"]),
  ],
  dependencies: [
    .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
  ],
  targets: [
    .target(name: "RoostLinks", dependencies: []),
    .target(name: "RoostShare", dependencies: ["RoostLinks"]),
    .target(name: "RoostPersistence", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
  ]
)
'''
        srcs = sources if sources is not None else {
            'Packages/RoostKit/Sources/RoostLinks/Links.swift': 'import Foundation\n',
            'Packages/RoostKit/Sources/RoostShare/Share.swift': 'import RoostLinks\n',
            'Packages/RoostKit/Sources/RoostPersistence/Store.swift': 'internal import GRDB\n',
        }
        write_minimal_repo(base, package_swift=pkg, sources=srcs, budget=DEFAULT_BUDGET)
        for idx, rel in enumerate(MOD.PACKAGE_RESOLVED_PATHS):
            p = base / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(self._grdb_resolved(origin_hash=f'hash-{idx}'))
        if notice is not None:
            (base / 'NOTICE').write_text(notice)

    def test_valid_grdb_external_dependency_and_different_origin_hash_pass(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self._write_grdb_repo(base)
            MOD.check_repository(base)

    def test_external_package_policy_rejects_unpinned_unregistered_and_bad_syntax(self):
        cases = [
            ('.package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1")', 'must pin exact version'),
            ('.package(url: "https://github.com/groue/GRDB.swift.git", branch: "main")', 'must pin exact version'),
            ('.package(path: "../GRDB.swift")', 'must pin exact version'),
            ('.package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.11.0")', '!= allowed'),
            ('.package(url: "https://github.com/apple/swift-collections.git", exact: "1.7.7")', 'unregistered external package'),
            ('.package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "600.0.0")', 'forbidden macro package'),
        ]
        for decl, pattern in cases:
            with self.subTest(decl=decl), tempfile.TemporaryDirectory() as td:
                base = Path(td)
                pkg = f'''
let package = Package(
  name: "RoostKit",
  dependencies: [{decl}],
  targets: [.target(name: "RoostIdentity", dependencies: [])]
)
'''
                write_minimal_repo(
                    base, package_swift=pkg,
                    sources={'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n'},
                    budget=DEFAULT_BUDGET,
                )
                with self.assertRaisesRegex(AssertionError, pattern):
                    MOD.check_repository(base)

    def test_external_product_ownership_visibility_and_extension_closure(self):
        # 1. GRDB-dynamic rejected
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            pkg = '''
let package = Package(
  name: "RoostKit",
  dependencies: [.package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1")],
  targets: [.target(name: "RoostPersistence", dependencies: [.product(name: "GRDB-dynamic", package: "GRDB.swift")])]
)
'''
            self._write_grdb_repo(base, package_swift=pkg, sources={'Packages/RoostKit/Sources/RoostPersistence/S.swift': 'import Foundation\n'})
            with self.assertRaisesRegex(AssertionError, 'forbidden external product'):
                MOD.check_repository(base)

        # 2. Test target cannot declare or import GRDB
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            pkg = '''
let package = Package(
  name: "RoostKit",
  dependencies: [.package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1")],
  targets: [
    .target(name: "RoostPersistence", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
    .testTarget(name: "RoostPersistenceTests", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
  ]
)
'''
            self._write_grdb_repo(base, package_swift=pkg, sources={
                'Packages/RoostKit/Sources/RoostPersistence/S.swift': 'import GRDB\n',
                'Packages/RoostKit/Tests/RoostPersistenceTests/T.swift': 'import GRDB\n',
            })
            with self.assertRaisesRegex(AssertionError, 'forbidden external product'):
                MOD.check_repository(base)

        # 3. public / package / @_exported import of GRDB rejected
        for stmt, pattern in [
            ('public import GRDB\n', 'public import of third-party module'),
            ('package import GRDB\n', 'package import of third-party module'),
            ('@_exported import GRDB\n', '@_exported import of third-party module'),
        ]:
            with self.subTest(stmt=stmt), tempfile.TemporaryDirectory() as td:
                base = Path(td)
                self._write_grdb_repo(base, sources={
                    'Packages/RoostKit/Sources/RoostLinks/Links.swift': 'import Foundation\n',
                    'Packages/RoostKit/Sources/RoostShare/Share.swift': 'import RoostLinks\n',
                    'Packages/RoostKit/Sources/RoostPersistence/Store.swift': stmt,
                })
                with self.assertRaisesRegex(AssertionError, pattern):
                    MOD.check_repository(base)

        # 4. Extension direct non-Apple import rejected
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(base, package_swift=BASE_PACKAGE, sources={
                'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
                'RoostShareExtension/Ext.swift': 'import GRDB\n',
            }, budget=DEFAULT_BUDGET)
            with self.assertRaisesRegex(AssertionError, 'forbidden non-Apple imports in extension'):
                MOD.check_repository(base)

        # 5. Extension transitive dependency closure pulling external product rejected
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            pkg = '''
let package = Package(
  name: "RoostKit",
  products: [
    .library(name: "RoostLinks", targets: ["RoostLinks"]),
    .library(name: "RoostShare", targets: ["RoostShare"]),
  ],
  dependencies: [.package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1")],
  targets: [
    .target(name: "RoostLinks", dependencies: []),
    .target(name: "RoostPersistence", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
    .target(name: "RoostShare", dependencies: ["RoostLinks", "RoostPersistence"]),
  ]
)
'''
            self._write_grdb_repo(base, package_swift=pkg, sources={
                'Packages/RoostKit/Sources/RoostLinks/Links.swift': 'import Foundation\n',
                'Packages/RoostKit/Sources/RoostPersistence/Store.swift': 'import GRDB\n',
                'Packages/RoostKit/Sources/RoostShare/Share.swift': 'import RoostLinks\nimport RoostPersistence\n',
            })
            # Even if ALLOWED_TARGET_DEPENDENCIES were relaxed, extension closure must still reject.
            with patch.dict(MOD.ALLOWED_TARGET_DEPENDENCIES, {'RoostShare': {'RoostLinks', 'RoostPersistence'}}):
                with self.assertRaisesRegex(AssertionError, 'transitive dependency .* links forbidden external product'):
                    MOD.check_repository(base)

        # 6. Unrecognized dependency syntax rejected
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            pkg = '''
let package = Package(
  name: "RoostKit",
  targets: [.target(name: "RoostIdentity", dependencies: [someHelper()])]
)
'''
            write_minimal_repo(base, package_swift=pkg, sources={'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n'}, budget=DEFAULT_BUDGET)
            with self.assertRaisesRegex(AssertionError, 'unrecognized dependency syntax'):
                MOD.check_repository(base)

        # 7. Build plugin target / plugins: parameter rejected
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            pkg = '''
let package = Package(
  name: "RoostKit",
  targets: [.target(name: "RoostIdentity", dependencies: [], plugins: [.plugin(name: "Bad")])]
)
'''
            write_minimal_repo(base, package_swift=pkg, sources={'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n'}, budget=DEFAULT_BUDGET)
            with self.assertRaisesRegex(AssertionError, 'build plugins are forbidden'):
                MOD.check_repository(base)

        # 8. @preconcurrency budget exceeded rejected
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(base, package_swift=BASE_PACKAGE, sources={
                'Packages/RoostKit/Sources/RoostIdentity/ID.swift': '@preconcurrency import Foundation\n',
                'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
            }, budget=DEFAULT_BUDGET)
            with self.assertRaisesRegex(AssertionError, 'preconcurrency_imports'):
                MOD.check_repository(base)

    def test_lockfiles_notice_and_validation_flags(self):
        # Stranded lockfile with no external deps fails
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            write_minimal_repo(base, package_swift=BASE_PACKAGE, sources={
                'Packages/RoostKit/Sources/RoostIdentity/ID.swift': 'import Foundation\n',
                'Packages/RoostKit/Sources/RoostDomain/Model.swift': 'import RoostIdentity\n',
                'Packages/RoostKit/Sources/RoostUI/Shell/View.swift': 'import RoostDomain\n',
            }, budget=DEFAULT_BUDGET)
            (base / 'Packages/RoostKit/Package.resolved').write_text('{}')
            with self.assertRaisesRegex(AssertionError, 'must not exist'):
                MOD.check_repository(base)

        # Missing one lockfile fails
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self._write_grdb_repo(base)
            (base / MOD.PACKAGE_RESOLVED_PATHS[1]).unlink()
            with self.assertRaisesRegex(AssertionError, 'Missing Package.resolved'):
                MOD.check_repository(base)

        # Mismatched pins across lockfiles fails
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self._write_grdb_repo(base)
            (base / MOD.PACKAGE_RESOLVED_PATHS[1]).write_text(self._grdb_resolved(revision='different'))
            with self.assertRaisesRegex(AssertionError, 'pins differ'):
                MOD.check_repository(base)

        # Missing NOTICE entry fails
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self._write_grdb_repo(base, notice='Roost has no deps\n')
            with self.assertRaisesRegex(AssertionError, 'NOTICE: missing required license entry'):
                MOD.check_repository(base)

        # Forbidden -skipMacroValidation flag in script fails
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self._write_grdb_repo(base)
            (base / 'scripts/bad.sh').write_text('xcodebuild -skipMacroValidation\n')
            with self.assertRaisesRegex(AssertionError, 'forbidden flag -skipMacroValidation'):
                MOD.check_repository(base)


if __name__ == '__main__':
    unittest.main()

import contextlib
import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))


def module(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), SCRIPTS / (name + '.py'))
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


generator = module('gen-contracts')


class PortableChecksTests(unittest.TestCase):
    def test_spec_index_check_is_read_only_and_detects_missing_or_stale_output(self):
        indexes = module('gen-contract-inventory')
        with tempfile.TemporaryDirectory() as directory:
            page = Path(directory) / 'inventory.md'
            pages = {page: '# Current\n'}
            with self.assertRaises(ValueError):
                indexes.write_pages(pages, check=True)
            self.assertFalse(page.exists())
            page.write_text('# Current\n')
            with patch.object(Path, 'write_text', side_effect=AssertionError('Check must not write')):
                indexes.write_pages(pages, check=True)
            page.write_text('# Stale\n')
            with self.assertRaises(ValueError):
                indexes.write_pages(pages, check=True)
            self.assertEqual(page.read_text(), '# Stale\n')

    def test_coverage_notes_require_existing_docs_relative_references(self):
        docs = module('check-docs')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'docs/status').mkdir(parents=True)
            (root / 'docs/evidence/endpoints').mkdir(parents=True)
            (root / 'docs/evidence/endpoints/polls.md').write_text('# Polls\n')
            (root / 'outside.md').write_text('# Outside\n')
            mapping = root / 'docs/status/acceptance-map.json'
            def write(reference):
                mapping.write_text(json.dumps({'scenarios': {'ACTION-07': {'remaining': reference}}}))
            write('证据见 evidence/endpoints/polls.md。')
            docs.check_status_references(root)
            for reference in ['poll-voting-2026-10-03.md', '../outside.md']:
                write(reference)
                with self.subTest(reference), self.assertRaises(ValueError):
                    docs.check_status_references(root)

    def test_doc_budget_rejects_reports_screenshots_and_growth(self):
        docs = module('check-docs')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = {'docs/README.md': '# Docs\n',
                     'docs/status/implementation-status.md': '# 实施状态\n',
                     'docs/evidence/endpoints/probe.md': '# Contract evidence\n',
                     'docs/evidence/performance-baseline.json': '{"toolchain":"Xcode 27.1\\nBuild version 27B74"}',
                     'docs/plan/core-experience-plan.md': '# Plan\n',
                     'evidence-archives.noindex/old.png': '',
                     'Contracts/enabled.json': '{"probe": "docs/evidence/endpoints/probe.md"}'}
            for name, content in files.items():
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text(content)
            docs.check_budget(root)
            for name, content in [('docs/status/feature-2026-10-17.md', '# Report\n'),
                                  ('docs/evidence/endpoints/feature.md', '# Uncited\n'),
                                  ('docs/evidence/tests/Roost-Unit.json', '{}'),
                                  ('docs/evidence/performance-current.json', '{}'),
                                  ('docs/status/acceptance-status.md', '# Generated\n'),
                                  ('docs/plan/screen.png', ''),
                                  ('docs/plan/research.md', '# External environment (2026-09)\n'),
                                  ('docs/audit/notes.md', '# Audit\n'),
                                  ('docs/notes.md', '# Notes\n'),
                                  ('docs/status/implementation-status.md', 'x' * 8193)]:
                path = root / name
                original = path.read_text() if path.exists() else None
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content)
                with self.subTest(name), self.assertRaises(ValueError):
                    docs.check_budget(root)
                if original is None:
                    path.unlink()
                else:
                    path.write_text(original)
            dated = root / 'docs/evidence/endpoints/probe-2026-10-01.md'
            dated.write_text('# Dated\n')
            (root / 'Contracts/enabled.json').write_text(
                '{"probe": "docs/evidence/endpoints/probe.md", "old": "docs/evidence/endpoints/probe-2026-10-01.md"}')
            with self.assertRaises(ValueError):
                docs.check_budget(root)
            dated.unlink()
            for index in range(8):
                (root / f'docs/plan/plan-{index}.md').write_text('# Plan\n')
            with self.assertRaises(ValueError):
                docs.check_budget(root)

    def test_performance_baseline_must_record_its_toolchain(self):
        docs = module('check-docs')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'docs/status').mkdir(parents=True)
            (root / 'docs/status/implementation-status.md').write_text('# Current\n')
            (root / 'docs/evidence').mkdir()
            baseline = root / 'docs/evidence/performance-baseline.json'
            for document in [{}, {'toolchain': ''}, {'toolchain': 'Xcode 27.1'}, {'toolchain': 'Swift 6.3'},
                             {'toolchain': ['Xcode 27.1', 'Build synthetic']}]:
                baseline.write_text(json.dumps(document))
                with self.subTest(document=document), self.assertRaises(ValueError):
                    docs.check_budget(root)
            for toolchain in ['Xcode 27.1\nBuild version 27B74', 'Xcode 28.0\nBuild version 28A1\nSwift 6.4']:
                baseline.write_text(json.dumps({'toolchain': toolchain}))
                docs.check_budget(root)
            baseline.unlink()
            docs.check_budget(root)

    def test_input_check_never_invokes_swift_or_writes_files(self):
        with patch.object(sys, 'argv', ['gen-contracts.py', '--check-inputs']), \
                patch.object(subprocess, 'run', side_effect=AssertionError('No external formatter')), \
                patch.object(Path, 'write_text', side_effect=AssertionError('Read-only check')), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            generator.main()
        self.assertIn('generated Swift are current', output.getvalue())

    def test_input_check_rejects_stale_generated_swift_without_swift_format(self):
        original = Path.read_text

        def read(path, *args, **kwargs):
            if path.name == 'ReviewedEndpoints.swift':
                return '// tampered\nenum GeneratedEndpoints { static let reviewed: [ReviewedEndpoint] = [] }\n'
            return original(path, *args, **kwargs)

        with patch.object(sys, 'argv', ['gen-contracts.py', '--check-inputs']), \
                patch.object(subprocess, 'run', side_effect=AssertionError('No external formatter')), \
                patch.object(Path, 'read_text', read), self.assertRaises(AssertionError):
            generator.main()

    def test_check_links_handles_symlinked_root_paths_like_macos_var(self):
        docs = module('check-docs')
        with tempfile.TemporaryDirectory() as directory:
            real_root = Path(directory).resolve() / 'real'
            real_root.mkdir()
            (real_root / 'README.md').write_text('# Roost\n\nSee [Guide](GUIDE.md).\n')
            (real_root / 'GUIDE.md').write_text('# Guide\n')
            alias = Path(directory) / 'alias'
            alias.symlink_to(real_root, target_is_directory=True)
            self.assertEqual(docs.check_links([alias / 'README.md'], alias), 1)

    def test_non_spec_root_docs_folder_is_not_mistaken_for_private_spec_repo(self):
        docs = module('check-docs')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'README.md').write_text('# Roost\n\nSee [Guide](docs/guide.md).\n')
            (root / 'docs/spec').mkdir(parents=True)
            (root / 'docs/guide.md').write_text('# Public Guide\n')
            with patch.dict('os.environ', {'ROOST_DOCS_DIR': ''}), \
                    contextlib.redirect_stdout(io.StringIO()) as output:
                docs.validate(root)
            self.assertIn('external docs directory not present', output.getvalue())

    def test_canonical_swift_preserves_token_boundaries(self):
        self.assertNotEqual(generator.canonical_swift('static let x = 1'), generator.canonical_swift('staticlet x = 1'))

    def test_input_check_still_rejects_stale_manifest(self):
        original = Path.read_text

        def read(path, *args, **kwargs):
            if path.name == 'generation-manifest.json':
                return '{}'
            return original(path, *args, **kwargs)

        with patch.object(sys, 'argv', ['gen-contracts.py', '--check-inputs']), \
                patch.object(Path, 'read_text', read), self.assertRaises(AssertionError):
            generator.main()

    def test_docs_validation_ignores_local_ai_configs_and_rejects_links_to_them(self):
        docs = module('check-docs')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = {
                'README.md': '# Roost\n\nSee [docs](docs/README.md).\n',
                'docs/README.md': '# Docs\n',
                'docs/status/implementation-status.md': '# Status\n',
                'docs/status/acceptance-map.json': json.dumps({'scenarios': {}}),
                'docs/spec/data/acceptance-scenarios.json': '[]',
                'docs/spec/data/graphql-operations.json': '[]',
            }
            for name, content in files.items():
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text(content)
            (root / 'docs/spec/api/graphql').mkdir(parents=True, exist_ok=True)
            with contextlib.redirect_stdout(io.StringIO()):
                docs.validate(root)

            # Local gitignored AI files may exist with local-only content and must not affect validation.
            (root / 'AGENTS.md').write_text('# Local\n\n[broken](missing.md)\n')
            (root / '.mcp.json').write_text('{not valid json')
            with contextlib.redirect_stdout(io.StringIO()):
                docs.validate(root)

            # Tracked docs must not link to gitignored local AI configs (would break on CI/fresh clone).
            for target in ['AGENTS.md', '.mcp.json']:
                (root / 'README.md').write_text(f'# Roost\n\n[AI]({target})\n')
                with self.subTest(target), self.assertRaises(ValueError):
                    docs.check_links([root / 'README.md'], root)

    def test_docs_validation_supports_standalone_repo_without_docs_directory(self):
        docs = module('check-docs')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'README.md').write_text('# Roost\n\nSee [Package](Packages/RoostKit/Package.swift).\n')
            (root / 'Packages/RoostKit').mkdir(parents=True)
            (root / 'Packages/RoostKit/Package.swift').write_text('// swift-tools-version: 6.0\n')
            with patch.dict('os.environ', {'ROOST_DOCS_DIR': ''}), \
                    contextlib.redirect_stdout(io.StringIO()) as output:
                docs.validate(root)
            self.assertIn('external docs directory not present', output.getvalue())
            (root / 'README.md').write_text('# Roost\n\nSee [docs](docs/README.md).\n')
            with patch.dict('os.environ', {'ROOST_DOCS_DIR': ''}), self.assertRaises(ValueError):
                docs.validate(root)


if __name__ == '__main__':
    unittest.main()

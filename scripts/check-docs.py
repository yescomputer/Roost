#!/usr/bin/env python3
"""Check contract JSON, identifiers, links and the document budget."""
import json
import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

from verification import docs_root

ROOT = Path(__file__).resolve().parents[1]
IGNORED_AI_DOCS = {'AGENTS.md', 'AGENTS.override.md', 'CLAUDE.md', 'CLAUDE.local.md', 'GEMINI.md'}
IGNORED_AI_ENTRIES = IGNORED_AI_DOCS | {
    '.mcp.json', 'mcp.json', '.agent', '.agents', '.claude', '.codex',
    '.cursor', '.cursorrules', '.windsurf', '.windsurfrules',
    '.gemini', '.antigravity', '.opencode', 'opencode.json',
}


def is_ignored_ai_path(relative):
    parts = relative.parts
    if not parts:
        return False
    return (
        relative.name in IGNORED_AI_DOCS
        or parts[0] in IGNORED_AI_ENTRIES
        or parts[:2] in {('.github', 'copilot-instructions.md'), ('.github', 'instructions')}
    )


def anchors(path):
    text = path.read_text(encoding='utf-8')
    result = set(re.findall(r'<a\s+(?:id|name)=["\']([^"\']+)', text))
    counts = {}
    for title in re.findall(r'^#{1,6}\s+(.+?)\s*#*$', text, re.M):
        title = re.sub(r'<[^>]+>', '', title).replace('`', '').lower()
        slug = re.sub(r'[^\w\- ]', '', title).replace(' ', '-')
        count = counts.get(slug, 0)
        counts[slug] = count + 1
        result.add(slug + (f'-{count}' if count else ''))
    return result


def check_links(paths, root=ROOT, allowed_roots=None):
    count = 0
    cached = {}
    root_resolved = root.resolve()
    roots = [r.resolve() for r in (allowed_roots or [root])]
    for path in paths:
        resolved = path.resolve()
        label = resolved.relative_to(root_resolved) if resolved.is_relative_to(root_resolved) else resolved
        text = re.sub(r'^```.*?^```\s*$', '', path.read_text(), flags=re.M | re.S)
        for target in re.findall(r'\[[^\]\n]*\]\(([^)\n]+)\)', text):
            target = target.strip().split(' "')[0].strip('<>')
            parsed = urlsplit(target)
            if parsed.scheme or parsed.netloc:
                continue
            destination = (path.parent / unquote(parsed.path)).resolve() if parsed.path else path.resolve()
            if not any(destination.is_relative_to(allowed) for allowed in roots) or not destination.exists():
                raise ValueError(f'Broken local link in {label}')
            if destination.is_relative_to(root_resolved) and is_ignored_ai_path(destination.relative_to(root_resolved)):
                raise ValueError(f'Link to gitignored local AI config in {label}')
            if parsed.fragment and destination.suffix == '.md':
                key = unquote(parsed.fragment)
                if destination not in cached:
                    cached[destination] = anchors(destination)
                if key not in cached[destination]:
                    dest_label = destination.relative_to(root_resolved) if destination.is_relative_to(root_resolved) else destination
                    raise ValueError(f'Broken anchor {key} in {label} -> {dest_label}')
            count += 1
    return count


def check_status_references(root=ROOT, docs=None):
    """Coverage notes use docs-relative paths, including references outside Markdown links."""
    docs = docs or docs_root(root)
    if docs is None:
        return
    path = docs / 'status/acceptance-map.json'
    document = json.loads(path.read_text())
    for identifier, row in document['scenarios'].items():
        for reference in re.findall(r'[A-Za-z0-9_./-]+\.md', row.get('remaining', '')):
            destination = (docs / reference).resolve()
            if not destination.is_relative_to(docs.resolve()) or not destination.is_file():
                raise ValueError(f'Broken document reference in {identifier}: {reference}')


DOCS_LAYOUT = {'README.md', 'guides', 'plan', 'status', 'spec', 'evidence'}
STATUS_FILES = {'implementation-status.md', 'acceptance-map.json'}
EVIDENCE_FILES = {'performance-baseline.json', 'contract-notes.json'}
MEDIA_SUFFIXES = {'.png', '.jpg', '.jpeg', '.heic', '.gif', '.mov', '.mp4', '.txt'}


def check_budget(root=ROOT, docs=None):
    """Enforce the document budget in docs/guides/contributing.md so docs/ stays small and ordered."""
    docs = docs or docs_root(root)
    if docs is None:
        return
    contracts = ''.join(p.read_text() for p in (root / 'Contracts').glob('*.json'))
    cited = set(re.findall(r'docs/evidence/[A-Za-z0-9_./-]+', contracts))
    for path in (root / 'Contracts').glob('*.json'):
        try:
            document = json.loads(path.read_text())
        except json.JSONDecodeError:
            continue
        for group in ('endpoints', 'operations'):
            for row in document.get(group, []):
                if not isinstance(row, dict):
                    continue
                values = list(row.get('evidence', [])) if isinstance(row.get('evidence'), list) else []
                if isinstance(row.get('probe'), str):
                    values.append(row['probe'])
                for value in values:
                    if isinstance(value, str) and re.fullmatch(r'[a-z0-9-]+', value):
                        cited.add(f'docs/evidence/endpoints/{value}.md')
    for path in docs.rglob('*'):
        if not path.is_file() or path.name == '.DS_Store':
            continue
        name = 'docs/' + path.relative_to(docs).as_posix()
        parts = path.relative_to(docs).parts
        if parts[0] not in DOCS_LAYOUT or (len(parts) == 1) != (parts[0] == 'README.md'):
            raise ValueError('docs/ holds only README.md, guides/, plan/, status/, spec/ and evidence/: ' + name)
        if path.suffix.lower() in MEDIA_SUFFIXES:
            raise ValueError('Screenshots and hierarchy dumps stay out of docs/: ' + name)
        if parts[0] == 'status' and (len(parts) != 2 or parts[1] not in STATUS_FILES):
            raise ValueError('docs/status keeps only the current status files: ' + name)
        if parts[0] == 'evidence' and name not in cited and not (len(parts) == 2 and parts[1] in EVIDENCE_FILES):
            raise ValueError('docs/evidence keeps only Contracts-cited evidence and the performance baseline: ' + name)
        if parts[0] == 'evidence' and re.search(r'\d{4}-\d{2}-\d{2}', path.name):
            raise ValueError('Evidence is kept per capability and rewritten in place, not in dated files: ' + name)
        if path.suffix == '.md' and parts[0] in {'plan', 'status', 'evidence'} \
                and re.search(r'\b20\d{2}[-_]\d{2}(?:[-_]\d{2})?\b',
                              path.stem + '\n' + path.read_text().split('\n', 1)[0]):
            raise ValueError('Document titles describe current purpose, not dated snapshots: ' + name)
    if (docs / 'status/implementation-status.md').stat().st_size > 8192:
        raise ValueError('implementation-status.md exceeds 8 KB; rewrite current facts instead of appending')
    if len(list((docs / 'plan').rglob('*.md'))) > 8:
        raise ValueError('docs/plan keeps at most 8 Markdown files; fold delivered plans into core-experience-plan.md')
    baseline = docs / 'evidence/performance-baseline.json'
    if baseline.exists():
        # The Xcode version is not pinned; perf-report.py compares this recorded toolchain with
        # the measured one, so a baseline without it can never be compared.
        toolchain = json.loads(baseline.read_text()).get('toolchain', '')
        if not isinstance(toolchain, str) or not re.fullmatch(
                r'Xcode \d+\.\d+(?:\.\d+)?\nBuild version [A-Za-z0-9]+(?:\n[\s\S]*)?', toolchain):
            raise ValueError('A performance baseline must record the Xcode version and build it was sampled with')


def validate(root=ROOT):
    root_docs = [p for p in sorted(root.glob('*.md')) if p.name not in IGNORED_AI_DOCS]
    links = check_links(root_docs, root)
    docs = docs_root(root)
    if docs is None:
        print(f'PASS: {links} links (external docs directory not present)')
        return
    spec = docs / 'spec'
    for path in sorted(docs.rglob('*.json')):
        json.loads(path.read_text(encoding='utf-8'))

    def data(name):
        return json.loads((spec / 'data' / (name + '.json')).read_text())

    scenarios = data('acceptance-scenarios')
    if len({r['id'] for r in scenarios}) != len(scenarios):
        raise ValueError('Duplicate acceptance IDs')
    for row in scenarios:
        if set(row) != {'id', 'title', 'requirement', 'given', 'when_then', 'risk'} \
                or not all(isinstance(value, str) and value.strip() for value in row.values()):
            raise ValueError('Acceptance definitions keep behavior and risk, not runtime status: ' + row['id'])
    operations = data('graphql-operations')
    documents = [row for row in operations if row.get('document_file')]
    if {row['document_file'] for row in documents} != {p.relative_to(spec).as_posix() for p in (spec / 'api/graphql').glob('*.graphql')}:
        raise ValueError('Query documents and operation definitions differ')
    for row in documents:
        text = (spec / row['document_file']).read_text()
        names = re.findall(r'^\s*(?:query|mutation|subscription)\s+([A-Za-z_][A-Za-z_0-9]*)', text, re.M)
        if names != [row['name']]:
            raise ValueError('GraphQL operation name differs: ' + row['id'])
    links += check_links(sorted(docs.rglob('*.md')), root, allowed_roots=[root, docs.parent])
    check_status_references(root, docs)
    check_budget(root, docs)
    print(f'PASS: {links} links, {len(documents)} operation names, doc budget')


if __name__ == '__main__':
    validate()

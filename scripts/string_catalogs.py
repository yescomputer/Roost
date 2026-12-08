"""Restore reviewed catalogs to repository form after Xcode's automatic metadata sync.

Only extractionState, empty extractor entries and JSON formatting change. Translations,
placeholders and all other fields remain in the source digest; normalization cannot conceal a translation edit.
"""
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CATALOGS = ['Roost/Localizable.xcstrings', 'RoostShareExtension/Localizable.xcstrings',
            'RoostActionExtension/Localizable.xcstrings', 'RoostActionExtension/InfoPlist.xcstrings',
            'Roost/AppShortcuts.xcstrings']


def normalize_catalog(path):
    data = json.loads(path.read_text())
    for entry in data.get('strings', {}).values():
        entry.pop('extractionState', None)
    # A generic interpolation may generate an extra %@ key beside a reviewed %lld key.
    # Empty entries contain no runtime translation; genuine missing strings still fail the
    # independent source-key localization check.
    data['strings'] = dict(sorted(
        (key, entry) for key, entry in data.get('strings', {}).items() if entry))
    canonical = json.dumps(data, ensure_ascii=False, indent=2) + '\n'
    if canonical != path.read_text():
        path.write_text(canonical)


def normalize_catalogs():
    for name in CATALOGS:
        normalize_catalog(ROOT / name)


if __name__ == '__main__':
    normalize_catalogs()

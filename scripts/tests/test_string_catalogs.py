import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    'string_catalogs', Path(__file__).resolve().parents[1] / 'string_catalogs.py')
catalogs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(catalogs)


class StringCatalogTests(unittest.TestCase):
    def test_normalization_is_idempotent_and_preserves_all_translation_fields(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'catalog.xcstrings'
            reviewed = {'sourceLanguage': 'en', 'version': '1.0', 'strings': {
                'Hello %@': {'comment': 'Keep this', 'localizations': {'zh-Hans': {
                    'stringUnit': {'state': 'translated', 'value': '你好 %@'}}}}}}
            extracted = json.loads(json.dumps(reviewed))
            extracted['strings']['Hello %@']['extractionState'] = 'stale'
            extracted['strings']['Untranslated extractor entry'] = {'extractionState': 'stale'}
            path.write_text(json.dumps(extracted))
            catalogs.normalize_catalog(path)
            self.assertEqual(json.loads(path.read_text()), reviewed)
            before = path.read_bytes()
            catalogs.normalize_catalog(path)
            self.assertEqual(path.read_bytes(), before)
            changed = json.loads(path.read_text())
            changed['strings']['Hello %@']['localizations']['zh-Hans']['stringUnit']['value'] = '新文本 %@'
            path.write_text(json.dumps(changed))
            catalogs.normalize_catalog(path)
            self.assertNotEqual(path.read_bytes(), before)

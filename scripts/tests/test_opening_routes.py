import json
from pathlib import Path
import re
import shutil
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[2]
CORPUS_PATH = ROOT / 'Packages/RoostKit/Tests/RoostTestSupport/Fixtures/opening-routes.json'
ACTION_JS_PATH = ROOT / 'RoostActionExtension/Action.js'
EXPECTED_HOSTS = (
    'post|user|home|search|notifications|bookmarks|settings|list|community|messages|chat|space|broadcast'
)
DEEPLINK_RE = re.compile(rf'^roost://({EXPECTED_HOSTS})([/?]|$)')
FORBIDDEN_RE = re.compile(r'[\u0000-\u001F\u007F\\]')


def python_action_accepts(link):
    return (
        isinstance(link, str)
        and len(link) <= 8192
        and not FORBIDDEN_RE.search(link)
        and bool(DEEPLINK_RE.match(link))
    )


class OpeningRoutesCorpusTests(unittest.TestCase):
    def test_action_js_allowlist_and_corpus_stay_aligned(self):
        action_js = ACTION_JS_PATH.read_text(encoding='utf-8')
        self.assertIn(f'^roost:\\/\\/({EXPECTED_HOSTS})([/?]|$)', action_js)
        corpus = json.loads(CORPUS_PATH.read_text(encoding='utf-8'))
        self.assertGreaterEqual(len(corpus), 40)
        seen_urls = set()
        for entry in corpus:
            url = entry['url']
            self.assertNotIn(url, seen_urls)
            seen_urls.add(url)
            if entry['openingLink'] is not None:
                self.assertTrue(
                    python_action_accepts(entry['openingLink']),
                    f"Action.js guard rejects RoostOpeningLink output: {entry['openingLink']}",
                )
            self.assertEqual(
                python_action_accepts(url),
                entry['actionAcceptedDeeplink'],
                f'Action.js direct deeplink mismatch for {url}',
            )

    def test_action_js_runtime_execution_matches_corpus(self):
        node = shutil.which('node')
        if not node:
            return
        corpus = json.loads(CORPUS_PATH.read_text(encoding='utf-8'))
        script = f"""
const fs = require('fs');
const vm = require('vm');
const code = fs.readFileSync({json.dumps(str(ACTION_JS_PATH))}, 'utf8');
const corpus = JSON.parse(fs.readFileSync({json.dumps(str(CORPUS_PATH))}, 'utf8'));

function runFinalize(deeplink, errorMessage) {{
  const alerts = [];
  const sandbox = {{
    document: {{ URL: 'https://x.com/', location: {{ href: null }} }},
    window: {{ alert: (msg) => alerts.push(msg) }}
  }};
  vm.createContext(sandbox);
  vm.runInContext(code, sandbox);
  const args = errorMessage !== undefined ? {{ errorMessage }} : {{ deeplink }};
  sandbox.ExtensionPreprocessingJS.finalize(args);
  return {{ href: sandbox.document.location.href, alerts }};
}}

for (const row of corpus) {{
  if (row.openingLink !== null) {{
    const res = runFinalize(row.openingLink);
    if (res.href !== row.openingLink || res.alerts.length !== 0) {{
      throw new Error('Expected navigation to ' + row.openingLink + ', got ' + JSON.stringify(res));
    }}
  }}
  const direct = runFinalize(row.url);
  const accepted = direct.href === row.url;
  if (accepted !== row.actionAcceptedDeeplink) {{
    throw new Error('Unexpected direct deeplink result for ' + row.url + ': ' + JSON.stringify(direct));
  }}
}}
const errRes = runFinalize(undefined, 'Unsupported link');
if (errRes.href !== null || errRes.alerts[0] !== 'Unsupported link') {{
  throw new Error('Error message handling broken: ' + JSON.stringify(errRes));
}}
const ctrlRes = runFinalize('roost://chat/bad\\u0000id');
if (ctrlRes.href !== null) {{
  throw new Error('Control characters must be rejected');
}}
const slashRes = runFinalize('roost://chat/bad\\\\id');
if (slashRes.href !== null) {{
  throw new Error('Backslashes must be rejected');
}}
"""
        completed = subprocess.run([node, '-e', script], capture_output=True, text=True)
        self.assertEqual(completed.returncode, 0, completed.stderr or completed.stdout)


if __name__ == '__main__':
    unittest.main()

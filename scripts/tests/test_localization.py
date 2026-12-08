import json
import importlib.util
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('check_localization', SCRIPTS / 'check-localization.py')
localization = importlib.util.module_from_spec(spec)
spec.loader.exec_module(localization)


class LocalizationTests(unittest.TestCase):
    def test_optional_localized_return_values_are_checked_against_catalog(self):
        source = '''
func status() -> LocalizedStringKey? {
  switch phase {
  case .ready: nil
  case .preparing: "Preparing account…"
  case .removing: "Removing account…"
  }
}
'''
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / 'Status.swift').write_text(source)
            keys = localization.source_keys([Path(folder)])
            catalog = Path(folder) / 'Localizable.xcstrings'
            catalog.write_text('{"strings": {}}')
            translated = localization.catalog_keys(catalog, 'zh-Hans', [])
            self.assertEqual(set(keys) - set(translated), {'Preparing account…', 'Removing account…'})
    def test_localized_resource_return_values_are_user_facing(self):
        source = '''
enum OpeningError: Error, CustomLocalizedStringResourceConvertible {
  case busy, tooLarge
  var localizedStringResource: LocalizedStringResource {
    switch self {
    case .busy: "Another request is waiting."
    case .tooLarge: "This text is too long."
    }
  }
}
func title(_ value: Int) -> LocalizedStringResource { value == 0 ? "Everyone" : "Followers" }
'''
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / 'Errors.swift').write_text(source)
            keys = localization.source_keys([Path(folder)])
        self.assertEqual(set(keys), {
            'Another request is waiting.', 'This text is too long.', 'Everyone', 'Followers'})

    def test_intent_titles_descriptions_and_parameters_are_localized(self):
        source = '''
static let title = LocalizedStringResource("Compose in Roost")
static let description = IntentDescription("Open the editor")
@Parameter(title: "Post content") var content: String?
static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Roost tab")
static let caseDisplayRepresentations = [.home: DisplayRepresentation(title: "Home")]
'''
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / 'Intent.swift').write_text(source)
            keys = localization.source_keys([Path(folder)])
        self.assertEqual(set(keys), {'Compose in Roost', 'Open the editor', 'Post content', 'Roost tab', 'Home'})

    def test_intent_parameter_summaries_match_named_catalog_parameters(self):
        source = 'static var parameterSummary: some ParameterSummary { Summary("Open \\(\\.$tab)") }\n'
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / 'Intent.swift').write_text(source)
            keys = localization.source_keys([Path(folder)])
            catalog = Path(folder) / 'Localizable.xcstrings'
            catalog.write_text(json.dumps({'strings': {'Open ${tab}': {'localizations': {
                'zh-Hans': {'stringUnit': {'state': 'translated', 'value': '打开${tab}'}}}}}}))
            problems = []
            translated = localization.catalog_keys(catalog, 'zh-Hans', problems)
        self.assertEqual(set(keys), {'Open {}'})
        self.assertEqual(translated, {'Open {}': 'Open ${tab}'})
        self.assertEqual(problems, [])
    def test_app_shortcut_phrases_match_their_own_catalog(self):
        source = """
AppShortcut(
  intent: TabIntent(),
  phrases: [
    "Open \\(\\.$tab) in \\(.applicationName)",
    "Open a tab in \\(.applicationName)",
  ],
  shortTitle: "Open a Roost tab",
  systemImageName: "rectangle.stack")
"""
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / 'Shortcuts.swift').write_text(source)
            phrases = localization.phrase_keys([Path(folder)])
            keys = localization.source_keys([Path(folder)])
            catalog = Path(folder) / 'AppShortcuts.xcstrings'
            catalog.write_text(json.dumps({'strings': {
                'Open ${tab} in ${applicationName}': {'localizations': {'zh-Hans': {
                    'stringUnit': {'state': 'translated', 'value': '在 ${applicationName} 中打开${tab}'}}}}}}))
            translated = localization.catalog_keys(catalog, 'zh-Hans', [])
        self.assertEqual(set(phrases), {'Open {} in {}', 'Open a tab in {}'})
        self.assertEqual(set(phrases) - set(translated), {'Open a tab in {}'})
        # Phrases stay out of the main catalog; the short title belongs there.
        self.assertEqual(set(keys), {'Open a Roost tab'})

    def test_extraction_metadata_is_rejected_without_losing_translations(self):
        with tempfile.TemporaryDirectory() as folder:
            catalog = Path(folder) / 'Localizable.xcstrings'
            catalog.write_text(json.dumps({'strings': {'Hello': {
                'extractionState': 'stale', 'localizations': {
                    'zh-Hans': {'stringUnit': {'state': 'translated', 'value': '你好'}}}}}}))
            problems = []
            self.assertEqual(localization.catalog_keys(catalog, 'zh-Hans', problems), {'Hello': 'Hello'})
            self.assertEqual(len(problems), 1)
            self.assertIn('EXTRACTION_STATE', problems[0])

    def test_brace_placeholders_in_a_catalog_are_rejected(self):
        # The checker's own {} form must never reach the catalog: at run time the key
        # carries %lld or %@, so a {} key is never found.
        with tempfile.TemporaryDirectory() as folder:
            catalog = Path(folder) / 'Localizable.xcstrings'
            catalog.write_text(json.dumps({'strings': {'Content warning: {}': {
                'localizations': {
                    'zh-Hans': {'stringUnit': {'state': 'translated', 'value': '内容警告：{}'}}}}}}))
            problems = []
            localization.catalog_keys(catalog, 'zh-Hans', problems)
            self.assertEqual(len(problems), 1)
            self.assertIn('BRACES', problems[0])

    def test_plural_variations_count_as_translated_and_keep_specifiers(self):
        plural = lambda one, other: {'variations': {'plural': {
            'one': {'stringUnit': {'state': 'translated', 'value': one}},
            'other': {'stringUnit': {'state': 'translated', 'value': other}}}}}
        with tempfile.TemporaryDirectory() as folder:
            catalog = Path(folder) / 'Localizable.xcstrings'
            catalog.write_text(json.dumps({'strings': {
                'Duration: %lld minutes': {'localizations': {
                    'en': plural('Duration: %lld minute', 'Duration: %lld minutes')}},
                'Votes: %lld': {'localizations': {
                    'en': plural('One vote', 'Votes: %lld')}},
                'No other form: %lld': {'localizations': {'en': {'variations': {'plural': {
                    'one': {'stringUnit': {'state': 'translated', 'value': '%lld item'}}}}}}},
                'Half done: %lld': {'localizations': {'en': {'variations': {'plural': {
                    'one': {'stringUnit': {'state': 'new', 'value': ''}},
                    'other': {'stringUnit': {'state': 'translated', 'value': '%lld done'}}}}}}},
            }}))
            problems = []
            translated = localization.catalog_keys(catalog, 'en', problems)
        self.assertEqual(set(translated), {'Duration: {} minutes', 'Votes: {}'})
        self.assertEqual(len(problems), 1)
        self.assertIn('SPECIFIERS en [one]', problems[0])

    def test_literals_passed_to_localized_parameters_are_user_facing(self):
        source = '''
struct Page: View {
  var body: some View {
    control(.append, title: "Load older posts")
    control(.middle, title: "Load \\(count) more")
    count(7, label: "Followers")
    badge("Pinned", style: "plain")
    Text(verbatim: control(.append, title: other))
  }
  private func control(_ direction: Direction, title: LocalizedStringKey) -> some View { EmptyView() }
  private func count(_ value: Int, label: LocalizedStringKey) -> some View { EmptyView() }
  private func badge(_ text: LocalizedStringKey, style: String) -> some View { EmptyView() }
}
'''
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / 'Page.swift').write_text(source)
            keys = localization.source_keys([Path(folder)])
        self.assertIn('Load older posts', keys)
        self.assertIn('Load {} more', keys)
        self.assertIn('Followers', keys)
        self.assertIn('Pinned', keys)
        # A String parameter and a non-literal argument are not keys.
        self.assertNotIn('plain', keys)

    def test_top_level_split_keeps_nested_and_quoted_commas(self):
        self.assertEqual(
            localization.top_level('a, f(b, c), "d, e", [g, h]'),
            ['a', ' f(b, c)', ' "d, e"', ' [g, h]'])

    def test_conditional_and_fallback_keys_do_not_include_conditions(self):
        source = '''
Text(flag == "blocked" ? "No blocked accounts" : "No muted accounts")
TextField(kind == .keyword ? "Word or phrase" : "Pattern", text: $text)
.accessibilityLabel(flag ? "Post image" : "Post media")
Text(error ?? "Please try again.")
Text(verbatim: "Not a key")
Label("Title", systemImage: "icon")
'''
        keys = localization.initializer_literals(source)
        self.assertEqual(set(keys), {"No blocked accounts", "No muted accounts", "Word or phrase", "Pattern", "Post image", "Post media", "Please try again.", "Title"})


    def test_struct_members_menus_and_search_prompts_are_user_facing(self):
        source = '''
struct Banner: View {
  struct Action {
    let title: LocalizedStringKey
    let perform: () -> Void
  }
  var action: Action? = nil
  var body: some View {
    Text(verbatim: "x")
  }
}
struct Notice {
  let title: String
  let count: Int
}
func show() {
  banner(action: .init(title: "Check and Retry", perform: { retry() }))
  other(Banner.Action(title: busy ? "Retrying" : "Retry", perform: {}))
  record(.init(title: "Not a key", count: 2))
  Menu("Save media") { EmptyView() }
  list.searchable(text: $prefix, prompt: "Search locations")
}
'''
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / 'Banner.swift').write_text(source)
            keys = localization.source_keys([Path(folder)])
        self.assertTrue({'Check and Retry', 'Retrying', 'Retry', 'Save media', 'Search locations'} <= set(keys))
        # A String member, even one sharing a label with a localized member, is not a key.
        self.assertNotIn('Not a key', keys)

    def test_balanced_calls_ignore_parentheses_in_strings(self):
        self.assertEqual(localization.initializer_literals('Text(flag ? "One (" : "Two )")'), ['One (', 'Two )'])


if __name__ == '__main__':
    unittest.main()

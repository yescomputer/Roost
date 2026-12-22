#!/usr/bin/env python3
"""Check that every user-facing string in the app sources has Simplified Chinese and English values.

Strings are found where SwiftUI treats a literal as a localized key (the first literal of common
initializers and modifiers, and search prompts), in String(localized:) calls, in functions and
computed properties typed LocalizedStringKey or LocalizedStringResource, where a literal is passed to a source function's
parameter typed LocalizedStringKey, and where a literal initializes a struct's stored property
typed LocalizedStringKey (by type name, or through `.init(` with only that struct's labels). Interpolations are compared as placeholders, so "Up to \\(n) items"
matches the catalog key "Up to %lld items", and an intent's Summary("Open \\(\\.$tab)") matches "Open ${tab}". Keys without letters (such as "@\\(name)") need no translation.

English is the development language, and both en and zh-Hans require explicit values so all
supported locales stay complete without falling back unexpectedly. Each value must
use the same format specifiers as its key. A value may vary by plural (English "1 minute" and
"2 minutes"): it then needs an `other` form, and every form keeps the key's specifiers. The share extension is its own bundle, so its strings
are checked against its own catalog.
"""
import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# Each catalog with the sources whose strings it translates.
CATALOGS = [
    ([ROOT / 'Packages/RoostKit/Sources/RoostComposition', ROOT / 'Packages/RoostKit/Sources/RoostUI',
      ROOT / 'Packages/RoostKit/Sources/RoostApplication', ROOT / 'Packages/RoostKit/Sources/RoostPlatform',
      ROOT / 'Packages/RoostKit/Sources/RoostLive', ROOT / 'Packages/RoostKit/Sources/RoostAppleBridges',
      ROOT / 'Roost'], ROOT / 'Roost/Localizable.xcstrings'),
    ([ROOT / 'RoostShareExtension'], ROOT / 'RoostShareExtension/Localizable.xcstrings'),
    ([ROOT / 'RoostActionExtension'], ROOT / 'RoostActionExtension/Localizable.xcstrings'),
    # App Shortcut phrases ship in their own catalog, which the App Intents metadata reads.
    ([ROOT / 'Roost'], ROOT / 'Roost/AppShortcuts.xcstrings', 'phrases'),
]
LANGUAGES = ('zh-Hans', 'en')
INITIALIZERS = (
    'Text|Button|Label|navigationTitle|Toggle|Picker|LabeledContent|ContentUnavailableView|Section|'
    'ProgressView|TextField|SecureField|Link|NavigationLink|Tab|TabSection|confirmationDialog|alert|'
    'accessibilityLabel|ShareLink|LocalizedStringResource|IntentDescription|Menu|DisclosureGroup|'
    'Stepper|DatePicker|GroupBox|PhotosPicker|ControlGroup|Summary|PageStatusBarButton|'
    'ModalConfirmButton|ReadingMenu')
LITERAL = r'"((?:[^"\\]|\\.)*)"'
FIRST_LITERAL = re.compile(r'\b(?:' + INITIALIZERS + r')\(\s*' + LITERAL)
LOCALIZED = re.compile(r'String\(\s*localized:\s*' + LITERAL)
PROMPT = re.compile(r'\bprompt:\s*' + LITERAL)
SPECIFIER = re.compile(r'%(?:(\d+)\$)?(lld|ld|d|@|lf|f)')


def interpolations(text):
    """Replaces each \\( ... ) with a placeholder, honoring nested parentheses."""
    out, index = [], 0
    while index < len(text):
        if text.startswith('\\(', index):
            depth, index = 1, index + 2
            while index < len(text) and depth:
                depth += {'(': 1, ')': -1}.get(text[index], 0)
                index += 1
            out.append('{}')
        else:
            out.append(text[index])
            index += 1
    return ''.join(out)


def normalize_source(text):
    return interpolations(text).replace('\\"', '"').replace('\\\\', '\\')


# App Intents parameter summaries name each parameter in the key, as in "Open ${tab}".
SUMMARY_PARAMETER = re.compile(r'\$\{\w+\}')


def normalize_catalog(text):
    return SUMMARY_PARAMETER.sub('{}', SPECIFIER.sub('{}', text))


def localized_functions(source):
    """String literals inside functions and computed properties typed LocalizedStringKey or
    LocalizedStringResource (an error's `localizedStringResource`, a menu's option titles)."""
    keys = []
    for match in re.finditer(
            r'(?:->|\bvar\s+\w+\s*:)\s*(?:LocalizedStringKey|LocalizedStringResource)\??\s*\{',
            source):
        depth, index = 1, match.end()
        while index < len(source) and depth:
            depth += {'{': 1, '}': -1}.get(source[index], 0)
            index += 1
        keys += re.findall(LITERAL, source[match.end():index])
    return keys


FUNCTION = re.compile(r'\bfunc\s+(\w+)\s*(?:<[^>]*>)?\s*\(')
PARAMETER = re.compile(r'\s*(\w+)(?:\s+\w+)?\s*:\s*(?:@\w+\s+)*LocalizedStringKey\b')


def argument_list(source, start):
    """Read a balanced call, ignoring delimiters inside strings and comments."""
    depth, index, quoted, escaped = 1, start, False, False
    while index < len(source) and depth:
        char = source[index]
        if quoted:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                quoted = False
        elif char == '"':
            quoted = True
        elif source.startswith('//', index):
            newline = source.find('\n', index)
            index = len(source) if newline < 0 else newline
            continue
        else:
            depth += {'(': 1, ')': -1}.get(char, 0)
        index += 1
    return source[start:index - 1]


def expression_literals(expression):
    """Localized branches, without treating condition operands or icon names as keys."""
    expression = expression.strip()
    literal = re.fullmatch(LITERAL, expression)
    if literal:
        return [literal.group(1)]
    masked = re.sub(LITERAL, lambda match: ' ' * len(match.group()), expression)
    depth, question, nested = 0, None, 0
    for index, char in enumerate(masked):
        depth += {'(': 1, '[': 1, '{': 1, ')': -1, ']': -1, '}': -1}.get(char, 0)
        if depth:
            continue
        if masked.startswith('??', index):
            return expression_literals(expression[index + 2:])
        if char == '?' and index + 1 < len(masked) and masked[index + 1].isspace():
            if question is None:
                question = index
            else:
                nested += 1
        elif char == ':' and question is not None:
            if nested:
                nested -= 1
            else:
                return (expression_literals(expression[question + 1:index])
                        + expression_literals(expression[index + 1:]))
    return []


def initializer_literals(source):
    keys = []
    for match in re.finditer(r'\b(?:' + INITIALIZERS + r')\(\s*', source):
        arguments = top_level(argument_list(source, match.end()))
        if arguments:
            keys += expression_literals(arguments[0])
    return keys


def top_level(arguments):
    """Splits an argument or parameter list at its top-level commas."""
    parts, depth, current, quoted = [], 0, [], False
    for index, char in enumerate(arguments):
        if char == '"' and (index == 0 or arguments[index - 1] != '\\'):
            quoted = not quoted
        if not quoted:
            depth += {'(': 1, '[': 1, '{': 1, ')': -1, ']': -1, '}': -1}.get(char, 0)
            if char == ',' and depth == 0:
                parts.append(''.join(current))
                current = []
                continue
        current.append(char)
    return parts + [''.join(current)]


def localized_parameters(sources):
    """(function, label, position) of each parameter typed LocalizedStringKey; `_` labels are None."""
    found = set()
    for folder in sources:
        for path in folder.rglob('*.swift'):
            source = path.read_text()
            for match in FUNCTION.finditer(source):
                for position, parameter in enumerate(top_level(argument_list(source, match.end()))):
                    typed = PARAMETER.match(parameter)
                    if typed:
                        label = None if typed.group(1) == '_' else typed.group(1)
                        found.add((match.group(1), label, position))
    return found


def parameter_literals(source, parameters):
    """Literals passed where a LocalizedStringKey parameter of a source function is expected."""
    keys = []
    for name, label, position in parameters:
        for call in re.finditer(r'\b' + name + r'\(', source):
            arguments = top_level(argument_list(source, call.end()))
            candidates = arguments[position:position + 1] if label is None else arguments
            for argument in candidates:
                prefix = '' if label is None else label + r':\s*'
                value = re.match(r'\s*' + prefix + r'(.*)', argument, re.DOTALL)
                if value:
                    keys += expression_literals(value.group(1))
    return keys


STRUCT = re.compile(r'\bstruct\s+(\w+)[^{]*\{')
STORED = re.compile(r'^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:private|fileprivate|internal|public)\s+)?'
                    r'(?:let|var)\s+(\w+)\s*:\s*([^=\n]+?)\s*(?:=.*)?$', re.M)


def outer_text(source, start):
    """The body of the block opening before `start`, without its nested blocks."""
    depth, index, kept = 1, start, []
    while index < len(source) and depth:
        char = source[index]
        depth += {'{': 1, '}': -1}.get(char, 0)
        if depth == 1 and char != '}':
            kept.append(char)
        index += 1
    return ''.join(kept)


def localized_members(sources):
    """{struct name: (all stored property names, those typed LocalizedStringKey)}."""
    members = {}
    for folder in sources:
        for path in folder.rglob('*.swift'):
            source = path.read_text()
            for match in STRUCT.finditer(source):
                stored = STORED.findall(outer_text(source, match.end()))
                names = {name for name, _ in stored}
                localized = {name for name, kind in stored
                             if re.fullmatch(r'LocalizedStringKey\??', kind.strip())}
                if localized:
                    members[match.group(1)] = (names, localized)
    return members


def member_literals(source, members):
    """Literals initializing a LocalizedStringKey member through `Type(` or an inferred `.init(`."""
    keys = []
    for call in re.finditer(r'(?:\b(\w+)|\.init)\(', source):
        if call.group(1) and call.group(1) not in members:
            continue
        arguments = top_level(argument_list(source, call.end()))
        labelled = [re.match(r'\s*(\w+)\s*:(.*)', argument, re.DOTALL) for argument in arguments]
        labels = {match.group(1) for match in labelled if match}
        if call.group(1):
            candidates = [members[call.group(1)]]
        else:
            candidates = [member for member in members.values() if labels and labels <= member[0]]
        localized = set().union(*(member[1] for member in candidates)) if candidates else set()
        for match in labelled:
            if match and match.group(1) in localized:
                keys += expression_literals(match.group(2))
    return keys


def phrase_keys(sources):
    """App Shortcut phrases; `\\(.applicationName)` and `\\(\\.$tab)` match `${applicationName}` and
    `${tab}` in the catalog."""
    keys = {}
    for folder in sources:
        for path in sorted(folder.rglob('*.swift')):
            source = path.read_text()
            for match in re.finditer(r'\bphrases:\s*\[', source):
                depth, index = 1, match.end()
                while index < len(source) and depth:
                    depth += {'[': 1, ']': -1}.get(source[index], 0)
                    index += 1
                for raw in re.findall(LITERAL, source[match.end():index - 1]):
                    shown = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
                    keys.setdefault(normalize_source(raw), shown.as_posix())
    return keys


def source_keys(sources):
    keys = {}
    parameters = localized_parameters(sources)
    members = localized_members(sources)
    for folder in sources:
        for path in sorted(folder.rglob('*.swift')):
            source = path.read_text()
            found = initializer_literals(source) + LOCALIZED.findall(source) + PROMPT.findall(source)
            found += localized_functions(source) + parameter_literals(source, parameters)
            found += member_literals(source, members)
            found += re.findall(r'\b(?:Parameter|DisplayRepresentation|TypeDisplayRepresentation)\(\s*(?:title|name):\s*' + LITERAL, source)
            found += re.findall(r'\bshortTitle:\s*' + LITERAL, source)
            for raw in found:
                key = normalize_source(raw)
                if re.search(r'[A-Za-z]', key.replace('{}', '')):
                    shown = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
                    keys.setdefault(key, shown.as_posix())
    return keys


def specifiers(text):
    """The specifier types in argument order; positional specifiers are placed at their index."""
    found = list(SPECIFIER.finditer(text))
    if any(match.group(1) for match in found):
        return sorted((int(match.group(1) or 0), match.group(2)) for match in found)
    return [(index + 1, match.group(2)) for index, match in enumerate(found)]


def catalog_keys(catalog, language, problems):
    data = json.loads(catalog.read_text())
    translated = {}
    for key, entry in data.get('strings', {}).items():
        if language == LANGUAGES[0] and 'extractionState' in entry:
            problems.append(f'EXTRACTION_STATE in {catalog.name}: {key!r}')
        units = localized_units(entry.get('localizations', {}).get(language, {}))
        # The checker writes interpolations as {}; in a catalog that is a literal, so the
        # runtime key (with %lld or %@) never matches and the source language shows instead.
        if '{}' in key or any('{}' in unit.get('value', '') for unit in units.values()):
            problems.append(f'BRACES {language} in {catalog.name}: {key!r}')
        if units and all(
                unit.get('state') == 'translated' and unit.get('value') for unit in units.values()):
            translated[normalize_catalog(key)] = key
            for form, unit in units.items():
                if specifiers(unit['value']) != specifiers(key):
                    shown = '' if form is None else f' [{form}]'
                    problems.append(
                        f'SPECIFIERS {language}{shown}: {key!r} -> {unit["value"]!r}')
    return translated


def localized_units(localization):
    """The string units a language shows, by plural form; None names a plain stringUnit.

    A plural variation counts only with its required `other` form, and every form needs a value.
    Other variation kinds (such as by device) are not used and read as untranslated.
    """
    if 'stringUnit' in localization:
        return {None: localization['stringUnit']}
    plural = localization.get('variations', {}).get('plural', {})
    if 'other' not in plural:
        return {}
    return {form: value.get('stringUnit', {}) for form, value in plural.items()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--list', action='store_true', help='print every source key and exit')
    args = parser.parse_args()
    problems, total = [], 0
    for sources, catalog, *kind in CATALOGS:
        keys = phrase_keys(sources) if kind == ['phrases'] else source_keys(sources)
        total += len(keys)
        if args.list:
            for key, path in sorted(keys.items()):
                print(f'{path}\t{key}')
            continue
        name = catalog.relative_to(ROOT).as_posix()
        for language in LANGUAGES:
            translated = catalog_keys(catalog, language, problems)
            missing = sorted(key for key in keys if key not in translated)
            stale = sorted(key for key in translated if key not in keys)
            problems += [f'MISSING {language}: {key!r} ({keys[key]})' for key in missing]
            problems += [f'UNUSED {language} in {name}: {translated[key]!r}' for key in stale]
    if args.list:
        return
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        raise SystemExit(f'FAIL: {len(problems)} localization problems')
    print(f'PASS: {total} user-facing strings have {" and ".join(LANGUAGES)} values')


if __name__ == '__main__':
    main()

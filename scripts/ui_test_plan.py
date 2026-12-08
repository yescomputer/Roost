"""Inventory ordinary UI selections (explicit or exclusion-based) without starting Xcode."""
import json
import re

SMOKE_TESTS = [
    'RoostUITests/RoostTimelinePostUITests/testPostFocusedScopeKeepsCoreTabsAndRemovesRetiredEntrances',
    'RoostUITests/RoostTimelinePostUITests/testPostActionsKeepNativeSelectionAndVisibleCountsWithoutSpokenOverrides',
    'RoostUITests/RoostComposerDraftsUITests/testSyntheticDraftIsSavedReopenedAndDeleted',
]


def declared_methods(root):
    declared = set()
    conditional = set()
    for path in sorted((root / 'RoostUITests').rglob('*.swift')):
        source = path.read_text()
        methods = re.findall(r'\bfunc\s+(test\w+)\s*\(', source)
        if not methods:
            continue
        classes = re.findall(r'^(?:final\s+)?class\s+(\w+)\s*:', source, re.M)
        if len(classes) != 1:
            raise ValueError('UI method inventory needs one explicit case class per file')
        names = {classes[0] + '/' + name + '()' for name in methods}
        if len(names) != len(methods) or declared.intersection(names):
            raise ValueError('Duplicate UI method declarations')
        declared.update(names)
        starts = list(re.finditer(r'\bfunc\s+(test\w+)\s*\(', source))
        for i, match in enumerate(starts):
            end = starts[i + 1].start() if i + 1 < len(starts) else len(source)
            if 'XCTSkip(' in source[match.start():end]:
                conditional.add(classes[0] + '/' + match[1] + '()')
    return declared, conditional


def resolve_target_methods(target, declared):
    selected = target.get('selectedTests')
    skipped = target.get('skippedTests')
    if selected is not None and skipped is not None:
        raise ValueError('UI test plan target cannot combine selectedTests and skippedTests')
    if selected is not None:
        if not selected or len(selected) != len(set(selected)):
            raise ValueError('Explicit UI plan must select each method once')
        return set(selected)
    if skipped is not None:
        if len(skipped) != len(set(skipped)):
            raise ValueError('Exclusion UI plan must not duplicate skipped entries')
        excluded = set()
        for entry in skipped:
            if '/' in entry:
                normalized = entry if entry.endswith('()') else entry + '()'
                if normalized not in declared:
                    raise ValueError('Skipped UI method is missing from sources: ' + entry)
                excluded.add(normalized)
            else:
                matched = {name for name in declared if name.startswith(entry + '/')}
                if not matched:
                    raise ValueError('Skipped UI class is missing from sources: ' + entry)
                excluded.update(matched)
        result = declared - excluded
        if not result:
            raise ValueError('Exclusion UI plan resolved to zero methods')
        return result
    if not declared:
        raise ValueError('UI plan resolved to zero methods')
    return set(declared)


def selected_methods(root, plan):
    targets = json.loads((root / f'TestPlans/{plan}.xctestplan').read_text())['testTargets']
    if len(targets) != 1 or targets[0]['target']['name'] != 'RoostUITests' \
            or targets[0].get('parallelizable') is not False:
        raise ValueError(f'{plan} must select one serial ordinary UI target')
    declared, _ = declared_methods(root)
    return resolve_target_methods(targets[0], declared)


def validate(root):
    declared, conditional = declared_methods(root)
    functional = selected_methods(root, 'Roost-UI')
    performance = selected_methods(root, 'Roost-Perf')
    if functional & performance or functional | performance != declared:
        raise ValueError('UI/Perf selections must cover every declared method exactly once; '
                         f'missing={sorted(declared - functional - performance)}, '
                         f'unknown={sorted((functional | performance) - declared)}, '
                         f'duplicate={sorted(functional & performance)}')
    smoke = {name.removeprefix('RoostUITests/') + '()' for name in SMOKE_TESTS}
    if len(smoke) != 3 or not smoke <= functional:
        raise ValueError('Smoke must be the explicit three-case subset of functional UI')
    prerequisites = json.loads((root / 'TestPlans/UI-Prerequisites.json').read_text())
    if set(prerequisites) - functional or set(prerequisites) != conditional:
        raise ValueError('Prerequisites must identify every conditional functional UI method')
    for name, entry in prerequisites.items():
        if not entry.get('environment') or not entry.get('setup'):
            raise ValueError(f'{name} needs explicit setup and environment')
    return {'functionalMethods': len(functional), 'performanceMethods': len(performance),
            'conditionalMethods': len(prerequisites)}

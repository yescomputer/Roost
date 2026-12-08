#!/usr/bin/env python3
"""Validate exact test mappings; report current results separately for each actual environment."""
import argparse
import json
import re
import subprocess
from verification import EVIDENCE, ROOT, docs_root, execution_environment, input_digests, matching_inputs
from ui_test_plan import selected_methods


def mask_swift(source):
    """Hide strings and nested comments before inspecting declaration scopes."""
    result = list(source)
    position = 0
    quotes = re.compile(r'(#{0,})("""|")')
    while position < len(source):
        start = position
        if source.startswith('//', position):
            end = source.find('\n', position)
            position = len(source) if end < 0 else end
        elif source.startswith('/*', position):
            position += 2
            depth = 1
            while position < len(source) and depth:
                if source.startswith('/*', position):
                    depth += 1
                    position += 2
                elif source.startswith('*/', position):
                    depth -= 1
                    position += 2
                else:
                    position += 1
        elif match := quotes.match(source, position):
            ending = match[2] + match[1]
            position = match.end()
            while position < len(source):
                if source.startswith(ending, position):
                    position += len(ending)
                    break
                if source.startswith('\\' + match[1], position):
                    position += 2 + len(match[1])
                else:
                    position += 1
        else:
            position += 1
            continue
        result[start:position] = ['\n' if c == '\n' else ' ' for c in source[start:position]]
    return ''.join(result)


def parameter_labels(source, start):
    depth, beginning, labels = 0, start, []
    for position in range(start, len(source)):
        character = source[position]
        if character in '([{<':
            depth += 1
        elif character == ')' and depth == 0 or character == ',' and depth == 0:
            parameter = source[beginning:position].strip()
            if parameter:
                label = re.match(r'(\w+)(?:\s+\w+)?\s*:', parameter)
                if not label:
                    raise ValueError('Unsupported test parameter declaration: ' + parameter)
                labels.append(label[1] + ':')
            if character == ')':
                return ''.join(labels)
            beginning = position + 1
        elif character in ')]}>':
            depth -= 1
    raise ValueError('Unclosed test parameters')


def declared_tests(root):
    manifest = (root / 'Packages/RoostKit/Package.swift').read_text()
    targets = re.findall(r'\.testTarget\(\s*name:\s*"(\w+)"', manifest)
    locations = [(name, root / 'Packages/RoostKit/Tests' / name) for name in targets]
    locations += [(name, root / name) for name in ['RoostTests', 'RoostUITests']]
    declaration = re.compile(r'\b(?:struct|class|enum|actor|extension)\s+(?P<type>\w+(?:\.\w+)*)[^{};]*\{'
                             r'|(?P<brace>[{}])|\bfunc\s+(?P<method>\w+)\s*\(')
    tests = set()
    for target, directory in locations:
        sources = [mask_swift(path.read_text()) for path in directory.rglob('*.swift')]
        support = [mask_swift(p.read_text()) for p in (root / 'RoostUITestSupport').rglob('*.swift')]
        parents = {match[1]: set(re.findall(r'\w+', match[2])) for source in sources + support
                   for match in re.finditer(r'\bclass\s+(\w+)\s*:\s*([^{}]+)\{', source)}
        xctest_suites = {'XCTestCase'}
        while inherited := {name for name, bases in parents.items() if bases & xctest_suites} - xctest_suites:
            xctest_suites |= inherited
        for source in sources:
            depth, boundary, types = 0, 0, []
            for match in declaration.finditer(source):
                if match['type']:
                    depth += 1
                    types.append((depth, match['type'], match['type'] in xctest_suites))
                    boundary = match.end()
                elif match['brace']:
                    depth += 1 if match['brace'] == '{' else -1
                    while types and types[-1][0] > depth:
                        types.pop()
                    boundary = match.end()
                elif types and types[-1][0] == depth:
                    method = match['method']
                    swift_test = re.search(r'@Test\b', source[boundary:match.start()])
                    if swift_test or types[-1][2] and method.startswith('test'):
                        suite = '.'.join(row[1] for row in types)
                        labels = parameter_labels(source, match.end())
                        identifier = f'{target}/{suite}/{method}({labels})'
                        if identifier in tests:
                            raise ValueError('Duplicate test declaration: ' + identifier)
                        tests.add(identifier)
    return tests


def validate_mapping(scenarios, mappings, root):
    assert set(mappings) <= {r['id'] for r in scenarios}, 'unknown acceptance ID'
    declared = declared_tests(root)
    ui = {'RoostUITests/' + name for plan in ['Roost-UI', 'Roost-Perf']
          for name in selected_methods(root, plan)}
    unit = json.loads((root / 'TestPlans/Roost-Unit.xctestplan').read_text())['testTargets']
    assert any(row['target']['name'] == 'RoostTests' and not row.get('skippedTests')
               and not row.get('selectedTests') and not row.get('skipped') for row in unit), 'App unit target excluded'
    for key, mapping in mappings.items():
        assert mapping['coverage'] in ['partial', 'full'], key
        assert mapping.get('scope', 'included') in ['included', 'excluded'], key
        tests = mapping['tests']
        assert len(tests) == len(set(tests)), f'{key}: duplicate test'
        if mapping.get('scope') == 'excluded':
            assert not tests and mapping['remaining'], key
        elif mapping['coverage'] == 'full':
            assert tests and not mapping['remaining'], f'{key}: full coverage needs tests and no declared gap'
        else:
            assert mapping['remaining'], f'{key}: partial coverage needs a declared gap'
        for test in tests:
            assert test in declared, f'{key}: test target, suite or method missing: {test}'
            assert not test.startswith('RoostUITests/') or test in ui, f'{key}: UI test is absent from its plan: {test}'


def state(mapping, evidence, inputs):
    if not mapping:
        return 'not_run', '尚无完整映射'
    if mapping.get('scope') == 'excluded':
        return 'out_of_scope', mapping['remaining']
    observed = {}
    environments = set()
    for run in evidence:
        if not matching_inputs(run, inputs) or run.get('state') != 'finished' or not run.get('inputsUnchanged'):
            continue
        environments.add(json.dumps(run.get('environment'), sort_keys=True))
        for result in run.get('runs', []):
            for test in result.get('tests', []):
                if 'id' in test and 'result' in test:
                    outcome = test['result']
                    if outcome != 'Failed' and (result.get('exitCode') != 0 or result.get('result') != 'Passed'):
                        outcome = 'Unavailable'
                    observed.setdefault(test['id'], []).append(outcome)
    if len(environments) > 1:
        return 'not_run', '不同环境的结果不能拼接验收'
    required = mapping['tests']
    if any('Failed' in observed.get(test, []) for test in required):
        return 'failed', '测试失败'
    if not required or any(not observed.get(test) or set(observed[test]) != {'Passed'} for test in required):
        return 'not_run', '结果缺失、已过期、跳过或范围不足'
    if mapping['coverage'] != 'full':
        return 'partial', mapping['remaining']
    return 'passed', '映射中的断言已通过；仅适用于本节环境与执行范围，不代表真实账号或其他平台'


def current_environments(evidence):
    groups = {}
    actual = {}
    for summary in evidence:
        if summary.get('verificationScope') != 'offline':
            continue
        environment = summary.get('environment', {})
        try:
            scope = (environment['platform'], environment['configuration'])
            if scope not in actual:
                actual[scope] = execution_environment(*scope)
            current = actual[scope]
        except (OSError, ValueError, KeyError, subprocess.CalledProcessError):
            continue
        # A changed SDK, runtime or toolchain cannot inherit a previous pass.
        if environment != current:
            continue
        key = json.dumps(environment, sort_keys=True)
        groups.setdefault(key, {'environment': environment, 'summaries': []})['summaries'].append(summary)
    return groups


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='only validate the mapping; read no results')
    args = parser.parse_args()
    docs = docs_root(ROOT)
    if docs is None:
        print('SKIP: external docs directory not present')
        return
    scenarios = json.loads((docs / 'spec/data/acceptance-scenarios.json').read_text())
    mappings = json.loads((docs / 'status/acceptance-map.json').read_text())['scenarios']
    validate_mapping(scenarios, mappings, ROOT)
    if args.check:
        print(f'PASS: acceptance map; {len(mappings)} scenarios; exact targets, suites, methods and UI plan membership')
        return
    evidence = [json.loads(p.read_text()) for p in sorted(EVIDENCE.glob('Roost-*.json'))]
    inputs = input_digests()
    groups = current_environments(evidence)
    if not groups:
        groups['unverified'] = {'environment': {}, 'summaries': []}
    lines = ['# 验收状态（生成）', '',
             '按当前源码、规格、映射和实际环境计算；各环境独立，不拼接主机、Simulator 或真实账号结果。full 是断言覆盖声明，不是运行结论。', '',
             '输入摘要：`' + json.dumps(inputs, sort_keys=True) + '`。', '']
    for _, group in sorted(groups.items()):
        environment, summaries = group['environment'], group['summaries']
        rows = [(r, *state(mappings.get(r['id']), summaries, inputs)) for r in scenarios]
        counts = {s: sum(status == s for _, status, _ in rows) for s in ['passed', 'partial', 'failed', 'not_run', 'out_of_scope']}
        lines += ['## ' + environment.get('platform', '无可核对的当前运行结果'), '',
                  '`' + json.dumps(environment, ensure_ascii=False, sort_keys=True) + '`', '',
                  ' / '.join(f'{k}: {v}' for k, v in counts.items()), '',
                  '| 场景 | 状态 | 测试与剩余范围 |', '| --- | --- | --- |']
        for scenario, status, reason in rows:
            mapping = mappings.get(scenario['id'], {})
            tests = mapping.get('tests', [])
            details = '<br>'.join('`' + t + '`' for t in tests)
            if mapping.get('remaining') and mapping['remaining'] != reason:
                reason += '<br>声明的缺口：' + mapping['remaining']
            lines.append(f'| {scenario["id"]} · {scenario["title"]} | {status} | {details}<br>{reason} |')
        lines.append('')
        print(environment.get('platform', 'unverified') + ': ' + json.dumps(counts))
    text = '\n'.join(lines) + '\n'
    output = ROOT / '.build/acceptance-status.md'
    output.parent.mkdir(exist_ok=True)
    output.write_text(text)
    print(output.relative_to(ROOT))


if __name__ == '__main__':
    main()

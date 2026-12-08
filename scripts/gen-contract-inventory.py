#!/usr/bin/env python3
"""Generate concise spec indexes from their current JSON definitions; no network access."""
from __future__ import annotations

import argparse
import collections
import json
import os
from pathlib import Path

from verification import docs_root

ROOT = Path(__file__).resolve().parents[1]


def escaped(value):
    return str(value).replace('|', '\\|').replace('\n', ' ')


def build_pages(root=ROOT, docs=None):
    docs = docs or docs_root(root)
    if docs is None:
        raise FileNotFoundError('External docs/spec directory not found')
    spec = docs / 'spec'
    contracts_rel = Path(os.path.relpath(root / 'Contracts', spec / 'api')).as_posix()
    def load(name):
        return json.loads((spec / 'data' / f'{name}.json').read_text())
    operations = load('graphql-operations')
    http = load('http-endpoints')
    inputs = load('graphql-input-types')
    shapes = load('data-shapes')
    scenarios = load('acceptance-scenarios')
    reviewed = json.loads((root / 'Contracts/reviewed.json').read_text())['endpoints']
    enabled = json.loads((root / 'Contracts/enabled.json').read_text())['endpoints']
    enabled_ids = {r['reviewed'] for r in enabled}
    active = collections.Counter(r['contractID'] for r in reviewed if r['id'] in enabled_ids)
    pages = {}
    def save(name, lines):
        pages[spec / name] = '\n'.join(lines).rstrip() + '\n'
    notice = '> 由 `scripts/gen-contract-inventory.py` 生成；修改 JSON 后重新生成，不在索引中维护第二份字段定义。'
    lines = ['# 合同清单', '', notice, '',
             '## 当前资料', '', '| 资源 | 数量 | 定义 |', '| --- | --- | --- |',
             f'| GraphQL 操作 | {len(operations)} | [接口索引](api/graphql.md) |',
             f'| 查询选择集 | {sum(bool(r.get("document_file")) for r in operations)} | `api/graphql/` |',
             f'| HTTP 接口 | {len(http)} | [接口索引](api/http.md) |',
             f'| 输入类型 | {len(inputs)} | [类型索引](api/input-types.md) |',
             f'| 响应形状 / 字段名 | {len(shapes)} / {sum(len(r["fields"]) for r in shapes)} | [字段索引](api/data-shapes.md) |',
             f'| 行为场景 | {len(scenarios)} | [行为索引](pitfalls.md) |',
             f'| 已审查 / 已启用请求记录 | {len(reviewed)} / {len(enabled)} | [审查与启用](../guides/contracts.md) |', '',
             '一个合同可绑定多个请求 profile，数量不能相互替代。查询文档说明选择集，不能证明线上可用；只有启用的已审查记录进入 App。', '',
             '## GraphQL 资料完整度', '', '| 范围 | 带查询文档 | 仅操作条目 |', '| --- | --- | --- |']
    groups = collections.defaultdict(collections.Counter)
    for row in operations:
        groups[row['group']]['document' if row.get('document_file') else 'operation'] += 1
    for group, counts in sorted(groups.items()):
        lines.append(f'| {group} | {counts["document"]} | {counts["operation"]} |')
    lines += ['', '仅操作条目因现用审查记录的绑定而保留；有效参数取自该审查记录。范围外与无内容、无现用引用的候选不积累在目录中。', '',
              '类型与字段名中未定义的必填性、可空性和响应语义保持未知。验证边界见[验证说明](validation.md)，实际缺口见[实施状态](../status/implementation-status.md)。']
    save('contract-inventory.md', lines)

    lines = ['# GraphQL 接口索引', '', notice, '',
             '[完整操作资料](../data/graphql-operations.json)保存方法、操作 ID、变量和响应根；选择集单独保存。表中“启用记录”只统计绑定当前合同 ID 的 profile。', '',
             '| ID | 操作 | 查询选择集 | 启用记录 |', '| --- | --- | --- | --- |']
    for row in operations:
        document = row.get('document_file')
        source = f'[查看]({document.removeprefix("api/")})' if document else '见已审查请求'
        lines.append(f'| <a id="{row["id"].lower()}"></a>{row["id"]} | `{row["name"]}` | {source} | {active[row["id"]]} |')
    lines += ['', f'当前网页新增的操作由[观察补充]({contracts_rel}/supplements.json)绑定稳定 RWEB ID；请求参数见[已审查记录]({contracts_rel}/reviewed.json)，不从其他操作拼接。']
    save('api/graphql.md', lines)

    lines = ['# HTTP 接口索引', '', notice, '',
             f'[完整资料](../data/http-endpoints.json)保存参数、响应和未验证说明。端点资料不自动授权发送，精确主机、方法和正文以[已审查记录]({contracts_rel}/reviewed.json)为准。', '',
             '| ID | 名称 | 方法 | 启用记录 |', '| --- | --- | --- | --- |']
    for row in http:
        lines.append(f'| <a id="{row["id"].lower()}"></a>{row["id"]} | {escaped(row["name"])} | {escaped(row["method"])} | {active[row["id"]]} |')
    lines += ['', f'X 内置翻译的 grok 路径属于翻译能力；应用内通知与系统推送分别界定。新增网页请求若不在目录中，按[观察补充]({contracts_rel}/supplements.json)核对。']
    save('api/http.md', lines)

    lines = ['# GraphQL 输入类型', '', notice, '',
             '[类型数据](../data/graphql-input-types.json)只保留当前查询文档引用的类型。枚举保存候选值；输入对象只保存已知字段名，字段类型与必填性未知，不能据此补造请求。', '',
             '| 类型 | 种类 | 字段 / 枚举项数 |', '| --- | --- | --- |']
    for row in inputs:
        lines.append(f'| `{row["name"]}` | {row["kind"]} | {len(row.get("fields", row.get("values", [])))} |')
    save('api/input-types.md', lines)

    lines = ['# 响应字段索引', '', notice, '',
             '[字段数据](../data/data-shapes.json)按稳定 DATA ID 保存名称、上下文和字段名。字段类型、可空性和服务端必填性均未确认；字段缺失时如何处理由归一化合同与具体观察决定。', '',
             '| 上下文 | 形状数 | 字段数 |', '| --- | --- | --- |']
    contexts = collections.defaultdict(lambda: [0, 0])
    for row in shapes:
        counts = contexts[row['context']]
        counts[0] += 1
        counts[1] += len(row['fields'])
    for context, counts in sorted(contexts.items()):
        lines.append(f'| `{context}` | {counts[0]} | {counts[1]} |')
    lines += ['', '该目录不是完整的服务端 schema，也不用于计算归一化覆盖率。帖子字段合并与文本坐标见[数据合同](../data-and-text.md)。']
    save('api/data-shapes.md', lines)

    lines = ['# 行为与风险索引', '', notice, '',
             '[场景 JSON](data/acceptance-scenarios.json)是要求、触发、预期和风险的唯一正文。测试对应与剩余范围见[验收映射](../status/acceptance-map.json)，运行结果由当前源码的实际执行产生。', '']
    categories = dict.fromkeys(row['id'].split('-')[0] for row in scenarios)
    for category in categories:
        lines += [f'## {category}', '', '| ID | 行为 |', '| --- | --- |']
        for row in scenarios:
            if row['id'].split('-')[0] == category:
                lines.append(f'| <a id="{row["id"].lower()}"></a>{row["id"]} | {escaped(row["title"])} |')
        lines.append('')
    save('pitfalls.md', lines)
    return pages


def write_pages(pages, check=False):
    for path, text in pages.items():
        if check:
            if not path.is_file() or path.read_text() != text:
                raise ValueError(f'Generated spec index differs: {path.name}')
        else:
            path.write_text(text)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='check all indexes without writing')
    args = parser.parse_args()
    docs = docs_root(ROOT)
    if docs is None:
        if args.check:
            print('SKIP: external docs/spec directory not present')
            return
        raise SystemExit('FAIL: external docs/spec directory not present (set ROOST_DOCS_DIR or keep ../Roost-docs/docs)')
    pages = build_pages(ROOT, docs)
    write_pages(pages, args.check)
    print(f'PASS: {len(pages)} spec indexes ' + ('are current' if args.check else 'generated'))


if __name__ == '__main__':
    main()

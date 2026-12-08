#!/usr/bin/env python3
"""Keep private values out of the public repository without printing them.

Built-in rules catch credential shapes and private network addresses in tracked text files.
A maintainer may also keep a private list outside the repository (one literal per line,
case-insensitive, or `re:<pattern>`; `#` starts a comment). It is read from
ROOST_PRIVATE_STRINGS or ../Roost-docs/private/private-strings.txt; an empty ROOST_PRIVATE_STRINGS
disables it. Values from ignored root `.env.*` files are added to that list. Without a list
(public CI) only the built-in rules run. Failures name the rule or list line, never the value.

Default: scan the tracked working tree. `--message-file PATH` (commit-msg hook) scans a message
being written and the staged changes. `--commits REV...` (pre-push hook) scans the added lines and
messages of the commits `git rev-list REV...` selects, so a value removed again before a push is
still caught.
"""
import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
BUILTIN = [
    ('private-ipv4', re.compile(
        r'(?<![\d.])(?:10\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01])|192\.168)\.\d{1,3}\.\d{1,3}(?![\d.])')),
    ('private-key', re.compile(r'-----BEGIN [A-Z ]*PRIVATE KEY-----')),
    ('session-cookie', re.compile(r'\b(?:auth_token|ct0|kdt|twid)=(?!\[)[A-Za-z0-9%_-]{16,}')),
    ('bearer-token', re.compile(r'Bearer\s+[A-Za-z0-9%._~+/=-]{40,}')),
]
SYNTHETIC = re.compile(r'(?i)synthetic|example|redacted')
MIN_ENV_VALUE = 6


def private_list_path():
    configured = os.environ.get('ROOST_PRIVATE_STRINGS')
    if configured is not None:
        return Path(configured) if configured else None
    return ROOT.parent / 'Roost-docs' / 'private' / 'private-strings.txt'


def load_private_rules(path=None, root=ROOT):
    """Return [(label, compiled pattern)] and whether a private list was found."""
    rules, found = [], False
    path = private_list_path() if path is None else path
    if path and path.is_file():
        found = True
        for number, line in enumerate(path.read_text(encoding='utf-8').splitlines(), 1):
            text = line.strip()
            if not text or text.startswith('#'):
                continue
            source = text[3:] if text.startswith('re:') else re.escape(text)
            rules.append((f'private list line {number}', re.compile(source, re.IGNORECASE)))
    for env_file in sorted(root.glob('.env.*')):
        if env_file.name in {'.env.example', '.env.sample'} or not env_file.is_file():
            continue
        for number, line in enumerate(env_file.read_text(encoding='utf-8', errors='replace').splitlines(), 1):
            key, sep, value = line.partition('=')
            value = value.strip().strip('"\'')
            if sep and not key.lstrip().startswith('#') and len(value) >= MIN_ENV_VALUE:
                found = True
                rules.append((f'{env_file.name} line {number}', re.compile(re.escape(value), re.IGNORECASE)))
    return rules, found


def builtin_hits(text):
    for name, pattern in BUILTIN:
        for match in pattern.finditer(text):
            if not SYNTHETIC.search(match.group()):
                yield name
                break


def line_hits(text, private_rules, binary=False):
    """Yield (line number, rule label) for one file or message."""
    for number, line in enumerate(text.splitlines(), 1):
        labels = [] if binary else list(builtin_hits(line))
        labels += [label for label, pattern in private_rules if pattern.search(line)]
        for label in labels:
            yield number, label


def scan_tree(private_rules, root=ROOT):
    names = subprocess.run(['git', 'ls-files', '-z'], cwd=root, check=True,
                           capture_output=True).stdout.decode().split('\0')
    for name in filter(None, names):
        path = root / name
        if not path.is_file() or path.is_symlink():
            continue
        data = path.read_bytes()
        binary = b'\0' in data[:8192]
        text = data.decode('latin-1' if binary else 'utf-8', errors='replace')
        for number, label in line_hits(text, private_rules, binary):
            yield f'{name}:{number}', label
    # File names are published too.
    for number, label in line_hits('\n'.join(filter(None, names)), private_rules):
        yield f'tracked path #{number}', label


def diff_hits(diff, private_rules, prefix):
    """Scan the paths and added lines of a unified diff."""
    current = '?'
    for line in diff.splitlines():
        if line.startswith('+++ '):
            current = line[6:] if line.startswith('+++ b/') else line[4:]
        elif line.startswith('diff --git '):
            for _, label in line_hits(line, private_rules):
                yield f'{prefix}path', label
        elif line.startswith('+'):
            for _, label in line_hits(line[1:], private_rules):
                yield f'{prefix}{current}', label


def git_diff(args, root):
    return subprocess.run(['git', *args, '--no-ext-diff', '--no-textconv', '--unified=0'], cwd=root,
                          check=True, capture_output=True, text=True, errors='replace').stdout


def scan_commits(revisions, private_rules, root=ROOT):
    commits = subprocess.run(['git', 'rev-list', *revisions], cwd=root, check=True,
                             capture_output=True, text=True).stdout.split()
    for commit in commits:
        short = commit[:12]
        message = subprocess.run(['git', 'log', '-1', '--format=%B', commit], cwd=root, check=True,
                                 capture_output=True, text=True).stdout
        for _, label in line_hits(message, private_rules):
            yield f'commit {short} message', label
        yield from diff_hits(git_diff(['show', '--format=', commit], root), private_rules, f'commit {short} ')


def scan_pending_commit(message_file, private_rules, root=ROOT):
    """commit-msg hook: the message being written and the staged changes."""
    message = '\n'.join(line for line in Path(message_file).read_text(encoding='utf-8', errors='replace')
                        .splitlines() if not line.startswith('#'))
    for number, label in line_hits(message, private_rules):
        yield f'commit message line {number}', label
    yield from diff_hits(git_diff(['diff', '--cached'], root), private_rules, 'staged ')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--message-file', type=Path,
                      help='commit-msg hook: scan this message and the staged changes instead of the tree')
    mode.add_argument('--commits', nargs=argparse.REMAINDER,
                      help='git rev-list arguments selecting commits to scan instead of the tree')
    args = parser.parse_args(argv)
    private_rules, found = load_private_rules()
    if args.message_file is not None:
        hits = list(scan_pending_commit(args.message_file, private_rules))
    elif args.commits is not None:
        hits = list(scan_commits(args.commits, private_rules))
    else:
        hits = list(scan_tree(private_rules))
    for location, label in hits:
        print(f'FAIL: {location}: {label}; value not printed', file=sys.stderr)
    scope = 'built-in and private rules' if found else 'built-in rules only (no private list found)'
    print(('FAIL' if hits else 'PASS') + f': private strings, {scope}')
    return 1 if hits else 0


if __name__ == '__main__':
    raise SystemExit(main())

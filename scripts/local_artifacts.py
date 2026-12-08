#!/usr/bin/env python3
"""Bound local build artifacts. Deletion is explicit; only owned, rebuildable paths qualify."""
import argparse
import contextlib
import fcntl
import json
import os
import plistlib
import shlex
import shutil
import sqlite3
import subprocess
import sys
import time
import uuid
from pathlib import Path

from verification import ROOT, atomic_json, timestamp

GIB = 1024 ** 3
MAX_BUILD_BYTES = 20 * GIB
MIN_FREE_BYTES = 5 * GIB
MAX_RESULT_BYTES = 5 * GIB
MAX_SUMMARY_BYTES = 2 * 1024 ** 2
MAX_AGE_SECONDS = 7 * 86400
MAX_UI_RUNS = 50
MAX_UI_BYTES = GIB // 2
CANONICAL_CACHES = {'DerivedData', 'ReleaseDerivedData', 'PerfDerivedData'}
TEST_PLANS = {'Roost-Unit', 'Roost-UI', 'Roost-Perf', 'Roost-Smoke'}
RESULT_PURPOSES = TEST_PLANS | {
    'Roost-Host', 'Roost-Host-selected', 'Roost-Unit-selected',
    'Roost-UI-selected', 'Roost-Perf-selected', 'release'}
EVIDENCE_FILES = {name + '.json' for name in RESULT_PURPOSES - {'release'}} | {
    'release-source.json', 'release-validation.json', 'performance-current.json'}
LOG_FILES = {name + '.log' for name in [
    'portable', 'build', 'host-tests', 'core', 'lint', 'ui-build', 'benchmark']}
BUILD_ITEMS = CANONICAL_CACHES | {
    'results', 'exports', 'evidence', 'logs', 'response-reading-benchmark',
    'artifact-roots.json', 'artifacts.lock', 'acceptance-status.md'}
SYNTHETIC_ACCOUNTS = {('x', '100001', 'roost_account', 'Synthetic Account'),
                      ('x', '100002', 'roost_account_two', 'Synthetic Account Two'),
                      # DevelopmentRuntimeObservations seeds these before profile enrichment.
                      ('x', '100001', None, None), ('x', '100002', None, None)}


def read_json(path):
    try:
        value = json.loads(path.read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def size(path):
    """du counts allocated blocks, including sparse files correctly. Never follow links."""
    if path.is_symlink() or not path.exists():
        return 0
    return int(subprocess.check_output(['du', '-sk', str(path)], text=True).split()[0]) * 1024


def remove(path, boundary):
    boundary = boundary.resolve()
    if path.is_symlink() or not path.exists() or path.resolve() != path.absolute() \
            or not path.is_relative_to(boundary) or path == boundary:
        raise ValueError('Refusing an unsafe cleanup path: ' + str(path))
    if path.is_file():
        path.unlink()
        return
    if not path.is_dir():
        raise ValueError('Refusing an unknown filesystem object')
    # Native rm handles millions of small build files without a second Python tree walk.
    # Both variants unlink child symlinks and refuse to traverse mounted filesystems.
    flags = ['-rf', '-x'] if sys.platform == 'darwin' else ['-rf', '--one-file-system']
    for attempt in range(3):
        result = subprocess.run(['/bin/rm', *flags, '--', str(path)])
        if result.returncode == 0 and not path.exists():
            return
        if attempt < 2 and path.exists():
            time.sleep(0.2)
    raise ValueError('A mounted subtree or concurrent metadata prevented complete cleanup: ' + str(path))


@contextlib.contextmanager
def project_lock(root=ROOT):
    directory = root / '.build'
    if directory.is_symlink():
        raise ValueError('.build must not be a symbolic link')
    directory.mkdir(exist_ok=True)
    lock = directory / 'artifacts.lock'
    if lock.is_symlink():
        raise ValueError('Artifact lock must not be a symbolic link')
    with lock.open('a') as stream:
        try:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ValueError('Another artifact operation/test run is active') from error
        yield


def protected_results(root=ROOT):
    result = set()
    for document in (root / '.build/evidence').glob('Roost-*.json'):
        try:
            value = json.loads(document.read_text())
            if not isinstance(value, dict) or not isinstance(value.get('runs', []), list):
                raise ValueError('Invalid evidence shape')
        except (OSError, ValueError) as error:
            raise ValueError('Unreadable latest evidence summary; refusing cleanup') from error
        for row in value.get('runs', []):
            value = row.get('artifact')
            if isinstance(value, str):
                path = Path(value)
                result.add((path if path.is_absolute() else root / path).resolve())
    return result


def result_roots(root=ROOT, extra=()):
    roots = {root / '.build/results', *(Path(p).resolve() for p in extra)}
    roots.update(Path(p) for p in read_json(root / '.build/artifact-roots.json').get('roots', []))
    return {p.resolve() for p in roots if p.is_dir() and not p.is_symlink()}


def register_root(path, root=ROOT):
    if path.is_symlink():
        raise ValueError('Result root must not be a symbolic link')
    path.mkdir(parents=True, exist_ok=True)
    roots = sorted(str(p) for p in result_roots(root, [path]))
    atomic_json(root / '.build/artifact-roots.json', {'roots': roots})


def running(path):
    record = read_json(path / 'artifact-run.json')
    if record.get('state') != 'running':
        return False
    try:
        os.kill(int(record['pid']), 0)
        return True
    except (KeyError, ValueError, ProcessLookupError):
        return False
    except PermissionError:
        return True


def choose_expired(paths, protected=(), count=MAX_UI_RUNS, budget=MAX_UI_BYTES,
                   age=MAX_AGE_SECONDS, now=None):
    now = time.time() if now is None else now
    keep, discard, used = [], [], 0
    ordered = sorted(paths, key=lambda p: p.stat().st_mtime, reverse=True)
    # Pinned/current records consume the budget; they are never silently deleted to meet it.
    pinned = [p for p in ordered if p in protected or running(p)]
    used = sum(size(p) for p in pinned)
    keep.extend(pinned)
    for path in ordered:
        if path in pinned:
            continue
        amount = size(path)
        if now - path.stat().st_mtime > age or len(keep) >= count or used + amount > budget:
            discard.append(path)
        else:
            keep.append(path)
            used += amount
    return discard


def result_paths(root=ROOT, extra=()):
    paths = []
    for directory in result_roots(root, extra):
        for path in directory.iterdir():
            if not path.is_dir() or path.is_symlink():
                continue
            record = read_json(path / 'artifact-run.json')
            if record.get('project') == str(root.resolve()) and record.get('purpose') == path.name:
                paths.append(path)
    return paths


def output_slot(purpose, root=ROOT, output_root=None, pid=None, before_replace=None):
    """Replace this project's one current result for a purpose; never adopt unknown contents."""
    if purpose not in RESULT_PURPOSES | {'release-export'}:
        raise ValueError('Output purpose must be one of the fixed project purposes')
    root = root.resolve()
    base = output_root or root / ('.build/exports' if purpose == 'release-export' else '.build/results')
    if base.is_symlink():
        raise ValueError('Output root must not be a symbolic link')
    base = base.resolve()
    path = base / purpose
    previous = [p for p in result_paths(root, [base]) if p.name == purpose]
    if path.exists() and path not in previous:
        if path.is_symlink() or any(path.iterdir()):
            raise ValueError('Refusing to replace unowned output contents')
    if path.is_symlink() or any(running(p) for p in previous):
        raise ValueError('Output is linked or a run is still active')
    assert_idle()
    if before_replace:
        before_replace()
    for old in previous:
        remove(old, old.parent)
    path.mkdir(parents=True, exist_ok=True)
    atomic_json(path / 'artifact-run.json', {
        'project': str(root), 'purpose': purpose, 'pid': pid or os.getpid(),
        'state': 'running', 'startedAt': timestamp(),
    })
    if purpose != 'release-export':
        register_root(base, root)
    return path


def finish_output(path, status, root=ROOT):
    record = read_json(path / 'artifact-run.json')
    if path.is_symlink() or record.get('project') != str(root.resolve()) \
            or record.get('purpose') != path.name:
        raise ValueError('Only owned current output can be finalized')
    record.update(state='finished', finishedAt=timestamp(), passed=status == 0, exitCode=status)
    atomic_json(path / 'artifact-run.json', record)


def configured_bundle_identifiers(root=ROOT):
    identifiers = set()
    for rel in ['Config/Signing.xcconfig', 'Config/Local.xcconfig']:
        path = root / rel
        if not path.is_file():
            continue
        for line in path.read_text(encoding='utf-8').splitlines():
            stripped = line.split('//', 1)[0].strip()
            if not stripped or '=' not in stripped:
                continue
            key, value = (part.strip() for part in stripped.split('=', 1))
            if key == 'ROOST_BUNDLE_ID_PREFIX' and value and '$(' not in value:
                identifiers.add(value)
    return identifiers


def unsigned_archive(path, root=ROOT):
    if path.is_symlink() or (path / 'export').exists():
        return False
    try:
        with (path / 'Roost.xcarchive/Info.plist').open('rb') as stream:
            properties = plistlib.load(stream)['ApplicationProperties']
        bundle_id = properties.get('CFBundleIdentifier')
        return bundle_id in configured_bundle_identifiers(root) \
            and not properties.get('SigningIdentity') and not properties.get('Team')
    except (OSError, ValueError, KeyError):
        return False


def legacy_candidates(root=ROOT):
    build = root / '.build'
    protected = protected_results(root) | set(result_paths(root))
    candidates = []
    for directory, names, files in os.walk(build, followlinks=False):
        parent = Path(directory)
        for name in list(names):
            path = parent / name
            if path.is_symlink() or any(a == path or path.is_relative_to(a) for a in protected) \
                    or parent == build and name in {*CANONICAL_CACHES, 'evidence', 'exports', 'results', 'logs'}:
                names.remove(name)
                continue
            if name.endswith('.xcarchive') or parent == build and name.startswith('archive.') \
                    and not unsigned_archive(path, root):
                names.remove(name)  # Never descend into signed or unknown archives.
                continue
            is_cache = (name == '.build'
                        or (path / 'Build/Products').is_dir()
                        or (path / 'build.db').is_file()
                        or (path / 'debug.yaml').is_file()
                        or swiftpm_cache(path))
            if parent == build and name.startswith('archive.') and unsigned_archive(path, root):
                reason = 'unsigned validation archive'
            elif parent == build and name.startswith('ios-tests.'):
                names.remove(name)  # Unowned old runs require consolidation before manual removal.
                continue
            elif is_cache:
                reason = 'duplicate build cache'
            elif name.endswith('.xcresult'):
                reason = 'old standalone result bundle'
            else:
                continue
            if any(a.is_relative_to(path) for a in protected):
                continue  # Keep the referenced bundle, but still inspect its siblings.
            candidates.append((path, build, reason))
            names.remove(name)
        for name in files:
            path = parent / name
            if not path.is_symlink() and not any(a == path or path.is_relative_to(a) for a in protected) \
                    and compiled_artifact(path):
                candidates.append((path, build, 'old compiled artifact'))
    return candidates


def swiftpm_cache(path):
    tag = path / 'CACHEDIR.TAG'
    state = path / 'workspace-state.json'
    if tag.is_symlink() or state.is_symlink() or not tag.is_file() or not state.is_file():
        return False
    with tag.open('rb') as stream:
        header = stream.read(256)
    return header.startswith(b'Signature: 8a477f597d28d172789f06886806bc55\n') \
        and b'created by (Swift Package Manager)' in header


def compiled_artifact(path):
    if not path.is_file() or not (path.stat().st_mode & 0o111 or path.suffix in {
            '.a', '.o', '.dylib', '.so', '.pcm', '.swiftmodule', '.swiftdoc', '.swiftsourceinfo'}):
        return False
    with path.open('rb') as stream:
        header = stream.read(8)
    return header[:4] in {
        b'\xcf\xfa\xed\xfe', b'\xfe\xed\xfa\xcf', b'\xce\xfa\xed\xfe', b'\xfe\xed\xfa\xce',
        b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca', b'\xca\xfe\xba\xbf', b'\xbf\xba\xfe\xca',
        b'\x7fELF', b'BC\xc0\xde', b'\xde\xc0\x17\x0b', b'CPCH',
    } or header in {b'!<arch>\n', b'!<thin>\n'}


def has_synthetic_run_marker(path):
    marker = path / 'synthetic-run-v1.json'
    if marker.is_symlink() or not marker.is_file():
        return False
    try:
        data = json.loads(marker.read_text())
    except (OSError, ValueError):
        return False
    return (
        isinstance(data, dict)
        and data.get('kind') == 'synthetic-ui-test'
        and isinstance(data.get('runID'), str)
        and data['runID'].upper() == path.name.upper()
    )


def synthetic_store(path):
    try:
        identifier = uuid.UUID(path.name)
        if identifier.version != 4:
            return False
        store = path / 'roost.store'
        if store.is_symlink() or not store.is_file():
            return False
        with contextlib.closing(sqlite3.connect(store.as_uri() + '?mode=ro', uri=True, timeout=0)) as db:
            db.execute('PRAGMA query_only=ON')
            accounts = db.execute(
                'SELECT ZPROVIDER,ZUSERID,ZUSERNAME,ZDISPLAYNAME FROM ZACCOUNTRECORD').fetchall()
        return all(tuple(row) in SYNTHETIC_ACCOUNTS for row in accounts) and (
            bool(accounts) or has_synthetic_run_marker(path)
        )
    except (ValueError, OSError, sqlite3.Error):
        return False


def processes():
    result = subprocess.check_output(['ps', '-axo', 'args='], text=True)
    for line in result.splitlines():
        try:
            words = shlex.split(line)
        except ValueError:
            continue
        if words:
            yield words


def assert_idle():
    if any(Path(words[0]).name in {'xcodebuild', 'swift-frontend', 'swift-build', 'swift-test'}
           for words in processes()):
        raise ValueError('A build/test process is active; do not clean its artifacts')


def simulator_candidates(home=Path.home(), udid=None, root=ROOT):
    if udid is None:
        import apple_environment
        try:
            udid = apple_environment.inspect()['udid']
        except (ValueError, KeyError, OSError, subprocess.CalledProcessError):
            return []
    base = home / f'Library/Developer/CoreSimulator/Devices/{udid}/data/Containers/Data/Application'
    active = set()
    for words in processes():
        if words[0].endswith('/Roost.app/Roost'):
            if '--roost-ui-test' not in words:
                raise ValueError('Roost is active without an identifiable namespace')
            index = words.index('--roost-ui-test') + 1
            if index >= len(words):
                raise ValueError('Roost is active without an identifiable namespace')
            active.add(words[index].upper())
    bundle_ids = configured_bundle_identifiers(root)
    candidates = []
    for container in base.glob('*'):
        try:
            with (container / '.com.apple.mobile_container_manager.metadata.plist').open('rb') as stream:
                if plistlib.load(stream).get('MCMMetadataIdentifier') not in bundle_ids:
                    continue
        except (OSError, ValueError):
            continue
        data = container / 'Library/Application Support/Roost-UI-Tests'
        paths = [p for p in data.glob('*') if p.is_dir() and not p.is_symlink()
                 and p.name.upper() not in active and synthetic_store(p)]
        for path in choose_expired(paths, count=MAX_UI_RUNS, budget=MAX_UI_BYTES):
            candidates.append((path, data, 'synthetic UI test data'))
            cache = container / 'Library/Caches/Roost-UI-Tests' / path.name
            if cache.is_dir() and not cache.is_symlink():
                candidates.append((cache, cache.parent, 'synthetic UI test cache'))
    return candidates


def clean(candidates, apply=False):
    counts = {}
    progress = time.monotonic()
    for path, boundary, reason in candidates:
        counts[reason] = counts.get(reason, 0) + 1
        if apply:
            remove(path, boundary)
            if time.monotonic() - progress >= 15:
                print('Cleanup progress: ' + json.dumps(counts), flush=True)
                progress = time.monotonic()
    return counts


def check_output(path, purposes, root):
    record = read_json(path / 'artifact-run.json')
    purpose = path.name
    if purpose not in purposes or path.is_symlink() or not path.is_dir() \
            or record.get('project') != str(root.resolve()) or record.get('purpose') != purpose:
        raise ValueError('Unowned or unexpected output slot: ' + str(path))
    files = {'artifact-run.json'}
    directories = set()
    if purpose in {'Roost-Host', 'Roost-Host-selected'}:
        files |= {'host.log', 'tests.xml', 'tests-swift-testing.xml'}
    elif purpose in {'release', 'release-export'}:
        files |= {'release-source.json', 'release-validation.json', 'archive.log',
                  'release-export-validation.json', 'export.log'}
        directories = {'Roost.xcarchive'} | ({'export'} if purpose == 'release-export' else set())
    else:
        files.add(purpose.removesuffix('-selected') + '.json')
        for name in ['app']:
            files |= {name + suffix for suffix in ['.log', '-metrics.json', '-summary.json', '-tests.json']}
            directories.add(name + '.xcresult')
    for child in path.iterdir():
        if child.name == '.DS_Store':
            continue
        valid = child.is_file() and child.name in files or child.is_dir() and child.name in directories
        if child.is_symlink() or not valid:
            raise ValueError('Unexpected work layer inside output: ' + str(child))


def check_layout(root=ROOT):
    """Reject retained work layers, without traversing caches or deleting unknown content."""
    build = root / '.build'
    if (root / 'Fixtures').exists():
        raise ValueError('Keep fixtures in their Package test targets, without a duplicate root Fixtures tree')
    if (root / 'Packages/.build').exists():
        raise ValueError('Reuse Packages/RoostKit/.build; remove the extra Packages/.build cache')
    archive = root / 'evidence-archives.noindex'
    if archive.exists() or archive.is_symlink():
        raise ValueError('Consolidate useful conclusions and remove evidence-archives.noindex')
    if build.is_symlink():
        raise ValueError('.build must be a real directory')
    if not build.exists():
        return
    if not build.is_dir():
        raise ValueError('.build must be a real directory')
    unexpected = sorted(p.name for p in build.iterdir()
                        if p.name != '.DS_Store' and p.name not in BUILD_ITEMS)
    if unexpected:
        raise ValueError('Consolidate useful conclusions into their owning docs and remove work layers: '
                         + ', '.join(unexpected[:8]))
    for path in build.iterdir():
        if path.name == '.DS_Store':
            continue
        if path.is_symlink():
            raise ValueError('Local artifact slots must not be symbolic links: ' + path.name)
        directory = path.name in BUILD_ITEMS - {'artifact-roots.json', 'artifacts.lock', 'acceptance-status.md'}
        if not (path.is_dir() if directory else path.is_file()):
            raise ValueError('Invalid artifact slot type: ' + path.name)
    for name, allowed in [('evidence', EVIDENCE_FILES), ('logs', LOG_FILES),
                          ('response-reading-benchmark', {'main.swift', 'benchmark'})]:
        for path in (build / name).glob('*'):
            if path.name == '.DS_Store':
                continue
            if path.name not in allowed or not path.is_file() or path.is_symlink():
                raise ValueError('Unexpected retained record: ' + str(path.relative_to(root)))
            if name == 'evidence':
                if path.stat().st_size > MAX_SUMMARY_BYTES or not isinstance(json.loads(path.read_text()), dict):
                    raise ValueError('Verification summaries must be JSON objects of at most 2 MiB: ' + path.name)
    for name, purposes in [('results', RESULT_PURPOSES),
                           ('exports', {'release-export'})]:
        for path in (build / name).glob('*'):
            if path.name == '.DS_Store':
                continue
            check_output(path, purposes, root)
    for path in result_paths(root):
        check_output(path, RESULT_PURPOSES, root)


def finish_task(root=ROOT, apply=False):
    """Discard temporary records after their useful conclusions have been consolidated."""
    check_layout(root)
    assert_idle()
    paths = result_paths(root)
    exports = list((root / '.build/exports').glob('*'))
    if any(running(path) for path in paths + exports):
        raise ValueError('A verification run is active; its records cannot be discarded')
    build = root / '.build'
    candidates = [(path, path.parent, 'temporary external result') for path in paths
                  if not path.is_relative_to(build)]
    for name in ['results', 'logs', 'response-reading-benchmark',
                 'artifact-roots.json', 'acceptance-status.md']:
        path = build / name
        if path.exists():
            candidates.append((path, build, 'completed task records'))
    for name in CANONICAL_CACHES:
        path = build / name / 'Logs'
        if path.exists():
            candidates.append((path, path.parent, 'compiler run logs'))
    for directory in [root / 'scripts', root / 'scripts/tests']:
        path = directory / '__pycache__'
        if path.exists():
            if path.is_symlink() or any(p.name != '.DS_Store' and (p.is_symlink() or not p.is_file() or p.suffix != '.pyc')
                                        for p in path.iterdir()):
                raise ValueError('Unknown contents in Python cache: ' + str(path))
            candidates.append((path, directory, 'Python bytecode cache'))
    return clean(candidates, apply)


def check_budget(root=ROOT):
    check_layout(root)
    amount = sum(size(p) for p in [root / '.build', root / 'Packages/RoostKit/.build'])
    if amount > MAX_BUILD_BYTES or shutil.disk_usage(root).free < MIN_FREE_BYTES:
        raise ValueError('Local build budget exceeded (20 GiB / 5 GiB free); '
                         'run python3 scripts/local_artifacts.py --legacy --apply')
    retained = result_paths(root)
    if sum(size(p) for p in retained) > MAX_RESULT_BYTES:
        raise ValueError('Current results exceed 5 GiB; reduce current artifacts before another run')
    if len({p.name for p in retained}) != len(retained):
        raise ValueError('A purpose has more than one current output directory')


def prepare(root=ROOT):
    assert_idle()
    check_budget(root)


def finish_archive(path, status, root=ROOT):
    if path != root.resolve() / '.build/results/release' or path.is_symlink():
        raise ValueError('Only the current unsigned release output can be finalized')
    if (path / 'export').exists() or (path / 'Roost.xcarchive/Info.plist').exists() \
            and not unsigned_archive(path, root):
        raise ValueError('Signed/exported archives are never removed by validation cleanup')
    if status == 0:
        if not unsigned_archive(path, root):
            raise ValueError('Refusing to remove a signed, exported or unknown archive')
        if read_json(path / 'release-validation.json').get('status') != 'passed' \
                or not read_json(path / 'release-source.json').get('sourceDigest'):
            raise ValueError('Release validation/source summary must exist before removing an archive')
        for name in ['release-source.json', 'release-validation.json']:
            atomic_json(root / '.build/evidence' / name, read_json(path / name))
        remove(path / 'Roost.xcarchive', path)
    else:
        source = read_json(path / 'release-source.json')
        atomic_json(root / '.build/evidence/release-validation.json', {
            'sourceDigest': source.get('sourceDigest'), 'status': 'failed', 'exitCode': status,
            'recordedAt': timestamp(),
        })
    finish_output(path, status, root)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--apply', action='store_true', help='delete the listed eligible artifacts')
    parser.add_argument('--legacy', action='store_true', help='include old duplicate caches/unsigned archives')
    parser.add_argument('--simulator-ui', action='store_true', help='include proven synthetic data; never boot a device')
    parser.add_argument('--result-root', type=Path, action='append', default=[])
    parser.add_argument('--check', action='store_true', help='check fixed output layout and size/free-space budgets')
    parser.add_argument('--check-layout', action='store_true', help='reject historical work layers; read-only and no Xcode required')
    parser.add_argument('--finish-task', action='store_true', help='discard temporary records after updating owning docs; add --apply to delete')
    parser.add_argument('--prepare', action='store_true', help='check budgets before a build')
    parser.add_argument('--start-output', metavar='PURPOSE', help='replace one current output by purpose')
    parser.add_argument('--pid', type=int, help='owner process for a shell output slot')
    parser.add_argument('--finish-output', type=Path)
    parser.add_argument('--finish-archive', type=Path)
    parser.add_argument('--status', type=int, default=0)
    args = parser.parse_args()
    try:
        if args.check_layout:
            check_layout()
            print('PASS: fixed local artifact slots; no retained work layers')
            return 0
        if args.check:
            check_budget()
            print('PASS: local artifact size, result retention and free-space budgets')
            return 0
        with project_lock():
            if args.finish_task:
                counts = finish_task(apply=args.apply)
                print(('Removed' if args.apply else 'Dry run') + ': ' + json.dumps(counts))
            elif args.start_output:
                if len(args.result_root) > 1:
                    raise ValueError('One output root is allowed')
                prepare()
                def invalidate_release():
                    if args.start_output == 'release':
                        atomic_json(ROOT / '.build/evidence/release-validation.json', {
                            'status': 'running', 'recordedAt': timestamp(),
                        })
                print(output_slot(args.start_output, output_root=next(iter(args.result_root), None),
                                  pid=args.pid, before_replace=invalidate_release))
            elif args.finish_output:
                finish_output(args.finish_output.resolve(), args.status)
            elif args.finish_archive:
                finish_archive(args.finish_archive.resolve(), args.status)
            elif args.prepare:
                for directory in args.result_root:
                    register_root(directory)
                prepare()
            else:
                assert_idle()
                candidates = []
                if args.legacy:
                    candidates += legacy_candidates()
                if args.simulator_ui:
                    candidates += simulator_candidates()
                if args.apply:
                    assert_idle()
                counts = clean(candidates, apply=args.apply)
                print(('Removed' if args.apply else 'Dry run') + ': ' + json.dumps(counts))
                if args.apply:
                    for directory in args.result_root:
                        register_root(directory)
        return 0
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print('FAIL: ' + str(error))
        return 1


if __name__ == '__main__':
    raise SystemExit(main())

#!/usr/bin/env python3
"""Create conservative redacted fixtures or scan fixtures without printing private values."""
import argparse
import hashlib
import hmac
import json
import re
import secrets
import subprocess
from pathlib import Path

SECRET_KEYS = {'authorization', 'cookie', 'setcookie', 'xcsrftoken', 'ct0', 'authtoken',
               'password', 'secret', 'privatekey', 'apikey', 'oauthsignature'}
PRIVATE_PROFILE_KEYS = {'birthdate', 'birthdateday', 'birthdatemonth', 'birthdateyear',
                        'birthdatevisibility', 'birthdateyearvisibility'}
IDENTITY_KEYS = {'id', 'idstr', 'restid', 'userid', 'tweetid', 'postid', 'conversationid',
                 'messageid', 'entryid', 'entryids', 'entryidtoreplace', 'moduleentryid',
                 'cursor', 'nextcursor', 'previouscursor', 'mediaid', 'mediaidstring', 'mediakey',
                 'nextcursorstr', 'previouscursorstr',
                 'useridstr', 'conversationidstr', 'inreplytostatusidstr', 'inreplytouseridstr', 'tweetidsstr',
                 'quotedstatusid', 'quotedstatusidstr', 'edittweetids', 'initialtweetid', 'latesttweetid',
                 'topicid', 'mediaids', 'inreplytostatusid', 'drafttweetid', 'drafttweetids', 'scheduledtweetid'}
# Protocol enumerations kept verbatim; the quality filter setting is an enabled / disabled value
# (X-REST-01), not account content, a post write answers its root with the status "Done", a
# list's `mode` is Public or Private, and a community names the viewer's `role` and its
# `join_policy` by enumeration, as a community member slice names each user's `community_role`.
ENUM_KEYS = {'typename', 'type', 'entrytype', 'itemtype', 'cursortype', 'instructiontype', 'contenttype', 'direction', 'mode',
             'sensitivemediawarning', 'aimediawarning',
             'role', 'joinpolicy', 'communityrole',
             'universalqualityfilteringenabled', 'favoritetweet', 'unfavoritetweet', 'tweetbookmarkput',
             'tweetbookmarkdelete',
             'src', 'resulttype', 'topictype', 'provider', 'category', 'command', 'mediatype',
             'mediacategory', 'includeextisblueverified', 'includeextprofileimageshape',
             'includeextverifiedtype'}
ENUM_VALUES = {'action': {'QuoteTweet', 'CopyLink', 'Like', 'VoteOnPoll', 'AddToMoment',
                           'PinToProfile', 'ShareTweetVia', 'React', 'Embed', 'Retweet',
                           'SendViaDm', 'AddToBookmarks', 'HideCommunityTweet', 'Reply', 'ViewTweetActivity'},
               'state': {'pending', 'in_progress', 'succeeded', 'failed', 'Scheduled'},
               'aigenerateddetectionsource': {'UserDeclared'},
               'drafttweetput': {'Done'}, 'drafttweetdelete': {'Done'},
               'drafttweetsbatchdelete': {'Done'}, 'scheduledtweetput': {'Done'},
               'scheduledtweetdelete': {'Done'},
               'listdelete': {'Done'},
               'tweetconversationcontrolput': {'Done'}, 'tweetconversationcontroldelete': {'Done'},
               'tweetaddcontentdisclosureput': {'Done'}, 'tweetaddcontentdisclosuredelete': {'Done'},
               'allowdownload': {'true', 'false'},
               'sensitivemediawarning': {'adult_content', 'graphic_violence', 'other'},
               'source': {'UniversalLink', 'Profile', 'Unknown'},
               'aimediawarning': {'adult_content', 'graphic_violence', 'other'},
               'tweetmoderateput': {'Done'}, 'tweetunmoderateput': {'Done'},
               'policy': {'MyNetwork'},
               'filtertype': {'Topic'}, 'status': {'OK'},
               'reason': {'ViewerRequestRequired', 'ViewerRequestPending', 'ViewerNotMember', 'ViewerIsMember'},
               'src': {'compose', 'compose_media_tagging', 'search_box'},
               'resulttype': {'users', 'topics', 'cashtags,events,users,topics,lists'},
               'topictype': {'hashtag'},
               'provider': {'giphy'},
               'category': {'trending'},
               'command': {'INIT', 'APPEND', 'FINALIZE', 'STATUS'},
               'mediatype': {'image/gif'},
               'mediacategory': {'tweet_gif'},
               'includeextisblueverified': {'1'},
               'includeextprofileimageshape': {'1'},
               'includeextverifiedtype': {'1'}}
REDACTED = '[redacted]'
# The synthetic clock starts on 2100-01-01 UTC. Related captures share an offset in whole
# seconds so that second and millisecond fields keep their units and relative timing.
FIXTURE_EPOCH = 4_102_444_800
FIXTURE_EPOCH_LIMIT = 7_258_118_400  # 2200-01-01 UTC
TIME_FIELD = re.compile(r'(?:createdat|updatedat|modifiedat|firstpublishedat|publishedat|'
                        r'deletedat|executeat|expiresat|timestamp|validfrom|validuntil)'
                        r'(?:ms|millis|milliseconds|secs|seconds)?')
# A GraphQL error's path names schema fields (snake_case) and list indices, never content.
ERROR_FIELD = re.compile(r'[a-z][a-z0-9_]{0,59}')


def normalized(key):
    return re.sub(r'[^a-z0-9]', '', key.lower())


def sensitive(key):
    key = normalized(key)
    return key in SECRET_KEYS | PRIVATE_PROFILE_KEYS or key.endswith(('token', 'secret', 'password', 'privatekey'))


def time_scale(key, number):
    name = normalized(key)
    if name.endswith(('secs', 'seconds')):
        return 1
    return 1000 if name.endswith(('ms', 'millis', 'milliseconds')) or number >= 100_000_000_000 else 1


def time_fields(value):
    if isinstance(value, dict):
        for key, child in value.items():
            if TIME_FIELD.fullmatch(normalized(key)) and (type(child) is int or
                    isinstance(child, str) and re.fullmatch(r'[0-9]{1,16}', child)):
                number = int(child)
                if number > 0:
                    yield value, key, number, time_scale(key, number)
            else:
                yield from time_fields(child)
    elif isinstance(value, list):
        for child in value:
            yield from time_fields(child)


def rebase_capture_times(value):
    fields = list(time_fields(value))
    if fields:
        offset = FIXTURE_EPOCH - min(number // scale for _, _, number, scale in fields)
        for parent, key, number, scale in fields:
            parent[key] = type(parent[key])(number + offset * scale)


def redact(value, salt, key=''):
    wrapper = {key: redact_fields(value, salt, key)}
    rebase_capture_times(wrapper)
    return wrapper[key]


def redact_fields(value, salt, key):
    if sensitive(key):
        return REDACTED
    if TIME_FIELD.fullmatch(normalized(key)):
        return value if value is None or type(value) is int and value >= 0 else REDACTED
    if isinstance(value, dict):
        # Snooze catalog values are opaque identities, not labels. Preserve their distinctness
        # without exposing values; unrelated dictionaries still use the conservative default.
        catalog_item = normalized(key) == 'filters' and {'icon_name', 'label', 'value'} <= value.keys()
        tag_item = value.get('__typename') == 'TagPinnedTimeline'
        cursor_item = any(value.get(field) == 'TimelineTimelineCursor'
                          for field in ['__typename', 'entryType', 'type'])
        return {k: redact_fields(v, salt, 'id' if ((catalog_item or cursor_item) and k == 'value') or (tag_item and k == 'tag') else k)
                for k, v in value.items()}
    if isinstance(value, list):
        if normalized(key) == 'errors':
            return [redact_error(v, salt) for v in value]
        return [redact_fields(v, salt, key) for v in value]
    # Card identity is carried both by creation.card_uri and a poll's legacy.url. Keep
    # its protocol prefix, never its remote value, with the same pseudonym in both places.
    if normalized(key) in {'carduri', 'url'} and isinstance(value, str) and value.startswith('card://'):
        return 'card://synthetic-' + hmac.new(salt, value.encode(), hashlib.sha256).hexdigest()[:24]
    if normalized(key) in {'nextcursorstr', 'previouscursorstr'} and value == '0':
        return '0'  # Observed REST termination marker, never a remote identity.
    if normalized(key) in IDENTITY_KEYS and value is not None:
        return 'synthetic-' + hmac.new(salt, str(value).encode(), hashlib.sha256).hexdigest()[:24]
    if isinstance(value, str):
        if value in ENUM_VALUES.get(normalized(key), set()):
            return value
        if normalized(key) in ENUM_KEYS and re.fullmatch(r'[A-Za-z][A-Za-z0-9_]{0,119}', value):
            return value
        return REDACTED
    return value


def error_field(value):
    return isinstance(value, int) or (isinstance(value, str) and ERROR_FIELD.fullmatch(value) is not None)


def redact_error(error, salt):
    if not isinstance(error, dict):
        return redact_fields(error, salt, 'errors')
    result = {k: redact_fields(v, salt, k) for k, v in error.items() if k != 'path'}
    if isinstance(error.get('path'), list):
        result['path'] = [p if error_field(p) else REDACTED for p in error['path']]
    elif 'path' in error:
        result['path'] = redact_fields(error['path'], salt, 'path')
    return result


def violations(value, synthetic=False, key=''):
    """Return category names only. Paths and values can themselves contain secrets."""
    if sensitive(key):
        if synthetic and normalized(key) in PRIVATE_PROFILE_KEYS:
            return violations(value, synthetic=True)
        safe = value is None or value == REDACTED or (synthetic and isinstance(value, str) and value.startswith('SYNTHETIC'))
        return [] if safe else ['credential']
    if not synthetic and TIME_FIELD.fullmatch(normalized(key)):
        if value is None or value == REDACTED or type(value) is int and value == 0:
            return []
        if type(value) is int and FIXTURE_EPOCH <= value // time_scale(key, value) < FIXTURE_EPOCH_LIMIT:
            return []
        return ['unredacted_timestamp']
    if isinstance(value, dict):
        return [issue for k, v in value.items() for issue in violations(v, synthetic, k)]
    if isinstance(value, list):
        if normalized(key) == 'errors':
            return [issue for v in value for issue in error_violations(v, synthetic)]
        return [issue for v in value for issue in violations(v, synthetic, key)]
    if not synthetic and isinstance(value, int) and not isinstance(value, bool) and value >= 10 ** 14:
        return ['unredacted_identifier']
    if not synthetic and isinstance(value, str):
        if normalized(key) in {'nextcursorstr', 'previouscursorstr'} and value == '0':
            return []
        safe = value == REDACTED or re.fullmatch(r'synthetic-[0-9a-f]{24}', value)
        safe = safe or (normalized(key) in {'carduri', 'url'} and re.fullmatch(r'card://synthetic-[0-9a-f]{24}', value))
        enum = normalized(key) in ENUM_KEYS and re.fullmatch(r'[A-Za-z][A-Za-z0-9_]{0,119}', value)
        return [] if safe or enum or value in ENUM_VALUES.get(normalized(key), set()) else ['unredacted_string']
    return []


def error_violations(error, synthetic):
    if not isinstance(error, dict) or not isinstance(error.get('path'), list):
        return violations(error, synthetic, 'errors')
    rest = {k: v for k, v in error.items() if k != 'path'}
    path = [p for p in error['path'] if not error_field(p)]
    return violations(rest, synthetic) + violations(path, synthetic, 'path')


REQUEST_FIELDS = {
    'observedRequest': {'tweet_id', 'user_id', 'cursor'},
    'request': {'id', 'duration', 'mute_options', 'mute_surfaces'},
    'before': {'id', 'keyword', 'created_at', 'valid_from', 'valid_until', 'mute_options', 'mute_surfaces'},
}
MUTE_VALUES = {'mute_surfaces': {'notifications', 'home_timeline', 'tweet_replies'},
               'mute_options': {'exclude_following_accounts'}}
EVIDENCE_LAYERS = ('native-normalized-data-root', 'official-full-envelope',
                   'official-independent-detail-data', 'official-request-body-candidate')


def safe_request_field(key, value, synthetic):
    if TIME_FIELD.fullmatch(normalized(key)):
        if isinstance(value, str) and re.fullmatch(r'[0-9]{1,16}', value):
            value = int(value)
        return not violations(value, key=key)
    if key == 'duration':
        return isinstance(value, str) and re.fullmatch(r'[0-9]{0,10}', value) is not None
    if key in MUTE_VALUES:
        if isinstance(value, str):
            value = value.split(',') if value else []
        return isinstance(value, list) and all(isinstance(part, str) and part in MUTE_VALUES[key] for part in value)
    pattern = r'(?i:synthetic)-[A-Za-z0-9-]{1,64}' if synthetic else r'synthetic-[0-9a-f]{24}'
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def fixture_violations(fixture):
    """Validate both the payload and the structured metadata shared with its consumers."""
    if not isinstance(fixture, dict) or fixture.get('provenance') not in ('synthetic', 'redacted-capture') or 'payload' not in fixture:
        return ['fixture_envelope']
    synthetic = fixture['provenance'] == 'synthetic'
    allowed = {'provenance', 'contractID', 'payload', 'omittedFields', 'evidenceLayer', 'captureScope', *REQUEST_FIELDS}
    if fixture.keys() - allowed:
        return ['unknown_metadata']
    if not synthetic or 'contractID' in fixture:
        contract = fixture.get('contractID')
        if not isinstance(contract, str) or not re.fullmatch(r'[A-Z][A-Z0-9]*(?:-[A-Za-z0-9]+)+(?:\.web\.\d+)?|web:[A-Za-z][A-Za-z0-9]*', contract):
            return ['contract_id']
    if 'captureScope' in fixture and fixture['captureScope'] != 'normalized-data-root':
        return ['capture_scope']
    if 'evidenceLayer' in fixture and fixture['evidenceLayer'] not in EVIDENCE_LAYERS:
        return ['evidence_layer']
    omitted = fixture.get('omittedFields', [])
    if not isinstance(omitted, list) or any(field not in ('edit_control', 'quoted_status_id_str') for field in omitted):
        return ['omitted_fields']
    for name, keys in REQUEST_FIELDS.items():
        if name in fixture:
            fields = fixture[name]
            if (not isinstance(fields, dict) or fields.keys() - keys
                    or not all(safe_request_field(k, v, synthetic) for k, v in fields.items())):
                return ['request_metadata']
    return violations(fixture['payload'], synthetic)


# Roost's own storage and routing formats rather than captures of X responses. Their JSON may
# hold no credential-shaped field; anything else under Fixtures must be a capture envelope or media.
INTERNAL_FIXTURES = {
    'Packages/RoostKit/Tests/RoostPersistenceTests/Fixtures/timeline-overlay.json',
    'Packages/RoostKit/Tests/RoostPersistenceTests/Fixtures/timeline-overlay.journal',
    'Packages/RoostKit/Tests/RoostTestSupport/Fixtures/opening-routes.json',
}
MEDIA_SUFFIXES = {'.gif', '.png', '.jpg', '.jpeg', '.heic', '.mov', '.mp4', '.m4s', '.ts', '.m3u8'}
# Camera, device and location metadata that a synthetic media sample never needs.
MEDIA_METADATA = (b'com.apple.quicktime.location', b'com.apple.quicktime.make',
                  b'com.apple.quicktime.model', b'com.apple.quicktime.software',
                  b'Exif\x00\x00', b'eXIf', b'exif:GPS', b'tiff:Make', b'tiff:Model')


def tracked_fixtures(root):
    listed = subprocess.run(['git', 'ls-files', '-z'], cwd=root, check=True,
                            capture_output=True).stdout.decode().split('\0')
    return [name for name in listed if name and 'Fixtures' in Path(name).parts[:-1]]


def fixture_file_issue(name, data):
    """Return one category for a tracked fixture, or None. Values are never returned."""
    suffix = Path(name).suffix.lower()
    if suffix in MEDIA_SUFFIXES:
        return 'media_metadata' if any(marker in data for marker in MEDIA_METADATA) else None
    if name in INTERNAL_FIXTURES:
        if suffix != '.json':
            return None
        return 'credential' if violations(json.loads(data), synthetic=True) else None
    if suffix != '.json':
        return 'unknown_fixture_type'
    try:
        value = json.loads(data)
    except ValueError:
        return 'invalid_json'
    issues = fixture_violations(value)
    return ', '.join(sorted(set(issues))) if issues else None


def tracked_fixture_issues(root):
    results = []
    for name in tracked_fixtures(root):
        path = root / name
        if path.is_file():
            issue = fixture_file_issue(name, path.read_bytes())
            if issue:
                results.append((name, issue))
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='action', required=True)
    export = sub.add_parser('redact')
    export.add_argument('input', type=Path)
    export.add_argument('output', type=Path)
    export.add_argument('--contract', required=True)
    scan = sub.add_parser('check')
    scan.add_argument('paths', nargs='*', type=Path, default=[Path('Fixtures')])
    scan.add_argument('--tracked', action='store_true',
                      help='scan every tracked file under a Fixtures directory instead of PATHS')
    args = parser.parse_args()
    if args.action == 'check' and args.tracked:
        issues = tracked_fixture_issues(Path(__file__).resolve().parents[1])
        for path, issue in issues:
            print(f'FAIL: {path}: {issue}; no values printed')
        if issues:
            raise SystemExit(1)
        print('PASS: every tracked fixture scanned')
        return
    if args.action == 'redact':
        root = Path(__file__).resolve().parents[1]
        if args.input.resolve() == args.output.resolve() or args.output.resolve().is_relative_to(root / 'docs'):
            parser.error('output must be separate from input and outside docs')
        value = json.loads(args.input.read_text())
        output = {'provenance': 'redacted-capture', 'contractID': args.contract,
                  'payload': redact(value, secrets.token_bytes(32))}
        if fixture_violations(output):
            parser.error('fixture cannot be safely represented with the requested contract and fields')
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(output, ensure_ascii=False, indent=2) + '\n')
        print('PASS: redacted fixture written; original values and redaction salt were not printed')
    else:
        count = 0
        for location in args.paths:
            for path in sorted(location.rglob('*.json')) if location.is_dir() else [location]:
                value = json.loads(path.read_text())
                issues = fixture_violations(value)
                if issues:
                    raise SystemExit('FAIL: unsafe fixture (' + ', '.join(sorted(set(issues))) + '); no values printed')
                count += 1
        print(f'PASS: {count} fixture files scanned')


if __name__ == '__main__':
    main()

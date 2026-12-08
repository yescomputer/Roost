import importlib.util
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    'fixture_redaction', Path(__file__).resolve().parents[1] / 'fixtures-redact.py')
redactor = importlib.util.module_from_spec(spec)
spec.loader.exec_module(redactor)


class FixtureRedactionTests(unittest.TestCase):
    def test_capture_clock_preserves_order_elapsed_time_and_wire_units(self):
        first = 1_700_500_123
        raw = [{'created_at': first, 'modified_at_secs': first + 61},
               {'created_at': first * 1000, 'execute_at': first * 1000 + 1234,
                'expires_after_secs': 7200, 'updated_at_ms': 0}]
        cleaned = redactor.redact(raw, b'test')
        epoch = redactor.FIXTURE_EPOCH
        self.assertEqual(cleaned, [{'created_at': epoch, 'modified_at_secs': epoch + 61},
                                   {'created_at': epoch * 1000, 'execute_at': epoch * 1000 + 1234,
                                    'expires_after_secs': 7200, 'updated_at_ms': 0}])
        self.assertEqual(raw[0]['created_at'], first)
        self.assertIn('unredacted_timestamp', redactor.violations(raw))
        self.assertEqual(redactor.violations(cleaned), [])
        self.assertEqual(redactor.redact('private date', b'test', 'created_at'), redactor.REDACTED)

    def test_metadata_cannot_hide_private_values_outside_the_payload(self):
        envelope = {'provenance': 'redacted-capture', 'contractID': 'XGQL-398', 'payload': {}}
        safe_cursor = 'synthetic-' + 'a' * 24
        self.assertEqual(redactor.fixture_violations({**envelope, 'observedRequest': {'cursor': safe_cursor}}), [])
        for extra in ({'note': 'private annotation'}, {'observedRequest': {'cursor': 'raw-cursor'}},
                      {'request': {'authorization': 'private'}}, {'before': {'created_at': '1700500123000'}},
                      {'observedRequest': {'tweet_id': {'private-key': True}}}, {'evidenceLayer': {}},
                      {'captureScope': 'private scope'}, {'omittedFields': ['private name']}):
            with self.subTest(metadata=tuple(extra)):
                self.assertTrue(redactor.fixture_violations({**envelope, **extra}))
        synthetic = {**envelope, 'provenance': 'synthetic', 'before': {'id': 'SYNTHETIC-muted-word-1',
                     'created_at': str(redactor.FIXTURE_EPOCH * 1000), 'mute_surfaces': ['notifications']}}
        self.assertEqual(redactor.fixture_violations(synthetic), [])
        self.assertTrue(redactor.fixture_violations({**synthetic, 'before': {'auth_token': 'private'}}))

    def test_rest_string_zero_is_terminal_but_nonterminal_cursors_remain_opaque(self):
        result = redactor.redact({'next_cursor_str': '0', 'previous_cursor_str': 'private-cursor',
                                  'users': [{'id_str': 'private-person'}]}, b'synthetic-salt')
        self.assertEqual(result['next_cursor_str'], '0')
        self.assertNotEqual(result['previous_cursor_str'], 'private-cursor')
        self.assertNotEqual(result['users'][0]['id_str'], 'private-person')
        self.assertEqual(redactor.violations(result), [])

    def test_profile_birthdate_numbers_are_private_even_without_secret_strings(self):
        payload = {'legacy_extended_profile': {'birthdate': {
            'day': 17, 'month': 4, 'year': 1997, 'visibility': 'self'}},
            'birthdate_day': 17, 'birthdate_month': 4, 'birthdate_year': 1997}
        result = redactor.redact(payload, b'salt')
        self.assertEqual(result['legacy_extended_profile']['birthdate'], redactor.REDACTED)
        for key in ['birthdate_day', 'birthdate_month', 'birthdate_year']:
            self.assertEqual(result[key], redactor.REDACTED)
        self.assertEqual(redactor.violations(result), [])
        self.assertTrue(redactor.violations(payload))

    def test_quotes_preserve_matching_and_mismatching_identity_without_content(self):
        for declared in ['private-quote', 'private-other']:
            payload = {'legacy': {'quoted_status_id_str': declared},
                       'quoted_status_result': {'result': {'rest_id': 'private-quote',
                                                          'full_text': 'private content'}}}
            result = redactor.redact(payload, b'salt')
            actual = result['quoted_status_result']['result']['rest_id']
            self.assertEqual(result['legacy']['quoted_status_id_str'] == actual,
                             declared == 'private-quote')
            self.assertEqual(result['quoted_status_result']['result']['full_text'],
                             redactor.REDACTED)
            self.assertEqual(redactor.violations(result), [])

    def test_management_preserves_exact_ack_and_capability_enums_only(self):
        keys = ['tweet_conversation_control_put', 'tweet_conversation_control_delete',
                'tweet_moderate_put', 'tweet_unmoderate_put']
        for key in keys:
            self.assertEqual(redactor.redact('Done', b'salt', key), 'Done')
            self.assertEqual(redactor.violations('Done', key=key), [])
            self.assertEqual(redactor.redact('private result', b'salt', key), redactor.REDACTED)
            self.assertEqual(redactor.violations('private result', key=key), ['unredacted_string'])
        self.assertEqual(redactor.redact('MyNetwork', b'salt', 'policy'), 'MyNetwork')
        self.assertEqual(redactor.redact('private policy', b'salt', 'policy'), redactor.REDACTED)

    def test_pinned_items_share_the_redacted_post_identity_without_disclosing_ids(self):
        payload = {'rest_id': 'private-root', 'pinned_items': {
            'tweet_ids_str': ['private-root', 'private-other', 'private-root']}}
        result = redactor.redact(payload, b'salt')
        values = result['pinned_items']['tweet_ids_str']
        self.assertEqual(result['rest_id'], values[0])
        self.assertEqual(values[0], values[2])
        self.assertNotEqual(values[0], values[1])
        self.assertEqual(redactor.violations(result), [])

    def test_edit_versions_preserve_membership_without_exposing_remote_ids(self):
        source = {'rest_id': 'private-latest', 'edit_control': {
            'initial_tweet_id': 'private-first', 'edit_control_initial': {
                'edit_tweet_ids': ['private-first', 'private-latest']}},
            'latest_tweet_id': 'private-latest', 'full_text': 'private version text'}
        result = redactor.redact(source, b'synthetic-test-salt')
        ids = result['edit_control']['edit_control_initial']['edit_tweet_ids']
        self.assertEqual(result['rest_id'], ids[-1])
        self.assertEqual(result['latest_tweet_id'], ids[-1])
        self.assertEqual(result['edit_control']['initial_tweet_id'], ids[0])
        self.assertNotEqual(ids[0], ids[-1])
        self.assertEqual(result['full_text'], redactor.REDACTED)
        self.assertEqual(redactor.violations(result), [])

    def test_thread_author_parent_and_conversation_share_stable_redacted_identities(self):
        payload = {
            'root': {'rest_id': 'private-root', 'legacy': {
                'id_str': 'private-root', 'user_id_str': 'private-author',
                'conversation_id_str': 'private-root', 'full_text': 'private root text'}},
            'reply': {'rest_id': 'private-reply', 'core': {'rest_id': 'private-author'},
                      'legacy': {'id_str': 'private-reply', 'user_id_str': 'private-author',
                                 'in_reply_to_status_id_str': 'private-root',
                                 'in_reply_to_user_id_str': 'private-author',
                                 'conversation_id_str': 'private-root',
                                 'full_text': 'private reply text'}}}
        result = redactor.redact(payload, b'synthetic-test-salt')
        root, reply = result['root'], result['reply']
        self.assertEqual(root['rest_id'], reply['legacy']['in_reply_to_status_id_str'])
        self.assertEqual(root['rest_id'], reply['legacy']['conversation_id_str'])
        self.assertEqual(reply['rest_id'], reply['legacy']['id_str'])
        self.assertNotEqual(root['rest_id'], reply['rest_id'])
        self.assertEqual(root['legacy']['user_id_str'], reply['core']['rest_id'])
        self.assertEqual(root['legacy']['user_id_str'], reply['legacy']['in_reply_to_user_id_str'])
        self.assertEqual(root['legacy']['full_text'], redactor.REDACTED)
        self.assertEqual(reply['legacy']['full_text'], redactor.REDACTED)
        self.assertEqual(redactor.violations(result), [])

    def test_list_delete_preserves_only_observed_done_acknowledgement(self):
        payload = {'list_delete': 'Done', 'name': 'private list name'}
        result = redactor.redact(payload, b'synthetic-test-salt')
        self.assertEqual(result['list_delete'], 'Done')
        self.assertEqual(result['name'], redactor.REDACTED)
        self.assertEqual(redactor.violations(result), [])
        self.assertEqual(redactor.redact('private result', b'salt', 'list_delete'), redactor.REDACTED)
        self.assertEqual(redactor.violations('private result', key='list_delete'), ['unredacted_string'])

    def test_topic_tags_keep_distinct_identity_without_content(self):
        payload = [{'__typename': 'TagPinnedTimeline', 'tag': tag, 'name': 'private label'}
                   for tag in ['one', 'two', 'one']]
        result = redactor.redact(payload, b'synthetic-test-salt')
        self.assertEqual(result[0]['tag'], result[2]['tag'])
        self.assertNotEqual(result[0]['tag'], result[1]['tag'])
        self.assertEqual(result[0]['name'], redactor.REDACTED)
        self.assertEqual(redactor.violations(result), [])

    def test_community_roles_and_topic_ids_keep_protocol_meaning_without_content(self):
        payload = {'items_results': [{'result': {'rest_id': 'private-a', 'community_role': 'Admin'}},
                                     {'result': {'rest_id': 'private-b', 'community_role': 'Member'}}],
                   'community_topics': [{'topic_id': '301', 'topic_name': 'Private name',
                                         'subtopics': [{'topic_id': '302', 'topic_name': 'Other'}]}]}
        result = redactor.redact(payload, b'salt')
        self.assertEqual([item['result']['community_role'] for item in result['items_results']],
                         ['Admin', 'Member'])
        topic = result['community_topics'][0]
        self.assertNotEqual(topic['topic_id'], topic['subtopics'][0]['topic_id'])
        self.assertNotIn('301', str(result))
        self.assertEqual(topic['topic_name'], redactor.REDACTED)
        self.assertEqual(redactor.violations(result), [])

    def test_community_request_reasons_preserve_protocol_states_only(self):
        payload = {'actions': [
            {'reason': 'ViewerRequestRequired'}, {'reason': 'ViewerRequestPending'},
            {'reason': 'ViewerNotMember'}, {'reason': 'private moderator note'}],
            'answer': 'private answer', 'question': 'private question'}
        result = redactor.redact(payload, b'synthetic-test-salt')
        self.assertEqual([x['reason'] for x in result['actions']],
                         ['ViewerRequestRequired', 'ViewerRequestPending',
                          'ViewerNotMember', redactor.REDACTED])
        self.assertEqual(result['answer'], redactor.REDACTED)
        self.assertEqual(result['question'], redactor.REDACTED)
        self.assertEqual(redactor.violations(result), [])
        self.assertEqual(redactor.violations('private moderator note', key='reason'),
                         ['unredacted_string'])

    def test_catalog_values_stay_distinct_without_preserving_labels_or_unrelated_values(self):
        payload = {'timeline_filters': [{'filter_type': 'Topic', 'filters': [
            {'icon_name': 'topic_one', 'label': 'private label one', 'value': 'private-identity-one'},
            {'icon_name': 'topic_two', 'label': 'private label two', 'value': 'private-identity-two'}]}],
            'unrelated': {'icon_name': 'anything', 'label': 'private', 'value': 'private-identity-one'}}
        result = redactor.redact(payload, b'synthetic-test-salt')
        group = result['timeline_filters'][0]
        self.assertEqual(group['filter_type'], 'Topic')
        first, second = group['filters']
        self.assertNotEqual(first['value'], second['value'])
        self.assertTrue(first['value'].startswith('synthetic-'))
        self.assertEqual(first['label'], redactor.REDACTED)
        self.assertEqual(first['icon_name'], redactor.REDACTED)
        self.assertEqual(result['unrelated']['value'], redactor.REDACTED)
        self.assertEqual(redactor.redact('private group', b'salt', 'filter_type'), redactor.REDACTED)
        self.assertEqual(redactor.violations(result), [])

    def test_typed_cursor_values_correlate_with_the_next_request_without_exposing_tokens(self):
        for discriminator in ['__typename', 'entryType', 'type']:
            payload = {'first': {discriminator: 'TimelineTimelineCursor', 'value': 'private-next'},
                       'request': {'cursor': 'private-next'},
                       'second': {discriminator: 'TimelineTimelineCursor', 'value': 'private-end'},
                       'unrelated': {'value': 'private-next'}}
            result = redactor.redact(payload, b'synthetic-test-salt')
            self.assertEqual(result['first']['value'], result['request']['cursor'])
            self.assertNotEqual(result['first']['value'], result['second']['value'])
            self.assertEqual(result['unrelated']['value'], redactor.REDACTED)
            self.assertEqual(redactor.violations(result), [])

    def test_processing_states_are_preserved_without_exposing_arbitrary_strings(self):
        for state in ['pending', 'in_progress', 'succeeded', 'failed']:
            payload = {'processing_info': {'state': state},
                       'description': 'private description', 'auth_token': 'private credential'}
            result = redactor.redact(payload, b'synthetic-test-salt')
            self.assertEqual(result['processing_info']['state'], state)
            self.assertEqual(result['description'], redactor.REDACTED)
            self.assertEqual(result['auth_token'], redactor.REDACTED)
            self.assertEqual(redactor.violations(result), [])
        for state in ['private_label', 'Pending', 'succeeded private']:
            self.assertEqual(redactor.redact(state, b'synthetic-test-salt', 'state'), redactor.REDACTED)
            self.assertEqual(redactor.violations(state, key='state'), ['unredacted_string'])

    def test_card_uri_keeps_only_a_pseudonymous_prefix_and_status_ok(self):
        payload = {'status': 'OK', 'card_uri': 'card://private-card-one',
                   'card': {'legacy': {'url': 'card://private-card-one'}},
                   'other': {'url': 'card://private-card-two'}, 'text': 'card://private-card-one'}
        result = redactor.redact(payload, b'synthetic-test-salt')
        self.assertEqual(result['status'], 'OK')
        self.assertRegex(result['card_uri'], r'^card://synthetic-[0-9a-f]{24}$')
        self.assertEqual(result['card_uri'], result['card']['legacy']['url'])
        self.assertNotEqual(result['card_uri'], result['other']['url'])
        self.assertEqual(result['text'], redactor.REDACTED)
        self.assertEqual(redactor.violations(result), [])
        self.assertEqual(redactor.violations(payload['card_uri'], key='card_uri'), ['unredacted_string'])
        self.assertEqual(redactor.redact('private status', b'salt', 'status'), redactor.REDACTED)
        self.assertEqual(redactor.violations('private status', key='status'), ['unredacted_string'])

    def test_every_tracked_fixture_needs_an_envelope_a_declaration_or_clean_media(self):
        issue = redactor.fixture_file_issue
        base = 'Packages/RoostKit/Tests/RoostExampleTests/Fixtures/'
        envelope = b'{"provenance": "synthetic", "payload": {"id": "SYNTHETIC-1"}}'
        self.assertIsNone(issue(base + 'page.json', envelope))
        self.assertEqual(issue(base + 'store.json', b'{"formatVersion": 3}'), 'fixture_envelope')
        self.assertEqual(issue(base + 'notes.txt', b'anything'), 'unknown_fixture_type')
        self.assertEqual(issue(base + 'broken.json', b'{'), 'invalid_json')
        internal = sorted(name for name in redactor.INTERNAL_FIXTURES if name.endswith('.json'))[0]
        self.assertIsNone(issue(internal, b'{"account": {"userID": "synthetic-owner"}}'))
        self.assertEqual(issue(internal, b'{"account": {"auth_token": "private"}}'), 'credential')
        self.assertIsNone(issue(base + 'clip.mp4', b'\x00\x00\x00\x18ftypmp42moov'))
        self.assertEqual(issue(base + 'clip.mov', b'moov...com.apple.quicktime.location.ISO6709'), 'media_metadata')
        self.assertEqual(issue(base + 'photo.JPG', b'\xff\xd8\xff\xe1..Exif\x00\x00MM'), 'media_metadata')

import copy
import importlib.util
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from verification import docs_root

spec = importlib.util.spec_from_file_location('gen_contracts', ROOT / 'scripts/gen-contracts.py')
gen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gen)


class StandaloneContractsTests(unittest.TestCase):
    def test_standalone_contract_check_passes_without_external_docs(self):
        reviewed_count, enabled_count = gen.check_standalone_contracts()
        self.assertGreater(reviewed_count, 0)
        self.assertEqual(reviewed_count, enabled_count)

    def test_standalone_validation_rejects_forbidden_headers_bad_hosts_and_mismatched_urls(self):
        document = json.loads((ROOT / 'Contracts/reviewed.json').read_text())
        supplements = json.loads((ROOT / 'Contracts/supplements.json').read_text())['operations']
        for record_id, changes in [
            ('XGQL-351.web.1', dict(headers={'authorization': 'Bearer SYNTHETIC'})),
            ('XGQL-351.web.1', dict(url='https://evil.example/i/api/graphql/abcdefghijklmnopqrstuv/HomeTimeline')),
            ('XGQL-351.web.1', dict(operationID='abcdefghijklmnopqrstuv')),
            ('XGQL-351.web.1', dict(operationID=None, url='https://x.com/home')),
            ('XGQL-351.web.1', dict(url='https://x.com/i/api/graphql/og4a4SdSF3WiQkkwaPCdPg/HomeTimeline?extra=1')),
            ('XGQL-351.web.1', dict(requestVariables=['count'])),
            ('RWEB-074.web.1', dict(method='POST')),
            ('RWEB-074.web.1', dict(encoding='form')),
            ('RWEB-074.web.1', dict(requestVariables=['user_id', 'retweets'])),
            ('RWEB-074.web.1', dict(requestVariables='')),
            ('RWEB-074.web.1', dict(url='https://x.com/i/api/1.1/friendships/update.json')),
            ('RWEB-070.web.1', dict(headers={'content-type': 'application/json'})),
            ('X-MEDIA-01.web.1', dict(method='GET')),
            ('X-MEDIA-01.web.1', dict(requestValues={'command': [], 'media_type': ['image/png'], 'media_category': ['tweet_image']})),
            ('X-MEDIA-01.web.1', dict(requestValues={'command': {'INIT': 7}, 'media_type': ['image/png'], 'media_category': ['tweet_image']})),
            ('X-CARD-01.web.1', dict(url='https://caps.x.com/v2/capi/arbitrary/2')),
            ('X-CARD-01.web.1', dict(encoding='document')),
            ('X-REST-09.web.1', dict(url='https://caps.x.com/1.1/friendships/create.json')),
            ('X-REST-09.web.1', dict(variables={'auth_token': 'SYNTHETIC'})),
            ('X-REST-01.web.1', dict(operationID='abcdefghijklmnopqrstuv')),
            ('X-REST-01.web.1', dict(query={'auth_token': 'SYNTHETIC'})),
            ('X-REST-32.web.1', dict(method='GET')),
            ('X-REST-32.web.1', dict(headers={'content-type': 'application/json'})),
            ('XGQL-351.web.1', dict(review='Observation notes stay in the private docs.')),
        ]:
            altered = copy.deepcopy(document)['endpoints']
            next(r for r in altered if r['id'] == record_id).update(changes)
            with self.subTest(record_id=record_id, changes=changes), self.assertRaises(AssertionError):
                gen.validate_standalone_reviewed(altered, supplements)
        for changes in [dict(note='Observed in the web client.'), dict(observedAt='2026-10-04')]:
            altered = copy.deepcopy(supplements)
            altered[0].update(changes)
            with self.subTest(changes=changes), self.assertRaises(AssertionError):
                gen.validate_standalone_reviewed(document['endpoints'], altered)

    def test_sync_digests_succeeds_with_real_fixtures_and_never_writes_on_failure(self):
        import contextlib
        import io
        import shutil
        import subprocess
        import tempfile
        from types import SimpleNamespace
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            shutil.copytree(ROOT / 'Contracts', root / 'Contracts')
            protocol_src = ROOT / 'Packages/RoostKit/Sources/RoostProtocol'
            protocol_dst = root / 'Packages/RoostKit/Sources/RoostProtocol'
            protocol_dst.mkdir(parents=True)
            for swift_file in protocol_src.rglob('*.swift'):
                if 'Generated' in swift_file.parts:
                    continue
                rel = swift_file.relative_to(protocol_src)
                dest = protocol_dst / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(swift_file, dest)
            (root / 'Packages/RoostKit/Tests').symlink_to(ROOT / 'Packages/RoostKit/Tests', target_is_directory=True)
            output_dir = root / 'Packages/RoostKit/Sources/RoostContracts/Generated'
            reviewed_path = root / 'Contracts/reviewed.json'
            enabled_path = root / 'Contracts/enabled.json'
            original_enabled = enabled_path.read_bytes()

            def run_sync(swift_format_side_effect=None):
                fake_run = swift_format_side_effect or (lambda cmd, input='', **kw: SimpleNamespace(stdout=input))
                with patch.object(gen, 'ROOT', root), \
                        patch.object(gen, 'OUTPUT', output_dir), \
                        patch.object(gen, 'docs_root', return_value=None), \
                        patch.object(gen.subprocess, 'run', side_effect=fake_run), \
                        patch.object(sys, 'argv', ['gen-contracts.py', '--sync-digests']), \
                        contextlib.redirect_stdout(io.StringIO()):
                    gen.main()

            # 1. A valid evidence change with real unmodified fixtures succeeds and updates enabled.json.
            doc = json.loads(reviewed_path.read_text())
            next(r for r in doc['endpoints'] if r['id'] == 'XGQL-351.web.1')['evidence'].append('sync-test-1')
            reviewed_path.write_text(json.dumps(doc, indent=2, ensure_ascii=False) + '\n')
            run_sync()
            synced_enabled = enabled_path.read_bytes()
            self.assertNotEqual(synced_enabled, original_enabled)

            # 2. Only corrupting one fixture SHA-256 fails before writing enabled.json.
            doc2 = json.loads(reviewed_path.read_text())
            next(r for r in doc2['endpoints'] if r['id'] == 'XGQL-351.web.1')['evidence'].append('sync-test-2')
            reviewed_path.write_text(json.dumps(doc2, indent=2, ensure_ascii=False) + '\n')
            enabled_doc = json.loads(enabled_path.read_text())
            enabled_doc['endpoints'][0]['fixtures'][0]['sha256'] = '0' * 64
            enabled_path.write_text(json.dumps(enabled_doc, indent=2, ensure_ascii=False) + '\n')
            before_sha_fail = enabled_path.read_bytes()
            with self.assertRaises(AssertionError):
                run_sync()
            self.assertEqual(enabled_path.read_bytes(), before_sha_fail)

            # 3. Restoring the valid SHA-256 while swift-format fails also leaves enabled.json untouched.
            enabled_path.write_bytes(synced_enabled)
            def fail_format(cmd, **kw):
                raise subprocess.CalledProcessError(1, cmd)
            with self.assertRaises(subprocess.CalledProcessError):
                run_sync(swift_format_side_effect=fail_format)
            self.assertEqual(enabled_path.read_bytes(), synced_enabled)

            # 4. Invalid reviewed record leaves enabled.json untouched.
            doc3 = json.loads(reviewed_path.read_text())
            next(r for r in doc3['endpoints'] if r['id'] == 'X-MEDIA-01.web.1')['method'] = 'GET'
            reviewed_path.write_text(json.dumps(doc3, indent=2, ensure_ascii=False) + '\n')
            with self.assertRaises(AssertionError):
                run_sync()
            self.assertEqual(enabled_path.read_bytes(), synced_enabled)


@unittest.skipIf(docs_root(ROOT) is None, 'external docs/spec directory not present')
class ReviewedContractTests(unittest.TestCase):
    def setUp(self):
        self.operations = gen.read('graphql-operations')
        self.http = gen.read('http-endpoints')
        self.document = json.loads((ROOT / 'Contracts/reviewed.json').read_text())

    def mutated(self, record_id, **changes):
        document = copy.deepcopy(self.document)
        record = next(r for r in document['endpoints'] if r['id'] == record_id)
        record.update(changes)
        return document

    def rejects(self, document):
        with self.assertRaises(AssertionError):
            gen.reviewed_records(self.operations, self.http, document)

    def test_relationship_lookup_is_an_exact_read_only_http_supplement(self):
        for changes in [dict(method='POST'), dict(url='https://x.com/i/api/1.1/friendships/update.json'),
                        dict(url='https://example.invalid/i/api/1.1/friendships/list.json'),
                        dict(encoding='postForm'), dict(response='document'), dict(bearer='none'),
                        dict(requestVariables=['user_id', 'retweets']), dict(query={'extra':'true'}),
                        dict(requiredRoots=['relationship']), dict(resultPath=['relationship'])]:
            with self.subTest(changes=changes):
                self.rejects(self.mutated('RWEB-074.web.1', **changes))
        document = json.loads((ROOT / 'Contracts/supplements.json').read_text())
        for changes in [dict(method='POST'), dict(operationType='mutation'),
                        dict(name='OtherHTTPAction'), dict(url='https://api.x.com/i/api/1.1/friendships/list.json')]:
            altered = copy.deepcopy(document)
            next(r for r in altered['operations'] if r['id'] == 'RWEB-074').update(changes)
            with self.subTest(changes=changes), self.assertRaises(AssertionError):
                gen.supplement_rows(self.operations, altered)

    def test_video_profiles_are_limited_to_the_observed_appendmulti_form(self):
        for rid in ['X-MEDIA-01.web.4', 'X-MEDIA-01.web.5', 'X-MEDIA-01.web.6']:
            for changes in [dict(method='GET'), dict(profileVersion=2),
                            dict(requestValues={'command': ['INIT', 'APPEND', 'FINALIZE'], 'media_type': ['video/mp4'], 'media_category': ['tweet_video']}),
                            dict(requestVariables=['command', 'media_id', 'original_md5'])]:
                self.rejects(self.mutated(rid, **changes))

    def test_card_creation_has_an_exact_http_supplement_without_widening_other_origins(self):
        rid = 'RWEB-019.web.1'
        for changes in [
            dict(url='https://caps.x.com/v2/capi/passthrough/1'),
            dict(url='https://caps.x.com:444/v2/cards/create.json'),
            dict(url='https://caps.x.com/v2/cards/create.json?extra=1'),
            dict(url='https://x.com/v2/cards/create.json'), dict(method='GET'),
            dict(encoding='postObject'), dict(response='document'),
            dict(bearer='none'), dict(transactionID='required'),
            dict(operationID='abcdefghijklmnopqrstuv'), dict(operationName='OtherAction'),
            dict(variables={'extra': 'value'}), dict(requestVariables=['card_data', 'other']),
            dict(requiredRoots=['card_uri']), dict(resultPath=['card_uri']),
            dict(features={}), dict(fieldToggles={}), dict(bodyFields=['queryId']), dict(query={}),
            dict(requestValues={'card_data': ['anything']}),
            dict(headers={'content-type': 'application/json'}),
        ]:
            with self.subTest(changes=changes):
                self.rejects(self.mutated(rid, **changes))
        self.rejects(self.mutated('X-REST-09.web.1', url='https://caps.x.com/1.1/friendships/create.json'))
        self.rejects(self.mutated('XGQL-317.web.1', url='https://caps.x.com/i/api/graphql/abcdefghijklmnopqrstuv/CreateTweet'))

    def test_http_supplement_metadata_cannot_supply_arbitrary_targets(self):
        document = json.loads((ROOT / 'Contracts/supplements.json').read_text())
        for changes in [dict(transport='other'), dict(transport='graphql'), dict(method='GET'),
                        dict(url='http://caps.x.com/v2/cards/create.json'),
                        dict(url='https://example.invalid/v2/cards/create.json'),
                        dict(operationType='query'), dict(name='OtherHTTPAction')]:
            altered = copy.deepcopy(document)
            next(r for r in altered['operations'] if r['id'] == 'RWEB-019').update(changes)
            with self.subTest(changes=changes), self.assertRaises(AssertionError):
                gen.supplement_rows(self.operations, altered)
        rows = gen.supplement_rows(self.operations, document)
        old = next(r for r in rows if r['id'] == 'RWEB-018')
        self.assertNotIn('transport', old)  # Existing descriptor digests must stay stable.
        new = next(r for r in rows if r['id'] == 'RWEB-019')
        self.assertEqual(new['transport'], 'http')
        self.assertEqual(new['method'], 'POST')
        self.assertEqual(new['path'], '/v2/cards/create.json')

    def test_feedback_and_conversation_wires_remain_closed(self):
        for rid in ['RWEB-070.web.1', 'RWEB-071.web.1', 'RWEB-072.web.1']:
            for changes in [dict(method='GET'), dict(url='https://example.invalid/feedback.json'),
                            dict(bearer='none'), dict(encoding='postObject'),
                            dict(requestVariables=['tweet_id', 'extra']), dict(requiredRoots=[]),
                            dict(query={'undo':'false'})]:
                with self.subTest(rid=rid, changes=changes):
                    self.rejects(self.mutated(rid, **changes))

    def test_analytics_has_only_observed_arrays_and_time_inputs(self):
        rid = 'RWEB-073.web.1'
        for changes in [dict(variables={}), dict(variables={'requested_organic_metrics':['Impressions']}),
                        dict(requestVariables=['restId']), dict(requestVariables=['first_48_hours_time','from_time','restId','to_time','extra'])]:
            with self.subTest(changes=changes):
                self.rejects(self.mutated(rid, **changes))

    def test_current_records_pass(self):
        records = gen.reviewed_records(self.operations, self.http, self.document)
        self.assertEqual({r['id'] for r in records}, {r['id'] for r in self.document['endpoints']})

    def test_vote_is_bound_to_one_observed_path_and_exact_web_form(self):
        for changes in [dict(url='https://caps.x.com/v2/capi/arbitrary/2'),
                        dict(url='https://caps.x.com/v2/cards/create.json'), dict(method='GET'),
                        dict(operationName='CreatePollCard'), dict(encoding='postObject'),
                        dict(variables={'twitter:string:cards_platform': 'Android-12'}),
                        dict(requestVariables=['selected_choice']), dict(requiredRoots=[]),
                        dict(query={}), dict(bearer='none'), dict(transactionID='required')]:
            self.rejects(self.mutated('X-CARD-01.web.1', **changes))

    def test_photo_metadata_is_limited_to_the_observed_description_request(self):
        rid = 'X-MEDIA-02.web.1'
        for changes in [dict(url='https://upload.x.com/1.1/media/metadata/create.json'),
                        dict(response='json'), dict(method='GET'), dict(variables={}),
                        dict(variables={'allow_download_status': {'allow_download': 'false'}}),
                        dict(requestVariables=['media_id', 'video']), dict(transactionID='omitted'),
                        dict(requiredRoots=['result']), dict(operationID='og4a4SdSF3WiQkkwaPCdPg')]:
            self.rejects(self.mutated(rid, **changes))

    def test_records_must_match_their_catalog_contract(self):
        self.rejects(self.mutated('XGQL-351.web.1', operationName='HomeLatestTimeline'))
        self.rejects(self.mutated('XGQL-351.web.1', contractID='XGQL-999'))
        self.rejects(self.mutated('X-WEB-03.web.1', url='https://x.com/explore'))
        self.rejects(self.mutated('XGQL-351.web.1', url='https://api.x.com/graphql/og4a4SdSF3WiQkkwaPCdPg/HomeTimeline'))

    def test_credentials_and_undeclared_shapes_are_not_reviewable(self):
        self.rejects(self.mutated('XGQL-351.web.1', headers={'authorization': 'Bearer SYNTHETIC'}))
        self.rejects(self.mutated('XGQL-351.web.1', headers={'x-client-transaction-id': 'SYNTHETIC'}))
        self.rejects(self.mutated('XGQL-351.web.1', requestVariables=['count']))
        self.rejects(self.mutated('XGQL-351.web.1', variables={'nested': {'a': 1}}))
        self.rejects(self.mutated('XGQL-351.web.1', evidence=['docs/evidence/missing.json']))
        self.rejects(self.mutated('XGQL-351.web.1', method='POST'))
        self.rejects(self.mutated('X-WEB-03.web.1', bearer='webClient'))

    def test_rest_reads_keep_to_the_catalog_host_path_and_a_plain_query(self):
        self.rejects(self.mutated('X-REST-01.web.1', url='https://x.com/1.1/account/settings.json'))
        self.rejects(self.mutated('X-REST-01.web.1', url='https://api.x.com/1.1/account/update_profile.json'))
        self.rejects(self.mutated('X-REST-01.web.1', url='https://api.x.com/1.1/account/settings.json?ext=ssoConnections'))
        self.rejects(self.mutated('X-REST-01.web.1', method='POST'))
        self.rejects(self.mutated('X-REST-01.web.1', encoding='form'))
        self.rejects(self.mutated('X-REST-01.web.1', response='document'))
        self.rejects(self.mutated('X-REST-01.web.1', operationID='og4a4SdSF3WiQkkwaPCdPg'))
        self.rejects(self.mutated('X-REST-01.web.1', requestVariables=['cursor']))
        self.rejects(self.mutated('X-REST-01.web.1', headers={'content-type': 'application/json'}))
        self.rejects(self.mutated('X-REST-01.web.1', query={'auth_token': 'SYNTHETIC'}))
        self.rejects(self.mutated('X-REST-01.web.1', query={'include': ['true']}))
        self.rejects(self.mutated('X-WEB-03.web.1', query={'ext': 'ssoConnections'}))
        self.rejects(self.mutated('XGQL-351.web.1', query={'ext': 'ssoConnections'}))

    def test_text_posts_keep_to_the_observed_translation_request(self):
        rid = 'X-REST-32.web.1'
        self.rejects(self.mutated(rid, url='https://x.com/2/grok/translation.json'))
        self.rejects(self.mutated(rid, url='https://api.x.com/2/grok/other.json'))
        self.rejects(self.mutated(rid, method='GET'))
        self.rejects(self.mutated(rid, response='json'))
        self.rejects(self.mutated(rid, headers={'content-type': 'application/json'}))
        self.rejects(self.mutated(rid, headers={'content-type': 'text/plain;charset=UTF-8',
                                                'x-csrf-token': 'SYNTHETIC'}))
        self.rejects(self.mutated(rid, variables=None))
        self.rejects(self.mutated(rid, variables={'content_type': {'nested': 1}}))
        self.rejects(self.mutated(rid, requestVariables=[]))
        self.rejects(self.mutated(rid, requestVariables=['id', 'content_type']))
        self.rejects(self.mutated(rid, features={'synthetic': True}))
        self.rejects(self.mutated(rid, operationID='og4a4SdSF3WiQkkwaPCdPg'))
        self.rejects(self.mutated(rid, query={'ext': 'x'}))
        self.rejects(self.mutated(rid, requiredRoots=['result']))
        # The catalog lists only POST for X-REST-32, so a text POST cannot claim a GET-only read.
        self.rejects(self.mutated('X-REST-01.web.1', encoding='postText', response='jsonLines'))

    def test_form_writes_keep_to_the_observed_follow_request(self):
        rid = 'X-REST-09.web.1'
        self.rejects(self.mutated(rid, url='https://example.com/i/api/1.1/friendships/create.json'))
        self.rejects(self.mutated(rid, url='https://x.com/1.1/friendships/create.json'))
        self.rejects(self.mutated(rid, url='https://x.com/i/api/1.1/friendships/update.json'))
        self.rejects(self.mutated(rid, method='GET'))
        self.rejects(self.mutated(rid, headers={'content-type': 'application/json'}))
        self.rejects(self.mutated(rid, variables={'include_blocking': 1}))
        self.rejects(self.mutated(rid, variables={'auth_token': 'SYNTHETIC'}))
        self.rejects(self.mutated(rid, requestVariables=[]))
        self.rejects(self.mutated(rid, features={'synthetic': True}))
        self.rejects(self.mutated(rid, operationID='og4a4SdSF3WiQkkwaPCdPg'))
        self.rejects(self.mutated(rid, resultPath=['id_str']))
        # The API host resolves too, but only to the catalog's own path.
        document = self.mutated(rid, url='https://api.x.com/1.1/friendships/create.json')
        gen.reviewed_records(self.operations, self.http, document)

    def test_media_uploads_keep_to_the_observed_photo_steps(self):
        rid = 'X-MEDIA-01.web.1'
        values = {'command': ['INIT', 'APPEND', 'FINALIZE'], 'media_type': ['image/png'], 'media_category': ['tweet_image']}
        self.rejects(self.mutated(rid, url='https://upload.twitter.com/1.1/media/upload.json'))
        self.rejects(self.mutated(rid, url='https://x.com/i/media/upload.json'))
        self.rejects(self.mutated(rid, transactionID='required'))
        self.rejects(self.mutated(rid, variables={'media_category': 'tweet_image'}))
        self.rejects(self.mutated(rid, requestValues=dict(values, command=['INIT', 'STATUS'])))
        self.rejects(self.mutated(rid, requestValues={'command': ['INIT']}))
        self.rejects(self.mutated(rid, headers={'content-type': 'application/json'}))
        self.rejects(self.mutated(rid, requiredRoots=['media_id_string']))
        # upload.x.com is reviewable only for these steps.
        self.rejects(self.mutated('X-REST-09.web.1', url='https://upload.x.com/1.1/friendships/create.json'))

    def test_card_image_profile_requires_exact_png_category_and_steps(self):
        rid = 'X-MEDIA-01.web.7'
        values = {'command': ['INIT', 'APPEND', 'FINALIZE'], 'media_type': ['image/png'], 'media_category': ['card_image']}
        gen.reviewed_records(self.operations, self.http, self.document)
        for changes in [
            dict(requestValues=dict(values, media_type=['image/jpeg'])),
            dict(requestValues=dict(values, media_type=['image/png', 'image/jpeg'])),
            dict(requestValues=dict(values, media_category=['tweet_image'])),
            dict(requestValues=dict(values, command=['INIT', 'APPEND', 'FINALIZE', 'STATUS'])),
            dict(requestValues=dict(values, command=['INIT', 'APPENDMULTI', 'FINALIZE'])),
            dict(requestValues=dict(values, command=['INIT', 'FINALIZE'])),
            dict(method='GET'),
            dict(requestVariables=['command', 'total_bytes', 'media_type', 'media_category', 'media_id', 'segment_index']),
            dict(requestVariables=['command', 'total_bytes', 'media_type', 'media_category', 'media_id', 'segment_index', 'original_md5', 'allow_async']),
        ]:
            self.rejects(self.mutated(rid, **changes))
        # The new profile must not broaden existing photo, GIF, or video categories.
        for previous in ['X-MEDIA-01.web.1', 'X-MEDIA-01.web.2', 'X-MEDIA-01.web.6']:
            self.rejects(self.mutated(previous, requestValues=values))

    def test_gif_and_status_profiles_cannot_broaden_media_or_methods(self):
        self.rejects(self.mutated('X-MEDIA-01.web.2', requestValues={'command': ['INIT', 'APPEND', 'FINALIZE'], 'media_type': ['video/mp4'], 'media_category': ['tweet_gif']}))
        self.rejects(self.mutated('X-MEDIA-01.web.2', method='GET'))
        self.rejects(self.mutated('X-MEDIA-01.web.3', method='POST'))
        self.rejects(self.mutated('X-MEDIA-01.web.3', requestVariables=['command', 'media_id', 'original_md5']))
        self.rejects(self.mutated('X-MEDIA-01.web.3', requestValues={'command': ['FINALIZE']}))

    def test_every_record_and_supplement_has_exactly_one_private_note(self):
        records = gen.reviewed_records(self.operations, self.http, self.document)
        supplements = gen.supplement_rows(self.operations)
        notes = gen.contract_notes(records, supplements)
        for change in [lambda d: d['reviewed'].pop('XGQL-351.web.1'),
                       lambda d: d['reviewed'].update({'XGQL-351.web.99': 'Unknown record.'}),
                       lambda d: d['reviewed'].update({'XGQL-351.web.1': ' '}),
                       lambda d: d['supplements'].pop('RWEB-001'),
                       lambda d: d['supplements']['RWEB-001'].update(observedAt='October'),
                       lambda d: d['supplements']['RWEB-001'].update(evidence=['timelines'])]:
            altered = copy.deepcopy(notes)
            change(altered)
            with self.assertRaises(AssertionError):
                gen.contract_notes(records, supplements, altered)
        self.rejects(self.mutated('XGQL-351.web.1', review='Observation notes stay in the private docs.'))
        document = json.loads((ROOT / 'Contracts/supplements.json').read_text())
        document['operations'][0]['note'] = 'Observed in the web client.'
        with self.assertRaises(AssertionError):
            gen.supplement_rows(self.operations, document)

    def test_supplements_cover_only_operations_missing_from_the_catalog(self):
        document = json.loads((ROOT / 'Contracts/supplements.json').read_text())
        rows = gen.supplement_rows(self.operations, document)
        self.assertTrue(all(r['contract_level'] == 'observation' for r in rows))
        clash = copy.deepcopy(document)
        clash['operations'][0]['name'] = 'HomeTimeline'
        with self.assertRaises(AssertionError):
            gen.supplement_rows(self.operations, clash)
        missing = copy.deepcopy(document)
        missing['operations'][0]['evidence'] = ['docs/evidence/missing.json']
        with self.assertRaises(AssertionError):
            gen.supplement_rows(self.operations, missing)

    def test_request_values_and_body_fields_stay_declared(self):
        self.rejects(self.mutated('RWEB-004.web.1', requestValues={'count': ['1']}))
        self.rejects(self.mutated('RWEB-004.web.1', requestValues={'rankingMode': []}))
        self.rejects(self.mutated('RWEB-003.web.1', bodyFields=['queryId']))
        self.rejects(self.mutated('RWEB-001.web.1', bodyFields=['operationName']))
        self.rejects(self.mutated('RWEB-001.web.1', operationName='HomeTimeline'))

    def test_enablement_needs_the_exact_digest_and_three_loaded_fixtures(self):
        records = gen.reviewed_records(self.operations, self.http, self.document)
        record = next(r for r in records if r['id'] == 'XGQL-351.web.1')
        fixture = 'Packages/RoostKit/Tests/RoostProtocolTests/Fixtures/XGQL-351/home-web.json'
        entry = {'reviewed': record['id'], 'digest': gen.canonical_digest(record), 'probe': 'timelines',
                 'fixtures': [{'path': fixture, 'sha256': gen.digest((ROOT / fixture).read_bytes())}]}
        with self.assertRaises(AssertionError):
            gen.enabled_records(records, {'schemaVersion': 2, 'endpoints': [entry]})
        # The same fixture three times is still one fixture.
        repeated = dict(entry, fixtures=entry['fixtures'] * 3)
        with self.assertRaises(AssertionError):
            gen.enabled_records(records, {'schemaVersion': 2, 'endpoints': [repeated]})
        # Fixtures of another contract do not count.
        directory = 'Packages/RoostKit/Tests/RoostProtocolTests/Fixtures/XGQL-053/'
        others = [directory + name + '.json' for name in ['normal', 'partial', 'malformed']]
        borrowed = dict(entry, fixtures=[{'path': p, 'sha256': gen.digest((ROOT / p).read_bytes())} for p in others])
        with self.assertRaises(AssertionError):
            gen.enabled_records(records, {'schemaVersion': 2, 'endpoints': [borrowed]})
        stale = dict(borrowed, digest='0' * 64)
        with self.assertRaises(AssertionError):
            gen.enabled_records(records, {'schemaVersion': 2, 'endpoints': [stale]})


if __name__ == '__main__':
    unittest.main()

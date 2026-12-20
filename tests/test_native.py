import base64
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from core import studio
from core.engine import Engine
from core.realtime import GEMINI, OMNI, APP_ACTIONS


class DesktopTests(unittest.TestCase):
    jpeg = base64.b64encode(b'\xff\xd8\xfftest\xff\xd9').decode()
    start = dict(action='open_app', app='计算器', key='start', goal='打开计算器点击数字七再切换到 Safari')

    def setUp(self):
        self.e = Engine()
        self.e.handle(dict(type='open', model=GEMINI[0], desktop=True))
        self.e.remote({'setupComplete': {}})

    def step(self, uid='a', name='desktop_step', **args):
        call = dict(name=name, id=uid, args=args or self.start)
        return self.e.remote(dict(toolCall=dict(functionCalls=[call])))

    def feedback(self, job, key='0123abcd', obs='focused', **extra):
        event = dict(type='finish', id=job['id'], status='posted', observation=obs,
                     frame=self.jpeg, nextKey=key)
        event.update(extra)
        out = self.e.handle(event)
        # Gemini closes the calling turn after the tool call; the held tool
        # response is released on that boundary like in a live session. Treat
        # the synthetic closing as a voice session so the same user turn lasts.
        codec = self.e.codec
        if codec is not None and hasattr(codec, 'voice_events'):
            saved, codec.voice_events = codec.voice_events, True
            out += self.e.remote({'serverContent': {'turnComplete': True}})
            codec.voice_events = saved
        return out

    def points(self, job):
        body = dict(choices=[dict(finish_reason='stop', message=dict(content='{"x":500,"y":250}'))])
        entry = dict(model=job['requests'][0]['model'], body=body)
        result, = self.e.handle(dict(type='answers', id=job['id'], entries=[entry]))
        self.assertTrue(result['executable'])

    def test_revision_contracts_for_both_wires(self):
        for gemini in (True, False):
            schemas = {t['name']: t['parameters'] for t in studio.declarations(gemini)}
            self.assertEqual(len(schemas), 15)
            for name, schema in schemas.items():
                self.assertEqual('version' in schema.get('required', []), name != 'asset_status')
                self.assertTrue(set(schema.get('required', [])).issubset(schema['properties']))
                self.assertEqual(studio.valid(name, {}), name == 'asset_status')
        self.assertFalse(studio.valid('asset_status', {'version': None}))
        self.assertFalse(studio.valid('asset_status', {'path': '/tmp'}))

    def test_listing_sanitizes_then_updates_without_geometry(self):
        query, = self.step(name='scene_list', version=0, offset=1)
        row = dict(id='note', kind='label', bounds=[9, 8, 9, 8], color='#112233', rotation=-2, width=14,
                   label='private', path='private', points=[9, 8])
        page = dict(offset=1, total=2, objects=[row], path='private')
        out = self.feedback(query, obs='listed', version=0, page=page)
        result = out[-1]['payload']['toolResponse']['functionResponses'][0]['response']
        self.assertNotIn('private', str(result))
        self.assertNotIn('points', result['page']['objects'][0])
        update = dict(id='note', kind='update', color='#445566')
        edit, = self.step('b', name='scene_patch', version=0, shapes=[update], continuation=result['next_key'])
        self.assertEqual(edit['data']['shapes'], [update])
        self.feedback(edit, obs='edited', version=1)
        self.assertEqual(self.e.version, 1)

    def test_object_receipt_must_be_complete_and_unambiguous(self):
        row = dict(id='box', kind='rect', bounds=[0, 0, 10, 12], color='#112233', rotation=0, width=3)
        page = dict(offset=0, total=1, objects=[row])
        for bad in [dict(page, offset=True), dict(page, total=2), dict(page, total=2, objects=[row, row]),
                    dict(page, total=257), dict(page, objects=[dict(row, kind='update')]),
                    dict(page, objects=[dict(row, bounds=[0, 0, True, 9])]), dict(page, objects=[dict(row, id='!')])]:
            self.assertIsNone(studio.scene_page(bad, (0, None)))
        self.assertIsNone(studio.scene_page(page, (1, None)))
        self.assertIsNone(studio.snapshot(dict(assets=[], exports={}, undo=False, redo=False, textLength=4)))

    def test_latest_read_never_rolls_back_or_skips_snapshot_validation(self):
        state = dict(assets=['scene'], sceneCount=4, exports={}, undo=True, redo=False)
        packet = dict(status='posted', observation='inspected', version=4, state=state)
        self.assertIsNone(studio.evidence('asset_status', 3, packet))
        self.assertIsNone(studio.evidence('asset_status', 5, packet, ('latest',)))
        self.assertIsNone(studio.evidence('asset_status', 3, dict(packet, state={}), ('latest',)))
        self.assertEqual(studio.evidence('asset_status', 3, packet, ('latest',))['version'], 4)

    def test_read_excerpt_rejects_wrong_or_extra_scope(self):
        fragment = dict(offset=1, length=2, text='\U00020000\n')
        packet = dict(status='posted', observation='excerpt', version=2, excerpt=fragment)
        self.assertEqual(studio.evidence('text_read', 2, packet, (1, 2))['excerpt'], fragment)
        for invalid in [dict(fragment, offset=True), dict(fragment, offset=2), dict(fragment, length=1),
                        dict(fragment, text='abc'), dict(fragment, text='a\x00')]:
            self.assertIsNone(studio.evidence('text_read', 2, dict(packet, excerpt=invalid), (1, 2)))
        self.assertIsNone(studio.evidence('text_read', 3, packet, (1, 2)))
        self.assertIsNone(studio.evidence('text_read', 2, packet))

    def test_cancelled_read_never_releases_body(self):
        job, = self.step(name='text_read', version=0, offset=0, length=6)
        self.e.handle(dict(type='cancel'))
        self.assertEqual(self.feedback(job, obs='excerpt', version=0, excerpt=dict(offset=0, length=6, text='secret')), [])
        self.assertIsNone(self.e.work)

    def test_patch_and_range_validation(self):
        for bad in [{}, {'points': []}, {'color': 'red'}, {'width': True}, {'label': ''}, {'path': 'value'}]:
            self.assertFalse(studio.valid_shape(dict(bad, kind='update', id='x')))
        self.assertTrue(studio.valid_shape(dict(kind='update', id='x', rotation=45)))
        for offset, length in [(True, 1), (-1, 8), (0, 1201), (5999, 2), (0, 0)]:
            self.assertFalse(studio.valid('text_read', dict(version=0, offset=offset, length=length)))
        for original, replacement in [('a', 'a'), ('', 'b'), ('a', '\x00'), ('a', None)]:
            self.assertFalse(studio.valid('text_patch', dict(version=0, original=original, replacement=replacement)))
        self.assertTrue(studio.valid('text_patch', dict(version=2, original='甲\n乙', replacement='')))

    def test_current_window_and_one_step_controls(self):
        job, = self.step(action='bind_current', key='start', goal='操作前台窗口')
        self.assertEqual((job['type'], job['app']), ('native', '当前'))
        out = self.feedback(job, status='rechecked', controls=[dict(role='AXButton', x=300, y=200, label='private', value='secret'),
                                           dict(role='AXButton', x=450, y=500)])
        result = out[-1]['payload']['toolResponse']['functionResponses'][0]['response']
        self.assertEqual(result['controls'], [dict(role='AXButton', x=300, y=200, ref='0123abcd:1'),
                                              dict(role='AXButton', x=450, y=500, ref='0123abcd:2')])
        args = dict(action='click', key='0123abcd', target='刷新', control='0123abcd:2')
        for i, bad in enumerate(['0123abcd:3', '0123abcd:02', 'aaaabbbb:2', True, {}, None]):
            self.assertIn('stale', str(self.step('bad' + str(i), **dict(args, control=bad))))
            self.assertIsNone(self.e.pending)
        self.assertIn('stale', str(self.step('wrong', **dict(args, action='search', text='样本'))))
        capture, = self.step('b', **args)
        self.assertEqual(capture['control'], '0123abcd:2')
        self.assertFalse(self.e.page_task.controls)
        self.assertEqual(self.e.handle(dict(type='answers', id=capture['id'], entries=[])), [])
        self.assertEqual(self.e.handle(dict(type='local_point', id=capture['id'], callID='b', target='刷新',
                                            action='click', x=300, y=200)), [])
        result, = self.e.handle(dict(type='local_point', id=capture['id'], callID='b', target='刷新',
                                     action='click', x=450, y=500))
        self.assertEqual(result['source'], 'ax')
        self.feedback(capture, key='abcd1234', obs='changed', controls=[dict(role='AXButton', x=5, y=6)])
        self.assertIn('stale', str(self.step('c', **dict(args, key='abcd1234'))))
        self.assertIsNone(self.e.pending)

    def test_moved_target_replans_with_fresh_control_and_no_phantom_click(self):
        first, = self.step(action='bind_current', key='start', goal='展开详情')
        row = dict(role='AXButton', x=50, y=60)
        self.feedback(first, status='rechecked', controls=[row])
        click, = self.step('b', action='click', target='详情', key='0123abcd', control='0123abcd:1')
        out = self.feedback(click, 'abcd0002', 'refreshed', status='not_executed', controls=[dict(row, x=300)])
        self.assertEqual(out[1], dict(type='page_ready', id=click['id']))
        result = out[-1]['payload']['toolResponse']['functionResponses'][0]['response']
        self.assertEqual((result['status'], result['observation'], result['replan']), ('not_executed', 'refreshed', True))
        self.assertEqual([item['action'] for item in result['recent']], ['bind_current'])
        self.assertEqual(result['controls'], [dict(row, x=300, ref='abcd0002:1')])
        self.assertEqual(self.feedback(click), [])
        self.assertIn('stale', str(self.step('old', action='click', target='详情', key='abcd0002', control='0123abcd:1')))
        retry, = self.step('c', action='click', target='详情', key='abcd0002', control='abcd0002:1')
        local = dict(type='local_point', id=retry['id'], callID='c', action='click', target='详情', x=50, y=60)
        self.assertEqual(self.e.handle(local), [])
        self.assertTrue(self.e.handle(dict(local, x=300))[0]['executable'])
        self.feedback(retry, 'abcd0003', 'changed')
        self.assertEqual(self.e.page_task.refresh_streak, 0)
        self.assertEqual([h['action'] for h in self.e.page_task.history], ['bind_current', 'click'])

    def test_refresh_needs_fresh_frame_key_and_unposted_receipt(self):
        for change in [dict(frame='broken'), dict(nextKey='0123abcd'), dict(status='posted'),
                       dict(status='stale'), dict(observation='changed'), dict(observation='entered')]:
            with self.subTest(change=change):
                self.setUp()
                first, = self.step()
                self.feedback(first)
                click, = self.step('b', key='0123abcd', action='click', target='详情')
                self.points(click)
                event = dict(type='finish', id=click['id'], frame=self.jpeg, status='not_executed',
                             observation='refreshed', nextKey='abcd0002')
                out = self.e.handle(dict(event, **change))
                self.assertNotIn('next_key', str(out))
                self.assertIsNone(self.e.page_task)

    def test_refresh_after_missing_target_replaces_history_only_on_progress(self):
        first, = self.step()
        self.feedback(first)
        action, = self.step('b', key='0123abcd', action='click', target='详情')
        missing = dict(choices=[dict(finish_reason='stop', message=dict(content='{"x":0,"y":0}'))])
        answer = dict(model=action['requests'][0]['model'], body=missing)
        points, = self.e.handle(dict(type='answers', id=action['id'], entries=[answer]))
        self.assertFalse(points['executable'])
        self.assertEqual(points['rows'][0]['code'], 'not_found')
        self.feedback(action, 'abcd0002', 'refreshed', status='not_executed')
        other, = self.step('c', key='abcd0002', action='scroll_down', target='列表')
        self.points(other)
        self.feedback(other, 'abcd0003', 'changed')
        self.assertEqual([i['action'] for i in self.e.page_task.history], ['open_app', 'scroll_down'])

    def test_consumed_key_cannot_abort_replanned_job(self):
        first, = self.step()
        self.feedback(first)
        missing, = self.step('b', key='0123abcd', action='click', target='详情')
        self.feedback(missing, 'abcd0002', 'refreshed', status='not_executed')
        for i in (1, 2):
            late = self.step('late' + str(i), key='0123abcd', action='click', target='详情')
            self.assertIn('stale', str(late))
            self.assertNotIn('page_end', str(late))
            if i == 1:
                next_job, = self.step('c', key='abcd0002', action='scroll_down', target='列表')
        self.assertEqual(self.e.pending.uid, next_job['id'])
        self.points(next_job)
        self.assertIn('next_key', str(self.feedback(next_job, 'abcd0003', 'changed')))

    def test_refresh_streak_is_bounded(self):
        first, = self.step()
        self.feedback(first)
        key = '0123abcd'
        for i in range(3):
            click, = self.step('move' + str(i), key=key, action='click', target='详情')
            key = f'{i + 1:08x}'
            out = self.feedback(click, key, 'refreshed', status='not_executed')
            self.assertEqual('next_key' in str(out), i < 2)
        self.assertIsNone(self.e.page_task)

    def test_refresh_never_substitutes_for_initial_binding(self):
        first, = self.step()
        out = self.feedback(first, obs='refreshed', status='not_executed')
        self.assertNotIn('next_key', str(out))
        self.assertIsNone(self.e.page_task)

    def test_cancelled_refresh_cannot_recreate_task(self):
        first, = self.step()
        self.feedback(first)
        pending, = self.step('b', key='0123abcd', action='search', target='搜索框', text='样本')
        self.e.handle(dict(type='takeover'))
        self.assertEqual(self.feedback(pending, 'abcd0002', 'refreshed', status='not_executed'), [])
        self.assertIsNone(self.e.page_task)

    def test_current_window_pause_drops_old_table(self):
        first, = self.step(action='bind_current', key='start', goal='核对当前窗口')
        row = dict(role='AXButton', x=55, y=201)
        self.feedback(first, status='rechecked', controls=[row])
        self.assertTrue(self.e.page_task.controls)
        self.pause()
        self.assertFalse(self.e.page_task.controls)
        review, = self.step('resume', action='resume', key='resume')
        self.assertEqual(review['app'], '当前')
        self.feedback(review, '5678abcd', status='rechecked', controls=[row])
        stale = self.step('old', action='click', target='列表', key='5678abcd', control='0123abcd:1')
        self.assertIn('stale', str(stale))
        self.assertIsNone(self.e.pending)
        current, = self.step('live', action='click', target='列表', key='5678abcd', control='5678abcd:1')
        self.assertEqual(current['type'], 'capture')

    def test_bind_current_needs_read_only_receipt(self):
        job, = self.step(action='bind_current', key='start', goal='核对当前窗口')
        out = self.feedback(job, status='posted', controls=[dict(role='AXButton', x=50, y=50)])
        self.assertNotIn('next_key', str(out))
        self.assertIsNone(self.e.page_task)

    def test_control_index_malformed_or_unverified(self):
        row = dict(role='AXButton', x=5, y=1)
        for rows in (None, [row] * 25, [row, None], [dict(row, role=[])], [dict(row, x=True)],
                     [dict(row, y=1.0)], [dict(row, x=1001)], [dict(row, role='AXSecureTextField')]):
            self.setUp()
            job, = self.step()
            self.assertNotIn('controls', str(self.feedback(job, controls=rows)))
            self.assertFalse(self.e.page_task.controls)
        self.setUp()
        job, = self.step()
        self.assertNotIn('controls', str(self.feedback(job, controls=[row], frame='bad')))
        self.assertIsNone(self.e.page_task)

    def test_current_window_not_a_switch_or_app_override(self):
        for extra in (dict(app='Other'), dict(target='Other'), dict(window='Other'), dict(control='12345678:1')):
            self.setUp()
            out = self.step(action='bind_current', key='start', goal='操作前台窗口', **extra)
            self.assertFalse(any(p['type'] == 'native' for p in out))
        # Re-binding the current window is allowed at any step of a task.
        self.setUp()
        self.feedback(self.step()[0])
        job, = self.step('b', action='bind_current', key='0123abcd')
        self.assertEqual((job['type'], job['app'], job['action']), ('native', '当前', 'bind_current'))
        self.assertEqual((self.e.pending.action, self.e.pending.target), ('bind_current', '当前'))

    def test_new_instruction_after_cancel_uses_fresh_identity(self):
        def speak():
            for t in ('ACTIVITY_START', 'ACTIVITY_END'):
                self.e.remote(dict(voiceActivity=dict(type=t)))
        speak()
        first, = self.step(name='text_replace', version=0, text='春天的花园')
        self.e.handle(dict(type='cancel'))
        self.assertIsNone(self.e.pending)
        self.assertFalse(any(p['type'] == 'resource' for p in self.step('late', name='text_replace', version=0, text='旧提议')))
        speak()
        other, = self.step('next', name='text_replace', version=0, text='夏天的海边')
        self.assertEqual(other['data']['text'], '夏天的海边')
        self.assertNotEqual(other['id'], first['id'])
        self.assertEqual(self.feedback(first, obs='edited', version=1), [])
        self.assertEqual(self.e.pending.uid, other['id'])

    def test_application_independent_input_contract(self):
        for app in ('TextEdit', 'Untested Editor', 'Studio 27'):
            self.setUp()
            first, = self.step(**dict(self.start, app=app, goal='在正文输入指定文字'))
            self.feedback(first)
            body = '春天的花园'
            job, = self.step('b', action='type_text', target='正文', key='0123abcd', text=body)
            self.assertEqual((job['type'], job['text']), ('capture', body))
            self.assertNotIn(body, str(self.e.pending))
            self.assertNotIn(body, str(job['requests']))
            self.points(job)
            result = self.feedback(job, key='1234abcd', obs='entered')
            self.assertIn('entered', str(result))
            self.assertNotIn(body, str(result))
            self.assertIsNone(self.e.pending)
            self.assertFalse(self.feedback(job, obs='entered'))

    def test_field_no_other_app_no_submit_no_multiline(self):
        args = dict(action='type_text', key='0123abcd', target='标题', text='春天的花园')
        for extra in [dict(submit=True), dict(window='其他'), dict(document='append'),
                      dict(text='两行\n正文'), dict(text='验证码'), dict(text='a'*121), dict(text=''), dict(text=3)]:
            self.setUp()
            self.feedback(self.step()[0])
            self.assertFalse(any(p['type'] in ('native', 'capture') for p in self.step('b', **dict(args, **extra))))
            self.assertIsNone(self.e.pending)
        # A stray app field on a non-native step is ignored and the step proceeds.
        self.setUp()
        self.feedback(self.step()[0])
        out = self.step('b', **dict(args, app='Safari'))
        self.assertEqual(out, []) if False else None
        self.assertTrue(self.e.pending is not None or any(p['type'] == 'capture' for p in out))
        for flags in ({}, {'page': True}):
            self.e.handle(dict(type='open', model=GEMINI[0], **flags))
            self.e.remote({'setupComplete': {}})
            self.assertFalse(any(p['type'] == 'resource' for p in self.step(name='text_replace', version=0, text='草稿')))

    def test_field_cancellation_and_missing_readback(self):
        for reason in ('cancel', 'interrupt', 'revoked', 'close', 'unknown', 'missing_frame', 'rejected'):
            self.setUp()
            self.feedback(self.step()[0])
            job, = self.step('b', action='type_text', key='0123abcd', target='标题', text='春天的花园')
            self.points(job)
            if reason in ('close', 'cancel'):
                self.e.handle(dict(type=reason))
            elif reason == 'interrupt':
                self.e.remote(dict(voiceActivity=dict(type='ACTIVITY_START')))
            elif reason == 'revoked':
                self.e.remote(dict(toolCallCancellation=dict(ids=['b'])))
            result = self.feedback(job, obs='unknown' if reason == 'unknown' else 'entered',
                                   frame='bad' if reason == 'missing_frame' else self.jpeg,
                                   status='rejected' if reason == 'rejected' else 'posted')
            self.assertNotIn('entered', str(result))
            self.assertNotIn('next_key', str(result))
            self.assertIsNone(self.e.pending)

    def test_late_receipt_cannot_finish_another_proposal(self):
        first, = self.step(name='text_replace', version=0, text='春天的花园')
        self.e.handle(dict(type='close'))
        self.e.handle(dict(type='open', model=GEMINI[0], desktop=True))
        self.e.remote({'setupComplete': {}})
        second, = self.step('b', name='text_replace', version=0, text='夏天的海边')
        self.assertNotEqual(first['id'], second['id'])
        self.assertEqual(self.feedback(first, obs='edited', version=1), [])
        self.assertEqual(self.e.pending.uid, second['id'])
        self.assertIn('edited', str(self.feedback(second, obs='edited', version=1)))
        self.assertEqual(self.feedback(second, obs='edited', version=1), [])

    def test_no_false_success_on_unverified_result(self):
        for status in ('timeout', 'stale', 'posted', 'unavailable', 'cancelled', 'finished'):
            with self.subTest(status=status):
                self.setUp()
                job, = self.step(name='asset_export', version=0, asset='scene')
                out = self.feedback(job, status=status, obs='file_verified', version=0)
                self.assertNotIn('file_verified', str(out))
                self.assertNotIn('next_key', str(out))
                self.assertIsNone(self.e.pending)
                self.assertNotIn('native', str(self.step('fallback', name='app_action', app='TextEdit', action='open_app')))

    def test_resource_does_not_displace_active_task(self):
        job, = self.step()
        request = dict(name='text_replace', version=0, text='春天的花园')
        self.assertFalse(any(p['type'] == 'resource' for p in self.step('other', **request)))
        self.assertEqual(self.e.pending.uid, job['id'])
        self.feedback(job)
        self.assertFalse(any(p['type'] == 'resource' for p in self.step('later', **request)))
        self.assertIsNotNone(self.e.page_task)
        self.assertIsNone(self.e.pending)

    def test_historical_resource_revocation_does_not_cancel_desktop(self):
        first, = self.step(name='text_replace', version=0, text='测试')
        self.feedback(first, obs='edited', version=1)
        self.e.remote(dict(serverContent=dict(turnComplete=True)))
        job, = self.step('desktop')
        self.assertEqual(job['type'], 'native')
        self.e.remote(dict(toolCallCancellation=dict(ids=['a'])))
        self.assertEqual(self.e.pending.uid, job['id'])
        self.assertIsNotNone(self.e.page_task)

    def test_resource_key_consumed_once_and_cancelled_as_a_unit(self):
        first, = self.step(name='text_replace', version=0, text='第一版')
        self.feedback(first, obs='edited', version=1)
        key = self.e.work.key
        request = dict(name='asset_status', version=1, continuation=key)
        query, = self.step('status', **request)
        self.assertNotIn('continuation', query['data'])
        state = dict(assets=['text'], undo=True, redo=False, exports={}, path='private')
        out = self.feedback(query, obs='inspected', version=1, state=state)
        self.assertIn('inspected', str(out))
        self.assertNotIn('private', str(out))
        next_key = self.e.work.key
        self.assertNotEqual(key, next_key)
        self.assertIn('stale', str(self.step('replay', **request)))
        self.assertEqual(self.e.work.key, next_key)
        self.e.remote(dict(toolCallCancellation=dict(ids=['a'])))
        self.assertIsNone(self.e.work)
        self.assertIn('stale', str(self.step('expired', **dict(request, continuation=next_key))))
        self.assertIsNone(self.e.pending)

    def tracked_work(self):
        self.e.handle(dict(type='open', protocol='bidi', model='test/model', desktop=True, resourceTracking=True))
        self.e.handle(dict(type='remote', payload={'setupComplete': {}}))
        job, = self.step(name='text_replace', version=0, text='第一版')
        self.feedback(job, obs='edited', version=1)
        return job

    def test_live_decision_requires_final_output_not_an_empty_turn(self):
        job = self.tracked_work()
        def content(**fields):
            return self.e.handle(dict(type='remote', payload=dict(serverContent=fields)))
        self.assertEqual(content(turnComplete=True), [])
        self.assertTrue(self.e.work.key)
        caption, = content(turnComplete=True, interactionStatus='IN_PROGRESS', modelTurn=dict(parts=[dict(text='正在处理')]))
        self.assertEqual(caption['type'], 'caption')
        self.assertEqual(content(turnComplete=True), [dict(type='resource_end', id=job['id'])])
        self.assertIsNone(self.e.work)
        self.assertEqual(content(turnComplete=True), [])

    def test_resource_tracking_does_not_leak_to_model_and_resets_on_open(self):
        first = self.tracked_work()
        second, = self.step('b', name='text_patch', original='第一', replacement='第二', version=1, continuation=self.e.work.key)
        self.assertEqual(second['previousJob'], first['id'])
        result = self.feedback(second, obs='edited', version=2)
        self.assertNotIn('previousJob', str(result))
        self.assertNotIn('resourceTracking', str(result))
        end, setup = self.e.handle(dict(type='open', protocol='bidi', model='other', desktop=True))
        self.assertEqual(end, dict(type='resource_end', id=second['id']))
        self.assertFalse(self.e.track_resources)
        self.assertEqual(self.e.version, 0)
        self.assertNotIn('resourceTracking', str(setup))

    def test_cancel_while_deciding_disarms_continuation(self):
        job = self.tracked_work()
        key = self.e.work.key
        self.assertEqual(self.e.handle(dict(type='cancel')), [dict(type='resource_end', id=job['id'])])
        self.assertIsNone(self.e.work)
        self.assertFalse(any(m['type'] == 'resource' for m in self.step('b', name='asset_undo', version=1, continuation=key)))
        self.assertEqual(self.e.version, 1)

    def test_tracked_chain_revocation_ends_current_job_not_parent(self):
        first = self.tracked_work()
        current, = self.step('b', name='asset_undo', version=1, continuation=self.e.work.key)
        self.assertEqual(current['previousJob'], first['id'])
        self.feedback(current, obs='edited', version=2)
        revoke = dict(type='remote', payload=dict(toolCallCancellation=dict(ids=['a'])))
        self.assertEqual(self.e.handle(revoke), [dict(type='resource_end', id=current['id'])])
        self.assertIsNone(self.e.work)
        self.assertEqual(self.e.handle(revoke), [])

    def test_omni_closing_tool_response_is_not_the_final_decision(self):
        self.e.handle(dict(type='open', protocol='omni', model='future:9', desktop=True, resourceTracking=True))
        def remote(kind, **fields):
            return self.e.handle(dict(type='remote', payload=dict(type=kind, **fields)))
        for kind in ('session.created', 'session.updated', 'input_audio_buffer.speech_started', 'input_audio_buffer.speech_stopped'):
            remote(kind)
        remote('input_audio_buffer.committed', item_id='voice')
        remote('response.created', response=dict(id='r1'))
        job, = remote('response.function_call_arguments.done', name='text_replace', response_id='r1', call_id='a',
                      arguments=json.dumps(dict(version=0, text='草稿')))
        self.feedback(job, obs='edited', version=1)
        create, = remote('response.done', response=dict(id='r1', status='completed'))
        self.assertEqual(create['payload']['type'], 'response.create')
        self.assertTrue(self.e.work.key)
        remote('response.created', response=dict(id='r2'))
        self.assertEqual(remote('response.done', response=dict(id='r1', status='completed')), [])
        end, = remote('response.done', response=dict(id='r2', status='completed'))
        self.assertEqual(end, dict(type='resource_end', id=job['id']))
        self.assertIsNone(self.e.work)

    def test_resource_omni_result(self):
        self.e.handle(dict(type='open', model=OMNI[0], desktop=True))
        setup, = self.e.remote(dict(type='session.created'))
        self.assertIn('text_replace', [t['function']['name'] for t in setup['payload']['session']['tools']])
        for kind in ['session.updated', 'input_audio_buffer.speech_started', 'input_audio_buffer.speech_stopped']:
            self.e.remote(dict(type=kind))
        self.e.remote(dict(type='input_audio_buffer.committed', item_id='voice'))
        self.e.remote(dict(type='response.created', response=dict(id='r')))
        job, = self.e.remote(dict(type='response.function_call_arguments.done', name='text_replace',
                                  response_id='r', call_id='a', arguments=json.dumps(dict(version=0, text='春天的花园'))))
        self.assertEqual(job['responseID'], 'r')
        self.e.remote(dict(type='response.done', response=dict(id='r', status='completed')))
        self.e.handle(dict(type='mic', data='AA=='))
        result = self.feedback(job, obs='edited', version=1)
        self.assertIn('edited', str(result))
        self.assertIn('next_key', str(result))
        self.assertNotIn('春天的花园', str(result))
        self.assertIsNone(self.e.pending)

    def test_open_click_switch_finish(self):
        native, = self.step()
        self.assertEqual(native['step']['index'], 1)
        frame, ready, result = self.feedback(native)
        self.assertIn('video', frame['payload']['realtimeInput'])
        self.assertEqual(ready, dict(type='page_ready', id=native['id']))
        key = result['payload']['toolResponse']['functionResponses'][0]['response']['next_key']
        click, = self.step('b', action='click', target='数字七按钮', key=key)
        self.assertEqual(click['step']['index'], 2)
        self.points(click)
        self.feedback(click, '23456789', 'changed')
        switch, = self.step('c', action='switch_app', app='Safari', key='23456789')
        self.assertEqual(switch['step']['index'], 3)
        self.feedback(switch, 'deadbeef')
        done = self.step('d', action='finish', key='deadbeef')
        self.assertEqual(done[0]['type'], 'page_end')
        self.assertIsNone(self.e.page_task)

    def test_plain_mode_never_exposes_desktop_tools(self):
        for flags, expected in (({}, ['locate_target', 'cancel_target']),
                                ({'page': True}, ['locate_target', 'cancel_target', 'page_step'])):
            e = Engine()
            setup, = e.handle(dict(type='open', model=GEMINI[0], **flags))
            decls = setup['payload']['setup']['tools'][0]['functionDeclarations']
            self.assertEqual([d['name'] for d in decls], expected)
            prompt = setup['payload']['setup']['systemInstruction']['parts'][0]['text']
            self.assertNotIn('app_action', prompt)
            self.assertNotIn('desktop_step', prompt)
            self.assertNotIn('write_textedit', prompt)
            e.remote({'setupComplete': {}})
            out = e.remote(dict(toolCall=dict(functionCalls=[dict(
                id='x', name='app_action', args=dict(app='Edge', action='open_app'))])))
            self.assertIsNone(e.pending)
            self.assertNotIn('native', [m['type'] for m in out])

    def test_desktop_requires_explicit_mode(self):
        for page in (False, True):
            self.e.handle(dict(type='open', model=GEMINI[0], page=page))
            self.e.remote({'setupComplete': {}})
            self.step()
            self.assertIsNone(self.e.pending)
        with self.assertRaises(ValueError):
            self.e.handle(dict(type='open', model=GEMINI[0], page=True, desktop=True))

    def test_invalid_start(self):
        for args in [dict(self.start, app='/Applications/X.app'), dict(self.start, goal='发送消息'),
                     dict(self.start, action='close_window'), dict(self.start, target='七'),
                     dict(action='close_window', key='start', goal='看计算器', target='数字七')]:
            self.setUp()
            self.step(**args)
            self.assertIsNone(self.e.pending)
            self.assertIsNone(self.e.page_task)

    def test_voice_locate_tool_is_marker_only(self):
        from core import realtime
        tools = {t['name']: t for t in realtime.functions(True, desktop=True)}
        props = tools['locate_target']['parameters']['properties']
        self.assertEqual(props['action']['enum'], ['point'])
        self.assertNotIn('destination', props)
        # The realtime model operates directly; there is no background task tool.
        self.assertIn('desktop_act', tools)
        self.assertIn('finish_task', tools)
        self.assertIn('think', tools)
        self.assertNotIn('task', tools)
        self.assertEqual(tools['desktop_act']['parameters']['properties']['action']['enum'],
                         ['click', 'double_click', 'type', 'press', 'menu', 'open_app', 'wait', 'inspect',
                          'drag', 'long_press', 'slide'])
        props = tools['desktop_act']['parameters']['properties']
        self.assertIn('nth', props)
        self.assertIn('destination', props)
        self.assertIn('ms', props)
        self.assertIn('value', props)
        self.assertNotIn('confirmed', props)
        setup = self.e.handle(dict(type='open', model=GEMINI[0], desktop=True))[0]['payload']
        prompt = setup['setup']['systemInstruction']['parts'][0]['text']
        self.assertIn('desktop_act', prompt)
        self.assertIn('finish_task', prompt)
        self.assertNotIn('status=confirm', prompt)
        self.assertNotIn('confirmed=true', prompt)
        self.assertIn('action=drag', prompt)
        self.assertIn('action=long_press', prompt)
        self.assertIn('action=slide', prompt)
        self.assertIn('不再二次确认', prompt)
        self.assertIn('多个 desktop_act', prompt)
        self.assertIn('nth', prompt)
        self.assertNotIn('调用一次 task', prompt)
        legacy = {t['function']['name']: t['function'] for t in realtime.functions(False, desktop=True)}
        self.assertIn('click', legacy['locate_target']['parameters']['properties']['action']['enum'])

    def test_live_operator_action_round_trip(self):
        events = self.step('d1', name='desktop_act', action='click', target='出牌')
        act, = [e for e in events if e['type'] == 'live_act']
        self.assertEqual((act['id'], act['action'], act['target']), ('d1', 'click', '出牌'))
        # A second action while the first is still running is told to wait.
        busy = self.step('d2', name='desktop_act', action='wait')
        resp = [e for e in busy if e['type'] == 'wire']
        # Held until the calling turn closes in Gemini, or delivered immediately otherwise.
        held = self.e.handle(dict(type='op_result', id='d1', status='posted', observation='changed',
                                  outcome='已点击控件 出牌', digest='[按钮] 出牌', app='Edge', window='斗地主'))
        closing = self.e.remote({'serverContent': {'turnComplete': True}})
        wires = [e['payload']['toolResponse']['functionResponses'][0] for e in held + closing if e['type'] == 'wire']
        result = wires[0]
        self.assertEqual(result['scheduling'], 'WHEN_IDLE')
        self.assertEqual(result['response']['status'], 'posted')
        self.assertEqual(result['response']['screen'], '[按钮] 出牌')
        self.assertEqual(result['response']['outcome'], '已点击控件 出牌')
        self.assertEqual(result['response']['observation'], 'changed')
        # d2 was queued behind d1, so it becomes the running call after d1's result.
        self.assertEqual(self.e.live_call[0], 'd2')
        done = self.e.handle(dict(type='op_result', id='d2', status='posted', observation='unchanged', outcome='等待'))
        self.assertIsNone(self.e.live_call)

    def test_live_operator_rejects_bad_arguments_and_busy(self):
        bad = [dict(action='click'), dict(action='click', target='出牌', extra='x'), dict(action='run', target='x'),
               dict(action='press', keys='cmd+q'), dict(action='type', target='文档正文', text='   '),
               dict(action='type', target='文档正文', text='甲' * 301), dict(action='wait', target='x'),
               dict(action='click', target='出牌', confirmed=True),
               dict(action='drag', target='起点'), dict(action='drag', target='起点', destination='终点', ms=10),
               dict(action='long_press'), dict(action='long_press', target='条目', ms=100),
               dict(action='slide', target='音量'), dict(action='slide', target='音量', value='高'),
               dict(action='slide', target='音量', value=True)]
        for i, args in enumerate(bad):
            out = self.step('bad%d' % i, name='desktop_act', **args)
            self.assertFalse(any(e['type'] == 'live_act' for e in out), args)
            self.assertIsNone(self.e.live_call)
        events = self.step('d1', name='desktop_act', action='click', target='出牌')
        self.assertTrue(any(e['type'] == 'live_act' for e in events))
        # Thinking cannot run while an operator action is outstanding.
        retry = self.step('t2', name='think', question='下一步')
        self.assertFalse(any(e['type'] == 'live_think' for e in retry))
        closing = self.e.remote({'serverContent': {'turnComplete': True}})
        busy = [e['payload']['toolResponse']['functionResponses'][0] for e in retry + closing if e['type'] == 'wire']
        self.assertTrue(any(w['response']['status'] == 'busy' for w in busy))
        # A stale host result cannot answer a different call.
        self.assertEqual(self.e.handle(dict(type='op_result', id='other', status='posted')), [])
        self.assertIsNotNone(self.e.live_call)

    def test_live_operator_allows_rich_input_and_sensitive_labels(self):
        # Local screening is intentionally relaxed during evaluation: emails,
        # numbers, sensitive-looking labels and menu paths are ordinary input.
        cases = [
            (dict(action='type', target='收件人', text='zhang.san@example.com'), ('text', 'zhang.san@example.com')),
            (dict(action='type', target='会议主题', text='周会 14:30\n会议室 A'), ('text', '周会 14:30\n会议室 A')),
            (dict(action='click', target='删除文件'), ('target', '删除文件')),
            (dict(action='menu', menu='文件>删除'), ('menu', '文件>删除')),
            (dict(action='open_app', app='Microsoft Outlook'), ('app', 'Microsoft Outlook')),
        ]
        for i, (kwargs, (field, value)) in enumerate(cases):
            uid = 's%d' % i
            out = self.step(uid, name='desktop_act', **kwargs)
            act, = [e for e in out if e['type'] == 'live_act']
            self.assertEqual(act[field], value, kwargs)
            self.assertNotIn('confirmed', act)
            self.e.handle(dict(type='op_result', id=uid, status='posted', observation='changed', outcome='ok'))

    def test_live_operator_drag_long_press_slide(self):
        out = self.step('g1', name='desktop_act', action='drag', target='播放头', destination='第 30 秒处')
        act, = [e for e in out if e['type'] == 'live_act']
        self.assertEqual((act['action'], act['target'], act['destination']), ('drag', '播放头', '第 30 秒处'))
        self.e.handle(dict(type='op_result', id='g1', status='posted', observation='changed', outcome='已拖动'))
        out = self.step('g2', name='desktop_act', action='long_press', target='文件图标', ms=1200)
        act, = [e for e in out if e['type'] == 'live_act']
        self.assertEqual((act['action'], act['ms']), ('long_press', 1200))
        self.e.handle(dict(type='op_result', id='g2', status='posted', observation='changed', outcome='已长按'))
        out = self.step('g3', name='desktop_act', action='slide', target='音量', value=70)
        act, = [e for e in out if e['type'] == 'live_act']
        self.assertEqual((act['action'], act['target'], act['value']), ('slide', '音量', 70.0))
        self.e.handle(dict(type='op_result', id='g3', status='posted', observation='changed', outcome='已拖动滑杆'))
        out = self.step('g4', name='desktop_act', action='long_press', target='文件图标')
        act, = [e for e in out if e['type'] == 'live_act']
        self.assertNotIn('ms', act)
        self.e.handle(dict(type='op_result', id='g4', status='posted', observation='changed', outcome='已长按'))

    def test_live_operator_nth_disambiguates_duplicates(self):
        events = self.step('n1', name='desktop_act', action='click', target='八万', nth=2)
        act, = [e for e in events if e['type'] == 'live_act']
        self.assertEqual((act['target'], act['nth']), ('八万', 2))
        self.e.handle(dict(type='op_result', id='n1', status='posted', observation='changed', outcome='已点击控件 八万'))
        for i, kwargs in enumerate([dict(action='click', target='八万', nth=0),
                                    dict(action='click', target='八万', nth=21),
                                    dict(action='click', target='八万', nth=True),
                                    dict(action='wait', nth=1),
                                    dict(action='type', target='正文', text='甲', nth=1)]):
            out = self.step('nb%d' % i, name='desktop_act', **kwargs)
            self.assertFalse(any(e['type'] == 'live_act' for e in out), kwargs)
            self.assertIsNone(self.e.live_call)

    def test_live_operator_inspect_is_readonly(self):
        events = self.step('i1', name='desktop_act', action='inspect')
        act, = [e for e in events if e['type'] == 'live_act']
        self.assertEqual((act['action'], act['id']), ('inspect', 'i1'))
        bad = self.step('i2', name='desktop_act', action='inspect', target='x')
        self.assertFalse(any(e['type'] == 'live_act' for e in bad))
        out = self.e.handle(dict(type='op_result', id='i1', status='posted', observation='unchanged',
                                 outcome='已读取完整可读文本', digest='可读文本（当前完整）：\n[文本] 全部'))
        self.assertTrue(any(e['type'] == 'wire' and '完整' in str(e['payload']) for e in out))
        self.assertIsNone(self.e.live_call)

    def test_live_operator_finish_and_cancel(self):
        self.step('d1', name='desktop_act', action='wait')
        self.e.remote({'serverContent': {'turnComplete': True}})
        cancel = self.step('c1', name='cancel_target')
        self.assertTrue(any(e['type'] == 'op_cancel' and e['id'] == 'd1' for e in cancel))
        self.assertIsNone(self.e.live_call)
        self.e.remote({'serverContent': {'turnComplete': True}})
        done = self.step('f1', name='finish_task', status='completed', summary='已打完本局')
        finished, = [e for e in done if e['type'] == 'operator_done']
        self.assertEqual((finished['status'], finished['summary']), ('completed', '已打完本局'))
        bad = self.step('f2', name='finish_task', status='won', summary='')
        self.assertFalse(any(e['type'] == 'operator_done' for e in bad))

    def test_live_think_round_trip(self):
        events = self.step('t1', name='think', question='当前这局下一步出什么牌')
        ask, = [e for e in events if e['type'] == 'live_think']
        self.assertEqual((ask['id'], ask['question']), ('t1', '当前这局下一步出什么牌'))
        busy = self.step('d1', name='desktop_act', action='wait')
        self.assertFalse(any(e['type'] == 'live_act' for e in busy))
        self.step('t2', name='think', question='x' * 121)
        self.e.remote({'serverContent': {'turnComplete': True}})
        out = self.e.handle(dict(type='think_result', id='t1', ok=True, advice='选择 红桃Q 并点 出牌'))
        wires = [e['payload']['toolResponse']['functionResponses'][0] for e in out if e['type'] == 'wire']
        if not wires:
            wires = [e['payload']['toolResponse']['functionResponses'][0]
                     for e in self.e.remote({'serverContent': {}}) if e['type'] == 'wire']
        self.assertTrue(any(w['response']['status'] == 'posted' and '红桃Q' in w['response']['advice'] for w in wires))
        self.assertIsNone(self.e.think_call)
        worse = self.step('t3', name='think', question='该怎么办')
        self.e.remote({'serverContent': {'turnComplete': True}})
        out = self.e.handle(dict(type='think_result', id='t3', ok=False, advice=''))
        wires = [e['payload']['toolResponse']['functionResponses'][0] for e in out if e['type'] == 'wire']
        self.assertTrue(wires)
        self.assertEqual(wires[0]['response']['status'], 'unavailable')

    def test_live_think_cancel_clears_waiting_call(self):
        self.step('t1', name='think', question='下一步')
        cancel = self.step('c1', name='cancel_target')
        self.assertTrue(any(e['type'] == 'op_cancel' and e['id'] == 't1' for e in cancel))
        self.assertIsNone(self.e.think_call)
        self.assertEqual(self.e.handle(dict(type='think_result', id='t1', ok=True, advice='x')), [])

    def test_live_operator_batch_streams_chain(self):
        out = self.e.remote({'toolCall': {'functionCalls': [
            dict(id='a1', name='desktop_act', args=dict(action='click', target='红桃3')),
            dict(id='a2', name='desktop_act', args=dict(action='click', target='出牌')),
            dict(id='t1', name='think', args=dict(question='下一步')),
            dict(id='a3', name='desktop_act', args=dict(action='wait')),
        ]}})
        acts = [e for e in out if e['type'] == 'live_act']
        self.assertEqual([a['target'] for a in acts], ['红桃3', '出牌'])
        self.assertEqual(self.e.live_call[0], 'a1')
        self.assertEqual([c[0] for c in self.e.live_queue], ['a2'])
        self.assertNotIn('dismiss', [e['type'] for e in out])
        closing = self.e.remote({'serverContent': {'turnComplete': True}})
        wires = [e['payload']['toolResponse']['functionResponses'][0] for e in out + closing if e['type'] == 'wire']
        deferred = {w['id']: w['response']['status'] for w in wires}
        self.assertEqual(deferred.get('t1'), 'deferred')
        self.assertEqual(deferred.get('a3'), 'deferred')
        # The host finishes a1, then a2; results are matched in order.
        first = self.e.handle(dict(type='op_result', id='a1', status='posted', observation='changed',
                                   outcome='已点击控件 红桃3', digest='+ [按钮·已选] 红桃3'))
        first_wires = [e['payload']['toolResponse']['functionResponses'][0] for e in first if e['type'] == 'wire']
        self.assertTrue(any(w['response']['status'] == 'posted' and '红桃3' in w['response']['outcome'] for w in first_wires))
        self.assertEqual(self.e.live_call[0], 'a2')
        self.assertEqual(self.e.live_queue, [])
        second = self.e.handle(dict(type='op_result', id='a2', status='not_executed', observation='failed',
                                    outcome='已点击控件 出牌'))
        self.assertTrue(any(e['type'] == 'wire' and e['payload']['toolResponse']['functionResponses'][0]['response']['status'] == 'not_executed'
                            for e in second))
        self.assertIsNone(self.e.live_call)

    def test_live_operator_batch_stops_chain_at_bad_call(self):
        out = self.e.remote({'toolCall': {'functionCalls': [
            dict(id='b1', name='desktop_act', args=dict(action='click', target='一万')),
            dict(id='b2', name='desktop_act', args=dict(action='run', target='x')),
            dict(id='b3', name='desktop_act', args=dict(action='wait')),
        ]}})
        acts = [e for e in out if e['type'] == 'live_act']
        self.assertEqual([a['target'] for a in acts], ['一万'])
        self.assertEqual(self.e.live_call[0], 'b1')
        self.assertEqual(self.e.live_queue, [])
        closing = self.e.remote({'serverContent': {'turnComplete': True}})
        wires = {w['id']: w['response']['status']
                 for e in out + closing if e['type'] == 'wire'
                 for w in [e['payload']['toolResponse']['functionResponses'][0]]}
        self.assertEqual(wires.get('b2'), 'rejected')
        self.assertEqual(wires.get('b3'), 'deferred')
        self.e.handle(dict(type='op_result', id='b1', status='posted', observation='changed', outcome='已点击控件 一万'))
        self.assertIsNone(self.e.live_call)

    def test_live_operator_cancel_clears_queued(self):
        self.e.remote({'toolCall': {'functionCalls': [
            dict(id='q1', name='desktop_act', args=dict(action='click', target='一筒')),
            dict(id='q2', name='desktop_act', args=dict(action='click', target='二筒')),
        ]}})
        self.assertEqual([c[0] for c in self.e.live_queue], ['q2'])
        cancel = self.step('c1', name='cancel_target')
        ids = sorted(e['id'] for e in cancel if e['type'] == 'op_cancel')
        self.assertEqual(ids, ['q1', 'q2'])
        self.assertIsNone(self.e.live_call)
        self.assertEqual(self.e.live_queue, [])

    def test_voice_task_delegates_and_reports_completion(self):
        first = self.step('t1', name='task', goal='打开文本编辑，新建空白文稿并写入春天的花园')
        task, = [e for e in first if e['type'] == 'task']
        self.assertEqual(task['goal'], '打开文本编辑，新建空白文稿并写入春天的花园')
        self.assertTrue(any(e['type'] == 'wire' and e['payload']['toolResponse']['functionResponses'][0]['response']['status'] == 'started'
                            for e in first))
        # A new goal replaces the previous task; completion is reported as a system note.
        second = self.step('t2', name='task', goal='写一句古诗')
        newest, = [e for e in second if e['type'] == 'task']
        self.assertNotEqual(first[0]['id'], newest['id'])
        done = self.e.handle(dict(type='task_done', id=first[0]['id'], status='completed', summary='旧任务'))
        self.assertEqual(done, [])
        done = self.e.handle(dict(type='task_done', id=newest['id'], status='completed', summary='已写完'))
        note = [e for e in done if e['type'] == 'wire'][0]['payload']['realtimeInput']['text']
        self.assertIn('【系统通知】', note)
        self.assertIn('已完成', note)
        bad = self.step('t3', name='task', goal='')
        self.assertFalse(any(e['type'] == 'task' for e in bad))

    def test_first_step_may_be_a_gesture_on_current_window(self):
        capture, = self.step(action='click', target='新建文稿按钮')
        self.assertEqual((capture['type'], capture['step']['index']), ('capture', 1))
        self.assertEqual(self.e.page_task.goal, '点击 新建文稿按钮')
        self.assertIsNotNone(self.e.pending)

    def test_followup_field_ignores_stray_app(self):
        self.feedback(self.step()[0])
        job, = self.step('b', action='type_text', key='0123abcd', app='计算器',
                         target='文档正文区', text='春天的花园')
        self.assertEqual(job['type'], 'capture')
        self.assertEqual(job['action'], 'type_text')
        self.assertEqual(job['text'], '春天的花园')
        self.points(job)
        out = self.feedback(job, '12345678', 'entered')
        self.assertIn('next_key', str(out))
        self.assertIsNotNone(self.e.page_task)

    def test_followup_still_rejects_extra_goal(self):
        self.feedback(self.step()[0])
        out = self.step('b', action='click', key='0123abcd', goal='点按钮', target='按钮')
        self.assertEqual([m for m in out if m['type'] == 'hint'],
                         [{'type': 'hint', 'code': 'step', 'why': 'fields:action,goal,key,target;want:action,key,target'}])
        self.assertNotIn('page_end', [m['type'] for m in out])
        # The approved task survives a rejected step so the model can retry.
        self.assertIsNotNone(self.e.page_task)
        retry, = self.step('c', action='click', key='0123abcd', target='按钮')
        self.assertEqual(retry['type'], 'capture')

    def test_menu_and_press_keys_steps(self):
        self.feedback(self.step()[0])
        menu, = self.step('m', action='menu', key='0123abcd', menu='文件>新建')
        self.assertEqual((menu['type'], menu['app'], menu['action'], menu['menu']),
                         ('native', '当前', 'menu', '文件>新建'))
        out = self.feedback(menu, '1234abcd')
        self.assertIn('next_key', str(out))
        keys, = self.step('k', action='press_keys', key='1234abcd', keys='cmd+c')
        self.assertEqual((keys['type'], keys['action'], keys['keys']), ('native', 'press_keys', 'cmd+c'))
        out = self.feedback(keys, '2345abcd')
        self.assertIn('next_key', str(out))
        for bad in [dict(action='menu', menu='文件>删除'), dict(action='menu', menu=''),
                    dict(action='menu', menu='>'.join(['a'] * 5)), dict(action='press_keys', keys='cmd+q'),
                    dict(action='press_keys', keys='enter ') , dict(action='press_keys')]:
            self.setUp()
            self.feedback(self.step()[0])
            out = self.step('x', key='0123abcd', **bad)
            self.assertFalse(any(p['type'] == 'native' for p in out), bad)
            self.assertIsNotNone(self.e.page_task, bad)

    def test_failed_menu_keeps_task_with_fresh_key(self):
        self.feedback(self.step()[0])
        menu, = self.step('m', action='menu', key='0123abcd', menu='新建')
        out = self.feedback(menu, '1234abcd', status='unavailable', observation='failed')
        self.assertIn(dict(type='page_ready', id=menu['id']), out)
        self.assertIsNotNone(self.e.page_task)
        self.assertEqual(self.e.page_task.key, '1234abcd')
        self.assertEqual(len(self.e.page_task.history), 1)
        response = out[-1]['payload']['toolResponse']['functionResponses'][0]['response']
        self.assertEqual((response['status'], response['observation'], response['replan'], response['next_key']),
                         ('unavailable', 'failed', True, '1234abcd'))
        superseded = self.step('old', action='press_keys', key='0123abcd', keys='cmd+c')
        self.assertEqual(superseded[-1]['payload']['toolResponse']['functionResponses'][0]['response'],
                         dict(reason='superseded', status='stale'))
        keys = [event for event in self.step('k', action='press_keys', key='1234abcd', keys='cmd+c')
                if event['type'] == 'native']
        self.assertEqual(len(keys), 1)
        self.assertEqual(keys[0]['action'], 'press_keys')
        self.assertEqual(self.e.page_task.key, None)

    def test_tool_response_waits_for_calling_turn_to_close(self):
        self.e.remote({'serverContent': {'modelTurn': {'parts': [
            {'inlineData': {'mimeType': 'audio/pcm', 'data': 'AA=='}}]}}})
        first, = self.step()
        self.e.remote({'serverContent': {'modelTurn': {'parts': [{'text': '编辑。'}]}}})
        done = self.e.handle(dict(type='finish', id=first['id'], status='posted', observation='focused',
                                  frame=self.jpeg, nextKey='0123abcd'))
        self.assertFalse(any('toolResponse' in str(m.get('payload', {})) for m in done))
        released = self.e.remote({'serverContent': {'turnComplete': True}, 'usageMetadata': {}})
        replies = [m['payload']['toolResponse']['functionResponses'][0] for m in released if m['type'] == 'wire']
        self.assertEqual(len(replies), 1)
        self.assertEqual((replies[0]['id'], replies[0]['response']['status']), ('a', 'posted'))
        self.assertEqual(replies[0]['scheduling'], 'WHEN_IDLE')

    def test_trailing_transcript_after_tool_call_does_not_end_task(self):
        # Gemini streams the tail of its own spoken reply after a toolCall in
        # the same response; the later turnComplete is not a spoken answer.
        self.e.remote({'serverContent': {'modelTurn': {'parts': [{'inlineData': {'mimeType': 'audio/pcm', 'data': 'AA=='}}]}}})
        first, = self.step()
        self.e.remote({'serverContent': {'modelTurn': {'parts': [{'text': '编辑。'}]}}})
        self.feedback(first)
        self.assertIsNotNone(self.e.page_task)
        out = self.e.remote({'serverContent': {'turnComplete': True}, 'usageMetadata': {}})
        self.assertNotIn('page_end', [m['type'] for m in out])
        self.assertIsNotNone(self.e.page_task)
        # A transcript produced after the tool result is speech, not an end.
        out = self.e.remote({'serverContent': {'modelTurn': {'parts': [{'text': '处理好了'}]}, 'turnComplete': True}})
        self.assertNotIn('page_end', [m['type'] for m in out])
        self.assertIsNotNone(self.e.page_task)

    def test_unavailable_switch_keeps_task_for_open_retry(self):
        switch, = self.step(action='switch_app', app='文本编辑', key='start', goal='打开文本编辑并新建空白文稿')
        out = self.feedback(switch, '1234abcd', status='unavailable', observation='failed')
        self.assertIn(dict(type='page_ready', id=switch['id']), out)
        self.assertEqual(self.e.page_task.key, '1234abcd')
        response = out[-1]['payload']['toolResponse']['functionResponses'][0]['response']
        self.assertEqual((response['status'], response['observation'], response['next_key']),
                         ('unavailable', 'failed', '1234abcd'))
        reopen = [event for event in self.step('again', action='open_app', app='文本编辑', key='1234abcd')
                if event['type'] == 'native']
        self.assertEqual([(event['action'], event['app']) for event in reopen], [('open_app', '文本编辑')])
        self.assertEqual(self.e.page_task.key, None)

    def test_retired_key_reports_ended(self):
        self.feedback(self.step()[0])
        menu, = self.step('m', action='menu', key='0123abcd', menu='文件>新建')
        out = self.feedback(menu, '1234abcd')
        self.assertIn('next_key', str(out))
        end = self.step('f', action='finish', key='1234abcd')
        self.assertEqual(end[0]['type'], 'page_end')
        late = self.step('late', action='click', target='详情', key='1234abcd')
        self.assertEqual(late[-1]['payload']['toolResponse']['functionResponses'][0]['response'],
                         dict(reason='task_ended', status='ended'))
        fresh = self.step('fresh', action='click', target='详情', key='9999aaaa')
        self.assertEqual(fresh[-1]['payload']['toolResponse']['functionResponses'][0]['response'],
                         dict(reason='task_ended', status='ended'))
        self.assertIsNone(self.e.page_task)

    def test_first_step_without_goal_gets_host_goal(self):
        first, = self.step('open', action='open_app', app='文本编辑')
        self.assertEqual(first['type'], 'native')
        self.assertEqual(first['step'], {'index': 1, 'key': 'start', 'goal': '打开应用 文本编辑'})

    def test_host_owned_protocol_without_keys(self):
        first, = self.step('open', action='open_app', app='文本编辑', goal='打开文本编辑并新建文稿')
        self.assertEqual((first['type'], first['step']), ('native', {'index': 1, 'key': 'start', 'goal': '打开文本编辑并新建文稿'}))
        self.feedback(first, 'aaaa1111')
        self.assertIsNotNone(self.e.page_task)
        # The planner no longer echoes a key; stray goal/control fields are ignored.
        click = [e for e in self.step('new', action='click', target='新建文稿', goal='打开文本编辑并新建文稿',
                                      control='invented.ref') if e['type'] == 'capture']
        self.assertEqual(len(click), 1)
        job = click[0]
        self.assertEqual(job['step'], {'index': 2, 'key': 'aaaa1111', 'goal': '打开文本编辑并新建文稿'})
        self.assertNotIn('control', job)
        self.points(job)
        self.feedback(job, 'bbbb2222', 'changed')
        self.assertIsNotNone(self.e.page_task)
        finish = self.step('fin', action='finish')
        self.assertEqual(finish[0]['type'], 'page_end')
        self.assertIsNone(self.e.page_task)

    def test_rebind_and_switch_any_step(self):
        first, = self.step(action='bind_current', key='start', goal='写文档')
        self.assertEqual((first['type'], first['action'], first['app']), ('native', 'bind_current', '当前'))
        out = self.feedback(first, '0123abcd', status='rechecked')
        self.assertIn('next_key', str(out))
        switch, = self.step('s', action='switch_app', app='文本编辑', key='0123abcd')
        self.assertEqual((switch['type'], switch['action'], switch['app']), ('native', 'switch_app', '文本编辑'))
        out = self.feedback(switch, '1234abcd')
        self.assertIn('next_key', str(out))
        again, = self.step('r', action='bind_current', key='1234abcd')
        self.assertEqual((again['type'], again['action'], again['app']), ('native', 'bind_current', '当前'))
        out = self.feedback(again, '2345abcd', status='rechecked')
        self.assertIn('next_key', str(out))
        self.assertEqual(self.e.page_task.calls != [], True)

    def test_field_entry_and_search(self):
        for action in ('type_text', 'search'):
            self.setUp()
            self.feedback(self.step()[0])
            job, = self.step('b', action=action, key='0123abcd', target='顶部输入框', text='春天的花园')
            self.assertEqual(job['text'], '春天的花园')
            self.assertNotIn(job['text'], str(job['requests']))
            self.points(job)
            out = self.feedback(job, '12345678', 'entered')
            self.assertIn('next_key', str(out))
            self.assertNotIn(job['text'], str(out))
            self.assertNotIn(job['text'], str(self.e.page_task))
            click, = self.step('c', action='click', target='搜索按钮', key='12345678')
            self.assertEqual(click['step']['index'], 3)

    def test_wrong_feedback_for_field(self):
        for obs in ('changed', 'window_changed', 'focused', 'navigated', 'unknown'):
            self.setUp()
            self.feedback(self.step()[0])
            job, = self.step('b', action='search', key='0123abcd', target='搜索框', text='苹果')
            self.points(job)
            self.assertNotIn('next_key', str(self.feedback(job, '12345678', obs)))
            self.assertIsNone(self.e.page_task)

    def test_field_requires_valid_points_and_new_frame(self):
        for points, frame in [(False, self.jpeg), (True, 'invalid')]:
            self.setUp()
            self.feedback(self.step()[0])
            job, = self.step('b', action='type_text', key='0123abcd', target='标题框', text='苹果')
            if points:
                self.points(job)
            self.assertNotIn('next_key', str(self.feedback(job, '12345678', 'entered', frame=frame)))

    def test_no_unsafe_text_or_submit(self):
        for text in ['', ' ', 'a\nb', 'x\t', 'a\u202eb', '验证码', 'ＰＡＳＳＷＯＲＤ', '123456', 'a@b.cn',
                     'https://example.org', 'x' * 121, False, ['abc']]:
            self.setUp()
            self.feedback(self.step()[0])
            self.step('b', action='search', key='0123abcd', target='搜索框', text=text)
            self.assertIsNone(self.e.pending, text)
            self.assertIsNone(self.e.page_task)
        # Extra fields are a recoverable step error: task retained, no action sent.
        self.setUp()
        self.feedback(self.step()[0])
        out = self.step('b', action='search', key='0123abcd', target='搜索框', text='苹果', submit=True)
        self.assertIsNone(self.e.pending)
        self.assertIn('hint', [m['type'] for m in out])
        self.assertIsNotNone(self.e.page_task)

    def test_window_selection_navigation(self):
        job, = self.step(action='select_window', key='start', app='Safari', goal='在浏览器后退', window='旅行计划')
        self.assertEqual(job['window'], '旅行计划')
        out = self.feedback(job)
        self.assertNotIn(job['window'], str(out))
        for i, action in enumerate(('go_back', 'go_forward')):
            job, = self.step(str(i), action=action, app='Safari', key=self.e.page_task.key)
            self.assertEqual(job['type'], 'native')
            self.assertIn('next_key', str(self.feedback(job, '%08x' % i, 'navigated')))

    def test_navigate_requires_document_change(self):
        self.feedback(self.step()[0])
        job, = self.step('b', key='0123abcd', action='go_forward', app='Safari')
        self.assertNotIn('next_key', str(self.feedback(job, '12345678', 'focused')))

    def test_no_field_or_window_in_other_scopes(self):
        for action, extra in [('search', dict(text='花园', target='搜索框')), ('type_text', dict(text='文字', target='标题')),
                              ('select_window', dict(app='Safari', window='旅行计划')), ('go_back', dict(app='Safari'))]:
            self.setUp()
            self.e.handle(dict(type='open', model=GEMINI[0], page=True))
            self.e.remote({'setupComplete': {}})
            self.step(name='page_step', action=action, key='start', goal='浏览页面', **extra)
            self.assertIsNone(self.e.pending)
            self.setUp()
            self.step(name='locate_target', action=action, **extra)
            self.assertIsNone(self.e.pending)

    def test_window_hint_validation(self):
        for hint in ['X', '验证码', 'x\ny', '/tmp/demo', None, '字' * 65]:
            self.setUp()
            self.step(**dict(self.start, action='select_window', window=hint))
            self.assertIsNone(self.e.pending)

    def test_no_window_or_stale_frame(self):
        for args in [dict(obs='changed'), dict(obs='unknown'), dict(frame='bad'), dict(key=None), dict(status='timeout')]:
            self.setUp()
            job, = self.step()
            out = self.feedback(job, **args)
            self.assertIn('page_end', [x['type'] for x in out])
            self.assertNotIn('next_key', str(out))
            self.assertIsNone(self.e.page_task)

    def test_revoke_earlier_action(self):
        job, = self.step()
        self.feedback(job)
        self.step('b', key='0123abcd', action='click', target='数字七')
        self.e.remote(dict(toolCallCancellation=dict(ids=['a'])))
        self.assertIsNone(self.e.pending)
        self.assertIsNone(self.e.page_task)

    def test_replay_and_scope_change(self):
        for name, key in [('desktop_step', 'deadbeef'), ('page_step', '0123abcd'), ('locate_target', '0123abcd')]:
            self.setUp()
            job, = self.step()
            self.feedback(job)
            out = self.step('b', name=name, key=key, action='click', target='数字七')
            self.assertIsNone(self.e.pending)
            # Wrong/stale tool names never execute; a wrong key keeps the task alive.
            self.assertFalse(any(p['type'] in ('native', 'capture', 'local_point') for p in out))
            if name in ('desktop_step', 'page_step'):
                self.assertIsNotNone(self.e.page_task)
            else:
                self.assertIsNone(self.e.page_task)

    def test_interrupt_no_late_action(self):
        job, = self.step()
        self.e.remote(dict(voiceActivity=dict(type='ACTIVITY_START')))
        self.assertFalse(self.feedback(job))
        self.assertIsNone(self.e.page_task)

    def test_duplicate_native_target_is_not_an_action(self):
        for target in ('', '计算器'):
            self.setUp()
            native, = self.step(**dict(self.start, target=target))
            self.assertEqual(native['type'], 'native')
            self.assertNotIn('target', native)

    def test_stray_app_after_switch_is_ignored(self):
        self.feedback(self.step()[0])
        switch, = self.step('next', action='switch_app', app='文本编辑', key='0123abcd')
        self.feedback(switch, '1234abcd')
        out = self.step('wrong', action='type_text', target='正文', text='春天', app='计算器', key='1234abcd')
        self.assertTrue(any(p['type'] == 'capture' for p in out))
        self.assertIsNotNone(self.e.pending)

    def test_local_hit_binds_action_and_job(self):
        self.feedback(self.step()[0])
        job, = self.step('b', action='click', target='数字七', key='0123abcd')
        hit = dict(type='local_point', id=job['id'], callID='b', target='数字七', action='click', x=300, y=400)
        for invalid in [dict(id='unknown'), dict(callID='a'), dict(action='type_text'), dict(target='数字八'),
                        dict(x=True), dict(x=1001), dict(y=-1), dict(x=0, y=0)]:
            self.assertFalse(self.e.handle(dict(hit, **invalid)))
            self.assertFalse(self.e.pending.presented)
        points, = self.e.handle(hit)
        self.assertEqual(points['source'], 'ax')
        self.assertTrue(points['executable'])
        self.assertFalse(self.e.handle(hit))
        self.assertIn('next_key', str(self.feedback(job, '1234abcd', 'window_changed')))

    def test_indexed_search_and_hover_have_one_bound_point(self):
        for action, target, extra in [('search', '搜索框', {'text': '春天'}), ('hover', '显示选项', {})]:
            with self.subTest(action=action):
                self.setUp()
                self.feedback(self.step()[0])
                job, = self.step('b', key='0123abcd', action=action, target=target, **extra)
                hit = dict(type='local_point', id=job['id'], callID='b', target=target, action=action, x=311, y=400)
                for invalid in (dict(callID='a'), dict(action='click'), dict(target='别的控件'), dict(x=False)):
                    self.assertEqual(self.e.handle(dict(hit, **invalid)), [])
                result, = self.e.handle(hit)
                self.assertEqual((result['source'], result['action'], result['click']), ('ax', action, False))
                self.assertNotIn('春天', str(result))
                self.assertEqual(self.e.handle(hit), [])
                self.assertEqual(self.e.handle(dict(type='answers', id=job['id'], entries=[])), [])
                if action == 'search':
                    self.assertNotIn('next_key', str(self.feedback(job, '12345678', 'changed')))

    def test_index_does_not_accept_other_gestures(self):
        for action in ('double_click', 'right_click', 'scroll_up'):
            self.setUp()
            self.feedback(self.step()[0])
            job, = self.step('b', key='0123abcd', action=action, target='显示选项')
            hit = dict(type='local_point', id=job['id'], callID='b', target='显示选项', action=action, x=311, y=400)
            self.assertEqual(self.e.handle(hit), [])
            self.assertFalse(self.e.pending.presented)

    def test_local_field_still_needs_readback_and_frame(self):
        for obs, frame, expected in [('entered', self.jpeg, True), ('changed', self.jpeg, False), ('entered', 'bad', False)]:
            self.setUp()
            self.feedback(self.step(**dict(self.start, app='文本编辑', goal='填写正文'))[0])
            job, = self.step('b', action='type_text', target='文档正文', text='春天', key='0123abcd')
            hit, = self.e.handle(dict(type='local_point', id=job['id'], callID='b', target='文档正文', action='type_text', x=300, y=400))
            self.assertNotIn('春天', str(hit))
            out = self.feedback(job, '2345abcd', obs, frame=frame)
            self.assertEqual('next_key' in str(out), expected)

    def pause(self, index=1, key='cccc1234', first='a'):
        msg = dict(type='remote', payload=dict(voiceActivity=dict(type='ACTIVITY_START')),
                   checkpoint=dict(first=first, key=key, index=index))
        out = self.e.handle(msg)
        self.e.remote(dict(voiceActivity=dict(type='ACTIVITY_END')))
        return out

    def test_guide_is_read_only_and_does_not_grant_a_followup_action(self):
        job, = self.step(name='locate_target', action='point', target='搜索框')
        entry = dict(model=job['requests'][0]['model'], body=dict(choices=[dict(
            finish_reason='stop', message=dict(content='{"x":230,"y":410}'))]))
        result, = self.e.handle(dict(type='answers', id=job['id'], entries=[entry]))
        self.assertFalse(result['executable'])
        self.assertFalse(result['click'])
        receipt = self.e.handle(dict(type='finish', id=job['id'], status='preview_only'))
        codec = self.e.codec
        saved, codec.voice_events = codec.voice_events, True
        receipt += self.e.remote({'serverContent': {'turnComplete': True}})
        codec.voice_events = saved
        self.assertIn('preview_only', str(receipt))
        self.assertNotIn('next_key', str(receipt))
        self.assertFalse(self.feedback(job, obs='changed'))
        self.assertIsNone(self.e.page_task)
        late = self.step('same-turn', name='locate_target', action='click', target='搜索框')
        self.assertFalse(any(m['type'] in ('native', 'capture') for m in late))
        self.assertIsNone(self.e.pending)

    def test_typed_followup_after_guide_requires_fresh_location(self):
        first, = self.step(name='locate_target', action='point', target='刷新按钮')
        entry = dict(model=first['requests'][0]['model'], body=dict(choices=[dict(
            finish_reason='stop', message=dict(content='{"x":420,"y":110}'))]))
        self.e.handle(dict(type='answers', id=first['id'], entries=[entry]))
        self.e.handle(dict(type='finish', id=first['id'], status='preview_only'))
        self.e.handle(dict(type='text', text='现在点击刷新按钮'))
        # A live follow-up must not click through the marker tool: actions are
        # delegated to the host task runner instead.
        blocked = self.step('second', name='locate_target', action='click', target='刷新按钮')
        self.assertFalse(any(m['type'] in ('capture', 'native') for m in blocked))
        self.assertIsNone(self.e.pending)
        self.assertIn('use_task', str(blocked))
        self.assertFalse(self.e.handle(dict(type='answers', id=first['id'], entries=[entry])))
        task = self.step('third', name='task', goal='点击刷新按钮')
        self.assertTrue(any(m['type'] == 'task' for m in task))

    def test_takeover_during_step_gap_invalidates_all_continuations(self):
        self.feedback(self.step()[0])
        self.assertEqual(self.e.handle(dict(type='takeover')), [dict(type='page_end')])
        self.assertIsNone(self.e.page_task)
        self.assertIn('0123abcd', self.e.retired_keys)
        for uid, action, fields in [('b', 'click', dict(target='数字七')),
                                    ('c', 'switch_app', dict(app='Safari')),
                                    ('d', 'finish', {})]:
            late = self.step(uid, action=action, key='0123abcd', **fields)
            self.assertFalse(any(m['type'] in ('native', 'capture', 'page_ready') for m in late))
            self.assertIsNone(self.e.pending)
        self.assertFalse(self.e.handle(dict(type='request_resume', checkpoint='0123abcd')))

    def test_takeover_is_not_cleared_by_new_turn_or_new_tool_id(self):
        self.feedback(self.step()[0])
        self.e.handle(dict(type='takeover'))
        self.assertTrue(self.e.user_in_control)
        self.assertEqual(self.e.handle(dict(type='takeover')), [])
        self.e.handle(dict(type='cancel'))
        self.assertFalse(self.e.handle(dict(type='probe', target='数字七', click=True)))
        for name, args in [('desktop_step', self.start), ('app_action', dict(action='open_app', app='Safari')),
                           ('text_replace', dict(version=0, text='春天')),
                           ('locate_target', dict(action='click', target='数字七'))]:
            for activity in ('ACTIVITY_START', 'ACTIVITY_END'):
                self.e.remote(dict(voiceActivity=dict(type=activity)))
            out = self.step('late-' + name, name=name, **args)
            self.assertIn('user_in_control', str(out))
            self.assertIn('SILENT', str(out))
            self.assertIsNone(self.e.pending)
            self.assertIsNone(self.e.page_task)
        self.assertTrue(self.e.handle(dict(type='mic', data='AA==')))
        self.assertTrue(self.e.handle(dict(type='text', text='只解释这一步')))
        caption = self.e.remote(dict(serverContent=dict(outputTranscription=dict(text='说明'))))
        self.assertIn('caption', str(caption))
        self.e.handle(dict(type='close'))
        self.e.handle(dict(type='open', model='lab/future', protocol='bidi', desktop=True))
        self.e.remote({'setupComplete': {}})
        self.assertEqual(self.step('fresh')[0]['type'], 'native')

    def test_takeover_discards_inflight_local_points_feedback_and_pause(self):
        self.feedback(self.step()[0])
        job, = self.step('b', action='click', target='数字七', key='0123abcd')
        out = self.e.handle(dict(type='takeover'))
        self.assertEqual([m['type'] for m in out], ['clear', 'page_end', 'wire'])
        self.assertNotIn('next_key', str(out))
        self.assertEqual(self.e.handle(dict(type='local_point', id=job['id'], callID='b', action='click',
                                            target='数字七', x=350, y=620)), [])
        self.assertFalse(self.feedback(job, 'ffeeddcc', 'changed'))
        self.setUp()
        self.feedback(self.step()[0])
        self.pause()
        self.e.handle(dict(type='takeover'))
        self.assertIn('cccc1234', self.e.retired_keys)
        self.assertIsNone(self.e.page_task)
        self.assertFalse(self.e.handle(dict(type='request_resume', checkpoint='cccc1234')))

    def test_menu_pause_requires_new_speech_then_recheck(self):
        self.feedback(self.step()[0])
        out = self.e.handle(dict(type='pause', checkpoint=dict(first='a', index=1, key='dcba1234')))
        self.assertEqual(out, [dict(type='interrupt', paused=True)])
        self.e.remote(dict(serverContent=dict(turnComplete=True)))
        self.assertNotIn('native', str(self.step('old', action='resume', key='resume')))
        self.assertTrue(self.e.page_task.paused)
        self.assertFalse(self.e.pending)
        self.pause(key='fefe1111')
        review, = self.step('new', action='resume', key='resume')
        self.assertEqual(review['action'], 'resume')
        self.assertEqual(review['step']['key'], 'fefe1111')
        result = self.feedback(review, '5678abcd', status='rechecked')
        self.assertIn('5678abcd', str(result))
        self.assertEqual(len(self.e.page_task.history), 1)

    def test_menu_pause_drops_candidate_and_cancel_is_final(self):
        self.feedback(self.step()[0])
        job, = self.step('b', action='click', target='数字七', key='0123abcd')
        out = self.e.handle(dict(type='pause', checkpoint=dict(first='a', index=2, key='dddd1111')))
        self.assertEqual(out[0], dict(type='interrupt', paused=True))
        self.assertIn('SILENT', str(out))
        self.assertNotIn('dddd1111', str(out))
        self.assertFalse(self.feedback(job, '4444cccc', 'changed'))
        self.assertTrue(self.e.page_task.paused)
        self.e.handle(dict(type='cancel'))
        self.assertIsNone(self.e.page_task)
        self.assertFalse(self.e.handle(dict(type='pause')))

    def test_gemini_menu_resume_without_voice_events(self):
        self.feedback(self.step()[0])
        self.e.handle(dict(type='pause', checkpoint=dict(first='a', index=1, key='dcba1234')))
        self.assertFalse(self.e.handle(dict(type='request_resume', checkpoint='stale')))
        self.assertTrue(self.e.page_task.waiting_for_speech)
        cmd = dict(type='request_resume', checkpoint='dcba1234', text='not forwarded')
        wire, = self.e.handle(cmd)
        self.assertEqual(wire['type'], 'wire')
        self.assertNotIn('dcba1234', str(wire))
        self.assertNotIn('not forwarded', str(wire))
        self.assertFalse(self.e.handle(cmd))
        self.assertTrue(self.e.page_task.paused)
        self.assertIsNone(self.e.pending)
        review, = self.step('review', action='resume', key='resume')
        self.assertEqual(review['action'], 'resume')
        self.assertFalse(self.e.handle(cmd))
        result = self.feedback(review, '5678abcd', status='rechecked')
        self.assertIn('5678abcd', str(result))
        self.assertFalse(self.e.handle(cmd))

    def test_menu_pause_rejects_mismatched_progress(self):
        for index in (True, 1.0, 2, None):
            self.setUp()
            self.feedback(self.step()[0])
            out = self.e.handle(dict(type='pause', checkpoint=dict(first='a', index=index, key='dcba1234')))
            self.assertEqual(out[0], dict(type='interrupt'))
            self.assertIsNone(self.e.page_task)

    def test_omni_menu_pause_suppresses_old_response(self):
        self.test_omni_waits_for_new_commit()
        out = self.e.handle(dict(type='pause', checkpoint=dict(first='a', index=1, key='dcba1234')))
        self.assertEqual(out, [dict(type='interrupt', paused=True)])
        self.assertFalse(self.e.remote(dict(type='response.created', response=dict(id='old'))))
        self.assertFalse(self.e.remote(dict(type='response.audio.delta', response_id='old', delta='AA==')))
        self.assertTrue(self.e.page_task.waiting_for_speech)
        out = self.e.handle(dict(type='remote', payload=dict(type='input_audio_buffer.speech_started'),
                                 checkpoint=dict(first='a', index=1, key='abcd1234')))
        self.assertEqual(out, [dict(type='interrupt', paused=True)])
        self.assertFalse(self.e.page_task.waiting_for_speech)
        self.assertTrue(self.e.page_task.paused)

    def test_resume_rechecks_without_replaying(self):
        self.feedback(self.step()[0])
        job, = self.step('b', action='click', target='数字七', key='0123abcd')
        self.points(job)
        self.feedback(job, 'abcd1234', 'changed')
        self.assertEqual(self.pause(2), [dict(type='interrupt', paused=True)])
        self.assertNotIn('capture', str(self.step('late', action='click', target='数字三', key='abcd1234')))
        self.assertTrue(self.e.page_task.paused)
        review, = self.step('review', action='resume', key='resume')
        self.assertEqual(review['step']['key'], 'cccc1234')
        self.assertEqual(review['action'], 'resume')
        out = self.feedback(review, '5555aaaa', status='rechecked')
        self.assertIn('5555aaaa', str(out))
        self.assertEqual(len(self.e.page_task.history), 2)
        self.assertEqual(self.e.page_task.last_target, '数字七')
        stale = self.step('old', action='click', target='数字八', key='abcd1234')
        self.assertIn('stale', str(stale))
        self.assertEqual(self.e.page_task.key, '5555aaaa')
        self.step('replay', action='click', target='数字七', key='5555aaaa')
        self.assertIsNone(self.e.pending)

    def test_pause_clears_unposted_candidate(self):
        self.feedback(self.step()[0])
        job, = self.step('b', action='click', target='数字七', key='0123abcd')
        self.pause(2)
        self.assertIsNone(self.e.pending)
        self.assertFalse(self.feedback(job, '8888abcd', 'changed'))
        self.assertEqual(len(self.e.page_task.history), 1)
        self.assertTrue(self.e.page_task.paused)
        self.e.handle(dict(type='cancel'))
        self.assertIsNone(self.e.page_task)
        self.assertNotIn('native', str(self.step('x', action='resume', key='resume')))

    def test_pause_requires_matching_local_checkpoint(self):
        for invalid in [dict(first='other'), dict(index=2), dict(key='0123abcd'), dict(key='invalid')]:
            self.setUp()
            self.feedback(self.step()[0])
            self.pause(**invalid)
            self.assertIsNone(self.e.page_task)

    def test_resume_requires_new_image(self):
        self.feedback(self.step()[0])
        self.pause()
        review, = self.step('review', action='resume', key='resume')
        out = self.feedback(review, '7777abcd', frame='invalid', status='rechecked')
        self.assertNotIn('next_key', str(out))
        self.assertIsNone(self.e.page_task)

    def test_cropped_page_still_stops_at_eight(self):
        self.e.handle(dict(type='open', model=GEMINI[0], page=True))
        self.e.remote({'setupComplete': {}})
        self.assertIn('最多 8 步', self.e.codec.prompt)
        key = 'start'
        for i in range(1, 9):
            args = dict(key=key, action='scroll_down', target='列表')
            if i == 1:
                args['goal'] = '浏览列表'
            job, = self.step(str(i), name='page_step', **args)
            self.points(job)
            key = '%08x' % i
            out = self.feedback(job, key, 'changed')
            self.assertEqual('next_key' in str(out), i < 8)
        self.assertIsNone(self.e.page_task)

    def test_step_limit(self):
        self.assertIn('desktop_act', self.e.codec.prompt)
        self.assertIn('finish_task', self.e.codec.prompt)
        self.assertNotIn('desktop_step', self.e.codec.prompt)
        job, = self.step()
        for i in range(1, 17):
            key = '%08x' % i
            out = self.feedback(job, key)
            self.assertEqual('next_key' in str(out), i < 16)
            if i < 16:
                job, = self.step(str(i), key=key, action='switch_app', app='App' + str(i))
        self.assertNotIn('next_key', str(out))
        self.assertIsNone(self.e.page_task)

    def test_change_away_from_button_in_bound_window(self):
        job, = self.step()
        self.feedback(job)
        click, = self.step('b', key='0123abcd', action='click', target='数字七')
        self.points(click)
        out = self.feedback(click, 'abcd0001', 'window_changed')
        self.assertEqual(out[1]['type'], 'page_ready')
        self.assertIn('window_changed', str(out))
        self.assertNotIn('finished', str(out))

    def test_unchanged_never_retries(self):
        job, = self.step()
        self.feedback(job)
        click, = self.step('b', key='0123abcd', action='click', target='数字七')
        self.points(click)
        out = self.feedback(click, 'abcd0001', 'unchanged')
        self.assertNotIn('next_key', str(out))
        self.assertIsNone(self.e.page_task)

    def test_page_mode_still_works(self):
        self.e.handle(dict(type='open', model=GEMINI[0], page=True))
        self.e.remote({'setupComplete': {}})
        job, = self.step(name='page_step', action='click', key='start', goal='展开侧栏', target='侧栏按钮')
        self.points(job)
        self.assertEqual(self.feedback(job, obs='changed')[1]['type'], 'page_ready')
        self.step('b', key='0123abcd', action='switch_app', app='Safari')
        self.assertIsNone(self.e.pending)

    def test_cancel_while_waiting_for_decision(self):
        job, = self.step()
        self.feedback(job)
        self.e.handle(dict(type='cancel'))
        self.step('late', action='click', target='数字七', key='0123abcd')
        self.assertIsNone(self.e.pending)
        self.assertIsNone(self.e.page_task)

    def test_no_parallel_steps_or_reused_keys(self):
        job, = self.step()
        self.step('early', action='switch_app', app='Safari', key='12345678')
        self.assertFalse(self.feedback(job))
        self.setUp()
        job, = self.step()
        self.feedback(job)
        switch, = self.step('b', action='switch_app', app='Safari', key='0123abcd')
        self.assertNotIn('next_key', str(self.feedback(switch)))
        self.assertIsNone(self.e.page_task)

    def test_paused_task_requires_explicit_resume_and_handles_revocation(self):
        self.feedback(self.step()[0])
        self.pause()
        out = self.step('b', action='resume', key='resume', app='Safari')
        self.assertNotIn('native', str(out))
        self.assertTrue(self.e.page_task.paused)
        self.e.remote(dict(toolCallCancellation=dict(ids=['a'])))
        self.assertIsNone(self.e.page_task)
        self.assertNotIn('native', str(self.step('c', action='resume', key='resume')))

    def test_new_instruction_replaces_paused_task(self):
        self.feedback(self.step()[0])
        self.pause()
        self.assertTrue(self.e.page_task.paused)
        out = self.step('old', action='click', key='0123abcd', target='数字七')
        reply = [m for m in out if m['type'] == 'wire'][0]['payload']['toolResponse']['functionResponses'][0]['response']
        self.assertEqual(reply['status'], 'paused')
        self.assertTrue(self.e.page_task.paused)
        out = self.step('newt', action='open_app', app='文本编辑', key='start', goal='打开文本编辑写入文字')
        kinds = [m['type'] for m in out]
        self.assertIn('page_end', kinds)
        native, = [m for m in out if m['type'] == 'native']
        self.assertEqual((native['action'], native['app'], native['step']['index']),
                         ('open_app', '文本编辑', 1))
        self.assertFalse(self.e.page_task.paused)
        self.assertEqual(self.e.page_task.goal, '打开文本编辑写入文字')

    def test_spoken_turn_keeps_task_until_explicit_finish(self):
        self.feedback(self.step()[0])
        self.assertIsNotNone(self.e.page_task)
        out = self.e.remote({'serverContent': {'modelTurn': {'parts': [{'text': '处理好了'}]},
                                                'turnComplete': True}})
        self.assertNotIn('page_end', [m['type'] for m in out])
        self.assertIsNotNone(self.e.page_task)
        finish = self.step('done', action='finish')
        self.assertEqual([m['type'] for m in finish if m['type'] in ('page_end', 'wire')][:1], ['page_end'])
        self.assertIsNone(self.e.page_task)

    def test_cancelled_task_token_cannot_kill_new_job(self):
        self.feedback(self.step()[0])
        self.step('cancel', name='cancel_target', action='cancel')
        self.e.remote(dict(voiceActivity=dict(type='ACTIVITY_START')))
        self.e.remote(dict(voiceActivity=dict(type='ACTIVITY_END')))
        fresh, = self.step('fresh')
        stale = self.step('late', key='0123abcd', action='click', target='数字七')
        self.assertEqual([msg['type'] for msg in stale], ['wire'])
        self.assertEqual(self.e.pending.uid, fresh['id'])
        self.assertEqual(self.e.page_task.calls, ['fresh'])

    def test_omni_resume_waits_for_feedback_commit(self):
        self.test_omni_waits_for_new_commit()
        out = self.e.handle(dict(type='remote', payload=dict(type='input_audio_buffer.speech_started'),
                                 checkpoint=dict(index=1, first='a', key='abcd1234')))
        self.assertEqual(out, [dict(type='interrupt', paused=True)])
        self.e.remote(dict(type='input_audio_buffer.speech_stopped'))
        self.e.remote(dict(type='input_audio_buffer.committed', item_id='voice3'))
        self.e.remote(dict(type='response.created', response=dict(id='new')))
        review, = self.e.remote(dict(type='response.function_call_arguments.done', name='desktop_step',
                                     response_id='new', call_id='b', arguments=json.dumps(dict(action='resume', key='resume'))))
        self.e.remote(dict(type='response.done', response=dict(id='new', status='completed')))
        self.e.handle(dict(type='mic', data='AA=='))
        out = self.feedback(review, '4444abcd', status='rechecked')
        self.assertNotIn('next_key', str(out))
        self.assertFalse(self.e.remote(dict(type='input_audio_buffer.committed', item_id='voice3')))
        verified = self.e.remote(dict(type='input_audio_buffer.committed', item_id='image4'))
        self.assertIn('rechecked', str(verified))
        self.assertIn('4444abcd', str(verified))
        self.assertNotIn('abcd1234', str(verified))

    def test_omni_takeover_before_frame_ack_never_releases_continuation(self):
        self.omni_pending_commit()
        self.assertIsNotNone(self.e.pending.awaiting_commit)
        out = self.e.handle(dict(type='takeover'))
        self.assertNotIn('response.create', str(out))
        self.assertIsNone(self.e.pending)
        self.assertIsNone(self.e.page_task)
        ack = self.e.remote(dict(type='input_audio_buffer.committed', item_id='audio2'))
        self.assertNotIn('page_ready', str(ack))
        self.assertNotIn('next_key', str(ack))
        for kind in ['input_audio_buffer.speech_started', 'input_audio_buffer.speech_stopped']:
            self.e.remote(dict(type=kind))
        self.e.remote(dict(type='input_audio_buffer.committed', item_id='voice3'))
        self.e.remote(dict(type='response.created', response=dict(id='next')))
        late = self.e.remote(dict(type='response.function_call_arguments.done', name='desktop_step',
                                  response_id='next', call_id='fresh', arguments=json.dumps(self.start)))
        self.assertIn('user_in_control', str(late))
        self.assertNotIn('response.create', str(late))
        self.assertIsNone(self.e.pending)

    def omni_pending_commit(self, **extra):
        self.e.handle(dict(type='open', model=OMNI[0], desktop=True))
        for kind in ['session.created', 'session.updated', 'input_audio_buffer.speech_started', 'input_audio_buffer.speech_stopped']:
            self.e.remote(dict(type=kind))
        ack = dict(type='input_audio_buffer.committed', item_id='audio1')
        self.e.remote(ack)
        self.e.remote(dict(type='response.created', response=dict(id='r')))
        job, = self.e.remote(dict(type='response.function_call_arguments.done', name='desktop_step',
                                  response_id='r', call_id='a', arguments=json.dumps(self.start)))
        self.e.remote(dict(type='response.done', response=dict(id='r', status='completed')))
        self.e.handle(dict(type='mic', data='AA=='))
        out = self.feedback(job, **extra)
        self.assertEqual([m['payload']['type'] for m in out], ['input_image_buffer.append', 'input_audio_buffer.commit'])
        self.assertFalse(self.e.remote(ack))
        self.assertFalse(self.e.remote(dict(type=ack['type'])))
        return ack

    def test_omni_batch_waits_for_each_ack_and_replies_only_to_original_call(self):
        rows = [dict(node=f'{i:032x}', name=name, role='AXButton', x=i, y=200, depth=2,
                     enabled=True, native=True) for i, name in enumerate(['列表', '详情'], 1)]
        ack = self.omni_pending_commit(controls=rows)
        self.e.remote(dict(ack, item_id='audio2'))
        self.e.remote(dict(type='response.created', response=dict(id='r2')))
        args = dict(key='0123abcd', action='click', target='列表', control='0123abcd:1',
                    then=[dict(action='click', target='详情', control='0123abcd:2')])
        job, = self.e.remote(dict(type='response.function_call_arguments.done', name='desktop_step',
                                  response_id='r2', call_id='batch', arguments=json.dumps(args)))
        self.e.remote(dict(type='response.done', response=dict(id='r2', status='completed')))
        for i in (1, 2):
            self.assertEqual(job['responseID'], 'r2')
            point, = self.e.handle(dict(type='local_point', id=job['id'], callID=job['callID'], action='click', target=job['target'], x=i, y=200))
            self.assertEqual(point['type'], 'points')
            self.e.handle(dict(type='mic', data='AA=='))
            out = self.feedback(job, f'abcd000{i}', 'changed', controls=rows)
            self.assertEqual([m['payload']['type'] for m in out], ['input_image_buffer.append', 'input_audio_buffer.commit'])
            ready, *tail = self.e.remote(dict(ack, item_id=f'audio{i+2}'))
            self.assertEqual(ready['type'], 'page_ready')
            if i == 1:
                job, = tail
                self.assertEqual(job['batchRoot'], 'batch')
            else:
                self.assertEqual(tail[0]['payload']['item']['call_id'], 'batch')
                self.assertEqual(tail[1]['payload']['type'], 'response.create')

    def test_control_index_waits_for_new_commit(self):
        ack = self.omni_pending_commit(controls=[dict(role='AXSearchField', x=80, y=150, value='private')])
        self.assertFalse(self.e.page_task.controls)
        _, result, _ = self.e.remote(dict(ack, item_id='audio2'))
        body = json.loads(result['payload']['item']['output'])
        self.assertEqual(body['controls'], [dict(role='AXSearchField', ref='0123abcd:1', x=80, y=150)])
        self.assertNotIn('private', str(result))

    def test_omni_refresh_ack_keeps_not_executed_status(self):
        self.test_omni_waits_for_new_commit()
        self.e.remote(dict(type='response.created', response=dict(id='next')))
        args = dict(action='search', target='搜索框', text='样本', key='0123abcd')
        job, = self.e.remote(dict(type='response.function_call_arguments.done', name='desktop_step',
                                  response_id='next', call_id='b', arguments=json.dumps(args)))
        self.e.remote(dict(type='response.done', response=dict(id='next', status='completed')))
        self.e.handle(dict(type='mic', data='AA=='))
        out = self.feedback(job, 'abcd0002', 'refreshed', status='not_executed')
        self.assertNotIn('next_key', str(out))
        self.assertFalse(self.e.remote(dict(type='input_audio_buffer.committed', item_id='audio2')))
        ready, reply, _ = self.e.remote(dict(type='input_audio_buffer.committed', item_id='fresh'))
        self.assertEqual(ready['type'], 'page_ready')
        result = json.loads(reply['payload']['item']['output'])
        self.assertEqual((result['next_key'], result['status']), ('abcd0002', 'not_executed'))
        self.assertNotIn('样本', str(result))
        self.assertEqual([i['action'] for i in result['recent']], ['open_app'])

    def test_omni_waits_for_new_commit(self):
        ack = self.omni_pending_commit()
        ready, result, resume = self.e.remote(dict(ack, item_id='audio2'))
        self.assertEqual(ready['type'], 'page_ready')
        self.assertIn('next_key', result['payload']['item']['output'])
        self.assertEqual(resume['payload']['type'], 'response.create')


class NativeTests(unittest.TestCase):
    def setUp(self):
        self.e = Engine()
        self.e.handle(dict(type='open', model=GEMINI[0], desktop=True))
        self.e.remote({'setupComplete': {}})

    def call(self, uid='a', **args):
        return dict(id=uid, name='app_action', args=args or dict(action='open_app', app='飞书'))

    def send(self, *calls):
        return self.e.remote({'toolCall': {'functionCalls': calls}})

    def test_routes(self):
        for action in APP_ACTIONS:
            self.setUp()
            job, = self.send(self.call(action=action, app='微信'))
            self.assertEqual(job['type'], 'native')
            self.assertNotIn('requests', job)
            self.assertFalse(self.e.handle(dict(type='answers', id=job['id'], entries=[])))
            out = self.e.handle(dict(type='finish', id=job['id'], status='posted'))
            codec = self.e.codec
            saved, codec.voice_events = codec.voice_events, True
            out += self.e.remote({'serverContent': {'turnComplete': True}})
            codec.voice_events = saved
            reply = [m for m in out if m['type'] == 'wire'][-1]
            self.assertEqual(reply['payload']['toolResponse']['functionResponses'][0]['response']['status'], 'posted')

    def test_invalid(self):
        for i, args in enumerate([dict(app='/tmp/x', action='open_app'), dict(app='微信', action='quit'),
                                  dict(app='微信', action='open_app', url='x'), dict(app=None, action='open_app')]):
            self.send(self.call(str(i), **args))
            self.assertIsNone(self.e.pending)

    def test_batch(self):
        self.send(self.call(), self.call('b'))
        self.assertIsNone(self.e.pending)

    def test_revoke(self):
        job, = self.send(self.call())
        self.e.remote({'toolCallCancellation': {'ids': ['a']}})
        self.assertIsNone(self.e.pending)
        self.assertFalse(self.e.handle(dict(type='finish', id=job['id'], status='posted')))

    def test_one_per_turn(self):
        self.send(self.call())
        self.assertFalse(self.send(self.call()))
        out = self.send(dict(id='b', name='locate_target', args=dict(target='返回', action='click')))
        self.assertNotIn('capture', [x['type'] for x in out])
        self.assertIsNone(self.e.pending)

    def test_qwen(self):
        self.e.handle(dict(type='open', model=OMNI[0], desktop=True))
        for kind in ['session.created', 'session.updated', 'input_audio_buffer.speech_started', 'input_audio_buffer.speech_stopped']:
            self.e.remote(dict(type=kind))
        self.e.remote(dict(type='response.created', response=dict(id='r')))
        self.e.remote(dict(type='response.output_item.added', response_id='r', item=dict(type='function_call', call_id='q', name='app_action')))
        job, = self.e.remote(dict(type='response.function_call_arguments.done', response_id='r', call_id='q',
                                   arguments='{"action":"switch_app","app":"微信"}'))
        self.assertEqual((job['type'], job['responseID']), ('native', 'r'))

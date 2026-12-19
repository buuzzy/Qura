import base64
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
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
        return self.e.handle(event)

    def points(self, job):
        body = dict(choices=[dict(finish_reason='stop', message=dict(content='{"x":500,"y":250}'))])
        entry = dict(model=job['requests'][0]['model'], body=body)
        result, = self.e.handle(dict(type='answers', id=job['id'], entries=[entry]))
        self.assertTrue(result['executable'])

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
        done, _ = self.step('d', action='finish', key='deadbeef')
        self.assertTrue(done['completed'])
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
                     dict(action='click', key='start', goal='看计算器', target='数字七')]:
            self.setUp()
            self.step(**args)
            self.assertIsNone(self.e.pending)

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
        self.assertEqual(out[0]['type'], 'page_end')
        self.assertEqual([m for m in out if m['type'] == 'hint'],
                         [{'type': 'hint', 'code': 'step', 'why': 'fields:action,goal,key,target;want:action,key,target'}])
        self.assertIsNone(self.e.page_task)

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
                     'https://example.org', 'x' * 121, '苹果', False, ['abc']]:
            self.setUp()
            self.feedback(self.step()[0])
            self.step('b', action='search', key='0123abcd', target='搜索框', text=text,
                      **({'submit': True} if text == '苹果' else {}))
            self.assertIsNone(self.e.pending, text)
            self.assertIsNone(self.e.page_task)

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
            self.step('b', name=name, key=key, action='click', target='数字七')
            self.assertIsNone(self.e.pending)
            self.assertIsNone(self.e.page_task)

    def test_interrupt_no_late_action(self):
        job, = self.step()
        self.e.remote(dict(voiceActivity=dict(type='ACTIVITY_START')))
        self.assertFalse(self.feedback(job))
        self.assertIsNone(self.e.page_task)

    def test_step_limit(self):
        job, = self.step()
        for i in range(1, 9):
            key = '%08x' % i
            out = self.feedback(job, key)
            if i < 8:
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

    def test_omni_waits_for_new_commit(self):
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
        out = self.feedback(job)
        self.assertEqual([m['payload']['type'] for m in out], ['input_image_buffer.append', 'input_audio_buffer.commit'])
        self.assertFalse(self.e.remote(ack))
        self.assertFalse(self.e.remote(dict(type=ack['type'])))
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
            reply, = self.e.handle(dict(type='finish', id=job['id'], status='posted'))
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

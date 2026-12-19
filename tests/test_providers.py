"""Offline protocol contracts. No service account, OS permissions or real media."""
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from core.engine import Engine
from core.realtime import Codec, GEMINI, OMNI


def reply(req, content='OK', calls=None, status=200):
    msg = dict(role='assistant', content=content)
    if calls is not None:
        msg.update(tool_calls=calls, content=None)
    choice = dict(message=msg, finish_reason='tool_calls' if calls is not None else 'stop')
    return dict(type='remote', payload=dict(requestID=req['requestID'], status=status, body=dict(choices=[choice])))


def call(name, **args):
    return dict(id='reused', type='function', function=dict(name=name, arguments=json.dumps(args)))


class ChatContracts(unittest.TestCase):
    def setUp(self):
        self.engine = Engine()
        self.send = self.engine.handle

    def begin(self, desktop=False, name='unknown-7:Q4'):
        req, = self.send(dict(type='open', protocol='chat-completions', model=name, desktop=desktop))
        self.assertNotIn('tools', req['payload'])
        self.assertEqual(req['payload']['model'], name)
        return req

    def armed(self):
        probe, = self.send(reply(self.begin(True)))
        challenge = probe['payload']['messages'][0]['content'].split()[-1]
        self.assertEqual(self.send(reply(probe, calls=[call('echo_check', value=challenge)])),
                         [dict(type='chat_ready', desktop=True)])

    def ask(self, text='打开文本编辑'):
        request, = self.send(dict(type='text', text=text))
        self.assertEqual(request['type'], 'chat_request')
        return request

    def test_takeover_removes_tools_not_history_or_measured_capability(self):
        self.armed()
        self.send(reply(self.ask('第一问'), '回答一'))
        old = self.ask()
        self.send(dict(type='takeover'))
        self.assertTrue(self.engine.codec.features.function_calls)
        self.assertFalse(self.engine.codec.desktop)
        action = call('app_action', action='open_app', app='Safari')
        self.assertEqual(self.send(reply(old, calls=[action])), [])
        current = self.ask('第二问')
        self.assertNotIn('tools', current['payload'])
        self.assertIn('回答一', str(current))
        self.assertNotIn('打开文本编辑', str(current))
        self.assertEqual(self.send(reply(current, calls=[action])), [dict(type='hint', code='bad_tool')])
        self.assertIsNone(self.engine.pending)
        self.assertEqual(self.send(reply(self.ask('继续'), '回答二'))[0]['type'], 'caption')
        self.armed()
        self.assertIn('tools', self.ask()['payload'])

    def test_loopback_host_and_isolated_child(self):
        # Exercise the real isolated core process. This host double implements
        # the macOS request envelope only; no Apple OS or external traffic.
        import http.client
        import http.server
        import subprocess
        import threading
        seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                seen.append((self.path, body))
                content = 'OK' if len(seen) == 1 else '测试回复'
                wire = reply(dict(requestID='fake'), content)['payload']['body']
                data = json.dumps(wire).encode()
                self.send_response(200)
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        with http.server.HTTPServer(('127.0.0.1', 0), Handler) as server:
            worker = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': 0.02}, daemon=True)
            worker.start()
            try:
                command = [sys.executable, '-I', '-B', '-S', '-X', 'utf8', str(ROOT / 'core' / 'engine.py')]
                with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
                    def exchange(msg):
                        child.stdin.write(json.dumps(dict(msg, epoch=17)).encode() + b'\n')
                        child.stdin.flush()
                        packet = json.loads(child.stdout.readline())
                        self.assertEqual(packet['epoch'], 17)
                        return packet

                    try:
                        self.assertEqual(json.loads(child.stdout.readline())['type'], 'ready')
                        for msg, expected in [(dict(type='open', model='lab/future:8b', protocol='chat-completions'), 'chat_ready'),
                                              (dict(type='text', text='你好'), 'caption')]:
                            req = exchange(msg)
                            self.assertEqual(req['type'], 'chat_request')
                            conn = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
                            try:
                                conn.request('POST', '/v1/chat/completions', json.dumps(req['payload']).encode())
                                response = conn.getresponse()
                                packet = exchange(dict(type='remote', payload=dict(requestID=req['requestID'],
                                                       status=response.status, body=json.loads(response.read()))))
                                self.assertEqual(packet['type'], expected)
                            finally:
                                conn.close()
                        self.assertEqual(packet['delta'], '测试回复')
                        self.assertEqual(len(seen), 2)
                        self.assertEqual(seen[1][1]['messages'][-1]['content'], '你好')
                        self.assertEqual(seen[0][1]['model'], 'lab/future:8b')
                    finally:
                        child.stdin.close()
                        child.wait(timeout=3)
            finally:
                server.shutdown()
                worker.join(timeout=3)

    def test_text_only_never_acts(self):
        self.assertEqual(self.send(reply(self.begin())), [dict(type='chat_ready', desktop=False)])
        req = self.ask()
        self.assertNotIn('tools', req['payload'])
        self.assertEqual(self.send(reply(req, calls=[call('app_action', action='open_app', app='abc')])),
                         [dict(type='hint', code='bad_tool')])
        self.assertIsNone(self.engine.pending)

    def test_challenge_cannot_execute_actions(self):
        for args in (dict(calls=[call('echo_check', value='wrong')]), dict(status=422), dict(status=400),
                     dict(calls=[call('app_action', action='open_app', app='abc')]), dict(content='OK')):
            probe, = self.send(reply(self.begin(True)))
            self.assertEqual(self.send(reply(probe, **args)), [dict(type='chat_ready', desktop=False)])
            self.assertNotIn('tools', self.ask()['payload'])

    jpeg = '/9j/dGVzdP/Z'

    @staticmethod
    def row(i, name, **extra):
        return dict(dict(node=f'{i:032x}', name=name, x=i, y=200, role='AXButton', depth=2,
                         parent='AXGroup', enabled=True, native=True), **extra)

    def desktop(self, rows, *, background=False, vision=False):
        if vision:
            req, = self.send(dict(type='open', protocol='chat-completions', desktop=True, vision=True, model='future:model'))
            probe, = self.send(reply(req))
            self.send(reply(probe, calls=[call('echo_check', value=self.engine.codec.challenge)]))
        else:
            self.armed()
        req = self.ask('调整视图')
        self.assertIn('desktop_step', [t['function']['name'] for t in req['payload']['tools']])
        start = dict(action='bind_background', app='Editor') if background else dict(action='bind_current')
        native, = self.send(reply(req, calls=[call('desktop_step', key='start', goal='调整视图', **start)]))
        self.assertEqual(native['type'], 'native')
        ready, decision = self.send(dict(type='finish', id=native['id'], status='rechecked', frame=self.jpeg,
                                         observation='background' if background else 'focused', controls=rows, nextKey='11111111'))
        self.assertEqual(ready['type'], 'page_ready')
        return decision

    def hit(self, job, x):
        self.assertEqual(job['origin'], 'chat')
        point, = self.send(dict(type='local_point', id=job['id'], callID=job['callID'], action=job['action'], target=job['target'], x=x, y=200))
        self.assertTrue(point['executable'])

    def plan(self, **extra):
        self.setUp()  # Each fixture has its own simulated host and snapshot tokens.
        rows = [self.row(1, '列表'), self.row(2, '详情')]
        req = self.desktop(rows)
        tail = dict(action='click', target='详情', control='11111111:2')
        root, = self.send(reply(req, calls=[call('desktop_step', key='11111111', action='click', target='列表',
                                                control='11111111:1', then=[tail], **extra)]))
        self.hit(root, 1)
        return root, rows

    def posted(self, job, rows, key='22222222', observation='changed'):
        return self.send(dict(type='finish', id=job['id'], status='posted', frame=self.jpeg,
                              observation=observation, controls=rows, nextKey=key))

    def test_text_planner_semantics_without_images_or_private_values(self):
        req = self.desktop([self.row(i, '选项'+str(i), selected=False, value='private') for i in range(1, 151)])
        payload = req['payload']
        self.assertNotIn(self.jpeg, str(payload))
        self.assertNotIn('private', str(payload))
        self.assertNotIn('node', str(payload['messages'][-1]))
        state = json.loads(payload['messages'][-1]['content'])['desktop_data']
        self.assertEqual(state['controls'][-1]['ref'], '11111111:150')
        self.assertEqual(state['controls'][0]['actions'], ['click', 'hover'])
        self.assertFalse(state['controls'][0]['selected'])
        end, caption = self.send(reply(req, '需要选择哪一项？'))
        self.assertEqual((end['type'], caption['type']), ('page_end', 'caption'))
        self.assertNotIn('选项150', str(self.ask('下一问')))

    def test_vision_only_on_explicit_turn(self):
        req = self.desktop([], vision=True)
        self.assertIn('data:image/jpeg;base64,' + self.jpeg, str(req))
        self.send(dict(type='takeover'))
        self.assertEqual(self.send(reply(req, '迟到')), [])
        self.assertNotIn(self.jpeg, str(self.ask('下一问')))

    def test_batch_rebind_and_single_result(self):
        root, rows = self.plan()
        ready, child = self.posted(root, rows[::-1])
        self.assertEqual(ready['type'], 'page_ready')
        self.assertEqual(child['control'], '22222222:1')
        self.assertEqual(child['batchRoot'], root['callID'])
        self.assertNotEqual(child['callID'], root['callID'])
        self.assertFalse(self.posted(root, rows))
        self.hit(child, 2)
        ready, req = self.posted(child, rows, key='33333333')
        self.assertEqual(req['type'], 'chat_request')
        self.assertEqual(len(self.engine.page_task.history), 3)
        end, receipt = self.send(reply(req, calls=[call('desktop_step', action='finish', key='33333333')]))
        self.assertTrue(end['completed'])
        self.assertEqual(receipt['status'], 'finished')

    def test_batch_same_name_replacement_or_changed_state_discards_tail(self):
        for change in [dict(node='f'*32), dict(enabled=False), dict(selected=True), dict(x=9)]:
            root, rows = self.plan()
            rows[1].update(change)
            _, req = self.posted(root, rows)
            self.assertIn('plan_invalidated', str(req))
            self.assertIsNone(self.engine.pending)
            self.assertFalse(self.engine.page_task.queue)

    def test_uncertain_effect_and_missing_expected_name_do_not_replay(self):
        for observation, args in [('uncertain', {}), ('changed', dict(expect='预览'))]:
            root, rows = self.plan(**args)
            _, req = self.posted(root, rows, observation=observation)
            state = json.loads(req['payload']['messages'][-1]['content'])['desktop_data']
            self.assertTrue(state['replan'])
            self.assertEqual(state['status'], 'posted')
            self.assertEqual(state['discarded'], 1)
            self.assertFalse(state['recent'][-1]['verified'])
            result = self.send(reply(req, calls=[call('desktop_step', key='22222222', action='click', target='列表按钮', control='22222222:1')]))
            self.assertNotIn('capture', str(result))

    def test_resume_keeps_user_request_not_just_model_summary(self):
        self.armed()
        text = '在标题栏填写四季'
        req = self.ask(text)
        start, = self.send(reply(req, calls=[call('desktop_step', key='start', goal='填写标题', action='bind_current')]))
        rows = [self.row(1, '标题', role='AXTextField', empty=True)]
        _, old = self.send(dict(type='finish', id=start['id'], status='rechecked', frame=self.jpeg,
                                observation='focused', controls=rows, nextKey='11111111'))
        checkpoint = dict(index=1, first=start['callID'], key='abcd0001')
        self.send(dict(type='pause', checkpoint=checkpoint))
        resume, = self.send(dict(type='request_resume', checkpoint=checkpoint['key']))
        self.assertNotIn('四季', str(resume))
        _, decision = self.send(dict(type='finish', id=resume['id'], status='rechecked', frame=self.jpeg,
                                     observation='focused', controls=rows, nextKey='abcd0002'))
        self.assertEqual(json.loads(decision['payload']['messages'][-1]['content'])['request'], text)
        self.assertEqual(self.send(reply(old, '迟到')), [])
        self.send(dict(type='cancel'))
        self.assertNotIn(text, str(self.ask('下一问')))

    def test_background_resume_requires_same_capture_mode(self):
        for mode in ('background', 'focused'):
            self.setUp()
            rows = [self.row(1, '列表', background=True)]
            old = self.desktop(rows, background=True)
            task = self.engine.page_task
            checkpoint = dict(index=1, first=task.calls[0], key='abcd0001')
            self.send(dict(type='pause', checkpoint=checkpoint))
            self.assertEqual(self.send(reply(old, '迟到')), [])
            resume, = self.send(dict(type='request_resume', checkpoint=checkpoint['key']))
            out = self.send(dict(type='finish', id=resume['id'], status='rechecked', frame=self.jpeg,
                                 observation=mode, controls=rows, nextKey='abcd0002'))
            self.assertEqual([p['type'] for p in out], ['page_ready', 'chat_request'] if mode == 'background'
                             else ['page_end', 'chat_receipt'])
            self.assertEqual(self.engine.page_task is not None, mode == 'background')

    def test_background_four_step_plan_rebinds_without_planner_roundtrips(self):
        rows = [self.row(i, '选项' + str(i), background=True) for i in range(1, 5)]
        req = self.desktop(rows, background=True)
        parts = [dict(action='click', target=row['name'], control=f'11111111:{i}') for i, row in enumerate(rows, 1)]
        job, = self.send(reply(req, calls=[call('desktop_step', key='11111111', then=parts[1:], **parts[0])]))
        root, ids = job['callID'], set()
        for i in range(1, 5):
            self.assertEqual(job['target'], '选项' + str(i))
            self.assertNotIn(job['callID'], ids)
            ids.add(job['callID'])
            if i > 1:
                self.assertEqual(job['batchRoot'], root)
            self.hit(job, i)
            rows = rows[1:] + rows[:1]
            ready, job = self.posted(job, rows, key=str(i + 1) * 8)
            self.assertEqual(ready['type'], 'page_ready')
            self.assertEqual(job['type'], 'capture' if i < 4 else 'chat_request')
        state = json.loads(job['payload']['messages'][-1]['content'])['desktop_data']
        self.assertTrue(state['background'])
        self.assertEqual(state['steps_taken'], 5)
        self.assertEqual(len(self.engine.page_task.history), 5)

    def test_replan_uses_new_control_after_unverified_action(self):
        root, rows = self.plan(expect='预览')
        _, decision = self.posted(root, rows, observation='uncertain')
        other, = self.send(reply(decision, calls=[call('desktop_step', key='22222222', action='click',
                                                     target='详情', control='22222222:2')]))
        self.assertNotIn('batchRoot', other)
        self.hit(other, 2)
        _, request = self.posted(other, rows, key='33333333')
        self.assertEqual(self.engine.page_task.refresh_streak, 0)
        self.assertFalse(self.engine.page_task.history[-2]['verified'])
        self.assertEqual(request['type'], 'chat_request')

    def test_background_never_uses_unbound_pointer(self):
        req = self.desktop([self.row(1, '列表', background=True)], background=True)
        self.assertIn('background', str(req))
        result = self.send(reply(req, calls=[call('desktop_step', key='11111111', action='click', target='列表')]))
        self.assertNotIn('capture', str(result))

    def test_background_entry_readback_allows_foreground_transition(self):
        req = self.desktop([self.row(1, '标题', background=True, role='AXTextField', empty=True)], background=True)
        job, = self.send(reply(req, calls=[call('desktop_step', action='type_text', key='11111111', target='标题',
                                               text='四季', control='11111111:1')]))
        self.hit(job, 1)
        _, req = self.posted(job, [self.row(1, '标题', background=True, role='AXTextField', empty=False)], observation='entered')
        data = json.loads(req['payload']['messages'][1]['content'])['desktop_data']
        self.assertEqual(data['controls'][0]['actions'], [])
        self.assertNotIn('四季', str(data))
        native, = self.send(reply(req, calls=[call('desktop_step', action='switch_app', key='22222222', app='Editor')]))
        self.assertEqual(native['action'], 'switch_app')

    def test_invalid_plan_is_rejected_before_dispatch(self):
        for tail in ([], [None], [dict(action='click', target='列表', control='11111111:1')],
                     [dict(action='click', target='详情', control='11111111:2')]*4):
            self.setUp()
            req = self.desktop([self.row(1, '列表'), self.row(2, '详情')])
            out = self.send(reply(req, calls=[call('desktop_step', key='11111111', action='click', target='列表',
                                                  control='11111111:1', then=tail)]))
            self.assertNotIn('capture', str(out))
            self.assertIsNone(self.engine.pending)

    def test_pause_discards_plan_and_resume_reobserves(self):
        root, rows = self.plan()
        task = self.engine.page_task
        checkpoint = dict(index=2, first=task.calls[0], key='1111abcd')
        self.send(dict(type='pause', checkpoint=checkpoint))
        self.assertFalse(task.queue)
        self.assertEqual(self.posted(root, rows), [])
        native, = self.send(dict(type='request_resume', checkpoint=checkpoint['key']))
        self.assertEqual(native['action'], 'resume')
        self.assertEqual(native['step']['key'], checkpoint['key'])

    def test_no_media_or_key(self):
        self.armed()
        for kind in ('mic', 'frame'):
            self.assertEqual(self.send(dict(type=kind, data='private')), [])
        req = self.ask()
        self.assertNotIn('private', json.dumps(req))
        self.assertEqual(set(req['payload']), {'model', 'messages', 'stream', 'tools'})

    def test_chat_to_local_approval_and_receipt(self):
        self.armed()
        req = self.ask('新建文稿写入春天')
        packet = reply(req, calls=[call('text_replace', version=0, text='春天')])
        action, = self.send(packet)
        self.assertEqual((action['type'], action['data']['text']), ('resource', '春天'))
        self.assertEqual(self.send(packet), [])
        follow, = self.send(dict(type='finish', id=action['id'], status='posted', observation='edited', version=1, frame='private'))
        self.assertEqual(follow['type'], 'chat_request')
        self.assertNotIn('private', str(follow))
        key = follow['payload']['messages'][0]['content'].split('next_key=')[-1]
        proposal, = self.send(reply(follow, calls=[call('asset_preview', asset='text', version=1, continuation=key)]))
        self.assertEqual(proposal['action'], 'asset_preview')
        receipt, = self.send(dict(type='finish', id=proposal['id'], status='cancelled'))
        self.assertEqual(receipt, dict(type='chat_receipt', status='cancelled', observation='unknown'))
        self.assertNotIn('春天', json.dumps(self.ask(), ensure_ascii=False))

    def test_revise_can_inspect_without_replaying_content(self):
        self.armed()
        job, = self.send(reply(self.ask('草稿甲'), calls=[call('text_replace', version=0, text='私有正文')]))
        old, = self.send(dict(type='finish', id=job['id'], status='posted', observation='edited', version=1))
        self.send(dict(type='cancel'))
        fresh = self.ask('还有哪些草稿')
        self.assertNotIn('草稿甲', str(fresh))
        self.assertIn('version=1', str(fresh))
        self.assertEqual(self.send(reply(old, calls=[call('asset_undo', version=1)])), [])
        query, = self.send(reply(fresh, calls=[call('asset_status', version=1)]))
        state = dict(assets=['text', 'media'], exports={'text': 'c'*32}, undo=True, redo=False,
                     text='private body', media=dict(duration=3, start=0, end=3, gains=[-3], path='private path'))
        follow, = self.send(dict(type='finish', id=query['id'], status='posted', observation='inspected', version=1, state=state))
        self.assertNotIn('private', str(follow))
        self.assertIn('c'*32, str(follow))
        self.assertIn('gains', str(follow))
        self.assertEqual(self.engine.version, 1)

    def test_wrong_continuation_finishes_chat_watch(self):
        self.armed()
        self.engine.track_resources = True
        job, = self.send(reply(self.ask('创建草稿'), calls=[call('text_replace', version=0, text='正文')]))
        follow, = self.send(dict(type='finish', id=job['id'], status='posted', observation='edited', version=1))
        end, receipt = self.send(reply(follow, calls=[call('asset_undo', version=1, continuation='0' * 32)]))
        self.assertEqual(end, dict(type='resource_end', id=job['id']))
        self.assertEqual(receipt['status'], 'stale')
        self.assertIsNone(self.engine.work)

    def test_chat_resource_watch_ends_on_final_response_not_tool_success(self):
        self.armed()
        self.engine.track_resources = True
        job, = self.send(reply(self.ask('创建草稿'), calls=[call('text_replace', version=0, text='正文')]))
        follow, = self.send(dict(type='finish', id=job['id'], status='posted', observation='edited', version=1))
        self.assertEqual(follow['type'], 'chat_request')
        self.assertNotIn('previousJob', job)
        key = self.engine.work.key
        inspect, = self.send(reply(follow, calls=[call('asset_status', continuation=key)]))
        self.assertEqual(inspect['previousJob'], job['id'])
        state = dict(assets=['text'], textLength=2, exports={}, undo=True, redo=False)
        again, = self.send(dict(type='finish', id=inspect['id'], status='posted', observation='inspected', version=1, state=state))
        self.assertNotIn('previousJob', str(again))
        self.assertEqual(self.send(reply(follow)), [])
        end, caption = self.send(reply(again, '好了'))
        self.assertEqual(end, dict(type='resource_end', id=inspect['id']))
        self.assertEqual(caption['type'], 'caption')
        self.assertIsNone(self.engine.work)

    def test_latest_snapshot_recovers_missed_edit_without_replaying_it(self):
        self.armed()
        pending, = self.send(reply(self.ask('更新'), calls=[call('text_replace', version=0, text='secret')]))
        self.send(dict(type='cancel'))
        query, = self.send(reply(self.ask('检查最新状态'), calls=[call('asset_status')]))
        self.assertEqual(query['data'], {})
        self.assertEqual(self.send(dict(type='finish', id=pending['id'], status='posted', observation='edited', version=1)), [])
        state = dict(assets=['text'], textLength=6, exports={}, undo=True, redo=False, text='secret')
        follow, = self.send(dict(type='finish', id=query['id'], status='posted', observation='inspected', version=1, state=state))
        self.assertNotIn('secret', str(follow))
        self.assertIn('textLength', str(follow))
        self.assertEqual(self.engine.version, 1)
        key = self.engine.work.key
        stale, = self.send(reply(follow, calls=[call('text_patch', version=0, original='secret', replacement='next', continuation=key)]))
        self.assertEqual(stale['status'], 'stale')
        self.assertIsNone(self.engine.pending)

    def test_old_export_ids_do_not_override_new_receipts(self):
        self.armed()
        job, = self.send(reply(self.ask('导出修订版'), calls=[call('asset_status')]))
        state = dict(assets=['text'], textLength=10, exports={'text': 'a'*32}, undo=True, redo=False)
        follow, = self.send(dict(type='finish', id=job['id'], status='posted', version=1, observation='inspected', state=state))
        self.assertIn('a'*32, str(follow))
        export = call('asset_export', version=1, continuation=self.engine.work.key, asset='text')
        task, = self.send(reply(follow, calls=[export]))
        after, = self.send(dict(type='finish', id=task['id'], status='posted', observation='file_verified', version=1, artifact='b'*32))
        self.assertIn('b'*32, str(after))
        self.assertNotIn('a'*32, str(after))

    def test_superseded_object_page_is_not_replayed_after_edit(self):
        self.armed()
        job, = self.send(reply(self.ask('局部调整颜色'), calls=[call('scene_list', version=0, offset=0)]))
        row = dict(id='note', kind='label', bounds=[1, 1, 1, 1], color='#ABCDEF', rotation=0, width=15)
        page = dict(offset=0, total=1, objects=[row])
        follow, = self.send(dict(type='finish', id=job['id'], status='posted', version=0, observation='listed', page=page))
        self.assertIn('#ABCDEF', str(follow))
        patch = call('scene_patch', version=0, continuation=self.engine.work.key, shapes=[dict(id='note', kind='update', width=21)])
        edit, = self.send(reply(follow, calls=[patch]))
        after, = self.send(dict(type='finish', id=edit['id'], status='posted', observation='edited', version=1))
        self.assertNotIn('#ABCDEF', str(after))

    def test_excerpt_is_only_used_for_immediate_decision(self):
        self.armed()
        query, = self.send(reply(self.ask('修改片段'), calls=[call('text_read', version=0, offset=1, length=6)]))
        excerpt = dict(offset=1, length=6, text='secret', path='private')
        follow, = self.send(dict(type='finish', id=query['id'], status='posted', observation='excerpt', version=0, excerpt=excerpt))
        system, user = follow['payload']['messages']
        self.assertNotIn('secret', system['content'])
        self.assertNotIn('private', str(follow))
        self.assertEqual(json.loads(user['content'])['draft_data']['text'], 'secret')
        self.assertNotIn('secret', str(self.engine.codec.receipts))
        edit, = self.send(reply(follow, calls=[call('text_patch', version=0, original='secret', replacement='public', continuation=self.engine.work.key)]))
        after, = self.send(dict(type='finish', id=edit['id'], status='posted', observation='edited', version=1))
        self.assertNotIn('secret', str(after))
        self.send(reply(after, content='完成'))
        self.assertNotIn('secret', str(self.ask('下一条')))

    def test_wrong_receipt_does_not_prove_success(self):
        self.armed()
        action, = self.send(reply(self.ask(), calls=[call('text_replace', version=0, text='春天')]))
        msg = dict(type='finish', status='posted', observation='entered', id='old')
        self.assertEqual(self.send(msg), [])
        receipt, = self.send(dict(msg, id=action['id']))
        self.assertEqual((receipt['observation'], receipt['status']), ('unknown', 'unverified'))
        self.assertIsNone(self.engine.work)

    def test_same_call_id_different_turns(self):
        self.armed()
        ids = set()
        for _ in range(2):
            action, = self.send(reply(self.ask(), calls=[call('app_action', app='文本编辑', action='open_app')]))
            ids.add(action['callID'])
            self.send(dict(type='finish', status='rejected', id=action['id']))
        self.assertEqual(len(ids), 2)

    def test_late_cancel_reopen_and_out_of_order(self):
        self.armed()
        old = self.ask()
        self.send(dict(type='cancel'))
        late = reply(old, calls=[call('app_action', action='open_app', app='abc')])
        self.assertEqual(self.send(late), [])
        self.armed()
        fresh = self.ask()
        self.assertEqual(self.send(late), [])
        self.assertEqual(self.send(reply(fresh))[0]['type'], 'caption')
        self.assertIsNone(self.engine.pending)

    def test_cancel_and_revise_without_reconnect(self):
        self.armed()
        self.send(reply(self.ask('上次问答'), content='之前的回答'))
        old = self.ask('取消这条指令')
        self.send(dict(type='cancel'))
        fresh = self.ask('改成打开计算器')
        self.assertIn('之前的回答', str(fresh))
        self.assertNotIn('取消这条指令', str(fresh))
        self.assertNotEqual(fresh['requestID'], old['requestID'])
        self.assertEqual(self.send(reply(old, calls=[call('app_action', app='TextEdit', action='open_app')])), [])
        action, = self.send(reply(fresh, calls=[call('app_action', app='计算器', action='open_app')]))
        self.assertEqual(action['app'], '计算器')
        self.assertTrue(self.engine.codec.desktop)

    def test_cancel_local_proposal_drops_old_receipt_and_body(self):
        self.armed()
        old = self.ask('新建文稿写入春天')
        action, = self.send(reply(old, calls=[call('text_replace', version=0, text='春天')]))
        self.assertEqual(self.send(dict(type='cancel')), [dict(type='clear', id=action['id'])])
        fresh = self.ask('改成仅回答')
        self.assertNotIn('春天', str(fresh))
        self.assertEqual(self.send(dict(type='finish', id=action['id'], status='posted',
                                        observation='entered', frame='/9j/2Q==')), [])
        self.assertEqual(self.send(reply(fresh, content='收到'))[0]['delta'], '收到')
        self.assertIsNone(self.engine.pending)

    def test_invalid_or_multiple_actions(self):
        self.armed()
        valid = call('app_action', action='open_app', app='TextEdit')
        dup = call('app_action')
        dup['function']['arguments'] = '{"app":"A","app":"B","action":"open_app"}'
        for calls in ([call('app_action', action='close_window', app='当前')], [call('locate_target')],
                      [valid, valid], [dup], [call('write_textedit', document='new', text='a\nb')]):
            if not self.engine.codec:
                self.armed()
            out = self.send(reply(self.ask(), calls=calls))
            self.assertTrue(out)
            self.assertFalse(any(m['type'] in ('native', 'capture') for m in out))
            self.assertIsNone(self.engine.pending)

    def test_history_bounded_and_disposed(self):
        self.send(reply(self.begin()))
        for i in range(8):
            self.send(reply(self.ask('question' + str(i)), content='answer' + str(i)))
        data = self.ask()['payload']['messages']
        self.assertEqual(len(data), 10)
        self.assertNotIn('question3', str(data))
        self.send(dict(type='close'))
        self.send(reply(self.begin(name='other')))
        self.assertNotIn('question', str(self.ask()))

    def test_http_errors_never_retry_or_echo(self):
        for code in (401, 429, 503):
            result = self.send(reply(self.begin(), status=code, content='private dump'))
            self.assertEqual(result, [dict(type='fault', code='http' + str(code))])
            self.assertIsNone(self.engine.codec)


class LiveContracts(unittest.TestCase):
    def test_future_id_both_handshakes(self):
        for protocol in ('bidi', 'omni'):
            e = Engine()
            name = 'vendor/future:9b+v2'
            out = e.handle(dict(type='open', model=name, protocol=protocol, desktop=True))
            if protocol == 'bidi':
                self.assertEqual(out[0]['payload']['setup']['model'], 'models/' + name)
                ack = dict(setupComplete={})
            else:
                self.assertEqual(out, [])
                setup, = e.handle(dict(type='remote', payload=dict(type='session.created')))
                self.assertEqual(setup['payload']['type'], 'session.update')
                ack = dict(type='session.updated')
            self.assertEqual(e.handle(dict(type='remote', payload=ack)), [{'type': 'online'}])
            self.assertEqual(e.codec.features.frame_ack, protocol == 'omni')
            self.assertEqual(e.codec.features.typed_input, protocol == 'bidi')

    def test_legacy_host_keeps_wire(self):
        for group, protocol in ((GEMINI, 'bidi'), (OMNI, 'omni')):
            for name in group:
                self.assertEqual(Codec(name).setup(), Codec(name, protocol=protocol).setup())

    def test_names_never_infer_new_protocol(self):
        for name in ('gemini-live-future', 'qwen-next', 'version-91'):
            with self.assertRaises(ValueError):
                Codec(name)
        with self.assertRaises(ValueError):
            Codec('new', protocol='missing')

    def test_non_identifiers_rejected(self):
        for name in ('', 'x?model=x', '../foo', 'a/../b', 'foo\n', 'a//b', 'a' * 193, 3, None):
            with self.assertRaises(ValueError):
                Codec(name, protocol='omni')

    def test_new_id_does_not_enable_desktop(self):
        e = Engine()
        setup, = e.handle(dict(type='open', model='new', protocol='bidi'))
        self.assertNotIn('write_textedit', json.dumps(setup))
        e.handle(dict(type='remote', payload={'setupComplete': {}}))
        action = dict(name='app_action', id='x', args=dict(app='TextEdit', action='open_app'))
        out = e.handle(dict(type='remote', payload={'toolCall': {'functionCalls': [action]}}))
        self.assertFalse(any(m['type'] == 'native' for m in out))
        self.assertIsNone(e.pending)

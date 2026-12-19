import io
import json
import plistlib
import re
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from core.engine import Engine, loop
from core.ground import HOLO, QWEN, InvalidPoint, parse, pixel, request, target_text
from core.realtime import Codec, GEMINI, OMNI


def reply(content):
    return {'choices': [{'finish_reason': 'stop', 'message': {'content': content}}]}


def google_tool(uid='c0', target='右上角设置', action='click'):
    return {'toolCall': {'functionCalls': [dict(id=uid, name='locate_target',
            args={'target': target, 'action': action})]}}


def online(e, google=True):
    setup = e.handle(dict(type='open', model=GEMINI[0] if google else OMNI[0]))
    if not google:
        assert not setup
        setup = e.handle(dict(type='remote', payload={'type': 'session.created'}))
    ack = {'setupComplete': {}} if google else {'type': 'session.updated'}
    assert e.handle(dict(type='remote', payload=ack)) == [{'type': 'online'}]
    return setup[0]['payload']


class NativeContract(unittest.TestCase):
    """Cross-platform source contracts, not Swift compilation or device tests."""
    def test_model_lists_match_the_native_host(self):
        source = (ROOT / 'mac' / 'Models.swift').read_text(encoding='utf-8')
        for name, models in [('google', GEMINI), ('ali', OMNI), ('holo', HOLO), ('vl', QWEN)]:
            declaration = re.search(r'static let ' + name + r' = (\[[^\]]+\])', source)
            self.assertIsNotNone(declaration)
            self.assertEqual(tuple(json.loads(declaration.group(1))), models)

    def test_bundle_and_permission_text(self):
        info = plistlib.loads((ROOT / 'mac' / 'Info.plist').read_bytes())
        self.assertEqual(info['CFBundleIdentifier'], 'dev.qura.desktop')
        self.assertEqual(info['CFBundleExecutable'], 'Qura')
        self.assertTrue(info['LSUIElement'])
        self.assertTrue(info['NSMicrophoneUsageDescription'] and info['NSScreenCaptureUsageDescription'])
        self.assertNotIn('NSCameraUsageDescription', info)

    def test_required_dev_entrypoints_present(self):
        for name in ['mac/main.swift', 'mac/Bench.swift', 'mac/Fixture.swift', 'core/engine.py',
                     'tools/score.py', 'tests/MacChecks.swift', 'dev.sh']:
            self.assertTrue((ROOT / name).is_file(), name)
        script = (ROOT / 'dev.sh').read_bytes()
        self.assertNotIn(b'\r', script, 'Mac bash needs LF endings')
        self.assertNotIn(b'tccutil', script)


class Points(unittest.TestCase):
    def test_grounding_contract_not_model_name(self):
        for name in ('lab/new-vision:Q4', HOLO[0], QWEN[0]):
            for fmt in ('structured', 'object', 'pair'):
                e = Engine()
                e.handle(dict(type='configure', grounding=dict(model=name, format=fmt)))
                job, = e.handle(dict(type='probe', target='工具', click=True))
                body, = job['requests']
                self.assertEqual(body['model'], name)
                self.assertEqual('structured_outputs' in body, fmt == 'structured')
                self.assertEqual('chat_template_kwargs' in body, fmt == 'structured')
                self.assertNotIn('format', body)
                points, = e.handle(dict(type='answers', id=job['id'], entries=[dict(model=name, body=reply('[10, 20]'))]))
                self.assertEqual(points['executable'], fmt == 'pair')
                self.assertFalse(any(m['type'] == 'capture' for m in e.handle(dict(type='probe', target='设置', compare=True))))

    def test_grounding_reconfigure_invalidates_pending(self):
        e = Engine()
        old, = e.handle(dict(type='probe', target='设置'))
        profile = dict(model='unknown/v2', format='object')
        self.assertEqual(e.handle(dict(type='configure', grounding=profile)), [dict(type='clear', id=old['id'])])
        self.assertEqual(e.handle(dict(type='answers', id=old['id'], entries=[])), [])
        for wrong in [dict(grounding=dict(profile, model='../x')), dict(grounding=dict(profile, format='magic')),
                      dict(grounding=dict(profile, url='local')), dict(grounding=profile, comparison=[profile]*2),
                      dict(grounding=profile, primary='holo')]:
            with self.assertRaises(ValueError):
                e.handle(dict(type='configure', **wrong))
        job, = e.handle(dict(type='probe', target='设置', click=True))
        points, = e.handle(dict(type='answers', id=job['id'], entries=[dict(model=profile['model'], body=reply('{"x":12,"y":45}'))]))
        self.assertTrue(points['executable'])

    def test_official_holo_fields(self):
        for model in HOLO:
            body = request(model, '搜索', 'data:image/png;base64,AA==')
            self.assertEqual(body['temperature'], 0)
            self.assertFalse(body['chat_template_kwargs']['enable_thinking'])
            self.assertNotIn('vl_high_resolution_images', body)
            self.assertEqual(body['structured_outputs']['json']['required'], ['x', 'y'])
            self.assertEqual([p['type'] for p in body['messages'][0]['content']], ['image_url', 'text'])
            self.assertNotIn('role', body)

    def test_qwen_fields(self):
        for model in QWEN:
            body = request(model, '工具栏搜索')
            self.assertEqual(body['temperature'], 0.1)
            self.assertEqual(set(body), {'model', 'temperature', 'max_tokens', 'messages'})
            self.assertNotIn('response_format', body)
            self.assertNotIn('enable_thinking', body)
            self.assertNotIn('chat_template_kwargs', body)
            self.assertNotIn('structured_outputs', body)
            self.assertIn('JSON 数组', body['messages'][0]['content'][-1]['text'])

    def test_qwen_array_output_is_strict(self):
        self.assertEqual(parse(reply('[878, 145]'), arrays=True), (878, 145))
        self.assertEqual(parse(reply('{"x": 878, "y": 145}'), arrays=True), (878, 145))
        self.assertEqual(parse(reply('```json\n[1, 1000]\n```'), arrays=True), (1, 1000))
        for s in ('[]', '[1]', '[1,2,3]', '[1.5, 2]', '[true, 2]', '[-1, 2]',
                  '[1001, 2]', '["1", 2]', '[0, 0]', '[NaN, 2]', 'note [1, 2]'):
            with self.subTest(s=s), self.assertRaises(InvalidPoint):
                parse(reply(s), arrays=True)
        with self.assertRaises(InvalidPoint):
            parse(reply('[878, 145]'))

    def test_qwen_standard_openai_payload_and_local_image(self):
        uri = 'data:image/jpeg;base64,AA=='
        for model in QWEN:
            before = request(model, '三个点')
            after = request(model, '三个点', uri)
            for body in (before, after):
                self.assertNotIn('vl_high_resolution_images', body)
                self.assertNotIn('extra_body', body)
                self.assertNotIn('response_format', body)
            self.assertEqual(after['messages'][0]['content'][0]['image_url']['url'], uri)
        for model in GEMINI + OMNI:
            self.assertNotIn('vl_high_resolution_images', json.dumps(Codec(model).setup()))

    def test_boundaries(self):
        self.assertEqual(parse(reply('{"x":125,"y":900}')), (125, 900))
        self.assertEqual(parse(reply('```json\n{"x":1,"y":1000}\n```')), (1, 1000))
        self.assertEqual(pixel((1000, 1000), (3024, 1964)), (3023, 1963))
        self.assertEqual(pixel((500, 250), (3024, 1964)), (1512, 491))
        self.assertEqual(pixel((500, 250), (1512, 982)), (756, 245))

    def test_malformed_and_pixel_space(self):
        for s in ('', 'hello', '{}', 'null', '[]', '{"x":0,"y":0}', '{"x":5.5,"y":89}',
                  '{"x":9,"y":true}', '{"x":-1,"y":19}', '{"x":"50","y":78}',
                  '{"x":1001,"y":1}', '{"x":8,"y":8,"x":5}', '{"x":1,"y":5,"cmd":"x"}',
                  'before {"x":1,"y":2}', '{"x":NaN,"y":2}'):
            with self.subTest(s=s), self.assertRaises(InvalidPoint):
                parse(reply(s))
        truncated = reply('{"x":123,"y":555}')
        truncated['choices'][0]['finish_reason'] = 'length'
        for item in ({}, truncated, None, {'choices': []}):
            with self.assertRaises(InvalidPoint):
                parse(item)

    def test_finish_reason_required(self):
        for reason in (None, 'length', 'tool_calls', 'content_filter', ''):
            choice = reply('{"x":10,"y":20}')['choices'][0]
            if reason is None:
                del choice['finish_reason']
            else:
                choice['finish_reason'] = reason
            with self.subTest(reason=reason), self.assertRaisesRegex(InvalidPoint, 'incomplete'):
                parse({'choices': [choice]})

    def test_projection_type_and_extent(self):
        for point, size in [((True, 10), (12, 15)), ((10, 9), (20.0, 40)), ((0, 2), (1, 0)),
                            ((-1, 3), (5, 6)), ((1, 1001), (7, 8))]:
            with self.assertRaises(ValueError):
                pixel(point, size)
        for w, h in ((1, 1), (1280, 720), (2880, 1800), (3024, 1964), (1691, 3201)):
            xs = [pixel((i, 500), (w, h))[0] for i in range(1001)]
            self.assertEqual((xs[0], xs[-1]), (0, w - 1))
            self.assertEqual(xs, sorted(xs))

    def test_target_display_boundaries(self):
        self.assertEqual(target_text('  查找  '), '查找')
        for value in ('A\nB', 'A\x00B', 'A\u2028B', 'A\u202eB', 'A\ud800B', 'x' * 241, True):
            with self.assertRaisesRegex(ValueError, 'bad_target'):
                target_text(value)

    def test_request_boundary(self):
        with self.assertRaises(ValueError):
            request(HOLO[0], 'Search', 'https://some.example/pic')
        with self.assertRaises(ValueError):
            request('other', 'OK')
        with self.assertRaises(ValueError):
            request(QWEN[0], '')


class Sessions(unittest.TestCase):
    def setUp(self):
        self.e = Engine()

    def remote(self, data):
        return self.e.handle(dict(type='remote', payload=data))

    def test_gemini_lifecycle(self):
        self.assertEqual(self.e.handle(dict(type='frame', data='x')), [])
        setup = online(self.e)['setup']
        self.assertEqual(setup['generationConfig']['responseModalities'], ['AUDIO'])
        self.assertEqual(setup['generationConfig']['speechConfig']['languageCode'], 'zh-Hans')
        self.assertEqual(setup['contextWindowCompression'], {'slidingWindow': {}})
        self.assertNotIn('inputAudioTranscription', setup)
        self.assertEqual(setup['tools'][0]['functionDeclarations'][0]['behavior'], 'NON_BLOCKING')
        frame = self.e.handle(dict(type='frame', data='image'))
        self.assertEqual(frame[0]['payload']['realtimeInput']['video']['mimeType'], 'image/jpeg')
        self.assertIn('audio', self.e.handle(dict(type='mic', data='AA=='))[0]['payload']['realtimeInput'])
        self.assertIn('text', self.e.handle(dict(type='text', text='解释它'))[0]['payload']['realtimeInput'])
        job = self.remote(google_tool())[0]
        self.assertEqual(job['origin'], 'voice')
        self.assertTrue(job['click'])
        self.assertEqual(self.remote(google_tool()), [])
        result = self.e.handle(dict(type='answers', id=job['id'], entries=[{
            'model': HOLO[0], 'body': reply('{"x":500,"y":200}'), 'ms': 431}]))
        self.assertEqual(result[0]['rows'][0]['y'], 200)
        out = self.e.handle(dict(type='finish', id=job['id'], status='preview_only'))
        codec = self.e.codec
        saved, codec.voice_events = codec.voice_events, True
        out += self.remote({'serverContent': {'turnComplete': True}})
        codec.voice_events = saved
        ff = out[0]['payload']['toolResponse']['functionResponses'][0]
        self.assertEqual((ff['id'], ff['response']['status']), ('c0', 'preview_only'))
        self.assertEqual(self.e.handle(dict(type='finish', id=job['id'], status='posted')), [])

    def test_caption_history_stream(self):
        for google in (True, False):
            online(self.e, google)
            for number in (1, 2):
                rid = str(number)
                if not google:
                    self.remote({'type': 'response.created', 'response': {'id': rid}})
                chunks = ['开头', '屏幕内容' * 180, '\n', ' ', '结尾']
                received = []
                for text in chunks:
                    msg = ({'serverContent': {'outputTranscription': {'text': text}}} if google else
                           dict(type='response.audio_transcript.delta', response_id=rid, delta=text))
                    row, = self.remote(msg)
                    self.assertEqual(row['reply'], number)
                    received.append(row['delta'])
                self.assertEqual(''.join(received), ''.join(chunks))
                self.remote({'serverContent': {'turnComplete': True}} if google else
                            {'type': 'response.done', 'response': {'id': rid, 'status': 'completed'}})
            self.e.handle({'type': 'close'})

    def test_playback_and_transcript(self):
        online(self.e)
        result = self.remote({'serverContent': {'modelTurn': {'parts': [
            {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': 'AA=='}},
            {'text': 'hidden', 'thought': True}]}, 'outputTranscription': {'text': '好'}}})
        self.assertEqual(result, [{'type': 'audio', 'data': 'AA=='}, {'type': 'caption', 'text': '好', 'delta': '好', 'reply': 1}])
        self.assertEqual(self.remote({'goAway': {}})[0]['code'], 'expired')

    def test_interrupt_clears_current_and_late_results(self):
        online(self.e)
        uid = self.remote(google_tool())[0]['id']
        r = self.remote({'serverContent': {'interrupted': True}})
        self.assertEqual([o['type'] for o in r], ['interrupt', 'clear', 'wire'])
        self.assertEqual(self.e.handle(dict(type='answers', id=uid, entries=[])), [])
        self.assertIsNone(self.e.pending)

    def test_revoked_calls_get_no_wire_reply(self):
        online(self.e)
        self.remote(google_tool())
        self.assertEqual(self.remote({'toolCallCancellation': {'ids': ['other']}}), [])
        self.assertEqual(self.remote({'toolCallCancellation': {'ids': ['c0']}}), [{'type': 'clear', 'id': '1'}])

    def test_reject_sensitive_and_unsupported(self):
        online(self.e)
        for i, t in enumerate(('删除文件', '授权此应用', 'Pay now', '发送消息', '提交')):
            output = self.remote(google_tool(str(i), t))
            self.assertEqual(output[0], {'type': 'hint', 'code': 'sensitive'})
            self.assertNotIn('capture', [m['type'] for m in output])
            self.assertIsNone(self.e.pending)
        cmd = google_tool('x')
        cmd['toolCall']['functionCalls'][0]['args']['x'] = 1
        self.assertNotIn('capture', [o['type'] for o in self.remote(cmd)])
        cmd = google_tool('y')
        cmd['toolCall']['functionCalls'][0]['name'] = 'unknown'
        self.assertEqual(self.remote(cmd)[0]['type'], 'hint')

    def test_qwen_no_image_before_audio(self):
        setup = online(self.e, False)['session']
        self.assertEqual(setup['tools'][0]['function']['name'], 'locate_target')
        self.assertEqual(setup['audio']['input']['format']['sample_rate'], 16000)
        self.assertEqual(setup['audio']['output']['format']['sample_rate'], 24000)
        img = dict(type='frame', data='ABCD')
        self.assertFalse(self.e.handle(img))
        self.assertEqual(self.e.handle(dict(type='mic', data='xxx'))[0]['payload']['type'], 'input_audio_buffer.append')
        self.assertFalse(self.e.handle(dict(type='frame', data='a' * 250000)))
        self.assertEqual(self.e.handle(img)[0]['payload']['type'], 'input_image_buffer.append')
        self.remote({'type': 'input_audio_buffer.committed'})
        self.assertFalse(self.e.handle(img))

    def test_qwen_deferred_followup(self):
        online(self.e, False)
        self.remote({'type': 'response.created', 'response': {'id': 'r'}})
        self.assertFalse(self.remote({'type': 'response.function_call_arguments.delta'}))
        job = self.remote(dict(type='response.function_call_arguments.done', response_id='r', call_id='call',
            name='locate_target', arguments='{"target":"蓝色文件夹","action":"point"}'))[0]
        self.assertFalse(job['click'])
        out = self.e.handle(dict(type='finish', id=job['id'], status='preview_only'))
        self.assertEqual(len(out), 1)
        self.assertEqual(out[0]['payload']['item']['call_id'], 'call')
        done = {'type': 'response.done', 'response': {'id': 'r', 'status': 'completed'}}
        self.assertEqual(self.remote(done)[0]['payload']['type'], 'response.create')
        self.assertFalse(self.remote(done))

    def test_qwen_name_on_item_event(self):
        online(self.e, False)
        self.remote({'type': 'response.created', 'response': {'id': 'r'}})
        args = json.dumps(dict(action='point', target='工具栏的加号'))
        for uid in ['one', 'two']:
            self.remote({'type': 'conversation.item.created', 'item':
                         {'type': 'function_call', 'name': 'locate_target', 'call_id': uid}})
        result = self.remote(dict(type='response.function_call_arguments.done', response_id='r',
                                  call_id='one', arguments=args))
        self.assertEqual(result[0]['target'], '工具栏的加号')
        mismatch = self.remote(dict(type='response.function_call_arguments.done', response_id='r',
                                    call_id='two', arguments=args, name='cancel_target'))
        self.assertIn({'type': 'hint', 'code': 'bad_tool'}, mismatch)
        self.assertIn({'type': 'clear', 'id': result[0]['id']}, mismatch)
        self.assertIsNone(self.e.pending)

    def test_qwen_old_turn_audio_rejected(self):
        online(self.e, False)
        self.remote({'type': 'response.created', 'response': {'id': 'r'}})
        self.remote({'type': 'input_audio_buffer.speech_started'})
        self.assertFalse(self.remote({'type': 'response.audio.delta', 'delta': 'ABC', 'response_id': 'r'}))
        self.assertFalse(self.remote({'type': 'response.function_call_arguments.done', 'response_id': 'r'}))
        self.remote({'type': 'input_audio_buffer.speech_stopped'})
        # No unscoped tail is allowed between VAD and the next response.created.
        self.assertFalse(self.remote({'type': 'response.audio_transcript.delta', 'delta': 'late'}))
        self.remote({'type': 'response.created', 'response': {'id': 'new'}})
        self.assertFalse(self.remote({'type': 'response.done', 'response': {'id': 'r', 'status': 'cancelled'}}))
        self.assertEqual(self.e.codec.response_id, 'new')
        self.assertFalse(self.remote({'type': 'response.audio_transcript.delta', 'delta': 'unscoped'}))
        self.assertEqual(self.remote({'type': 'response.audio_transcript.delta', 'response_id': 'new',
                                      'delta': 'hi'}), [{'type': 'caption', 'text': 'hi', 'delta': 'hi', 'reply': 1}])

    def test_qwen_only_scoped_audio_and_captions_can_play(self):
        for model in OMNI:
            with self.subTest(model=model):
                self.e.handle(dict(type='open', model=model))
                self.remote({'type': 'session.created'})
                self.remote({'type': 'session.updated'})
                self.remote({'type': 'response.created', 'response': {'id': 'live'}})
                for kind in ('response.audio.delta', 'response.output_audio.delta',
                             'response.audio_transcript.delta', 'response.output_audio_transcript.delta',
                             'response.text.delta', 'response.output_text.delta'):
                    audio = kind.endswith('audio.delta')
                    part = {'type': kind, 'delta': 'AA==' if audio else '好'}
                    for fields in ({}, {'response_id': 'other'}, {'response': {'id': 'live'}}):
                        self.assertEqual(self.remote({**part, **fields}), [])
                    current = self.remote(dict(part, response_id='live'))
                    self.assertEqual(current[0]['type'], 'audio' if audio else 'caption')
                self.assertEqual(self.e.codec.transcript, '好' * 4)

    def test_qwen_tool_requires_a_matching_response_id(self):
        msg = dict(type='response.function_call_arguments.done', call_id='tool', name='locate_target',
                   arguments='{"target":"侧栏","action":"point"}')
        for fields in ({}, {'response': {'id': 'r'}}, {'response_id': None}, {'response_id': '   '},
                       {'response_id': 1}, {'response_id': 'r\n'}, {'response_id': 'x' * 257},
                       {'response_id': 'r', 'response': {'id': 'mismatch'}}):
            with self.subTest(fields=fields):
                online(self.e, False)
                self.remote({'type': 'response.created', 'response': {'id': 'r'}})
                self.assertEqual(self.remote({**msg, **fields}), [{'type': 'fault', 'code': 'protocol'}])
                self.assertIsNone(self.e.pending)
                self.assertIsNone(self.e.codec)

    def test_qwen_malformed_done_revokes_review_instead_of_resuming(self):
        for fields in ({'response': {'id': 'r'}}, {'response': {'status': 'completed'}},
                       {'response': None}, {'response': {'id': 'r', 'status': 'in_progress'}},
                       {'response_id': 'other', 'response': {'id': 'r', 'status': 'completed'}}):
            with self.subTest(fields=fields):
                online(self.e, False)
                self.remote({'type': 'response.created', 'response': {'id': 'r'}})
                job = self.remote(dict(type='response.function_call_arguments.done', response_id='r',
                    call_id='tool', name='locate_target', arguments='{"target":"侧栏","action":"click"}'))[0]
                out = self.remote({'type': 'response.done', **fields})
                self.assertEqual(out, [{'type': 'clear', 'id': job['id']}, {'type': 'fault', 'code': 'protocol'}])
                self.assertFalse(self.e.handle(dict(type='finish', id=job['id'], status='posted')))
                self.assertIsNone(self.e.pending)
                self.assertIsNone(self.e.codec)

    def test_qwen_cancel_after_preview_blocks_deferred_speech(self):
        for by_voice in (False, True):
            with self.subTest(by_voice=by_voice):
                online(self.e, False)
                self.remote({'type': 'response.created', 'response': {'id': 'r'}})
                job = self.remote(dict(type='response.function_call_arguments.done', response_id='r',
                    call_id='tool', name='locate_target', arguments='{"target":"侧栏","action":"point"}'))[0]
                self.e.handle(dict(type='answers', id=job['id'], entries=[{
                    'model': HOLO[0], 'body': reply('{"x":125,"y":200}')}]))
                out = self.e.handle(dict(type='finish', id=job['id'], status='preview_only'))
                self.assertEqual([o['payload']['type'] for o in out], ['conversation.item.create'])
                self.assertIsNone(self.e.pending)
                self.assertTrue(self.e.codec.need_continue)
                if by_voice:
                    cancel = self.remote(dict(type='response.function_call_arguments.done', response_id='r',
                                         call_id='cancel', name='cancel_target', arguments='{}'))
                    self.assertIn({'type': 'dismiss'}, cancel)
                else:
                    self.assertFalse(self.e.handle({'type': 'cancel'}))
                self.assertFalse(self.e.codec.need_continue)
                self.assertFalse(self.remote({'type': 'response.done', 'response': {'id': 'r', 'status': 'completed'}}))
                self.assertFalse(self.e.codec.in_turn)

    def test_qwen_cancel_stops_a_followup_already_in_flight(self):
        online(self.e, False)
        self.remote({'type': 'response.created', 'response': {'id': 'original'}})
        call = dict(type='response.function_call_arguments.done', response_id='original',
                    call_id='one', name='locate_target', arguments='{"target":"侧栏","action":"point"}')
        job = self.remote(call)[0]
        self.remote({'type': 'response.done', 'response': {'id': 'original', 'status': 'completed'}})
        self.e.handle(dict(type='answers', id=job['id'], entries=[{
            'model': HOLO[0], 'body': reply('{"x":112,"y":205}')}]))
        out = self.e.handle(dict(type='finish', id=job['id'], status='preview_only'))
        self.assertEqual(out[-1]['payload'], {'type': 'response.create'})
        self.e.handle({'type': 'cancel'})
        self.assertFalse(self.remote({'type': 'response.created', 'response': {'id': 'late'}}))
        self.assertFalse(self.remote({'type': 'response.audio.delta', 'response_id': 'late', 'delta': 'AA=='}))
        self.assertFalse(self.remote(dict(call, call_id='tail', response_id='late')))
        self.assertTrue(self.e.handle(dict(type='mic', data='AQ==')))
        self.remote({'type': 'input_audio_buffer.speech_started'})
        self.remote({'type': 'input_audio_buffer.speech_stopped'})
        self.remote({'type': 'response.created', 'response': {'id': 'new'}})
        self.assertFalse(self.remote({'type': 'response.audio.delta', 'response_id': 'late', 'delta': 'AA=='}))
        self.assertEqual(self.remote(dict(call, call_id='two', response_id='new'))[0]['type'], 'capture')

    def test_qwen_cancel_retires_active_response_until_next_speech(self):
        online(self.e, False)
        self.remote({'type': 'response.created', 'response': {'id': 'one'}})
        call = dict(type='response.function_call_arguments.done', response_id='one',
                    call_id='original', name='locate_target', arguments='{"target":"侧栏","action":"click"}')
        job = self.remote(call)[0]
        self.remote(dict(type='response.text.delta', response_id='one', delta='旧字幕'))
        cancel = self.e.handle(dict(type='cancel'))
        self.assertEqual(cancel[0], {'type': 'clear', 'id': job['id']})
        self.assertEqual([o['payload']['type'] for o in cancel[1:]], ['conversation.item.create'])
        self.assertIsNone(self.e.codec.response_id)
        self.assertEqual(self.e.codec.transcript, '')
        self.assertFalse(self.e.handle(dict(type='cancel')))
        self.assertFalse(self.e.handle(dict(type='finish', id=job['id'], status='posted')))
        for tail in ('speech_stopped', 'committed'):
            self.remote({'type': 'input_audio_buffer.' + tail})
            self.assertFalse(self.remote({'type': 'response.created', 'response': {'id': tail}}))
            self.assertFalse(self.remote(dict(call, call_id=tail, response_id=tail)))
            self.assertFalse(self.remote(dict(type='response.text.delta', response_id=tail, delta='尾音')))
        self.assertTrue(self.e.handle(dict(type='mic', data='AA==')))
        self.remote({'type': 'input_audio_buffer.speech_started'})
        self.remote({'type': 'input_audio_buffer.committed'})
        self.remote({'type': 'response.created', 'response': {'id': 'next'}})
        for old in ('one', 'speech_stopped', 'committed'):
            self.assertFalse(self.remote({'type': 'response.created', 'response': {'id': old}}))
        self.assertEqual(self.remote(dict(type='response.text.delta', response_id='next', delta='新')),
                         [{'type': 'caption', 'text': '新', 'delta': '新', 'reply': 2}])

    def test_gemini_cancel_keeps_mic_and_reopens_only_at_turn_boundary(self):
        for vad in (False, True):
            with self.subTest(vad=vad):
                self.e = Engine()
                online(self.e)
                if vad:
                    for moment in ('ACTIVITY_START', 'ACTIVITY_END'):
                        self.remote({'voiceActivity': {'type': moment}})
                job = self.remote(google_tool('initial'))[0]
                out = self.e.handle({'type': 'cancel'})
                self.assertEqual(out[0], {'type': 'clear', 'id': job['id']})
                result = out[1]['payload']['toolResponse']['functionResponses'][0]
                self.assertEqual((result['scheduling'], result['response']['status']), ('SILENT', 'cancelled'))
                self.assertTrue(self.e.handle(dict(type='mic', data='AA==')))
                self.assertFalse(self.remote(google_tool('late')))
                self.assertFalse(self.remote({'serverContent': {'outputTranscription': {'text': '旧字幕'}}}))
                self.remote({'serverContent': {'turnComplete': True}})
                if vad:
                    self.remote({'voiceActivity': {'type': 'ACTIVITY_END'}})
                    self.assertFalse(self.remote(google_tool('after_end')))
                    self.remote({'voiceActivity': {'type': 'ACTIVITY_START'}})
                    self.assertFalse(self.remote(google_tool('while_speaking')))
                    self.remote({'voiceActivity': {'type': 'ACTIVITY_END'}})
                self.assertEqual(self.remote(google_tool('new'))[0]['type'], 'capture')

    def test_gemini_voice_cancel_does_not_rearm_at_partial_completion(self):
        online(self.e)
        self.remote(google_tool('locate'))
        cancelled = self.remote({'toolCall': {'functionCalls': [{'id': 'stop', 'name': 'cancel_target'}]}})
        self.assertIn({'type': 'dismiss'}, cancelled)
        self.assertIsNone(self.e.pending)
        replies = [o['payload']['toolResponse']['functionResponses'][0] for o in cancelled if o['type'] == 'wire']
        self.assertEqual([(r['id'], r['scheduling']) for r in replies], [('locate', 'SILENT'), ('stop', 'SILENT')])
        self.remote({'serverContent': {'turnComplete': True, 'interactionStatus': 'IN_PROGRESS'}})
        self.assertFalse(self.remote(google_tool('late')))
        self.assertFalse(self.remote({'serverContent': {'modelTurn': {'parts': [
            {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': 'AA=='}}]}}}))
        self.remote({'serverContent': {'turnComplete': True, 'interactionStatus': 'IDLE'}})
        self.assertEqual(self.remote(google_tool('fresh'))[0]['type'], 'capture')

    def test_cancelled_session_state_never_crosses_a_reconnect(self):
        for google in (False, True):
            with self.subTest(google=google):
                online(self.e, google)
                self.e.handle({'type': 'cancel'})
                self.e.handle({'type': 'close'})
                self.assertFalse(self.e.handle(dict(type='mic', data='AA==')))
                online(self.e, google)
                if google:
                    answer = self.remote(google_tool('new'))
                else:
                    self.remote({'type': 'response.created', 'response': {'id': 'new'}})
                    answer = self.remote(dict(type='response.function_call_arguments.done', response_id='new',
                        call_id='next', name='locate_target', arguments='{"target":"搜索图标","action":"point"}'))
                self.assertEqual(answer[0]['type'], 'capture')
                self.e.handle({'type': 'close'})

    def test_gemini_cancel_after_finished_turn_does_not_swallow_next_request(self):
        online(self.e)
        self.remote(google_tool('initial'))
        self.remote({'serverContent': {'turnComplete': True, 'interactionStatus': 'IDLE'}})
        self.e.handle({'type': 'cancel'})
        self.assertEqual(self.remote(google_tool('next'))[0]['type'], 'capture')

    def test_qwen_result_after_done(self):
        codec = Codec(OMNI[0])
        self.assertFalse(codec.media('mic', 'data'))
        self.assertFalse(codec.consume({'type': 'session.updated'}))
        update = codec.consume({'type': 'session.created'})
        self.assertEqual(update[0]['payload']['type'], 'session.update')
        self.assertFalse(codec.consume({'type': 'session.created'}))
        self.assertEqual(codec.consume({'type': 'session.updated'}), [{'type': 'online'}])
        self.assertEqual([o['payload']['type'] for o in codec.result('id', 'locate_target', 'posted')],
                         ['conversation.item.create', 'response.create'])

    def test_compare_missing_result_and_changed_model(self):
        self.e.handle(dict(type='configure', holo=HOLO[1], qwen=QWEN[1], primary='qwen'))
        a = self.e.handle(dict(type='probe', target='A', click=True))[0]
        self.assertEqual(a['requests'][0]['model'], QWEN[1])
        b = self.e.handle(dict(type='probe', target='B', click=True, compare=True))
        self.assertEqual(b[0]['type'], 'clear')
        b = b[1]
        self.assertFalse(b['click'])
        self.assertFalse(self.e.handle(dict(type='answers', id=a['id'], entries=[])))
        entries = [dict(model=QWEN[1], body=reply('{"x":24,"y":37}'), ms=500)]
        out = self.e.handle(dict(type='answers', id=b['id'], entries=entries))[0]
        self.assertEqual(out['rows'][0]['code'], 'unavailable')
        self.assertEqual(out['rows'][1]['x'], 24)
        self.assertFalse(self.e.handle(dict(type='answers', id=b['id'], entries=entries)))

    def test_gemini_vad_is_not_a_transcript(self):
        online(self.e)
        self.assertEqual(self.remote({'voiceActivity': {'type': 'ACTIVITY_START'}}), [{'type': 'interrupt'}])
        self.assertFalse(self.remote(google_tool('during')))
        self.assertFalse(self.remote({'voiceActivity': {'type': 'ACTIVITY_END'}}))
        job = self.remote(google_tool('one'))[0]
        self.assertEqual(job['callID'], 'one')
        self.assertFalse(self.remote({'serverContent': {'inputTranscription': {'text': '旧的输入'}}}))
        self.assertEqual(self.e.pending.uid, job['id'])
        out = self.remote({'voiceActivity': {'type': 'ACTIVITY_START'}})
        self.assertIn({'type': 'clear', 'id': job['id']}, out)
        self.assertIsNone(self.e.pending)
        self.remote({'voiceActivity': {'type': 'ACTIVITY_END'}})
        self.assertEqual(self.remote(google_tool('two'))[0]['type'], 'capture')

    def test_gemini_revocation_before_call_and_multiple_calls(self):
        online(self.e)
        self.remote({'toolCallCancellation': {'ids': ['early']}})
        self.assertFalse(self.remote(google_tool('early')))
        batch = google_tool('a')
        batch['toolCall']['functionCalls'].extend(google_tool('b')['toolCall']['functionCalls'])
        out = self.remote(batch)
        self.assertNotIn('capture', [o['type'] for o in out])
        self.assertIn({'type': 'dismiss'}, out)
        self.assertIsNone(self.e.pending)
        self.assertFalse(self.remote(google_tool('b')))
        self.assertNotIn('capture', [o['type'] for o in self.remote(google_tool('c'))])
        self.remote({'serverContent': {'turnComplete': True}})
        self.assertEqual(self.remote(google_tool('d'))[0]['type'], 'capture')

    def test_gemini_interrupt_suppresses_tail(self):
        online(self.e)
        self.remote({'serverContent': {'interrupted': True}})
        self.assertFalse(self.remote({'serverContent': {'outputTranscription': {'text': 'late'}}}))
        self.assertFalse(self.remote(google_tool('late')))
        self.remote({'serverContent': {'turnComplete': True}})
        self.assertEqual(self.remote(google_tool('fresh'))[0]['type'], 'capture')

    def test_disallow_secondary_targets_within_turn(self):
        online(self.e)
        job = self.remote(google_tool('first'))[0]
        out = self.remote(google_tool('second'))
        self.assertIn({'type': 'clear', 'id': job['id']}, out)
        self.assertNotIn('capture', [m['type'] for m in out])
        self.assertIsNone(self.e.pending)
        self.assertFalse(self.e.handle(dict(type='finish', status='posted', id=job['id'])))
        self.remote({'serverContent': {'turnComplete': True}})
        self.assertEqual(self.remote(google_tool('third'))[0]['type'], 'capture')

    def test_sensitive_and_invalid_after_valid_request(self):
        for uid, text in [('x', 'ＰＡＹ now'), ('y', 'A\u202eB'), ('\t', '设置'), ('   ', '查找')]:
            online(self.e)
            one = self.remote(google_tool('first'))[0]
            out = self.remote(google_tool(uid, text))
            self.assertIn({'type': 'clear', 'id': one['id']}, out)
            self.assertNotIn('capture', [m['type'] for m in out])
            self.assertIsNone(self.e.pending)

    def test_qwen_response_cancelled_and_failed(self):
        for status in ('cancelled', 'canceled', 'incomplete', 'failed'):
            with self.subTest(status=status):
                online(self.e, False)
                self.remote({'type': 'response.created', 'response': {'id': 'r1'}})
                job = self.remote(dict(type='response.function_call_arguments.done', call_id='c1',
                    response_id='r1', name='locate_target', arguments='{"target":"蓝色","action":"click"}'))[0]
                self.assertEqual((job['callID'], job['responseID']), ('c1', 'r1'))
                out = self.remote({'type': 'response.done', 'response': {'id': 'r1', 'status': status}})
                self.assertIn({'type': 'clear', 'id': job['id']}, out)
                self.assertNotIn('wire', [m['type'] for m in out])
                self.assertIn('fault' if status == 'failed' else 'interrupt', [m['type'] for m in out])
                self.assertIsNone(self.e.pending)
                self.assertFalse(self.e.handle(dict(type='answers', id=job['id'], entries=[])))

    def test_qwen_no_followup_on_cancelled_response(self):
        online(self.e, False)
        self.remote({'type': 'response.created', 'response': {'id': 'r1'}})
        self.e.codec.result('a', 'locate_target', 'preview_only')
        self.assertTrue(self.e.codec.need_continue)
        self.assertEqual(self.remote({'type': 'response.done', 'response': {'id': 'r1', 'status': 'cancelled'}}),
                         [{'type': 'interrupt'}])
        self.assertFalse(self.e.codec.need_continue)
        self.assertFalse(self.e.codec.in_turn)

    def test_qwen_retirement_is_bounded(self):
        online(self.e, False)
        for i in range(350):
            rid = str(i)
            self.remote({'type': 'response.created', 'response': {'id': rid}})
            self.remote({'type': 'response.done', 'response': {'id': rid, 'status': 'completed'}})
            self.assertFalse(self.remote({'type': 'response.audio.delta', 'response_id': rid, 'delta': 'AA=='}))
        self.assertEqual(len(self.e.codec.old_responses), 256)
        self.assertNotIn('0', self.e.codec.old_responses)
        self.assertIn('349', self.e.codec.old_responses)
        self.remote({'type': 'response.created', 'response': {'id': 'current'}})
        self.assertFalse(self.remote({'type': 'response.done', 'response': {'id': '0', 'status': 'failed'}}))
        self.assertEqual(self.e.codec.response_id, 'current')

    def test_qwen_duplicate_arg_and_followup(self):
        online(self.e, False)
        self.remote({'type': 'response.created', 'response': {'id': 'r'}})
        args = '{"target":"A","action":"point","action":"click"}'
        bad = self.remote(dict(type='response.function_call_arguments.done', response_id='r', call_id='invalid',
                               name='locate_target', arguments=args))
        self.assertIn({'type': 'hint', 'code': 'bad_tool'}, bad)
        self.assertIsNone(self.e.pending)
        cmd = dict(type='response.function_call_arguments.done', response_id='r', call_id='valid',
                   name='locate_target', arguments='{"target":"A","action":"point"}')
        job = self.remote(cmd)[0]
        self.remote({'type': 'response.done', 'response': {'id': 'r', 'status': 'completed'}})
        out = self.e.handle(dict(type='finish', id=job['id'], status='preview_only'))
        self.assertEqual(out[-1]['payload']['type'], 'response.create')
        self.remote({'type': 'response.created', 'response': {'id': 'followup'}})
        repeat = self.remote(dict(cmd, response_id='followup', call_id='repeat'))
        self.assertNotIn('capture', [m['type'] for m in repeat])
        self.assertIn({'type': 'hint', 'code': 'bad_tool'}, repeat)
        self.remote({'type': 'input_audio_buffer.speech_started'})
        self.remote({'type': 'input_audio_buffer.committed'})
        self.remote({'type': 'response.created', 'response': {'id': 'fresh'}})
        self.assertEqual(self.remote(dict(cmd, response_id='fresh', call_id='new'))[0]['type'], 'capture')

    def test_ambiguous_answers_cannot_be_posted(self):
        online(self.e)
        job = self.remote(google_tool())[0]
        rows = [dict(model=HOLO[0], body=reply('{"x":1,"y":8}'))] * 2
        result = self.e.handle(dict(type='answers', id=job['id'], entries=rows))[0]
        self.assertFalse(result['click'])
        self.assertEqual(result['rows'][0]['code'], 'protocol')
        done = self.e.handle(dict(type='finish', id=job['id'], status='posted'))[0]
        self.assertEqual(done['payload']['toolResponse']['functionResponses'][0]['response']['status'], 'rejected')

    def test_sanitize_errors(self):
        online(self.e)
        self.assertEqual(self.remote({'error': {'code': 429, 'message': 'private text'}}),
                         [{'type': 'fault', 'code': 'http429'}])

    def test_takeover_fences_late_tools_even_at_current_epoch(self):
        commands = [dict(type='open', protocol='bidi', model='future/unknown', desktop=True, epoch=6),
                    dict(type='remote', payload={'setupComplete': {}}, epoch=6),
                    dict(type='remote', payload=google_tool('first', action='point'), epoch=6),
                    dict(type='takeover', epoch=7),
                    dict(type='answers', entries=[], id='1', epoch=6),
                    dict(type='text', text='只解释', epoch=7),
                    dict(type='remote', payload=google_tool('late'), epoch=7),
                    dict(type='remote', payload=google_tool('new-id', action='point'), epoch=7)]
        sink = io.BytesIO()
        loop(io.BytesIO(b''.join(json.dumps(c).encode() + b'\n' for c in commands)), sink)
        events = [json.loads(line) for line in sink.getvalue().splitlines()]
        self.assertEqual([e['type'] for e in events[:4]], ['ready', 'wire', 'online', 'capture'])
        self.assertEqual([e['type'] for e in events[4:]], ['clear', 'wire', 'wire', 'wire', 'wire'])
        self.assertTrue(all(e['epoch'] == 7 for e in events[4:]))
        self.assertEqual(events[6]['payload']['realtimeInput']['text'], '只解释')
        for i in (5, 7, 8):
            response, = events[i]['payload']['toolResponse']['functionResponses']
            self.assertEqual(response['response'], {'status': 'user_in_control'})
            self.assertEqual(response['scheduling'], 'SILENT')

    def test_utf8_event_stream_and_epoch(self):
        commands = [dict(type='configure', primary='holo', holo=HOLO[0], qwen=QWEN[0], epoch=76),
                    dict(type='probe', target='查找', epoch=81, compare=True),
                    dict(type='cancel', epoch=82),
                    dict(type='answers', entries=[], id='1', epoch=81)]
        source = io.BytesIO(b''.join((json.dumps(c, ensure_ascii=False) + '\n').encode() for c in commands))
        sink = io.BytesIO()
        loop(source, sink)
        messages = [json.loads(line) for line in sink.getvalue().splitlines()]
        self.assertEqual([m['type'] for m in messages], ['ready', 'capture', 'clear'])
        self.assertEqual((messages[1]['target'], messages[1]['epoch'], messages[2]['epoch']), ('查找', 81, 82))
        self.assertEqual([row['model'] for row in messages[1]['requests']], [HOLO[0], QWEN[0]])

    # This checks the actual child flags and JSONL pipe, not the AppKit host.
    # Run it on every supported Python platform, including Windows.
    def test_wire_isolated_subprocess(self):
        p = subprocess.run([sys.executable, '-B', '-I', '-S', '-u', str(ROOT / 'core' / 'engine.py')],
            input=(json.dumps(dict(type='probe', target='查找', epoch=81), ensure_ascii=False) + '\n').encode(),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True, timeout=5)
        messages = [json.loads(line) for line in p.stdout.splitlines()]
        self.assertEqual(messages[0], {'type': 'ready', 'version': 1})
        self.assertEqual((messages[1]['target'], messages[1]['epoch']), ('查找', 81))
        self.assertFalse(p.stderr)

    def test_corrupt_stream(self):
        sink = io.BytesIO()
        loop(io.BytesIO(b'not-json\n{"type":"cancel"}\n'), sink)
        self.assertEqual(json.loads(sink.getvalue().splitlines()[1])['type'], 'fault')


if __name__ == '__main__':
    unittest.main()

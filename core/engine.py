"""Qura protocol v1. One line per event. No microphone, OS control, keys or sockets."""
from __future__ import annotations

import json
import re
import sys
import unicodedata
from collections import deque
from dataclasses import dataclass
from pathlib import Path

if __package__:
    from .ground import HOLO, QWEN, InvalidPoint, parse, request, target_text
    from .realtime import Codec, event
else:
    # The host starts Python in isolated mode (-I) and does not rely on the cwd.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from ground import HOLO, QWEN, InvalidPoint, parse, request, target_text
    from realtime import Codec, event

SENSITIVE = re.compile(
    r'支付|购买|转账|付款|交易|密码|验证码|授权|允许|删除|清空|废纸篓|发送|提交|发布|确认订单|'
    r'口令|充值|汇款|信任|同意|订阅|安装|登录|解锁|退出账号|注销|格式化|永久|抹掉|'
    r'password|passcode|unlock|authenticat|authoriz|allow|approve|trust|install|sign in|log in|'
    r'delete|erase|remove|trash|purchase|pay|checkout|buy|submit|send|publish|transfer|subscribe|otp', re.I)
ALLOWED_STATUS = {'preview_only', 'posted', 'rejected', 'cancelled', 'timeout', 'stale', 'unavailable'}


@dataclass
class Job:
    uid: str
    target: str
    models: tuple
    click: bool
    call: tuple | None
    presented: bool = False


class Engine:
    def __init__(self):
        self.holo, self.qwen, self.primary = HOLO[0], QWEN[0], 'holo'
        self.codec = None
        self.pending = None
        self.count = 0
        self.last_voice_turn = None
        self.recent = deque(maxlen=256)

    def reply(self, call, status, resume=True):
        if call and self.codec:
            return self.codec.result(*call, status=status, resume=resume)
        return []

    def abandon(self, status='cancelled', notify=True):
        job, self.pending = self.pending, None
        if job is None:
            return []
        out = [event('clear', id=job.uid)]
        if notify:
            out += self.reply(job.call, status, False)
        return out

    def locate(self, text, click, compare=False, call=None):
        out = self.abandon()
        try:
            target = target_text(text)
        except ValueError:
            return out + [event('hint', code='bad_target')] + self.reply(call, 'invalid_target', False)
        self.count += 1
        models = (self.holo, self.qwen) if compare else (
            self.holo if self.primary == 'holo' else self.qwen,)
        if SENSITIVE.search(unicodedata.normalize('NFKC', target)):
            # Do not forward a potentially sensitive description or a fresh
            # screenshot to a second service, even for a mark-only request.
            return out + [event('hint', code='sensitive')] + self.reply(call, 'rejected', False)
        if call:
            # Calls may arrive in different packets, including a tool follow-up.
            # Additional targets from the same recognized turn cancel the old
            # review, but must not cause another high-resolution upload.
            if self.last_voice_turn == self.codec.turn:
                return out + [event('dismiss'), event('hint', code='bad_tool')] + self.reply(call, 'rejected', False)
            self.last_voice_turn = self.codec.turn
        can_request = click and not compare
        self.pending = Job(str(self.count), target, models, bool(can_request), call)
        capture = event('capture', id=self.pending.uid, target=target,
                        click=self.pending.click, origin='voice' if call else 'manual',
                        requests=[request(m, target) for m in models])
        if call:
            capture['callID'] = call[0]
            if self.codec.response_id:
                capture['responseID'] = self.codec.response_id
        out.append(capture)
        return out

    def tool(self, info):
        name, uid, args = info['name'], info['id'], info['args']
        if not isinstance(uid, str) or not uid.strip() or len(uid) > 256 or not uid.isprintable():
            return self.abandon() + [event('hint', code='bad_tool')]
        if uid in self.recent:
            return []
        self.recent.append(uid)
        if name not in ('cancel_target', 'locate_target'):
            return self.abandon() + [event('hint', code='bad_tool')]
        call = uid, name
        if name == 'cancel_target':
            self.last_voice_turn = self.codec.turn
            self.codec.cancel_action()
            return self.abandon() + [event('dismiss')] + self.reply(call, 'cancelled', False)
        if (not isinstance(args, dict) or set(args) != {'target', 'action'} or
                args['action'] not in ('point', 'click')):
            return self.abandon() + [event('hint', code='bad_tool')] + self.reply(call, 'invalid_arguments', False)
        return self.locate(args['target'], args['action'] == 'click', call=call)

    def remote(self, data):
        out = []
        messages = self.codec.consume(data)
        tools = [m for m in messages if m['type'] == 'tool']
        if len(tools) > 1:
            # One speech request must not initiate a sequence of screenshots or clicks.
            # Cancel first; acknowledge valid IDs without acting on the ambiguous batch.
            self.last_voice_turn = self.codec.turn
            out += self.abandon() + [event('dismiss'), event('hint', code='bad_tool')]
            for m in tools:
                uid, name = m['id'], m['name']
                if (name in ('locate_target', 'cancel_target') and isinstance(uid, str)
                        and 0 < len(uid) <= 256 and uid.isprintable() and uid not in self.recent):
                    self.recent.append(uid)
                    out += self.reply((uid, name), 'rejected', False)
        for info in messages:
            kind = info['type']
            if kind == 'tool':
                if len(tools) == 1:
                    out += self.tool(info)
            elif kind == 'interrupt':
                out += [info] + self.abandon()
            elif kind == 'turn_cancelled':
                out += [event('interrupt')] + self.abandon(notify=False)
            elif kind == 'revoked':
                ids = info['ids']
                if isinstance(ids, list):
                    for uid in ids:
                        if isinstance(uid, str) and 0 < len(uid) <= 256 and uid not in self.recent:
                            self.recent.append(uid)
                    if self.pending and self.pending.call and self.pending.call[0] in ids:
                        out += self.abandon(notify=False)
            elif kind == 'hint' and info.get('code') == 'bad_tool':
                out += self.abandon() + [info]
            elif kind == 'fault':
                # Do not retain anything actionable after failed or expired turns.
                out += self.abandon(notify=False) + [info]
                self.codec = None
                return out
            else:
                out.append(info)
        return out

    def answers(self, entries):
        job = self.pending
        if job.presented:
            return []
        job.presented = True
        rows = []
        for name in job.models:
            matches = [i for i in entries if isinstance(i, dict) and i.get('model') == name]
            if len(matches) > 1:
                rows.append(dict(model=name, ms=0, code='protocol'))
                continue
            item = matches[0] if matches else {}
            ms = item.get('ms', 0)
            row = dict(model=name, ms=ms if type(ms) is int and ms >= 0 else 0)
            if 'body' not in item:
                row['code'] = item.get('code', 'unavailable')
            else:
                try:
                    row['x'], row['y'] = parse(item['body'], arrays=name in QWEN)
                except InvalidPoint as err:
                    row['code'] = str(err)
            rows.append(row)
        if not any('x' in row for row in rows):
            job.click = False
        return [event('points', id=job.uid, target=job.target, click=job.click, rows=rows)]

    def handle(self, e: dict) -> list[dict]:
        kind = e['type']
        if kind == 'configure':
            if e['holo'] not in HOLO or e['qwen'] not in QWEN or e['primary'] not in ('holo', 'qwen'):
                raise ValueError('bad_config')
            self.primary, self.holo, self.qwen = e['primary'], e['holo'], e['qwen']
            return self.abandon()
        if kind == 'open':
            self.codec = Codec(e['model'])
            self.last_voice_turn = None
            self.recent.clear()
            # Gemini requires setup first. DashScope sends session.created first.
            return self.abandon(notify=False) + ([self.codec.setup()] if self.codec.gemini else [])
        if kind == 'close':
            self.codec = None
            return self.abandon(notify=False)
        if kind == 'cancel':
            # A preview releases the job before its spoken follow-up arrives.
            # Cancel the provider output even if there is no pending job.
            if self.codec:
                self.codec.cancel_action()
            return self.abandon()
        if kind == 'probe':
            return self.locate(e['target'], e.get('click') is True, e.get('compare') is True)
        if self.codec:
            if kind == 'remote':
                return self.remote(e['payload'])
            if kind in ('mic', 'frame'):
                return self.codec.media(kind, e['data'])
            if kind == 'text':
                return self.abandon() + self.codec.text(target_text(e['text']))
        if self.pending and e.get('id') == self.pending.uid:
            if kind == 'answers':
                return self.answers(e['entries'])
            if kind == 'finish':
                status = e.get('status')
                job, self.pending = self.pending, None
                if status not in ALLOWED_STATUS or (status == 'posted' and not (job.presented and job.click)):
                    status = 'rejected'
                return self.reply(job.call, status, status in ('posted', 'preview_only', 'unavailable'))
        # A response from a pre-interruption snapshot can never reopen a job.
        return []


def loop(source, sink):
    engine = Engine()

    def emit(obj):
        sink.write(json.dumps(obj, ensure_ascii=False, allow_nan=False,
                              separators=(',', ':')).encode('utf-8') + b'\n')
        sink.flush()

    emit(event('ready', version=1))
    for line in source:
        try:
            if len(line) > 4 * 1024 * 1024:
                raise ValueError('too_long')
            incoming = json.loads(line)
            for msg in engine.handle(incoming):
                # Invalidate even messages already in transit when the host stops.
                if 'epoch' in incoming:
                    msg['epoch'] = incoming['epoch']
                emit(msg)
        except (AttributeError, ValueError, TypeError, KeyError, IndexError, OverflowError, RecursionError):
            emit(event('fault', code='protocol'))
            engine = Engine()


if __name__ == '__main__':
    loop(sys.stdin.buffer, sys.stdout.buffer)

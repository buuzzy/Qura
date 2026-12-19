"""Qura protocol v1. One line per event. No microphone, OS control, keys or sockets."""
from __future__ import annotations

import base64
import binascii
import json
import re
import sys
import unicodedata
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path

if __package__:
    from .ground import HOLO, QWEN, InvalidPoint, parse, request, target_text
    from .realtime import APP_ACTIONS, FIELD_ACTIONS, FOCUS_ACTIONS, GESTURES, MAX_STEPS, NAV_ACTIONS, TOOLS, Codec, event
else:
    # The host starts Python in isolated mode (-I) and does not rely on the cwd.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from ground import HOLO, QWEN, InvalidPoint, parse, request, target_text
    from realtime import APP_ACTIONS, FIELD_ACTIONS, FOCUS_ACTIONS, GESTURES, MAX_STEPS, NAV_ACTIONS, TOOLS, Codec, event

SENSITIVE = re.compile(
    r'支付|购买|转账|付款|交易|密码|验证码|授权|允许|删除|清空|废纸篓|发送|提交|发布|确认订单|'
    r'口令|充值|汇款|信任|同意|订阅|安装|登录|解锁|退出账号|注销|格式化|永久|抹掉|'
    r'password|passcode|unlock|authenticat|authoriz|allow|approve|trust|install|sign in|log in|'
    r'delete|erase|remove|trash|purchase|pay|checkout|buy|submit|send|publish|transfer|subscribe|otp', re.I)
ALLOWED_STATUS = ('preview_only', 'posted', 'rejected', 'cancelled', 'timeout', 'stale', 'unavailable')


def valid_frame(frame):
    """Check the host's live JPEG envelope, not the high-resolution grounding image."""
    if not isinstance(frame, str) or not 0 < len(frame) <= 248_000:
        return False
    try:
        data = base64.b64decode(frame, validate=True)
    except (ValueError, binascii.Error):
        return False
    return (len(data) <= 184_000 and data.startswith(b'\xff\xd8\xff')
            and data.endswith(b'\xff\xd9'))


def normalized(text):
    return unicodedata.normalize('NFKC', text).casefold()


def plain_input(value):
    if (not isinstance(value, str) or not 1 <= len(value) <= 120 or
            not value.isprintable() or value != value.strip()):
        return False
    text = normalized(value)
    return not SENSITIVE.search(text) and not re.search(
        r'@|[/\\]|[<>`$;|&]|^[-=+]|\.[a-z]{2,}\b|\d[\d -]{3,}\d|[a-z0-9_-]{20,}|'
        r'token|secret|api[ _-]?key|bearer|密钥|身份证|银行卡|手机号|账号|pin\b|\w+:', text)


@dataclass
class Job:
    uid: str
    target: str
    models: tuple
    action: str
    call: tuple | None
    destination: str = ''
    presented: bool = False
    valid_points: bool = False
    # Only a confirmed image-buffer commit may release a Qwen page continuation.
    awaiting_commit: dict | None = None

    @property
    def acts(self):
        return self.action in GESTURES or self.action in FIELD_ACTIONS


@dataclass
class PageTask:
    """A single, short-lived user goal. No model-proposed plan or queued actions."""
    goal: str
    key: str | None = None
    calls: list = field(default_factory=list)
    history: list = field(default_factory=list)
    parent: str | None = None
    keys: set[str] = field(default_factory=set)
    last_target: str = ''


class Engine:
    def __init__(self):
        self.holo, self.qwen, self.primary = HOLO[0], QWEN[0], 'holo'
        self.codec = self.pending = self.page_task = None
        self.count = 0
        self.last_voice_turn = None
        self.recent = deque(maxlen=256)

    def reply(self, call, status, resume=True, details=None):
        if call and self.codec:
            return self.codec.result(*call, status=status, resume=resume, details=details)
        return []

    def abandon(self, status='cancelled', notify=True):
        job, self.pending = self.pending, None
        task, self.page_task = self.page_task, None
        out = [event('clear', id=job.uid)] if job else []
        if task:
            if self.codec:
                self.codec.need_continue = False
            out.append(event('page_end'))
        if job and notify:
            out += self.reply(job.call, status, False)
        return out

    def reject(self, call=None, code='bad_tool', status='rejected', why=None):
        hint = event('hint', code=code)
        if why:
            # Field names and symbolic reasons only: never argument values.
            hint['why'] = why
        return self.abandon() + [hint] + self.reply(call, status, False)

    def locate(self, text, action, compare=False, call=None, destination=None, step=None):
        # Ordinary requests still use the one-action-per-recognized-turn fence.
        # Only a validated page_step can bypass it. Never overlap two steps.
        out = [] if step else self.abandon()
        try:
            target = target_text(text)
            end = target_text(destination) if action == 'drag' else ''
        except ValueError:
            return out + self.reject(call, 'bad_target', 'invalid_target')
        labels = [target, end] if end else [target]
        if any(SENSITIVE.search(normalized(t)) for t in labels):
            return out + self.reject(call, 'sensitive')
        if end and normalized(target) == normalized(end):
            return out + self.reject(call, 'bad_target', 'invalid_target')
        if call and not step:
            if self.last_voice_turn == self.codec.turn:
                return out + [event('dismiss')] + self.reject(call)
            self.last_voice_turn = self.codec.turn
        primary = self.holo if self.primary == 'holo' else self.qwen
        if compare:
            action, models, labels = 'point', (self.holo, self.qwen), [target, target]
        else:
            models = (primary,) * len(labels)
        self.count += 1
        job = self.pending = Job(str(self.count), target, models, action, call, end)
        capture = event('capture', id=job.uid, target=target, action=action, destination=end,
                        click=action == 'click', origin='voice' if call else 'manual',
                        requests=[request(m, label) for m, label in zip(models, labels)])
        if call:
            capture['callID'] = call[0]
            if self.codec.response_id:
                capture['responseID'] = self.codec.response_id
        if step:
            capture['step'] = step
        return out + [capture]

    def step(self, call, args):
        desktop = call[1] == 'desktop_step'
        enabled = self.codec.desktop if desktop else self.codec.page
        if not enabled or self.pending or not isinstance(args, dict):
            why = 'disabled' if not enabled else ('busy' if self.pending else 'not_object')
            return self.reject(call, 'step', why=why)
        action, key = args.get('action'), args.get('key')
        task = self.page_task
        first = key == 'start'
        if first:
            if task or self.last_voice_turn == self.codec.turn:
                return self.reject(call, 'step', why='restart')
            try:
                goal = target_text(args.get('goal'))
            except ValueError:
                return self.reject(call, 'bad_target', why='goal')
            if len(goal) > 40 or SENSITIVE.search(normalized(goal)):
                return self.reject(call, 'sensitive' if len(goal) <= 40 else 'bad_target',
                                   why='goal_text')
            task = PageTask(goal)
        # Actual speech starts revoke tasks in remote(); a Gemini model turn
        # boundary without VAD does not necessarily mean the user spoke.
        elif not task:
            return self.reject(call, 'step', why='no_task')
        elif not isinstance(key, str) or key != task.key or (task.parent and task.parent == self.codec.response_id):
            return self.reject(call, 'step', why='key')
        elif action == 'finish' and set(args) == {'action', 'key'}:
            self.page_task = None
            self.last_voice_turn = self.codec.turn
            return [event('page_end', completed=True)] + self.reply(call, 'finished', True)
        focus = desktop and action in FOCUS_ACTIONS
        native = focus or (desktop and action in NAV_ACTIONS)
        entry = desktop and action in FIELD_ACTIONS
        # Follow-up mouse/field steps sometimes repeat the bound app name.
        # The field is only meaningful on native steps (the bound app is fixed
        # by step one), so drop a stray copy instead of failing the task.
        if not native and 'app' in args:
            args = {k: v for k, v in args.items() if k != 'app'}
        fields = {'action', 'key', 'app' if native else 'target'}
        if first:
            fields.add('goal')
        if action == 'drag':
            fields.add('destination')
        if entry:
            fields.add('text')
        if action == 'select_window':
            fields.add('window')
        if ((desktop and first and not focus) or not (native or entry or action in GESTURES) or
                set(args) != fields or len(task.calls) >= MAX_STEPS):
            if len(task.calls) >= MAX_STEPS:
                why = 'steps'
            elif desktop and first and not focus:
                why = 'first_native'
            elif not (native or entry or action in GESTURES):
                why = 'action'
            else:
                why = ('fields:' + ','.join(sorted(str(k) for k in args)) +
                       ';want:' + ','.join(sorted(fields)))
            return self.reject(call, 'step', 'invalid_arguments', why=why)
        if native and (not isinstance(args['app'], str) or not re.fullmatch(r'[\w -]{1,64}', args['app'])
                       or not args['app'].strip() or args['app'].strip() == '当前'):
            return self.reject(call, 'step', 'invalid_arguments', why='app')
        if entry or action == 'select_window':
            value = args['text' if entry else 'window']
            if not plain_input(value) or (not entry and not 2 <= len(value) <= 64):
                return self.reject(call, 'sensitive', why='input')
            if entry and isinstance(args['target'], str) and normalized(value) in normalized(args['target']):
                return self.reject(call, 'bad_target', why='text_in_target')
        # Repeating an action can undo a selection. Scrolling is different:
        # the content under the same point can have changed.
        if task.history and action not in ('scroll_up', 'scroll_down'):
            previous = task.history[-1]
            label = args['app' if native else 'target']
            if (action != 'select_window' and (action == previous['action'] or (focus and previous['action'] in FOCUS_ACTIONS))
                    and isinstance(label, str) and normalized(label.strip()) == normalized(task.last_target)):
                return self.reject(call, 'step', why='repeat')
        self.last_voice_turn = self.codec.turn
        task.key, task.parent = None, self.codec.response_id
        task.calls.append(call[0])
        self.page_task = task
        step = {'index': len(task.calls), 'key': key, 'goal': task.goal}
        if native:
            app = args['app'].strip()
            self.count += 1
            self.pending = Job(str(self.count), app, (), action, call)
            extra = {'window': args['window']} if action == 'select_window' else {}
            return [event('native', id=self.pending.uid, app=app, action=action, step=step,
                          callID=call[0], responseID=self.codec.response_id, **extra)]
        out = self.locate(args['target'], action, call=call, destination=args.get('destination'), step=step)
        # Only the local review gets the value, never the grounding prompt or recent actions.
        if entry and len(out) == 1 and out[0]['type'] == 'capture':
            out[0]['text'] = args['text']
        return out

    def tool(self, info):
        name, uid, args = info['name'], info['id'], info['args']
        if not isinstance(uid, str) or not uid.strip() or len(uid) > 256 or not uid.isprintable():
            return self.reject()
        if uid in self.recent:
            return []
        self.recent.append(uid)
        if name not in TOOLS:
            return self.reject()
        call = uid, name
        if name == 'cancel_target':
            self.last_voice_turn = self.codec.turn
            self.codec.cancel_action()
            return self.abandon() + [event('dismiss')] + self.reply(call, 'cancelled', False)
        if name in ('page_step', 'desktop_step'):
            return self.step(call, args)
        if self.page_task:
            return self.reject(call, 'step')
        if name == 'app_action':
            if not self.codec.desktop:
                return self.reject(call, 'step')
            if (not isinstance(args, dict) or set(args) != {'app', 'action'} or
                    args['action'] not in APP_ACTIONS or not isinstance(args['app'], str) or
                    not re.fullmatch(r'[\w -]{1,64}', args['app']) or not args['app'].strip()):
                return self.reject(call, status='invalid_arguments')
            if self.last_voice_turn == self.codec.turn:
                return self.reject(call)
            out = self.abandon()
            self.last_voice_turn = self.codec.turn
            self.count += 1
            app = args['app'].strip()
            self.pending = Job(str(self.count), app, (), args['action'], call)
            return out + [event('native', id=self.pending.uid, app=app, action=args['action'],
                                callID=uid, responseID=self.codec.response_id)]
        action = args.get('action') if isinstance(args, dict) else None
        fields = {'target', 'action', 'destination'} if action == 'drag' else {'target', 'action'}
        if (not isinstance(args, dict) or set(args) != fields or
                (action != 'point' and (self.codec.page or action not in GESTURES))):
            return self.reject(call, status='invalid_arguments')
        return self.locate(args['target'], action, call=call, destination=args.get('destination'))

    def remote(self, data):
        out = []
        messages = self.codec.consume(data)
        tools = [m for m in messages if m['type'] == 'tool']
        if len(tools) > 1:
            # Reject the entire batch, even when the model included a cancellation.
            self.last_voice_turn = self.codec.turn
            out += self.abandon() + [event('dismiss'), event('hint', code='bad_tool')]
            for m in tools:
                uid, name = m['id'], m['name']
                if (name in TOOLS and isinstance(uid, str)
                        and 0 < len(uid) <= 256 and uid.isprintable() and uid not in self.recent):
                    self.recent.append(uid)
                    out += self.reply((uid, name), 'rejected', False)
        for info in messages:
            kind = info['type']
            if kind == 'tool':
                if len(tools) == 1:
                    out += self.tool(info)
            elif kind == 'buffer_ack':
                if self.pending and self.pending.awaiting_commit and self.page_task:
                    ack = self.pending.awaiting_commit
                    out += self.complete('posted', ack['observation'], ack['key'])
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
                    if ((self.pending and self.pending.call and self.pending.call[0] in ids) or
                            (self.page_task and any(c in ids for c in self.page_task.calls))):
                        out += self.abandon(notify=False)
            elif kind == 'hint' and info.get('code') == 'bad_tool':
                out += self.abandon() + [info]
            elif kind == 'fault':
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
        drag = job.action == 'drag'
        rows = []
        for slot, name in enumerate(job.models):
            # Two different drag targets can share a model, but never a slot.
            matches = [i for i in entries if isinstance(i, dict) and i.get('model') == name and
                       (not drag or (type(i.get('slot')) is int and i['slot'] == slot))]
            if len(matches) > 1 or (drag and (len(entries) != 2 or not matches)):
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
        points = {(row['x'], row['y']) for row in rows if 'x' in row}
        job.valid_points = len(points) == len(rows) and len(entries) == len(rows)
        if drag:
            for slot, row in enumerate(rows):
                row['slot'] = slot
                if not job.valid_points:
                    # Never degrade a partial drag to a single click.
                    row['code'] = row.get('code', 'bad_point')
                    row.pop('x', None); row.pop('y', None)
        return [event('points', id=job.uid, target=job.target, action=job.action,
                      click=job.action == 'click' and job.valid_points,
                      executable=job.acts and job.valid_points, rows=rows)]

    def finish(self, e):
        job = self.pending
        if job.awaiting_commit is not None:
            return []
        status = e.get('status')
        if (status not in ALLOWED_STATUS or (not job.models and status == 'preview_only') or
                (status == 'posted' and job.models and not (job.acts and job.presented and job.valid_points))):
            status = 'rejected'
        out, observed = [], 'unknown'
        if status == 'posted' and job.call:
            # Never let the tool result or continuation overtake its live frame.
            frame = e.get('frame')
            if valid_frame(frame):
                out = self.codec.media('frame', frame)
            if out and job.action in GESTURES and e.get('observation') in ('changed', 'unchanged'):
                observed = e['observation']
            if out and self.page_task and self.codec.desktop:
                if job.action in GESTURES and e.get('observation') == 'window_changed':
                    observed = 'window_changed'
                elif job.action in FOCUS_ACTIONS and e.get('observation') == 'focused':
                    observed = 'focused'
                elif job.action in FIELD_ACTIONS and e.get('observation') == 'entered':
                    observed = 'entered'
                elif job.action in NAV_ACTIONS and e.get('observation') == 'navigated':
                    observed = 'navigated'
            if out and self.page_task and not self.codec.gemini:
                if self.codec.speaking or self.codec.await_new_speech or self.codec.voice_commit_pending:
                    return self.complete(status, 'unknown', None)
                # In Qwen the append does not create a conversation item. Wait for
                # the AV buffer ack; Swift times out and cancels if none arrives.
                job.awaiting_commit = dict(observation=observed, key=e.get('nextKey'))
                return out + [self.codec.commit_page_frame()]
        return out + self.complete(status, observed, e.get('nextKey'))

    def complete(self, status, observation, key):
        job, self.pending = self.pending, None
        task, self.page_task = self.page_task, None
        out, details = [], {}
        if status == 'posted' and (job.models or task) and job.call:
            details['observation'] = observation
        if task:
            self.last_voice_turn = self.codec.turn
            expected = ('changed', 'window_changed', 'focused', 'entered', 'navigated')
            if (details.get('observation') in expected and len(task.calls) < MAX_STEPS and
                    isinstance(key, str) and re.fullmatch(r'[a-f0-9]{8}', key) and key not in task.keys):
                task.keys.add(key)
                task.key, task.last_target = key, job.target
                item = dict(action=job.action)
                if job.action not in FIELD_ACTIONS:
                    item['target'] = job.target[:72]
                if job.destination:
                    item['destination'] = job.destination[:72]
                task.history.append(item)
                self.page_task = task
                out.append(event('page_ready', id=job.uid))
                details.update(next_key=key, goal=task.goal, steps_taken=len(task.calls), recent=task.history[-3:])
            else:
                out.append(event('page_end'))
        return out + self.reply(job.call, status, status in ('posted', 'preview_only', 'unavailable'), details)

    def handle(self, e: dict) -> list[dict]:
        kind = e['type']
        if kind == 'configure':
            if e['holo'] not in HOLO or e['qwen'] not in QWEN or e['primary'] not in ('holo', 'qwen'):
                raise ValueError('bad_config')
            self.primary, self.holo, self.qwen = e['primary'], e['holo'], e['qwen']
            return self.abandon()
        if kind == 'open':
            self.codec = Codec(e['model'], page=e.get('page') is True, desktop=e.get('desktop') is True)
            self.last_voice_turn = None
            self.recent.clear()
            return self.abandon(notify=False) + ([self.codec.setup()] if self.codec.gemini else [])
        if kind == 'close':
            self.codec = None
            return self.abandon(notify=False)
        if kind == 'cancel':
            if self.codec:
                self.codec.cancel_action()
            return self.abandon()
        if kind == 'probe':
            return self.locate(e['target'], 'click' if e.get('click') is True else 'point', e.get('compare') is True)
        if self.codec:
            if kind == 'remote':
                return self.remote(e['payload'])
            if kind in ('mic', 'frame'):
                return self.codec.media(kind, e['data'])
            if kind == 'text':
                return self.abandon() + self.codec.text(target_text(e['text']))
        if self.pending and e.get('id') == self.pending.uid:
            if kind == 'answers' and self.pending.models:
                return self.answers(e['entries'])
            if kind == 'finish':
                return self.finish(e)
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

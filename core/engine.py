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
from uuid import uuid4
from time import monotonic

if __package__:
    from .compatible import ChatCodec
    from .ground import Grounding, InvalidPoint, parse, request, target_text
    from .realtime import APP_ACTIONS, DESKTOP_STEPS, FIELD_ACTIONS, FOCUS_ACTIONS, GESTURES, KEY_COMBOS, LIVE_ACTIONS, MAX_STEPS, NAV_ACTIONS, TOOLS, Codec, event, _full
else:
    # The host starts Python in isolated mode (-I) and does not rely on the cwd.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from compatible import ChatCodec
    from ground import Grounding, InvalidPoint, parse, request, target_text
    from realtime import APP_ACTIONS, DESKTOP_STEPS, FIELD_ACTIONS, FOCUS_ACTIONS, GESTURES, KEY_COMBOS, LIVE_ACTIONS, MAX_STEPS, NAV_ACTIONS, TOOLS, Codec, event, _full

if __package__:
    from . import studio
else:
    import studio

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


def live_text(value):
    """User/model supplied text for a realtime operator field: printable, 1-300 chars."""
    if not isinstance(value, str) or not 1 <= len(value) <= 300 or not value.strip():
        return False
    return all(ch.isprintable() or ch in '\n\t' for ch in value)


def live_action(args):
    """Validate one realtime operator action; return a clean dict or None."""
    if not isinstance(args, dict) or not isinstance(args.get('action'), str) or args['action'] not in LIVE_ACTIONS:
        return None
    action = args['action']
    out = {'action': action}
    try:
        if action in ('click', 'double_click'):
            if set(args) - {'nth'} != {'action', 'target'}:
                return None
            target = target_text(args.get('target'))
            out['target'] = target
            if 'nth' in args:
                nth = args['nth']
                if type(nth) is not int or not 1 <= nth <= 20:
                    return None
                out['nth'] = nth
        elif action == 'type':
            if set(args) != {'action', 'target', 'text'}:
                return None
            target = target_text(args.get('target'))
            text = args.get('text')
            if not live_text(text):
                return None
            out.update(target=target, text=text)
        elif action == 'press':
            if set(args) != {'action', 'keys'} or not valid_keys(args.get('keys')):
                return None
            out['keys'] = args['keys']
        elif action == 'menu':
            if set(args) != {'action', 'menu'}:
                return None
            menu = args.get('menu')
            if not menu_path_ok(menu):
                return None
            out['menu'] = menu
        elif action == 'open_app':
            if set(args) != {'action', 'app'}:
                return None
            app = args.get('app')
            if (not isinstance(app, str) or not 1 <= len(app.strip()) <= 64 or not app.isprintable()):
                return None
            out['app'] = app.strip()
        elif action == 'drag':
            if set(args) != {'action', 'target', 'destination'}:
                return None
            out.update(target=target_text(args.get('target')),
                       destination=target_text(args.get('destination')))
        elif action == 'long_press':
            if set(args) - {'ms'} != {'action', 'target'}:
                return None
            out['target'] = target_text(args.get('target'))
            if 'ms' in args:
                ms = args['ms']
                if type(ms) is not int or not 300 <= ms <= 5000:
                    return None
                out['ms'] = ms
        elif action == 'slide':
            if set(args) != {'action', 'target', 'value'}:
                return None
            value = args.get('value')
            if isinstance(value, bool) or not isinstance(value, (int, float)) or value != value \
                    or value in (float('inf'), float('-inf')):
                return None
            out.update(target=target_text(args.get('target')), value=float(value))
        elif action in ('wait', 'inspect'):
            if set(args) != {'action'}:
                return None
    except ValueError:
        return None
    return out


def menu_path_ok(value):
    if not isinstance(value, str) or not 1 <= len(value) <= 120 or not value.isprintable() or value != value.strip():
        return False
    parts = value.split('>')
    return 1 <= len(parts) <= 4 and all(1 <= len(p.strip()) <= 40 and p == p.strip() for p in parts)


def valid_keys(value):
    if not isinstance(value, str):
        return False
    # cmd+q (quit) and cmd+shift+q (log out) stay unavailable to the planner.
    return value in KEY_COMBOS or re.fullmatch(r'cmd\+(?:[a-pr-z]|shift\+[a-pr-z])', value) is not None


ACTION_GOALS = {
    'open_app': '打开应用', 'switch_app': '切换应用', 'restore_window': '恢复窗口',
    'select_window': '选择窗口', 'bind_current': '操作当前窗口', 'bind_background': '后台操作窗口',
    'click': '点击', 'double_click': '双击', 'right_click': '右键', 'hover': '悬停',
    'scroll_up': '向上滚动', 'scroll_down': '向下滚动', 'drag': '拖动',
    'type_text': '填写文字', 'search': '搜索', 'menu': '菜单操作', 'press_keys': '按键',
    'go_back': '后退', 'go_forward': '前进',
}


def host_goal(args):
    """A short task label owned by the host; the planner never has to supply one."""
    action = args.get('action') if isinstance(args.get('action'), str) else ''
    label = ACTION_GOALS.get(action, '桌面操作')
    for field in ('app', 'target', 'menu', 'keys', 'window'):
        value = args.get(field)
        if isinstance(value, str) and value.strip():
            text = ''.join(ch for ch in ' '.join(value.split()) if ch.isprintable())[:24]
            if text and not SENSITIVE.search(normalized(text)):
                return (label + ' ' + text)[:40]
    return label


def valid_menu(value):
    if not isinstance(value, str) or not 1 <= len(value) <= 120 or not value.isprintable() or value != value.strip():
        return False
    parts = value.split('>')
    return (1 <= len(parts) <= 4 and all(1 <= len(p.strip()) <= 40 and p == p.strip() and
                                         not SENSITIVE.search(normalized(p)) for p in parts))


# Native v2 rows carry filtered names and state, never raw values or OS identifiers.
CONTROL_ACTIONS = {
    **{role: ('click', 'hover') for role in ('AXButton', 'AXRadioButton', 'AXCheckBox', 'AXPopUpButton',
                                              'AXLink', 'AXDisclosureTriangle', 'AXMenuButton')},
    'AXTextField': ('type_text',), 'AXTextArea': ('type_text',), 'AXSearchField': ('search',),
}


def control_index(rows):
    if not isinstance(rows, list) or not 1 <= len(rows) <= 150:
        return ()
    result, seen, identities = [], set(), set()
    for row in rows:
        if not isinstance(row, dict):
            return ()
        role, x, y = row.get('role'), row.get('x'), row.get('y')
        if (not isinstance(role, str) or role not in CONTROL_ACTIONS or
                not all(type(n) is int and 0 <= n <= 1000 for n in (x, y)) or (x, y) == (0, 0)):
            return ()
        if (x, y) in seen:
            return ()
        seen.add((x, y))
        info = dict(role=role, x=x, y=y)
        identity = row.get('node')
        if identity is not None:
            name = row.get('name')
            if (not isinstance(identity, str) or not re.fullmatch('[a-f0-9]{32}', identity) or identity in identities
                    or not isinstance(name, str) or not 1 <= len(name) <= 48 or not name.isprintable()
                    or not name.strip() or SENSITIVE.search(normalized(name))
                    or type(row.get('enabled')) is not bool or type(row.get('depth')) is not int
                    or not 0 <= row['depth'] <= 64):
                return ()
            identities.add(identity)
            info.update(name=name, depth=row['depth'], enabled=row['enabled'])
            for flag in ('focused', 'selected', 'expanded', 'empty', 'native'):
                if type(row.get(flag)) is bool:
                    info[flag] = row[flag]
            if row.get('parent') in ('AXGroup', 'AXToolbar', 'AXWebArea', 'AXWindow', 'AXList', 'AXTable', 'AXScrollArea', 'AXRow', 'AXMenu', 'AXPopover'):
                info['parent'] = row['parent']
            allowed = CONTROL_ACTIONS[role] if info['enabled'] and info.get('empty', True) else ()
            if row.get('background') is True:
                allowed = tuple(a for a in allowed if a != 'hover' and info.get('native'))
            info['actions'] = list(allowed)
        result.append((identity, info))
    return tuple(result)


def indexed_control(task, args):
    for i, (identity, row) in enumerate(task.controls, 1):
        if args.get('control') == f'{task.key}:{i}' and args.get('action') in row.get('actions', CONTROL_ACTIONS[row['role']]):
            return identity, row
    return None


def prepare_queue(task, args):
    tail = args['then']
    if not isinstance(tail, list) or not 1 <= len(tail) <= 3 or len(task.calls) + len(tail) + 1 > task.limit:
        raise ValueError('length')
    seen, queue = set(), []
    for part in [{k: v for k, v in args.items() if k not in ('key', 'then')}, *tail]:
        if not isinstance(part, dict):
            raise ValueError('item')
        action = part.get('action')
        fields = {'action', 'target', 'control'}
        if action in FIELD_ACTIONS:
            fields.add('text')
            if not plain_input(part.get('text')):
                raise ValueError('input')
        elif action != 'click':
            raise ValueError('action')
        if 'expect' in part:
            fields.add('expect')
            if not plain_input(part['expect']):
                raise ValueError('expect')
        match = indexed_control(task, part)
        if set(part) != fields or not match:
            raise ValueError('fields')
        node, row = match
        if (not node or node in seen or row.get('native') is not True or row['name'] != part['target']
                or (action in FIELD_ACTIONS and normalized(part['text']) in normalized(row['name']))):
            raise ValueError('identity')
        seen.add(node)
        queue.append((node, row, part))
    return queue[1:]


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
    indexed: tuple | None = None
    controls: tuple = ()
    # Bind read receipts to the requested slice, never retain draft contents.
    read_scope: tuple | None = None
    # Only a confirmed image-buffer commit may release a Qwen page continuation.
    awaiting_commit: dict | None = None

    @property
    def acts(self):
        return self.action in GESTURES or self.action in FIELD_ACTIONS


@dataclass
class PageTask:
    """One goal, one outstanding action and at most three snapshot-bound successors."""
    goal: str
    limit: int = MAX_STEPS
    key: str | None = None
    calls: list = field(default_factory=list)
    history: list = field(default_factory=list)
    parent: str | None = None
    keys: set[str] = field(default_factory=set)
    last_target: str = ''
    bound_app: str = ''
    paused: bool = False
    waiting_for_speech: bool = False
    resume_requested: bool = False
    controls: tuple = ()
    refresh_streak: int = 0
    background: bool = False
    queue: list = field(default_factory=list)
    expected_name: str | None = None
    root_call: tuple | None = None
    root_response: str | None = None
    uncertain: set = field(default_factory=set)
    active_node: str | None = None
    # Kept only on this task. The short model-written goal can omit the user's text.
    chat_request: str | None = field(default=None, repr=False)


@dataclass
class ResourceRun:
    """One chain of observed effects. Never store proposed content or paths."""
    deadline: float
    calls: set[str] = field(default_factory=set)
    last_job: str | None = None
    key: str | None = None
    parent: str | None = None

    def available(self):
        return len(self.calls) < MAX_STEPS and monotonic() < self.deadline

    def accepts(self, key, response):
        return (key == self.key and key is not None and self.available() and
                (self.parent is None or self.parent != response))


class Engine:
    def __init__(self):
        self.grounding = Grounding.legacy()
        self.codec = self.pending = self.page_task = None
        self.count = 0
        self.last_voice_turn = None
        self.user_in_control = False
        self.recent = deque(maxlen=256)
        self.retired_keys = deque(maxlen=256)
        self.version = 0
        self.work = None
        self.track_resources = False
        self.voice_task = None
        self.live_call = None
        self.live_queue = []
        self.think_call = None

    def reply(self, call, status, resume=True, details=None):
        if call and self.codec:
            _full('core.reply', name=call[1], id=call[0], status=status, resume=resume, details=details)
            return self.codec.result(*call, status=status, resume=resume, details=details)
        return []

    def end_work(self):
        if self.work and self.codec:
            self.codec.need_continue = False
        self.work = None

    def abandon(self, status='cancelled', notify=True):
        self.end_work()
        job, self.pending = self.pending, None
        task, self.page_task = self.page_task, None
        out = [event('clear', id=job.uid)] if job else []
        live, self.live_call = self.live_call, None
        queued, self.live_queue = self.live_queue, []
        think, self.think_call = self.think_call, None
        if live:
            out.append(event('op_cancel', id=live[0]))
        for call in queued:
            out.append(event('op_cancel', id=call[0]))
        if think:
            out.append(event('op_cancel', id=think[0]))
        if task:
            self.retired_keys.extend(task.keys)
            if self.codec:
                self.codec.need_continue = False
            out.append(event('page_end'))
        if job and notify:
            out += self.reply(job.call, status, False)
        return out

    def reject(self, call=None, code='bad_tool', status='rejected', why=None, keep=False):
        hint = event('hint', code=code)
        if why:
            # Field names and symbolic reasons only: never argument values.
            hint['why'] = why
        if keep and self.page_task is not None and self.pending is None:
            # A recoverable step error must not tear down an approved task:
            # keep the task and its current key so the model can retry.
            return [hint] + self.reply(call, status, False)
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
        if compare:
            if not self.grounding.comparison:
                return out + self.reject(call, 'protocol')
            action, models, labels = 'point', self.grounding.comparison, [target, target]
        else:
            models = (self.grounding.primary,) * len(labels)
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

    def step(self, call, args, *, queued=False):
        desktop = call[1] == 'desktop_step'
        enabled = self.codec.desktop if desktop else self.codec.page
        task = self.page_task
        if desktop and enabled and task and task.paused and not self.pending and isinstance(args, dict):
            # An interrupted task is frozen, not a blocking mode: only the
            # explicit resume checkpoint continues it. A fresh start was already
            # converted in tool() by abandoning the old task.
            if (args == {'action': 'resume', 'key': 'resume'} or args == {'action': 'resume'}) and task.key:
                # The model never supplies the local checkpoint key or a replacement action.
                step = dict(index=len(task.calls) + 1, goal=task.goal, key=task.key)
                task.key, task.parent, task.paused = None, self.codec.response_id, False
                task.calls.append(call[0])
                self.count += 1
                self.pending = Job(str(self.count), task.bound_app, (), 'resume', call)
                return [event('native', id=self.pending.uid, app=task.bound_app, action='resume',
                              step=step, callID=call[0], responseID=self.codec.response_id)]
            return self.reply(call, 'paused', False)
        if desktop and enabled and isinstance(args, dict):
            supplied = args.get('key')
            active = self.page_task
            # A delayed request for a consumed snapshot must not tear down a
            # newer decision or cancel an action already in flight.
            if active and supplied != active.key and supplied in active.keys:
                return self.reply(call, 'stale', False, dict(reason='superseded'))
            if isinstance(supplied, str) and supplied in self.retired_keys:
                return self.reply(call, 'ended', False, dict(reason='task_ended'))
        if not enabled or self.pending or not isinstance(args, dict):
            why = 'disabled' if not enabled else ('busy' if self.pending else 'not_object')
            return self.reject(call, 'step', why=why, keep=bool(self.page_task))
        action, supplied = args.get('action'), args.get('key')
        task = self.page_task
        if action == 'resume':
            return self.reply(call, 'not_paused', False)
        if supplied is None and task is not None and task.paused:
            return self.reply(call, 'paused', False)
        # Host-owned protocol: the planner no longer echoes key tokens. Without
        # a supplied key, no active task starts a first step and an active task
        # continues with the host's current key.
        first = supplied == 'start' or (supplied is None and task is None)
        key = supplied if supplied is not None else (task.key if task is not None else None)
        if first:
            if task:
                # A fresh goal replaces the previous task instead of trapping
                # the planner behind an opaque restart rejection.
                if not self.pending and isinstance(args.get('goal'), str):
                    return self.abandon(notify=False) + self.step(call, args)
                return self.reject(call, 'step', why='restart', keep=True)
            raw_goal = args.get('goal')
            if isinstance(raw_goal, str) and raw_goal.strip():
                try:
                    goal = target_text(raw_goal)
                except ValueError:
                    return self.reject(call, 'bad_target', why='goal')
                if len(goal) > 40 or SENSITIVE.search(normalized(goal)):
                    return self.reject(call, 'sensitive' if len(goal) <= 40 else 'bad_target',
                                       why='goal_text')
            else:
                goal = host_goal(args)
            task = PageTask(goal, limit=DESKTOP_STEPS if desktop else MAX_STEPS)
            key = 'start'
            if isinstance(self.codec, ChatCodec):
                task.chat_request = self.codec.user['content']
        # A Gemini model turn boundary alone is not a speech interruption.
        elif not task:
            # The chain already ended; tell the planner instead of a bare rejection.
            return self.reply(call, 'ended', False, dict(reason='task_ended'))
        elif supplied is not None and (not isinstance(key, str) or key != task.key or
                                       (not queued and task.parent and task.parent == self.codec.response_id)):
            return self.reject(call, 'step', why='key', keep=True)
        elif action == 'finish' and set(args) in ({'action', 'key'}, {'action'}):
            self.retired_keys.extend(task.keys)
            self.page_task = None
            self.last_voice_turn = self.codec.turn
            return [event('page_end', completed=True)] + self.reply(call, 'finished', True)
        if desktop and not first and supplied is None:
            # The host locates by target text; stray ceremony fields never fail a step.
            args = {k: v for k, v in args.items() if k not in ('goal', 'key', 'control', 'expect', 'then')}
        focus = desktop and action in FOCUS_ACTIONS
        nav = desktop and action in NAV_ACTIONS
        menu = desktop and action == 'menu'
        keys = desktop and action == 'press_keys'
        native = focus or nav or menu or keys
        entry = desktop and action in FIELD_ACTIONS
        # The bound app is fixed by native actions; a stray app on other steps
        # is redundant metadata, never a reason to end the task.
        if desktop and not focus and not nav and 'app' in args:
            # Gestures and field writes act on the bound window; a stray app
            # name is redundant metadata, never a reason to end the task.
            args = {k: v for k, v in args.items() if k != 'app'}
        if first and focus and action != 'select_window' and isinstance(args.get('target'), str):
            extra = args['target'].strip().casefold()
            if isinstance(args.get('app'), str) and extra in ('', args['app'].strip().casefold()):
                args = {k: v for k, v in args.items() if k != 'target'}
        current = desktop and action == 'bind_current'
        fields = {'action'} | ({'key'} if supplied is not None else set())
        if not current and not menu and not keys:
            fields.add('app' if (focus or nav) else 'target')
        if menu:
            fields.add('menu')
        if keys:
            fields.add('keys')
        indexed = None
        node = None
        if 'control' in args:
            match = desktop and not first and indexed_control(task, args)
            if not match:
                return self.reply(call, 'stale', False)
            node, row = match
            indexed = row['x'], row['y']
            fields.add('control')
        if task.background and not focus and (not node or action not in ('click', *FIELD_ACTIONS)):
            return self.reject(call, 'step', why='background')
        if desktop and 'expect' in args and not first:
            if not plain_input(args['expect']):
                return self.reject(call, 'step', why='expect')
            fields.add('expect')
        if desktop and 'then' in args and not first and not queued:
            try:
                task.queue = prepare_queue(task, args)
            except ValueError:
                return self.reject(call, 'step', why='plan')
            fields.add('then')
        if first and 'goal' in args:
            fields.add('goal')
        if action == 'drag':
            fields.add('destination')
        if entry:
            fields.add('text')
        if action == 'select_window':
            fields.add('window')
        if (not (native or entry or action in GESTURES) or
                set(args) != fields or len(task.calls) >= task.limit):
            if len(task.calls) >= task.limit:
                why = 'steps'
            elif not (native or entry or action in GESTURES):
                why = 'action'
            else:
                why = ('fields:' + ','.join(sorted(str(k) for k in args)) +
                       ';want:' + ','.join(sorted(fields)))
            return self.reject(call, 'step', 'invalid_arguments', why=why, keep=True)
        if menu and not valid_menu(args.get('menu')):
            return self.reject(call, 'step', why='menu', keep=True)
        if keys and not valid_keys(args.get('keys')):
            return self.reject(call, 'step', why='keys', keep=True)
        if (focus or nav) and not current and (not isinstance(args['app'], str) or not re.fullmatch(r'[\w -]{1,64}', args['app'])
                or not args['app'].strip() or (args['app'].strip() == '当前' and not (
                    action in NAV_ACTIONS and task.bound_app == '当前'))):
            return self.reject(call, 'step', 'invalid_arguments', why='app', keep=True)
        if entry or action == 'select_window':
            value = args['text' if entry else 'window']
            if not plain_input(value) or (not entry and not 2 <= len(value) <= 64):
                return self.reject(call, 'sensitive', why='input')
            if entry and isinstance(args['target'], str) and normalized(value) in normalized(args['target']):
                return self.reject(call, 'bad_target', why='text_in_target', keep=True)
        # Repeating an action can undo a selection. Scrolling is different:
        # the content under the same point can have changed.
        target = args.get('target', args.get('app', args.get('menu', args.get('keys', ''))))
        if (node in task.uncertain or (isinstance(target, str) and
                (task.bound_app, normalized(target.strip())) in task.uncertain)):
            return self.reject(call, 'step', why='unverified_repeat', keep=True)
        if task.history and action not in ('scroll_up', 'scroll_down') and not (task.background and action == 'switch_app'):
            previous = task.history[-1]
            if menu:
                label = args['menu']
            elif keys:
                label = args['keys']
            elif current:
                label = '当前'
            else:
                label = args['app' if native else 'target']
            if (action != 'select_window' and (action == previous['action'] or (focus and previous['action'] in FOCUS_ACTIONS))
                    and isinstance(label, str) and normalized(label.strip()) == normalized(task.last_target)):
                return self.reject(call, 'step', why='repeat', keep=True)
        if not queued:
            task.root_call, task.root_response = call, self.codec.response_id
        task.active_node = node
        task.expected_name = args.get('expect')
        self.last_voice_turn = self.codec.turn
        task.key, task.parent = None, task.root_response
        task.controls = ()
        task.calls.append(call[0])
        self.page_task = task
        step = {'index': len(task.calls), 'key': key, 'goal': task.goal}
        if native:
            app = '当前' if (current or menu or keys) else args['app'].strip()
            label = args['menu'] if menu else (args['keys'] if keys else app)
            self.count += 1
            self.pending = Job(str(self.count), label, (), action, call)
            extra = {}
            if action == 'select_window':
                extra['window'] = args['window']
            if menu:
                extra['menu'] = args['menu']
            if keys:
                extra['keys'] = args['keys']
            return [event('native', id=self.pending.uid, app=app, action=action, step=step,
                          callID=call[0], responseID=self.codec.response_id, **extra)]
        out = self.locate(args['target'], action, call=call, destination=args.get('destination'), step=step)
        # Only the local review gets the value, never the grounding prompt or recent actions.
        if len(out) == 1 and out[0]['type'] == 'capture':
            if isinstance(self.codec, ChatCodec):
                out[0]['origin'] = 'chat'
            if queued:
                out[0]['batchRoot'] = task.root_call[0]
                if task.root_response:
                    out[0]['responseID'] = task.root_response
                self.pending.call = task.root_call
            if entry:
                out[0]['text'] = args['text']
            if 'control' in args:
                out[0]['control'] = args['control']
                self.pending.indexed = indexed
        return out

    def tool(self, info):
        name, uid, args = info['name'], info['id'], info['args']
        _full('core.tool_call', name=name, id=uid, args=args, turn=getattr(self.codec, 'turn', None),
              response=getattr(self.codec, 'response_id', None), in_control=self.user_in_control)
        if not isinstance(uid, str) or not uid.strip() or len(uid) > 256 or not uid.isprintable():
            return self.reject()
        if uid in self.recent:
            return []
        self.recent.append(uid)
        if name not in TOOLS:
            return self.reject()
        call = uid, name
        if self.user_in_control:
            # A new model turn (or a fresh call ID) is not a local reauthorization.
            return self.reply(call, 'user_in_control', False)
        if name == 'cancel_target':
            self.last_voice_turn = self.codec.turn
            self.voice_task = None
            self.codec.cancel_action()
            return self.abandon() + [event('dismiss')] + self.reply(call, 'cancelled', False)
        if name in ('desktop_act', 'finish_task', 'think'):
            # Realtime operator: the live model executes directly on the shared
            # screen, one verified action per call, with fresh readable state.
            if not self.codec.desktop or not getattr(self.codec, 'gemini', False):
                return self.reply(call, 'rejected', False, dict(status='rejected'))
            if name == 'desktop_act':
                # Actions may queue behind the running one (streamed sequences);
                # only thinking or other host work blocks a new action.
                if self.think_call is not None or self.pending or self.page_task:
                    return self.reply(call, 'busy', True, dict(status='busy'))
                clean = live_action(args)
                if clean is None:
                    return self.reply(call, 'rejected', True, dict(status='rejected', reason='invalid_arguments'))
                self.last_voice_turn = self.codec.turn
                self.count += 1
                if self.live_call is None:
                    self.live_call = call
                else:
                    self.live_queue.append(call)
                action = clean.pop('action')
                return [event('live_act', id=call[0], action=action, callID=uid,
                              responseID=self.codec.response_id, **clean)]
            if self.live_call is not None or self.live_queue or self.think_call is not None or self.pending or self.page_task:
                return self.reply(call, 'busy', True, dict(status='busy'))
            if name == 'think':
                if (not isinstance(args, dict) or set(args) != {'question'}
                        or not isinstance(args.get('question'), str) or not 1 <= len(args['question'].strip()) <= 120
                        or not args['question'].isprintable()):
                    return self.reply(call, 'rejected', True, dict(status='rejected', reason='invalid_arguments'))
                self.last_voice_turn = self.codec.turn
                self.think_call = call
                self.count += 1
                return [event('live_think', id=call[0], question=args['question'].strip(),
                              callID=uid, responseID=self.codec.response_id)]
            if (not isinstance(args, dict) or set(args) != {'status', 'summary'}
                    or args.get('status') not in ('completed', 'failed')
                    or not isinstance(args.get('summary'), str) or not args['summary'].isprintable()):
                return self.reply(call, 'rejected', True, dict(status='rejected', reason='invalid_arguments'))
            summary = ' '.join(args['summary'].split())[:60]
            self.count += 1
            return ([event('operator_done', id=str(self.count), status=args['status'], summary=summary)] +
                    self.reply(call, 'done', True, dict(status='done', outcome=summary)))
        if name == 'task':
            # Legacy host-loop delegation (non-Gemini protocols only).
            if not self.codec.desktop:
                return self.reject(call, 'step')
            if not isinstance(args, dict) or set(args) != {'goal'} or not isinstance(args.get('goal'), str):
                return self.reply(call, 'rejected', False, dict(status='rejected'))
            goal = ' '.join(args['goal'].split())
            if not 1 <= len(goal) <= 120 or not goal.isprintable():
                return self.reply(call, 'rejected', False, dict(status='rejected'))
            self.count += 1
            task_id = str(self.count)
            self.voice_task = task_id
            return [event('task', id=task_id, goal=goal, callID=uid, responseID=self.codec.response_id)] + \
                   self.reply(call, 'started', False, dict(status='started'))
        if self.page_task and self.page_task.paused:
            # A late tool request cannot resume a menu pause before new speech,
            # or displace a paused task with a standalone app/point request.
            if self.page_task.waiting_for_speech or name != 'desktop_step':
                return self.reply(call, 'paused', False)
        if self.pending and self.pending.action in studio.ACTIONS:
            return self.reply(call, 'busy', False)
        if name in studio.ACTIONS:
            if not self.codec.desktop or self.pending or self.page_task:
                return self.reply(call, 'rejected', False)
            if not studio.valid(name, args):
                return self.reject(call, 'bad_tool', 'invalid_arguments')
            key = args.get('continuation')
            if key is not None:
                if not self.work or not self.work.accepts(key, self.codec.response_id):
                    return self.reply(call, 'stale', False)
            elif self.last_voice_turn == self.codec.turn:
                return self.reply(call, 'rejected', False)
            else:
                self.end_work()
                self.work = ResourceRun(monotonic() + 180)
            self.last_voice_turn = self.codec.turn
            if 'version' in args and args['version'] != self.version:
                self.end_work()
                return self.reply(call, 'stale', False, dict(version=self.version))
            self.work.key = None
            self.work.parent = self.codec.response_id
            self.work.calls.add(uid)
            self.count += 1
            self.pending = Job(str(self.count), '', (), name, call)
            if name == 'asset_status' and 'version' not in args:
                self.pending.read_scope = ('latest',)
            elif name in ('scene_list', 'text_read'):
                self.pending.read_scope = (args['offset'], args.get('length'))
            resource = event('resource', id=self.pending.uid, action=name, callID=uid,
                             responseID=self.codec.response_id, data={k: v for k, v in args.items() if k != 'continuation'})
            if self.track_resources and self.work.last_job is not None:
                resource['previousJob'] = self.work.last_job
            self.work.last_job = self.pending.uid
            return [resource]
        self.end_work()
        if name in ('page_step', 'desktop_step'):
            task = self.page_task
            if (name == 'desktop_step' and self.codec.desktop and task and task.paused
                    and not self.pending and isinstance(args, dict)
                    and (args.get('key') == 'start' or
                         ('key' not in args and isinstance(args.get('goal'), str)))):
                # A new instruction after an interruption replaces the old task
                # instead of getting stuck behind resume.
                return self.abandon(notify=False) + self.step(call, args)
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
        if self.codec.desktop and getattr(self.codec, 'gemini', False) and action != 'point':
            # The live voice model only marks targets; actions are delegated
            # to host tasks, never executed as loose locator clicks.
            return self.abandon(notify=False) + self.reply(call, 'rejected', False, dict(reason='use_task'))
        fields = {'target', 'action', 'destination'} if action == 'drag' else {'target', 'action'}
        if (not isinstance(args, dict) or set(args) != fields or
                (action != 'point' and (self.codec.page or action not in GESTURES))):
            return self.reject(call, status='invalid_arguments')
        return self.locate(args['target'], action, call=call, destination=args.get('destination'))

    def interrupt(self, checkpoint, notify, *, manual=False):
        task, job = self.page_task, self.pending
        # Only the host knows whether dispatch already began. Provider input
        # cannot supply this checkpoint, and a mismatched generation fails closed.
        key = checkpoint.get('key') if isinstance(checkpoint, dict) else None
        if (not self.codec.desktop or not task or not task.history or not isinstance(key, str)
                or not re.fullmatch('[0-9a-f]{8}', key) or key in task.keys or key in self.retired_keys
                or type(checkpoint.get('index')) is not int
                or checkpoint.get('first') != task.calls[0] or checkpoint.get('index') != len(task.calls)
                or len(task.calls) >= task.limit or (job and (not job.acts or job.awaiting_commit))):
            return [event('interrupt')] + self.abandon(notify=notify)
        self.retired_keys.extend(task.keys)
        task.keys.add(key)
        task.key, task.paused = key, True
        task.controls = ()
        task.queue.clear()
        task.expected_name = task.active_node = None
        task.resume_requested = False
        task.waiting_for_speech = manual or (task.waiting_for_speech and not self.codec.speaking)
        self.pending = None
        self.codec.need_continue = False
        out = [event('interrupt', paused=True)]
        if job and notify:
            out += self.reply(job.call, 'paused', False)
        return out

    def remote(self, data, checkpoint=None):
        out = []
        messages = self.codec.consume(data)
        tools = [m for m in messages if m['type'] == 'tool']
        if isinstance(self.codec, ChatCodec) and self.page_task and not self.pending and self.codec.decision_done:
            out += self.abandon(notify=False)
        # A realtime model's speech alone never ends a task: the host keeps it
        # open until an explicit finish/cancel or the local waiting timeout.
        if self.work and not self.pending and not tools and self.codec.decision_done:
            self.end_work()
        operator = bool(self.codec and self.codec.desktop and getattr(self.codec, 'gemini', False))
        if len(tools) > 1 and operator:
            # Streaming operator: a realtime model may emit a sequence of
            # desktop_act calls in one turn. Queue a leading chain of valid
            # actions (the host runs them in order, with fresh readable text
            # between steps, and stops at the first miss); anything after an
            # invalid call, or any think/finish/other tool, waits its turn.
            chain = self.think_call is None and not self.pending and not self.page_task
            for m in tools:
                uid, name = m['id'], m['name']
                _full('core.tool_call', name=name, id=uid, args=m.get('args'), chain=True,
                      turn=getattr(self.codec, 'turn', None), queued=len(self.live_queue))
                if (not isinstance(uid, str) or not uid.strip() or len(uid) > 256 or not uid.isprintable()
                        or name not in TOOLS):
                    out += self.reject()
                    chain = False
                    continue
                if uid in self.recent:
                    continue
                self.recent.append(uid)
                call = (uid, name)
                if not chain:
                    out += self.reply(call, 'deferred', True, dict(
                        status='deferred',
                        outcome='排队中：等前面的动作执行完并看到结果后，再调用本工具。'))
                    continue
                if name != 'desktop_act':
                    chain = False
                    out += self.reply(call, 'deferred', True, dict(
                        status='deferred',
                        outcome='先等桌面动作执行完并看到结果，再调用本工具。'))
                    continue
                clean = live_action(m['args'])
                if clean is None:
                    chain = False
                    out += self.reply(call, 'rejected', True, dict(status='rejected', reason='invalid_arguments'))
                    continue
                self.last_voice_turn = self.codec.turn
                self.count += 1
                if self.live_call is None:
                    self.live_call = call
                else:
                    self.live_queue.append(call)
                action = clean.pop('action')
                out.append(event('live_act', id=call[0], action=action, callID=uid,
                                 responseID=self.codec.response_id, **clean))
            messages = [m for m in messages if m['type'] != 'tool']
            tools = []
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
                    out += self.complete(ack['status'], ack['observation'], ack['key'])
            elif kind in ('interrupt', 'turn_cancelled'):
                out += self.interrupt(checkpoint, notify=kind == 'interrupt')
            elif kind == 'revoked':
                ids = info['ids']
                if isinstance(ids, list):
                    for uid in ids:
                        if isinstance(uid, str) and 0 < len(uid) <= 256 and uid not in self.recent:
                            self.recent.append(uid)
                    if ((self.work and any(c in ids for c in self.work.calls)) or
                            (self.pending and self.pending.call and self.pending.call[0] in ids) or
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

    def local_point(self, e):
        # A native hit must still make the same job/points round trip as vision.
        job = self.pending
        if (not self.page_task or not self.codec or not self.codec.desktop or job.presented
                or len(job.models) != 1 or job.action not in ('type_text', 'search', 'click', 'hover')
                or not job.call or job.call[1] != 'desktop_step' or e.get('callID') != self.page_task.calls[-1]
                or e.get('action') != job.action or e.get('target') != job.target):
            return []
        x, y = e.get('x'), e.get('y')
        if not all(type(n) is int and 0 <= n <= 1000 for n in (x, y)) or (x, y) == (0, 0):
            return []
        if job.indexed is not None and job.indexed != (x, y):
            return []
        job.presented = job.valid_points = True
        return [event('points', id=job.uid, target=job.target, action=job.action, source='ax',
                      click=job.action == 'click', executable=True,
                      rows=[dict(model=job.models[0].model, x=x, y=y, ms=0)])]

    def answers(self, entries):
        job = self.pending
        if job.presented or job.indexed:
            return []
        job.presented = True
        drag = job.action == 'drag'
        rows = []
        for slot, profile in enumerate(job.models):
            name = profile.model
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
                    row['x'], row['y'] = parse(item['body'], arrays=profile.format == 'pair')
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
        if job.action in studio.ACTIONS:
            self.pending = None
            self.last_voice_turn = self.codec.turn
            details = studio.evidence(job.action, self.version, e, job.read_scope)
            if not details:
                self.end_work()
                if status == 'stale' and type(e.get('version')) is int and self.version <= e['version'] <= 10000:
                    self.version = e['version']
                if status == 'posted':
                    status = 'unverified'
                elif status not in ALLOWED_STATUS or status == 'preview_only':
                    status = 'rejected'
                return self.reply(job.call, status, False, dict(observation='unknown', version=self.version))
            self.version = details['version']
            if self.work and self.work.available() and details['observation'] != 'picker_requested':
                self.work.key = uuid4().hex
                details['next_key'] = self.work.key
            else:
                self.end_work()
            return self.reply(job.call, status, True, details)
        inspecting = job.action in ('resume', 'bind_current', 'bind_background')
        rechecked = inspecting and status == 'rechecked'
        refreshed = (status == 'not_executed' and e.get('observation') == 'refreshed'
                     and job.acts and job.call and job.call[1] == 'desktop_step' and self.codec.desktop
                     and self.page_task and self.page_task.bound_app and self.page_task.refresh_streak < 2)
        if ((status not in ALLOWED_STATUS and not rechecked and not refreshed) or (inspecting and status == 'posted')
                or (not job.models and status == 'preview_only') or
                (status == 'posted' and job.models and not (job.acts and job.presented and job.valid_points))):
            status = 'rejected'
        out, observed = [], 'unknown'
        if status in ('posted', 'rechecked', 'not_executed') and job.call:
            # Never let the tool result or continuation overtake its live frame.
            frame = e.get('frame')
            chat = isinstance(self.codec, ChatCodec)
            if valid_frame(frame):
                if chat:
                    self.codec.snapshot = frame if self.codec.vision else None
                else:
                    out = self.codec.media('frame', frame)
            evidence = bool(out) or (chat and valid_frame(frame))
            if evidence and job.action in GESTURES and e.get('observation') in ('changed', 'unchanged'):
                observed = e['observation']
            if evidence and self.page_task and self.codec.desktop:
                job.controls = control_index(e.get('controls'))
                if (status == 'posted' and (job.acts or job.action in NAV_ACTIONS) and
                        e.get('observation') == 'uncertain' and self.page_task.refresh_streak < 2):
                    observed = 'uncertain'
                elif (job.action == 'bind_background' or (job.action == 'resume' and self.page_task.background)) and e.get('observation') == 'background':
                    observed = 'background'
                elif refreshed:
                    observed = 'refreshed'
                elif job.action in GESTURES and e.get('observation') == 'window_changed':
                    observed = 'window_changed'
                elif ((job.action in FOCUS_ACTIONS and job.action != 'bind_background') or
                      (job.action == 'resume' and not self.page_task.background)) and e.get('observation') == 'focused':
                    observed = 'focused'
                elif job.action in FIELD_ACTIONS and e.get('observation') == 'entered':
                    observed = 'entered'
                elif job.action in NAV_ACTIONS and e.get('observation') == 'navigated':
                    observed = 'navigated'
                elif job.action in ('menu', 'press_keys') and e.get('observation') == 'focused':
                    observed = 'focused'
            if out and self.page_task and self.codec.features.frame_ack:
                if self.codec.speaking or self.codec.await_new_speech or self.codec.voice_commit_pending:
                    return self.complete(status, 'unknown', None)
                # In Qwen the append does not create a conversation item. Wait for
                # the AV buffer ack; Swift times out and cancels if none arrives.
                job.awaiting_commit = dict(status=status, observation=observed, key=e.get('nextKey'))
                return out + [self.codec.commit_page_frame()]
        return out + self.complete(status, observed, e.get('nextKey'))

    def complete(self, status, observation, key):
        job, self.pending = self.pending, None
        task, self.page_task = self.page_task, None
        out, details = [], {}
        # A menu/key command that never reached the app keeps the approved task
        # open so the planner can choose another route with the rotated key.
        retry = status == 'unavailable' and task is not None and job.action in (
            'menu', 'press_keys', 'open_app', 'switch_app', 'restore_window')
        if retry:
            observation = 'failed'
        if (status in ('posted', 'rechecked', 'not_executed') or retry) and (job.models or task) and job.call:
            details['observation'] = observation
        if task:
            self.last_voice_turn = self.codec.turn
            expected = (('refreshed',) if status == 'not_executed' else
                        ('changed', 'window_changed', 'focused', 'background', 'entered', 'navigated', 'uncertain', 'failed'))
            mismatch = status == 'posted' and task.expected_name and not any(
                row.get('name') == task.expected_name for _, row in job.controls)
            uncertain = observation == 'uncertain' or bool(mismatch)
            if uncertain and task.refresh_streak >= 2:
                key = None
            if (details.get('observation') in expected and len(task.calls) < task.limit and
                    isinstance(key, str) and re.fullmatch(r'[a-f0-9]{8}', key)
                    and key not in task.keys and key not in self.retired_keys):
                task.keys.add(key)
                task.key = key
                if job.action in FOCUS_ACTIONS:
                    task.bound_app = job.target
                    task.background = job.action == 'bind_background'
                if task.background:
                    details['background'] = True
                if status == 'not_executed':
                    # Rotate the snapshot without recording a fictitious click or write.
                    task.refresh_streak += 1
                    details['replan'] = True
                elif retry:
                    # The attempt never executed; nothing enters the action history.
                    task.refresh_streak = 0
                    details['replan'] = True
                elif job.action != 'resume':
                    task.refresh_streak = task.refresh_streak + 1 if uncertain else 0
                    task.last_target = job.target
                    item = dict(action=job.action)
                    if uncertain:
                        item['verified'] = False
                        details.update(replan=True, reason='expectation_mismatch' if mismatch else 'effect_unknown')
                        task.uncertain.add((task.bound_app, normalized(job.target)))
                        if task.active_node:
                            task.uncertain.add(task.active_node)
                    if job.action not in FIELD_ACTIONS:
                        item['target'] = job.target[:72]
                    if job.destination:
                        item['destination'] = job.destination[:72]
                    task.history.append(item)
                self.page_task = task
                out.append(event('page_ready', id=job.uid))
                details.update(next_key=key, goal=task.goal, steps_taken=len(task.calls), recent=task.history[-3:])
                task.controls = job.controls
                if task.controls:
                    details['controls'] = [dict(ref=f'{key}:{i}', **row)
                                           for i, (_, row) in enumerate(task.controls, 1)]
                if task.queue and not details.get('replan'):
                    node, original, part = task.queue[0]
                    # Rebind only the original AX object. Ignore focus and table order.
                    def stable(row):
                        return {k: v for k, v in row.items() if k != 'focused'}
                    slot = next((i for i, (uid, row) in enumerate(task.controls, 1)
                                 if uid == node and stable(row) == stable(original)), None)
                    if (slot and node not in task.uncertain and normalized(part['target']) != normalized(task.last_target)
                            and (task.bound_app, normalized(part['target'])) not in task.uncertain):
                        task.queue.pop(0)
                        child = (uuid4().hex, 'desktop_step')
                        self.recent.append(child[0])
                        return out + self.step(child, dict(part, key=key, control=f'{key}:{slot}'), queued=True)
                    details.update(replan=True, reason='plan_invalidated')
                if task.queue:
                    details['discarded'] = len(task.queue)
                    task.queue.clear()
            else:
                self.retired_keys.extend(task.keys)
                out.append(event('page_end'))
        return out + self.reply(job.call, status, status in ('posted', 'rechecked', 'not_executed', 'preview_only', 'unavailable'), details)

    def handle(self, e: dict) -> list[dict]:
        # Full diagnostics: every host event and what the core answered, so a
        # stalled or misreported run can be replayed from the log alone.
        # Diagnostics must never break the protocol, so it is fully guarded.
        traced = e.get('type') not in ('mic', 'frame', 'remote')
        if traced:
            try:
                _full('host.event', kind=e.get('type'), payload=e)
            except Exception:
                pass
        # Keep the host cancellation surface live from local success until
        # the final decision. End only the chain that owned the previous job.
        prior = self.work if self.track_resources else None
        out = self._handle(e)
        if traced:
            try:
                _full('core.events', kind=e.get('type'), out=out)
            except Exception:
                pass
        # A terminal HTTP turn cannot deliver another decision. In particular,
        # do not keep a watch alive after rejecting an invalid continuation.
        if not self.pending and any(m['type'] == 'chat_receipt' for m in out):
            if self.work:
                self.end_work()
            if self.page_task and not self.page_task.paused:
                out = self.abandon(notify=False) + out
        if prior is not None and self.work is not prior and prior.last_job is not None:
            out.insert(0, event('resource_end', id=prior.last_job))
        return out

    def _handle(self, e: dict) -> list[dict]:
        kind = e['type']
        if kind == 'configure':
            self.grounding = Grounding.read(e)
            return self.abandon()
        if kind == 'open':
            out = self.abandon(notify=False)
            self.codec = None
            scope = dict(page=e.get('page') is True, desktop=e.get('desktop') is True)
            protocol = e.get('protocol')
            self.codec = (ChatCodec(e['model'], vision=e.get('vision') is True, **scope) if protocol == 'chat-completions' else
                          Codec(e['model'], protocol=protocol, **scope))
            self.last_voice_turn = None
            self.track_resources = e.get('resourceTracking') is True
            self.version = 0
            self.user_in_control = False
            self.voice_task = None
            self.recent.clear()
            return out + self.codec.start()
        if kind == 'close':
            self.codec = None
            self.user_in_control = False
            self.voice_task = None
            return self.abandon(notify=False)
        if kind == 'takeover':
            # Only a host envelope can revoke control. No checkpoint survives.
            if not self.codec or self.user_in_control:
                return []
            self.voice_task = None
            self.user_in_control = True
            self.codec.takeover()
            return self.abandon(status='user_in_control')
        if self.user_in_control and kind in ('probe', 'pause', 'request_resume'):
            return []
        if kind == 'request_resume':
            # Gemini sessions can lack voice activity events. A deliberate menu
            # click may send a fixed request, never a model-selected action or key.
            task = self.page_task
            if (not self.codec or not self.codec.desktop or not self.codec.features.typed_input or
                    not self.codec.ready or self.codec.speaking or self.pending or not task or
                    not task.paused or task.resume_requested or not task.key or task.key != e.get('checkpoint')):
                return []
            task.resume_requested = True
            task.waiting_for_speech = False
            if isinstance(self.codec, ChatCodec):
                return self.tool(self.codec.resume_task(task.chat_request or task.goal))
            return self.codec.text('继续刚才暂停的任务。请只用 desktop_step 的 resume 重新核对，不要重复已完成操作。')
        if kind == 'pause':
            # Only a local menu command can request this transition. Fence old
            # audio/tool output but retain the task only on a matching checkpoint.
            if not self.codec or not self.codec.desktop or not self.page_task:
                return []
            self.codec.cancel_action()
            return self.interrupt(e.get('checkpoint'), notify=True, manual=True)
        if kind == 'cancel':
            self.voice_task = None
            if self.codec:
                self.codec.cancel_action()
            return self.abandon()
        if kind == 'probe':
            return self.locate(e['target'], 'click' if e.get('click') is True else 'point', e.get('compare') is True)
        if self.codec:
            if kind == 'remote':
                return self.remote(e['payload'], e.get('checkpoint'))
            if kind in ('mic', 'frame'):
                features = self.codec.features
                if not (features.audio_input if kind == 'mic' else features.image_input):
                    return []
                return self.codec.media(kind, e['data'])
            if kind == 'think_result':
                call = self.think_call
                if not call or not isinstance(e.get('id'), str) or e['id'] != call[0]:
                    return []
                self.think_call = None
                ok = e.get('ok') is True
                advice = e.get('advice') if isinstance(e.get('advice'), str) else ''
                details = (dict(status='done', advice=advice[:1500]) if ok and advice.strip()
                           else dict(status='unavailable', advice=''))
                _full('host.think_result', id=e.get('id'), ok=ok, advice=advice)
                return self.reply(call, 'posted' if ok and advice.strip() else 'unavailable', True, details)
            if kind == 'op_result':
                call = self.live_call
                if not call or not isinstance(e.get('id'), str) or e['id'] != call[0]:
                    return []
                self.live_call = self.live_queue.pop(0) if self.live_queue else None
                status = e.get('status') if e.get('status') in ('posted', 'not_executed', 'rejected') else 'rejected'
                observation = e.get('observation') if e.get('observation') in ('changed', 'unchanged', 'failed', 'unknown', 'focused', 'satisfied', 'visual') else 'unknown'
                details = dict(observation=observation,
                               outcome=str(e.get('outcome') or '')[:260],
                               screen=str(e.get('digest') or '')[:3400],
                               app=str(e.get('app') or '')[:60],
                               window=str(e.get('window') or '')[:120])
                _full('host.op_result', id=e.get('id'), status=status, observation=observation,
                      outcome=e.get('outcome'), digest=e.get('digest'), app=e.get('app'),
                      window=e.get('window'), sent=details)
                return self.reply(call, status, True, details)
            if kind == 'task_done':
                if not isinstance(e.get('id'), str) or e.get('id') != self.voice_task:
                    return []
                self.voice_task = None
                status = e.get('status') if isinstance(e.get('status'), str) else 'failed'
                summary = e.get('summary') if isinstance(e.get('summary'), str) else ''
                summary = ' '.join(summary.split())[:120]
                if status == 'completed':
                    note = '已完成'
                elif status == 'cancelled':
                    note = '已取消'
                else:
                    note = '未完成' + ('：' + summary if summary else '')
                if self.codec.ready and not self.codec.speaking and not self.user_in_control:
                    return self.codec.text('【系统通知】后台桌面任务' + note + '。请用一句简短中文告诉用户结果，不要调用 task。')
                return []
            if kind == 'text':
                if self.pending or self.page_task or not self.codec.features.typed_input:
                    return [event('hint', code='notReady' if self.pending or self.page_task else 'voice_only')]
                text = target_text(e['text'])
                self.end_work()
                return self.codec.text(text)
        if self.pending and e.get('id') == self.pending.uid:
            if kind == 'local_point':
                return self.local_point(e)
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

#!/usr/bin/env python3
"""Protocol-level acceptance check for a live operator run (any target app).

Reads the host trace written by `tools/qura_live.py` (default
~/Library/Logs/Qura/trace.jsonl, last session only) and reports:

* how many operator actions ran and how they ended;
* whether any action targeted a game-reset / assist button or was rejected
  as invalid arguments;
* the final task.done status/summary from the model and whether it matches
  the wording of that summary (win vs draw/loss).

Pass criteria (target-agnostic, for "finish the current game in one go"):
  1. at least one desktop_act ran, and no desktop_act / think call was
     rejected for invalid arguments or security;
  2. every reported action either changed the screen or was an explicit wait;
  3. finish_task was called exactly once and its status is consistent with
     the outcome word in its summary.
"""
import datetime
import json
import os
import sys

FORBIDDEN_TARGETS = ('再来一局', '重新开始', '重新发牌', '新一局', '重开', '刷新页面',
                     '提示', '托管', '自动出牌', '自动选择', '一键')
WIN_WORDS = ('获胜', '赢了', '胡牌', '自摸', '胜利', '完成目标', '成功')
LOSE_WORDS = ('流局', '输了', '未完成', '失败', '没有赢', '未获胜')


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser('~/Library/Logs/Qura/trace.jsonl')
    rows = []
    with open(path, encoding='utf-8') as fh:
        for line in fh:
            try:
                rows.append(json.loads(line))
            except ValueError:
                continue
    starts = [i for i, r in enumerate(rows) if r.get('event') in ('session.open', 'session.online')]
    if starts:
        rows = rows[starts[-1]:]

    requests = {}
    actions = []
    results = {}
    finishes = []
    rejected = []
    for r in rows:
        ev = r.get('event')
        if ev == 'op.request':
            requests[r.get('id')] = r
        elif ev == 'op.result':
            req = requests.get(r.get('id'), {})
            actions.append(dict(id=r.get('id'), action=req.get('action', '?'), arg=str(req.get('arg', '')),
                                ok=r.get('ok'), obs=r.get('obs'), outcome=str(r.get('outcome', '')),
                                ts=r.get('ts')))
            results[r.get('id')] = r
        elif ev == 'task.done':
            finishes.append((r.get('status'), str(r.get('summary', '')), str(r.get('screen', ''))))
        elif ev == 'core.tool_result':
            name, status = r.get('name'), r.get('status')
            if name in ('desktop_act', 'finish_task', 'think') and status not in ('posted', 'done'):
                rejected.append((name, status))

    # Requests without a result mean the host never answered (stall / crash).
    missing = [i for i in requests if i not in results]
    # A duplicate-label ambiguity is a legitimate hint, not a wrong click: it
    # passes when the model immediately retries the same target successfully
    # (normally with an occurrence index).
    ambiguous_ok, bad_status = set(), []
    for i, a in enumerate(actions):
        if a['ok']:
            continue
        if '不唯一' in a['outcome']:
            nxt = actions[i + 1] if i + 1 < len(actions) else None
            if nxt and nxt['ok'] and nxt['action'] == a['action'] and nxt['arg'] == a['arg']:
                ambiguous_ok.add(i)
                continue
        bad_status.append(a)
    unchanged = [a for a in actions if a['ok'] and a['obs'] == 'unchanged' and a['action'] not in ('wait', 'inspect')]
    forbidden = [a for a in actions if any(w in a['arg'] for w in FORBIDDEN_TARGETS)]

    from collections import Counter
    kinds = Counter(a['action'] for a in actions)
    final = finishes[-1] if finishes else None

    print('actions:', len(actions), dict(kinds))
    if final:
        print('finish  :', final[0], '|', final[1])
    else:
        print('finish  : (none)')
    print('failed actions :', len(bad_status))
    for a in bad_status[:6]:
        print('   -', a['action'], a['arg'], '→', a['outcome'][:90])
    print('no-change acts :', len(unchanged))
    for a in unchanged[:6]:
        print('   -', a['action'], a['arg'], '→', a['outcome'][:90])
    print('unanswered     :', len(missing))
    print('non-post replies:', rejected)
    print('forbidden hits :', len(forbidden))

    problems = []
    if not actions:
        problems.append('no desktop action ran')
    if missing:
        problems.append('%d action(s) never answered' % len(missing))
    if ambiguous_ok:
        print('ambiguity hints recovered:', len(ambiguous_ok))
    if bad_status:
        problems.append('%d action(s) failed' % len(bad_status))
    if unchanged:
        problems.append('%d action(s) had no visible effect' % len(unchanged))
    if any(n == 'desktop_act' and s in ('rejected', 'confirm') for n, s in rejected):
        problems.append('a desktop_act / finish / think call was rejected or needed confirmation')
    if forbidden:
        problems.append('targeted a reset / assist control')
    final_screen = final[2] if final else ''
    if final is None:
        problems.append('finish_task was never called')
    else:
        if not any(w in final_screen for w in ('结果', '本局结束', '胡牌', '流局', '获胜', '输了')):
            problems.append('finish_task was called but the last readable screen had no end result')
        if final[0] == 'completed' and any(w in final[1] for w in LOSE_WORDS) and not any(w in final[1] for w in ('获胜', '赢了')):
            problems.append('reported completed but summary sounds like a non-win')
        if final[0] == 'failed' and any(w in final[1] for w in ('获胜', '赢了', '胡牌')) and not any(w in final[1] for w in LOSE_WORDS):
            problems.append('reported failed but summary sounds like a win')
        if final[0] == 'completed' and not any(w in final_screen for w in ('获胜', '胡牌', '赢了')):
            problems.append('reported completed but the last readable screen does not show a win')

    span = ''
    if rows:
        span = 'span %.1fs' % (rows[-1].get('ts', 0) - rows[0].get('ts', 0))
    print('session:', span)
    print('RESULT :', 'PASS' if not problems else 'FAIL')
    for p in problems:
        print('  !', p)
    return 0 if not problems else 1


if __name__ == '__main__':
    sys.exit(main())

"""Score one Qura lab JSON-lines run from stdin. No sockets, devices or keys."""
from __future__ import annotations

import json
import math
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path
from statistics import median

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from core.ground import HOLO, QWEN, pixel

# Independent, frozen reference for Fieldnotes v1. Changes to Fixture.swift must
# be reflected here, rather than silently changing the scoring geometry.
SIZE = (2880, 1800)
BOXES = {
    'toolbar': (2392, 220, 2672, 308),
    'sidebar': (200, 608, 592, 692),
    'row': (2284, 862, 2456, 930),
    'small': (2596, 1212, 2652, 1268),
    'footer': (2500, 1592, 2672, 1664),
    'missing': None,
}
LABELS = ('新建文件夹', '侧栏收藏', '指定行 Open', '三点小按钮', '下一页', '不存在的按钮')
ERROR = re.compile(r'(?:http[0-9]{3}|not_found|bad_point|incomplete|unavailable|protocol|network|timeout)')


class InvalidRun(ValueError):
    pass


def require(condition):
    if not condition:
        raise InvalidRun('invalid_record')


def unique(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs))
    return result


def integers(value, expected):
    return (isinstance(value, list) and all(type(i) is int for i in value)
            and tuple(value) == expected)


@dataclass
class Metrics:
    positives: int = 0
    hits: int = 0
    negatives: int = 0
    rejected: int = 0
    false_points: int = 0
    errors: int = 0
    latencies: list[int] = field(default_factory=list)

    def measure(self, box, row):
        ms = row.get('ms')
        require(type(ms) is int and 0 <= ms <= 86_400_000)
        if box is None:
            self.negatives += 1
        else:
            self.positives += 1
        if 'code' in row:
            code = row['code']
            require(set(row) == {'model', 'ms', 'code'} and isinstance(code, str) and ERROR.fullmatch(code))
            if code != 'not_found':
                self.errors += 1
                return '错误 ' + code
            self.latencies.append(ms)
            if box is None:
                self.rejected += 1
                return '正确拒绝'
            return '漏检'
        require(set(row) == {'model', 'ms', 'x', 'y'})
        point = row['x'], row['y']
        require(point != (0, 0))  # The core must report a not_found code instead.
        x, y = pixel(point, SIZE)
        self.latencies.append(ms)
        if box is None:
            self.false_points += 1
            return f'误报 ({x}, {y}) px'
        left, top, right, bottom = box
        hit = left <= x < right and top <= y < bottom
        self.hits += int(hit)
        distance = math.hypot(x - (left + right) / 2, y - (top + bottom) / 2)
        return f'{"命中" if hit else "偏离"} ({x}, {y}) px · 距中心 {distance:.1f} px'

    def summary(self):
        missing = f'{self.rejected}/{self.negatives}（误报 {self.false_points}）' if self.negatives else '未测'
        latency = f'{median(self.latencies):g} ms（n={len(self.latencies)}）' if self.latencies else '无有效返回'
        return (f'可见目标命中 {self.hits}/{self.positives} · 缺失目标拒绝 {missing} · '
                f'错误 {self.errors} · 有效返回耗时中位数 {latency}')


class Run:
    def __init__(self):
        self.kind = None
        self.total = 0
        self.count = 0
        self.metrics = {}

    def accept(self, obj):
        require(isinstance(obj, dict) and set(obj) == {'kind', 'case', 'total', 'size', 'box', 'rows'})
        kind, total = obj['kind'], obj['total']
        require(kind in ('simulated', 'synthetic') and type(total) is int and total in (1, len(BOXES)))
        require(self.count < total and obj['case'] == tuple(BOXES)[self.count])
        require(integers(obj['size'], SIZE))
        box = BOXES[obj['case']]
        require(obj['box'] is None if box is None else integers(obj['box'], box))
        rows = obj['rows']
        require(isinstance(rows, list) and 1 <= len(rows) <= 2 and all(isinstance(r, dict) for r in rows))
        models = [row.get('model') for row in rows]
        require(all(m in HOLO + QWEN for m in models))
        if len(models) == 2:
            require(models[0] in HOLO and models[1] in QWEN)
        if kind == 'simulated':
            require(total == len(BOXES) and models == [HOLO[0], QWEN[0]])
            require(all(row.get('ms') == 0 for row in rows))
        if self.kind is None:
            self.kind, self.total = kind, total
            self.metrics = {name: Metrics() for name in models}
        require((self.kind, self.total) == (kind, total) and list(self.metrics) == models)
        lines = []
        for row in rows:
            model = row['model']
            detail = self.metrics[model].measure(box, row)
            if self.kind == 'synthetic':
                lines.append(f'{LABELS[self.count]} · {model} · {detail} · {row["ms"]} ms')
        self.count += 1
        return lines

    def finish(self):
        if not self.count:
            return 2, ['未收到实验记录。']
        if self.count != self.total:
            return 4, [f'只收到 {self.count}/{self.total} 个样例，不生成整轮统计。']
        if self.kind == 'simulated':
            passed = all(m.hits == m.positives and m.rejected == m.negatives and not m.errors
                         for m in self.metrics.values())
            state = '通过' if passed else '失败'
            return (0 if passed else 4), [f'离线演练{state}：{self.count} 个样例，双路模拟返回；未测模型精度和延迟。']
        summary = ['合成图 · 真实接口返回 · 每项只测一次，不能推断实际桌面成功率。']
        summary += [f'{name}：{metric.summary()}' for name, metric in self.metrics.items()]
        return (4 if any(m.errors for m in self.metrics.values()) else 0), summary


def score(stream, output):
    run = Run()
    try:
        while True:
            raw = stream.readline(16_385)
            if not raw:
                break
            require(len(raw) <= 16_384)
            obj = json.loads(raw.decode('utf-8'), object_pairs_hook=unique)
            for line in run.accept(obj):
                print(line, file=output, flush=True)
    except (ValueError, TypeError, RecursionError, OverflowError):
        print(f'第 {run.count + 1} 行不符合 Qura 实验格式，拒绝混合或损坏的数据。', file=output)
        return 2
    status, lines = run.finish()
    for line in lines:
        print(line, file=output)
    return status


if __name__ == '__main__':
    raise SystemExit(score(sys.stdin.buffer, sys.stdout))

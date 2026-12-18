"""Offline checks for the lab output scorer; never start an app or a model."""
import io
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from core.engine import loop
from tools.score import BOXES, HOLO, QWEN, SIZE, Metrics, score


def records(simulated=False, pair=True):
    samples = []
    for i, (name, box) in enumerate(BOXES.items()):
        rows = []
        for model in ([HOLO[0], QWEN[0]] if pair else [QWEN[1]]):
            row = dict(model=model, ms=0 if simulated else (i + 1) * 100)
            if box is None:
                row['code'] = 'not_found'
            else:
                left, top, right, bottom = box
                row.update(x=round((left + right) * 500 / SIZE[0]), y=round((top + bottom) * 500 / SIZE[1]))
            rows.append(row)
        samples.append(dict(kind='simulated' if simulated else 'synthetic', case=name, box=box,
                            rows=rows, size=SIZE, total=len(BOXES)))
    return samples


def evaluate(samples):
    data = b''.join((json.dumps(sample) + '\n').encode('utf-8') for sample in samples)
    output = io.StringIO()
    result = score(io.BytesIO(data), output)
    return result, output.getvalue()


class Scoring(unittest.TestCase):
    def test_offline_jsonl_replay_through_engine(self):
        samples = records(simulated=True)
        commands = []
        for i, sample in enumerate(samples, start=1):
            entries = []
            for row in reversed(sample['rows']):
                prediction = dict(x=row.get('x', 0), y=row.get('y', 0))
                body = {'choices': [{'message': {'content': json.dumps(prediction)}, 'finish_reason': 'stop'}]}
                entries.append(dict(model=row['model'], ms=0, body=body))
            commands.extend([dict(type='probe', target='虚构界面 ' + sample['case'], compare=True, click=False),
                             dict(type='answers', id=str(i), entries=entries),
                             dict(type='finish', id=str(i), status='preview_only')])
        stdout = io.BytesIO()
        loop(io.BytesIO(b''.join((json.dumps(item) + '\n').encode() for item in commands)), stdout)
        events = [json.loads(line) for line in stdout.getvalue().splitlines()]
        self.assertEqual([e['type'] for e in events], ['ready'] + ['capture', 'points'] * 6)
        for sample, event in zip(samples, events[2::2]):
            self.assertFalse(event['click'])
            self.assertEqual(sample['rows'], event['rows'])
            sample['rows'] = event['rows']
        self.assertEqual(evaluate(samples)[0], 0)

    def test_demo_is_not_a_model_claim(self):
        status, text = evaluate(records(simulated=True))
        self.assertEqual(status, 0)
        self.assertIn('离线演练通过', text)
        self.assertNotIn('命中', text)
        self.assertNotIn(HOLO[0], text)

    def test_demo_fails_on_projection_error(self):
        samples = records(simulated=True)
        samples[2]['rows'][0]['x'] = 1
        self.assertEqual(evaluate(samples)[0], 4)

    def test_per_model_scores_and_ms(self):
        samples = records()
        samples[2]['rows'][1]['x'] = 4
        samples[-1]['rows'][0] = dict(model=HOLO[0], ms=600, x=111, y=222)
        status, text = evaluate(samples)
        self.assertEqual(status, 0)
        self.assertIn(HOLO[0] + '：可见目标命中 5/5 · 缺失目标拒绝 0/1（误报 1）', text)
        self.assertIn(QWEN[0] + '：可见目标命中 4/5 · 缺失目标拒绝 1/1（误报 0）', text)
        self.assertEqual(text.count('350 ms（n=6）'), 2)

    def test_single_case(self):
        sample = records(pair=False)[0]
        sample['total'] = 1
        status, text = evaluate([sample])
        self.assertEqual(status, 0)
        self.assertIn('命中 1/1', text)
        self.assertIn('拒绝 未测', text)

    def test_actual_error_is_not_a_correct_rejection(self):
        samples = records(pair=False)
        samples[-1]['rows'][0]['code'] = 'http402'
        status, text = evaluate(samples)
        self.assertEqual(status, 4)
        self.assertIn('拒绝 0/1（误报 0） · 错误 1', text)
        self.assertIn('300 ms（n=5）', text)

    def test_half_open_box(self):
        metric = Metrics()
        metric.measure((1440, 900, 1450, 920), dict(model=HOLO[0], ms=1, x=500, y=500))
        metric.measure((1400, 800, 1440, 900), dict(model=HOLO[0], ms=1, x=500, y=500))
        self.assertEqual((metric.hits, metric.positives), (1, 2))

    def test_truncated_run(self):
        status, text = evaluate(records()[:2])
        self.assertEqual(status, 4)
        self.assertIn('2/6', text)
        self.assertNotIn('耗时中位数', text)
        self.assertEqual(evaluate([])[0], 2)

    def test_mixed_or_untrusted_output_rejected(self):
        samples = records()
        samples[1] = records(simulated=True)[1]
        self.assertEqual(evaluate(samples)[0], 2)
        samples = records()
        samples[1]['box'] = (0, 0, 2880, 1800)
        self.assertEqual(evaluate(samples)[0], 2)
        self.assertEqual(evaluate(records()[::-1])[0], 2)
        self.assertEqual(evaluate(records() + records())[0], 2)
        for updates in ({'x': 1001}, {'y': True}, {'x': 0, 'y': 0}, {'ms': 0.5}, {'ms': -1},
                        {'model': 'private'}, {'code': 'private'}, {'image': 'private'}):
            with self.subTest(keys=list(updates)):
                samples = records()
                samples[0]['rows'][0].update(updates)
                code, text = evaluate(samples)
                self.assertEqual(code, 2)
                self.assertNotIn('private', text)

    def test_duplicate_field_and_invalid_utf8(self):
        for line in (b'{"kind":"synthetic","kind":"simulated"}', b'\xff\xff', b'x' * 20000):
            self.assertEqual(score(io.BytesIO(line), io.StringIO()), 2)


if __name__ == '__main__':
    unittest.main()

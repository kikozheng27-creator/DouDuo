#!/usr/bin/env python3
"""Verify the production chapter mapper, Codable model, and seek helpers."""
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'DouDuo/DouyinFeedView.swift'


def verify_gesture_routing():
    source = (ROOT / 'DouDuo/PlayerGestureView.swift').read_text(encoding='utf-8')
    should_begin = source.split('func gestureRecognizerShouldBegin', 1)[1].split('func gestureRecognizer(', 1)[0]
    assert 'let location = pg.location(in: v)' in should_begin
    assert 'let translation = pg.translation(in: v)' in should_begin
    assert 'CGPoint(x: location.x - translation.x, y: location.y - translation.y)' in should_begin
    assert 'start.y > v.bounds.height - (parent.seekBandHeight ?? 64)' in should_begin

    handle_pan = source.split('func handlePan(', 1)[1].split('func gestureRecognizerShouldBegin', 1)[0]
    band_seek = re.search(r'^ {12}if bandSeek \{\n(.*?)^ {12}\}', handle_pan, re.M | re.S)
    assert band_seek, 'handlePan must route the band seek independently'
    band_body = band_seek[1]
    assert 'onBandSeekChanged?' in band_body and 'onBandSeekEnded()' in band_body
    assert 'onHorizontalDrag' not in band_body and 'onHorizontalSwipe' not in band_body
    assert band_body.rstrip().endswith('return'), 'band seek must exit before navigation'
    assert not re.search(r'onHorizontalDrag|onHorizontalSwipe', handle_pan[:band_seek.start()])

    cancelled = band_body.split('case .cancelled, .failed:', 1)[1].split('default:', 1)[0]
    assert 'bandSeek = false' in cancelled and 'onBandSeekCancelled()' in cancelled
    assert 'onBandSeekEnded' not in cancelled and 'seekTo' not in cancelled

    player = (ROOT / 'DouDuo/ShortVideoPlayer.swift').read_text(encoding='utf-8')
    bar = player.split('private func progressBar(', 1)[1].split('private func updateBandSeek(', 1)[0]
    assert 'DragGesture' not in bar and '.allowsHitTesting(false)' in bar
    assert bar.rstrip().endswith('.allowsHitTesting(false)\n    }'), 'the whole bar must pass touches through'
    assert 'barWidth = g.size.width' in bar
    assert 'onBandSeekCancelled: resetBandSeek' in player
    reset_band = player.split('private func resetBandSeek()', 1)[1].split('// MARK:', 1)[0]
    assert 'seeking = false' in reset_band and 'previewImage = nil' in reset_band
    assert 'seekTo' not in reset_band
    print('PASS UIKit touch-down, sole band ownership, and cancellation')


NODE_TEST = r'''
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[1], 'utf8');
const requestJS = source.match(/static let requestJS = #"""\n([\s\S]*?)\n\s*"""#/)[1];
const mapA = vm.runInNewContext(requestJS + '\nmapA', { URLSearchParams });

const sample = {
  aweme_id: 'synthetic',
  author: {},
  video: { duration: 0 },
  chapter_abstract: 'A synthetic summary',
  chapter_list: [
    { timestamp: 7500, desc: ' Last ' },
    { timestamp: 1250, desc: '  ', detail: ' First ' },
    { timestamp: 1250, desc: 'Duplicate' },
    { timestamp: -1, desc: 'Negative' },
    { timestamp: NaN, desc: 'NaN' },
    { timestamp: Infinity, desc: 'Infinite' },
    { timestamp: 'NaN', desc: 'String NaN' },
    { timestamp: '3000', desc: 'Numeric string' },
    { timestamp: null, desc: 'Null' },
    { timestamp: true, desc: 'Boolean' },
    { timestamp: 3000, desc: '  ', detail: '\t' },
    { timestamp: 4000, desc: ' Middle ', detail: 'Unused fallback' },
    { timestamp: 10000, desc: 'At duration' },
    { timestamp: 12000, desc: 'Beyond duration' },
    null
  ]
};
const mapped = mapA(sample);
const expected = [
  { t: 1.25, title: 'First' },
  { t: 4, title: 'Middle' },
  { t: 7.5, title: 'Last' },
  { t: 10, title: 'At duration' },
  { t: 12, title: 'Beyond duration' }
];
assert.deepEqual(JSON.parse(JSON.stringify(mapped.chapters)), expected);
assert.deepEqual(
  JSON.parse(JSON.stringify(mapA({ ...sample, video: { duration: 10000 } }).chapters)),
  expected
);
assert.equal(mapped.chapterAbstract, sample.chapter_abstract);
const withZero = mapA({
  ...sample, chapter_list: [...sample.chapter_list, { timestamp: 0, desc: ' Start ' }]
});
assert.deepEqual(JSON.parse(JSON.stringify(withZero.chapters)), [{ t: 0, title: 'Start' }, ...expected]);

for (const chapter_list of [undefined, {}, [], [{ timestamp: 0, desc: ' ' }]]) {
  const item = mapA({ ...sample, chapter_list });
  assert.equal(Object.hasOwn(item, 'chapters'), false);
  assert.equal(item.chapterAbstract, sample.chapter_abstract);
}
for (const chapter_abstract of [undefined, 42, '', '  ']) {
  assert.equal(Object.hasOwn(mapA({ ...sample, chapter_abstract }), 'chapterAbstract'), false);
}
for (const item of [mapA({ ...sample, aweme_type: 68 }), mapA({ ...sample, video: undefined })]) {
  assert.equal(Object.hasOwn(item, 'chapters'), false);
  assert.equal(Object.hasOwn(item, 'chapterAbstract'), false);
}
fs.writeFileSync(process.argv[2], JSON.stringify(mapped));
console.log('PASS mapA chapter mapping');
'''

SWIFT_TEST = r'''
typealias Chapter = DYAweme.Chapter

let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let item = try JSONDecoder().decode(DYAweme.self, from: data)
let first = Chapter(t: 1.25, title: "First")
let middle = Chapter(t: 4, title: "Middle")
let last = Chapter(t: 7.5, title: "Last")
precondition(item.chapters == [
    first, middle, last, Chapter(t: 10, title: "At duration"), Chapter(t: 12, title: "Beyond duration")
])
precondition(item.chapterAbstract == "A synthetic summary")

let usable = Chapter.usable(item.chapters, duration: 10)
precondition(usable == [first, middle, last])
precondition(Chapter.index(at: 1.249, in: usable) == nil)
precondition(Chapter.index(at: 1.25, in: usable) == 0)
precondition(Chapter.index(at: 3.999, in: usable) == 0)
precondition(Chapter.index(at: 4, in: usable) == 1)
precondition(Chapter.index(at: 10, in: usable) == 2)
precondition(Chapter.index(at: .nan, in: usable) == nil)
precondition(Chapter.index(at: 5, in: []) == nil)
precondition(Chapter.chapter(at: 0, in: usable) == nil)
precondition(Chapter.chapter(at: 1.249, in: usable) == nil)
precondition(Chapter.chapter(at: 1.25, in: usable) == first)
precondition(Chapter.chapter(at: 5, in: usable) == middle)
precondition(Chapter.chapter(at: 10, in: usable) == last)
precondition(Chapter.chapter(at: 5, in: []) == nil)
for duration in [0, -1, Double.nan, Double.infinity] {
    precondition(Chapter.usable(item.chapters, duration: duration).isEmpty)
    precondition(Chapter.markerFractions(item.chapters, duration: duration).isEmpty)
}
precondition(Chapter.usable(nil, duration: 10).isEmpty)

let zero = Chapter(t: 0, title: "Start")
let chapters = [
    Chapter(t: .nan, title: "NaN"), Chapter(t: -.infinity, title: "Infinite"),
    Chapter(t: -1, title: "Negative"), zero
] + (item.chapters ?? [])
precondition(Chapter.usable(chapters, duration: 10) == [zero, first, middle, last])
precondition(Chapter.chapter(at: 0, in: [zero, first]) == zero)
precondition(Chapter.index(at: 0, in: [zero, first]) == 0)
precondition(Chapter.markerFractions(chapters, duration: 10) == [0.125, 0.4, 0.75])

var legacy = try JSONSerialization.jsonObject(with: data) as! [String: Any]
legacy.removeValue(forKey: "chapters")
legacy.removeValue(forKey: "chapterAbstract")
let oldData = try JSONSerialization.data(withJSONObject: legacy)
let oldItem = try JSONDecoder().decode(DYAweme.self, from: oldData)
precondition(oldItem.chapters == nil && oldItem.chapterAbstract == nil)
print("PASS Swift chapter bounds, lookup, marker fractions, and legacy decoding")
'''

verify_gesture_routing()
source = SOURCE.read_text(encoding='utf-8')
model = source[source.index('struct DYAweme:'):source.index('/// 点赞/收藏的结果')]
with tempfile.TemporaryDirectory(prefix='video-chapters-') as directory:
    path = Path(directory)
    mapped = path / 'mapped.json'
    subprocess.run(['node', '-e', NODE_TEST, str(SOURCE), str(mapped)], check=True)
    harness = path / 'main.swift'
    harness.write_text('import Foundation\n' + model + SWIFT_TEST, encoding='utf-8')
    executable = path / 'verify'
    subprocess.run(['swiftc', str(harness), '-o', str(executable)], check=True)
    subprocess.run([str(executable), str(mapped)], check=True)

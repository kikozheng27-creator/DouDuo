#!/usr/bin/env python3
"""Check pause ordering in the short-video player without running the app.

AVPlayer.pause() posts rateDidChangeNotification synchronously, and PlayerPage's
observer may call resumeIfStolen() right away. The pause intent (isPlaying /
userPaused) must therefore be written before any pause call in these paths.
"""
import re
from pathlib import Path

root = Path(__file__).resolve().parents[1]
source = (root / 'DouDuo/ShortVideoPlayer.swift').read_text(encoding='utf-8')
TOKENS = r'//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"'


def strip_comments(text):
    return re.sub(TOKENS, lambda m: m[0] if m[0].startswith('"') else ' ' * len(m[0]), text)


def block_body(text, header):
    match = re.search(header + r'\s*\{', text)
    assert match, f'RED: missing block for {header}'
    depth = 1
    body = text[match.end():]
    for token in re.finditer(TOKENS + r'|[{}]', body):
        if token[0] == '{':
            depth += 1
        elif token[0] == '}':
            depth -= 1
            if depth == 0:
                return body[:token.start()]
    raise AssertionError(f'RED: unclosed block for {header}')


PAUSE_CALL = re.compile(r'\.pause\(\)')


def assert_written_before_pause(body, name, value, context):
    first_pause = PAUSE_CALL.search(body)
    assert first_pause, f'RED: {context}: no pause call found'
    write = re.search(r'\b' + name + r'\s*=(?!=)\s*' + value + r'\b', body)
    assert write and write.start() < first_pause.start(), \
        f'RED: {context}: {name} = {value} must come before the first .pause() call'


src = strip_comments(source)

toggle = block_body(src, r'private func togglePlay\(\)')
av_player = re.search(r'guard let p = player else \{\s*return\s*\}', toggle)
assert av_player, 'RED: togglePlay AVPlayer guard is missing'
manual_pause = block_body(toggle[av_player.end():], r'if isPlaying\b')
assert_written_before_pause(manual_pause, 'isPlaying', 'false', 'togglePlay')
assert_written_before_pause(manual_pause, 'userPaused', 'true', 'togglePlay')

background = block_body(src, r'private func pauseInlineForBackground\(\)')
av_background = block_body(background, r'if let p = player\b')
background_pause = block_body(av_background, r'if isPlaying\s*\|\|\s*p\.rate\s*!=\s*0')
assert_written_before_pause(background_pause, 'isPlaying', 'false', 'pauseInlineForBackground')

resume = block_body(src, r'private func resumeIfStolen\([^\n]*\)')
assert re.search(r'\bguard\b[^{}]*,\s*isPlaying\s*,\s*!userPaused\s+else\b', resume), \
    'RED: resumeIfStolen must guard on isPlaying, !userPaused'

print('PASS short-video pause ordering: state is set before AVPlayer pause')

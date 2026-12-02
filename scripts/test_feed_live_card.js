// 推荐流直播卡片：cell_room.rawdata（字符串 JSON）→ 直播页条目；视频照常；广告丢弃。
const fs = require('fs'), path = require('path'), assert = require('assert');
const s = fs.readFileSync(path.join(__dirname, '..', 'DouDuo', 'DouyinFeedView.swift'), 'utf8');
const cut = (from, to) => { const i = s.indexOf(from); assert(i > 0, from); const j = s.indexOf(to, i); return s.slice(i, j); };
const unesc = t => t.replace(/\\\\/g, '\\');
const parse = t => { try { return JSON.parse(t); } catch (e) { return null; } };
const first = o => (o && o.url_list && o.url_list[0]) || null;
eval(unesc(cut('const compatibleLiveFLV = su =>', 'const req =')).replace('const compatibleLiveFLV', 'var compatibleLiveFLV'));
eval(unesc(cut('const mapLiveCard = a =>', 'const tall =')).replace('const mapLiveCard', 'var mapLiveCard').replace('const items = raw.map', 'var items = (raw) => raw.map').replace(/\.filter\(Boolean\);\s*$/, '.filter(Boolean);'));
const mapA = a => ({ id: String(a.aweme_id), live: null });
const rd = { id: 7710083151640431387, id_str: '7710083151640431387', status: 2, title: '英语sini老师正在直播', user_count: 246,
  cover: { url_list: ['https://p11-webcast-sign.douyinpic.com/c.jpg'] },
  owner: { nickname: '英语sini老师', web_rid: '123456', avatar_thumb: { url_list: ['https://a/b.jpg'] } },
  stream_url: { default_resolution: 'HD1', hls_pull_url: 'http://pull-x4-t5-hls.douyincdn.com/x/index.m3u8', flv_pull_url: { FULL_HD1: 'http://pull/x.flv' } } };
const out = items([
  { aweme_id: '1', video: {} },
  { aweme_id: '2', cell_room: { rawdata: JSON.stringify(rd) } },
  { aweme_id: '3', video: {}, is_ads: true },
  { aweme_id: '4', cell_room: { rawdata: JSON.stringify(Object.assign({}, rd, { status: 4 })) } },
]);
// 广告不再丢，只带 isAd 标记交给原生侧按设置过滤
assert.deepStrictEqual(out.map(x => x.id), ['1', 'live_7710083151640431387', '3']);
assert.strictEqual(out[2].isAd, true);
assert.strictEqual(out[0].isAd, undefined);
const L = out[1].live;
assert.strictEqual(L.roomID, '7710083151640431387');
assert.strictEqual(L.webRid, '123456');
assert.strictEqual(L.hls.HD1, 'http://pull-x4-t5-hls.douyincdn.com/x/index.m3u8');
assert.strictEqual(L.viewers, '246');
assert.strictEqual(out[1].play, null);
// 标题：「xx正在直播」这种泛标题时用卡片文案；没文案就保留原标题
const g = items([{ cell_room: { rawdata: JSON.stringify(rd) }, desc: '今晚口语课：10 分钟搞定连读' }]);
assert.strictEqual(g[0].live.title, '今晚口语课：10 分钟搞定连读');
assert.strictEqual(g[0].desc, '今晚口语课：10 分钟搞定连读');
assert.strictEqual(out[1].live.title, '英语sini老师正在直播');
// 设置开关：推荐插直播 / 商品胶囊，默认开
const settings = fs.readFileSync(path.join(__dirname, '..', 'DouDuo', 'DYSettingsScreen.swift'), 'utf8');
assert(settings.includes('Toggle("推荐里插入直播间", isOn: $feedLive)'));
assert(settings.includes('Toggle("显示视频商品（小黄车）", isOn: $feedProduct)'));
assert(/private var feedLive = true/.test(settings) && /private var feedProduct = true/.test(settings));
assert(s.includes('withoutDisabledLive(candidates.filter'), '关掉直播时推荐过滤掉直播条目');
const pill = fs.readFileSync(path.join(__dirname, '..', 'DouDuo', 'DYProductPill.swift'), 'utf8');
assert(pill.includes('if enabled { pill }'), '关掉商品时不画胶囊');
const swift = name => fs.readFileSync(path.join(__dirname, '..', 'DouDuo', name + '.swift'), 'utf8');
const method = (code, declaration) => {
  const start = code.indexOf(declaration);
  const end = code.indexOf('\n    }', start);
  assert(start >= 0 && end > start, declaration);
  return code.slice(start, end);
};
const ordered = (code, ...parts) => {
  let offset = 0;
  for (const part of parts) {
    const index = code.indexOf(part, offset);
    assert(index >= 0, `missing or out of order: ${part}`);
    offset = index + part.length;
  }
};

const card = swift('DYFeedLivePage');
const start = method(card, 'private func start(');
ordered(start, 'sources.firstIndex(of: h.source)',
  'fallbackMemo[h.source.url] == nil || h.transport.url == h.source.url',
  'source: h.source, transport: h.transport, assignedAt: h.assignedAt',
  'let s = sources[sourceIndex]', 'guard c.acceptsReplacement else { failed = true; return }',
  'c.play(url: attempt.url, headers: DYMedia.liveHeaders, cachingMs: s.cacheMS)',
  'bindAttempt(c, source: s, transport: attempt');
assert.match(start, /^        let attempt = transport\.flatMap \{ \$0\.originalURL == s\.url \? \$0 : nil \}\n            \?\? s\.transportAttempt\(fallbackMemo: fallbackMemo\)$/m,
  'the passed fallback must override a fresh HTTPS attempt for the same candidate');
assert.strictEqual((start.match(/\bc\.play\(/g) || []).length, 1, 'one card load uses the chosen attempt URL');
ordered(method(card, 'private func bindAttempt('), 'let load = c.loadID', 'let id = transport.id',
  'fallbackMemo.record(transport)', 'playback = Playback(source: source, transport: transport',
  'playback?.transport.noteDisplayedPictures(c.mediaPlayer.media?.statistics.displayedPictures)',
  'c.onError =', 'handleFailure(.error, controller: c, attemptID: id, load: load)',
  'armStallWatch(c, attemptID: id, load: load)');
const check = method(card, 'private func isCurrentAttempt(');
for (const guard of ['started && isCurrent', 'c === (warm?.controller ?? player)', 'c.loadID == load',
  'playback?.loadID == load', 'playback?.transport.id == attemptID']) assert(check.includes(guard), guard);
ordered(method(card, 'private func armStallWatch('), '!Task.isCancelled',
  'isCurrentAttempt(c, attemptID: attemptID, load: load)', 'handleFailure(.stall, controller: c, attemptID: attemptID, load: load)');
const failure = method(card, 'private func handleFailure(');
ordered(failure, 'isCurrentAttempt(', 'reason == .stall',
  'guard stallRetries < 2', 'stallRetries += 1',
  'transport.noteDisplayedPictures(c.mediaPlayer.media?.statistics.displayedPictures)',
  'let fallback = c.mediaPlayer.state == .ended ? nil : transport.consumeFallback(for: attemptID, reason: reason)');
assert.match(failure, /^        if fallback != nil \|\| rebuild \|\| wasWarm \{\n            start\(reusing: transport\)\n        \} else if sourceIndex \+ 1 < room\.liveStreams\.count \{\n            sourceIndex \+= 1$/m,
  'the fallback branch loads the mutated HTTP attempt and bypasses next-source recovery');
const policy = swift('DYLiveTransportPolicy');
const consume = method(policy, 'mutating func consumeFallback(');
ordered(consume, 'guard id == attemptID, mayFallback, !hasShownPicture else { return nil }',
  'fallbackReason = reason', 'url = originalURL', 'return url');
ordered(card, 'guard let displayed, isCurrentAttempt(',
  'playback?.transport.noteDisplayedPictures(controller.mediaPlayer.media?.statistics.displayedPictures)', 'stallRetries = 0');
const lifecycle = card.split('UIApplication.didEnterBackgroundNotification')[1]
  .split('NotificationCenter.default.publisher(for: DDAudioFloor.changed')[0];
ordered(lifecycle, 'stop()', 'UIApplication.willEnterForegroundNotification', 'guard isCurrent, !started', 'start()');
for (const declaration of ['private func stop()', 'private func invalidateAttempt()']) {
  assert(!method(card, declaration).includes('fallbackMemo'), 'foreground restart retains the card memo');
}
ordered(method(card, 'private func stop()'), 'invalidateAttempt()', 'DYFeedLiveWarm.stopLater(player)');
ordered(method(card, 'private func handOffOrStop()'), 'playback.loadID == c.loadID',
  'playback.transport.noteDisplayedPictures(c.mediaPlayer.media?.statistics.displayedPictures)',
  'invalidateAttempt()', 'c.onError = nil', 'source: playback.source',
  'transport: playback.transport', 'assignedAt: playback.assignedAt');
ordered(method(card, 'private func invalidateAttempt()'), 'started = false', 'playback = nil', 'stallTask?.cancel()');

const warm = swift('DYFeedLiveWarm');
for (const path of ['func captureFrame(', 'func update(current:']) {
  ordered(method(warm, path), 'let transport = s.transportAttempt()', 'c.play(url: transport.url',
    'let assignedAt = ProcessInfo.processInfo.systemUptime', 'source: s, transport: transport', 'assignedAt: assignedAt');
}
assert(method(warm, 'func takeEntering(').includes('return e'));

const room = swift('DouyinLiveRoom');
ordered(method(room, 'func updateWarmNext()'), 'let transport = source.transportAttempt()',
  'c.play(url: transport.url', 'source: source, transport: transport');
assert(method(room, 'private func capturePreview(').includes('warm?.controller === c'));
ordered(method(room, 'func open(_ room:'), 'takeEntering(room.id)',
  'source: h.source, transport: h.transport', 'assignedAt: h.assignedAt', 'play(room)');
ordered(method(room, 'private func adoptWarm('), 'policy.candidates.first == w.source',
  'sourceAttempt = w.transport', 'attemptID: w.transport.id, loadID: w.controller.loadID',
  'sources = [w.source]', 'assignedAt: w.assignedAt');
assert(settings.includes('@AppStorage(DYLiveHTTPSPreference.key) private var liveHTTPS = DYLiveHTTPSPreference.defaultValue'));
assert(settings.includes('static let defaultValue = true'));
assert(settings.includes('Toggle("直播优先使用 HTTPS", isOn: $liveHTTPS)'));
console.log('ok feed live card');

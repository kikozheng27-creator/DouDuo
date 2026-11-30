#!/usr/bin/env python3
"""Exercise the actual AI signer script and pure Swift parser using synthetic data."""
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "DouDuo"

NODE_TEST = r'''
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const { webcrypto } = require('node:crypto');
const source = fs.readFileSync(process.argv[1], 'utf8');
const script = source.match(/static let aiStreamJS = #"""\n([\s\S]*?)\n\s*"""#/)[1];
const payload = { query: '模拟 & 合成', extra: { itemId: '123', query: '模拟 & 合成' } };

function harness(origin = 'https://www.douyin.com') {
  const messages = [], requests = [], timers = new Map();
  let timer = 0;
  class XHR {
    status = 200;
    responseText = '';
    mime = 'text/event-stream; charset=UTF-8';
    headers = {};
    aborts = 0;
    open(method, path) { this.method = method; this.path = path; }
    setRequestHeader(key, value) { this.headers[key] = value; }
    getResponseHeader(key) { return key === 'Content-Type' ? this.mime : null; }
    send(body) { this.body = body; requests.push(this); }
    abort() { this.aborts++; this.onabort?.(); }
    progress(chunk) { this.responseText += chunk; this.onprogress?.(); }
    end(chunk = '') { this.responseText += chunk; this.onload?.(); }
  }
  const window = { webkit: { messageHandlers: { ddAIStream: {
    postMessage: value => messages.push(JSON.parse(JSON.stringify(value)))
  } } } };
  vm.runInNewContext(script, { window, location: { origin }, URLSearchParams, crypto: webcrypto,
    XMLHttpRequest: XHR, setTimeout(fn, ms) { timers.set(++timer, { fn, ms }); return timer; },
    clearTimeout(id) { timers.delete(id); }
  });
  const api = window.__ddAI;
  const compact = () => messages.map(({ kind, value }) => [kind, value]);
  const answer = (id = 'request') => {
    assert.equal(api.start(id, api.page, payload), true);
    return requests.at(-1);
  };
  const get = (id = 'suggestions') => {
    assert.equal(api.suggest(id, api.page, '123', { device_platform: 'webapp', aid: '6383' }), true);
    return requests.at(-1);
  };
  const settled = xhr => {
    assert.equal(xhr.aborts, 1);
    for (const name of ['onprogress', 'onload', 'onerror', 'ontimeout', 'onabort']) {
      assert.equal(xhr[name], null, name);
    }
    assert.equal(timers.size, 0);
  };
  return { window, api, answer, get, compact, requests, messages, timers, settled };
}

function block(data, sep = '\n', suffix = sep + sep) {
  return ['event:message', 'type:ai_card', 'data:' + JSON.stringify(data)].join(sep) + suffix;
}
function answerItem(value, extra = {}) {
  return {
    display: { display: { data: [
      { updateDataModel: { path: '/other', value: 'ignore' } },
      { updateDataModel: { path: '/content', value } }
    ] } },
    ...extra
  };
}
const first = { status_code: 200, data: [answerItem('初稿')] };
const last = { data: [answerItem('初稿与**终稿**', {
  is_end: true,
  container_info: { business_data: [
    { data: { raw_data: 'synthetic malformed optional card' } },
    { data: { raw_data: JSON.stringify({ display: { query_list: [
      { content: '再问一题' }, { content: ' 再问一题 ' }, { content: 1 }, null, { content: ' ' }
    ] } }) } }
  ] }
})] };
const endOnly = { status_code: 0, data: [answerItem('终稿', { is_end: true })] };
const followUp = { status_code: 0, data: [{ container_info: { business_data: [{
  data: { raw_data: JSON.stringify({ display: { query_list: [{ content: '终止块后的追问' }] } }) }
}] } }] };
const firstText = block(first, '\r\n');
const lastText = block(last, '\r\n', ''); // no trailing newline
const complete = firstText + lastText;
for (let split = 0; split <= complete.length; split++) {
  const h = harness(), xhr = h.answer();
  xhr.progress(complete.slice(0, split));
  xhr.end(complete.slice(split));
  const deltas = h.compact().filter(([kind]) => kind === 'delta');
  assert.deepEqual(deltas.at(-1), ['delta', '初稿与**终稿**']);
  assert.equal(deltas.length, split >= firstText.length - 1 ? 2 : 1);
  assert.deepEqual(h.compact().slice(-2), [['suggest', ['再问一题']], ['done', null]]);
  assert.deepEqual(h.messages.map(x => x.seq), h.messages.map((_, i) => i + 1));
  assert(h.messages.every(x => x.page === h.api.page && x.id === 'request'));
  h.settled(xhr);
}
{
  const h = harness(), xhr = h.answer();
  for (const ch of complete) xhr.progress(ch);
  xhr.end();
  assert.deepEqual(h.compact(), [['delta', '初稿'], ['delta', '初稿与**终稿**'], ['suggest', ['再问一题']], ['done', null]]);
  const url = new URL(xhr.path, 'https://www.douyin.com');
  assert.equal(xhr.method, 'POST');
  assert.equal(url.pathname, '/aweme/v1/flower/stream/');
  assert.equal(url.searchParams.get('query'), payload.query);
  assert.equal(url.searchParams.get('extra[itemId]'), payload.extra.itemId);
  assert.equal(url.searchParams.get('extra[query]'), payload.extra.query);
  assert.deepEqual(JSON.parse(xhr.body), payload);
  assert.equal(xhr.withCredentials, true);
  assert.equal(xhr.headers['Content-Type'], 'application/json');
}
{
  const h = harness(), xhr = h.answer();
  const queuedLoad = xhr.onload, queuedProgress = xhr.onprogress;
  xhr.progress(block(first) + block(last) + block(last));
  queuedLoad();
  queuedProgress();
  assert.deepEqual(h.compact(), [['delta', '初稿与**终稿**'], ['suggest', ['再问一题']], ['done', null]]);
  h.settled(xhr);
}
{
  const h = harness(), xhr = h.answer();
  xhr.progress(block(first));
  xhr.progress(block(endOnly) + block(followUp));
  assert.deepEqual(h.compact(), [
    ['delta', '初稿'], ['delta', '终稿'], ['suggest', ['终止块后的追问']], ['done', null]
  ]);
  h.settled(xhr);
}
{
  const h = harness(), xhr = h.answer();
  xhr.progress(block(first, '\r'));
  xhr.progress(block(endOnly, '\r') + block(followUp, '\r'));
  assert.deepEqual(h.compact(), [
    ['delta', '初稿'], ['delta', '终稿'], ['suggest', ['终止块后的追问']], ['done', null]
  ]);
  h.settled(xhr);
}
for (const final of [false, true]) {
  for (const tail of ['data:{bad JSON}\n\n', 'data:' + 'x'.repeat(1048577), 'data:' + 'x'.repeat(8388609)]) {
    const h = harness(), xhr = h.answer();
    const invalid = block({ data: [answerItem('丢弃整块'), answerItem('x'.repeat(32769))] });
    const text = block(endOnly) + 'bad framing\ndata:ignored\n\n' + invalid + block(followUp) + tail;
    if (final) xhr.end(text);
    else xhr.progress(text);
    assert.deepEqual(h.compact(), [['delta', '终稿'], ['suggest', ['终止块后的追问']], ['done', null]]);
    h.settled(xhr);
  }
}
{
  const h = harness(), xhr = h.answer();
  xhr.progress(block(first));
  xhr.end(block({ status_code: 500, data: [answerItem('不应当完成', { is_end: true })] }));
  assert.deepEqual(h.compact(), [['delta', '初稿'], ['error', 'http']]);
  h.settled(xhr);
}
{
  const h = harness(), xhr = h.answer();
  xhr.end('event:message\ndata:{"status_code":200,\ndata:"data":[{"is_end":true,' +
    '"display":{"display":{"data":[{"updateDataModel":{"path":"/content","value":"合成"}}]}}}]}');
  assert.deepEqual(h.compact(), [['delta', '合成'], ['done', null]]);
}
{
  const h = harness(), xhr = h.answer();
  xhr.progress(block(first));
  xhr.end(block({ data: [answerItem('', { is_end: true })] }));
  assert.deepEqual(h.compact(), [['delta', '初稿'], ['delta', ''], ['error', 'empty']]);
  h.settled(xhr);
}
for (const [code, response, mime, status] of [
  ['http', block({ status_code: 500 })],
  ['http', '{"status_code":8}', 'application/json', 403],
  ['loginExpired', block({ status_code: 8 })],
  ['loginExpired', '{"status_msg":"用户未登录"}', 'application/json'],
  ['mediaType', '<html>synthetic</html>', 'text/html'],
  ['empty', ''],
  ['empty', block({ data: [{ is_end: true }] })],
  ['malformed', 'garbage'],
  ['malformed', 'data:not JSON'],
  ['malformed', 'data:[]'],
  ['malformed', block({ data: [answerItem('x'.repeat(32769))] })],
  ['interrupted', block(first)]
]) {
  const h = harness(), xhr = h.answer();
  if (mime !== undefined) xhr.mime = mime;
  if (status !== undefined) xhr.status = status;
  xhr.end(response);
  assert.deepEqual(h.compact().at(-1), ['error', code]);
  assert.equal(h.compact().filter(([kind]) => kind === 'error' || kind === 'done').length, 1);
  h.settled(xhr);
}
{
  const h = harness(), xhr = h.get();
  xhr.end('{"status_code":8,"status_msg":"用户未登录"}');
  assert.deepEqual(h.compact(), [['error', 'loginExpired']]);
  h.settled(xhr);
}
for (const [callback, error] of [['onerror', 'network'], ['onabort', 'interrupted'], ['ontimeout', 'timeout']]) {
  const h = harness(), xhr = h.answer();
  const queued = xhr[callback];
  xhr.progress(block(first));
  queued();
  queued();
  assert.deepEqual(h.compact(), [['delta', '初稿'], ['error', error]]);
  h.settled(xhr);
}
for (const delay of [30000, 120000]) {
  const h = harness(), xhr = h.answer();
  const oldIdle = [...h.timers.keys()][0];
  xhr.progress(block(first));
  assert(!h.timers.has(oldIdle));
  [...h.timers.values()].find(x => x.ms === delay).fn();
  assert.deepEqual(h.compact(), [['delta', '初稿'], ['error', 'timeout']]);
  h.settled(xhr);
}
{
  const h = harness(), xhr = h.answer();
  const queuedProgress = xhr.onprogress, queuedLoad = xhr.onload;
  xhr.progress(block(first));
  h.api.abort('request', h.api.page);
  xhr.responseText += block(last);
  queuedProgress();
  queuedLoad();
  h.api.abort('request', h.api.page);
  assert.deepEqual(h.compact(), [['delta', '初稿']]);
  h.settled(xhr);
}
{
  const h = harness(), get = h.get('old-get'), post = h.answer('old-post');
  const lateGet = get.onload, latePost = post.onprogress;
  h.api.abort('old-get', h.api.page);
  h.api.abort('old-post', h.api.page);
  get.responseText = '{"status_code":0,"question_list":[{"content":"旧账号"}]}';
  post.responseText = block(last);
  lateGet();
  latePost();
  assert.deepEqual(h.compact(), []);

  const next = h.get('new-get');
  next.end('{"status_code":0,"question_list":[{"content":"视频总结"},{"content":"音乐识别"}]}');
  assert.equal(next.method, 'GET');
  assert.equal(next.body, null);
  const url = new URL(next.path, 'https://www.douyin.com');
  assert.equal(url.pathname, '/douyin/select/study/ai_assistant/watch/sug/get');
  assert.equal(url.searchParams.get('item_id'), '123');
  assert.equal(url.searchParams.get('aid'), '6383');
  assert.deepEqual(h.compact(), [['suggest', ['视频总结', '音乐识别']], ['done', null]]);
  h.settled(next);
}
{
  const h = harness();
  assert.equal(Object.isFrozen(h.api), true);
  assert.equal(Reflect.set(h.window, '__ddAI', {}), false);
  assert.equal(Reflect.deleteProperty(h.window, '__ddAI'), false);
  for (const method of ['start', 'abort', 'suggest']) {
    assert.equal(Reflect.set(h.api, method, () => false), false);
    assert.equal(Reflect.deleteProperty(h.api, method), false);
  }
  assert.equal(h.api.start('bad-page', 'old-document', payload), false);
  assert.equal(h.api.suggest('bad-page', 'old-document', '123', {}), false);
  assert.equal(h.requests.length, 0);
  h.get().end('{"status_code":0,"question_list":[]}');
  assert.deepEqual(h.compact(), [['suggest', []], ['done', null]]);
  assert.equal(harness('https://live.douyin.com').api, undefined);
  assert.equal(harness('http://www.douyin.com').api, undefined);
}
console.log('PASS aiStreamJS chunking, collapse, parameters, suggestions, errors, deadlines, cancellation and late delivery');
'''

SWIFT_TEST = r'''
import Foundation
import CoreGraphics

typealias Parser = DYAIAssistParse
typealias Block = Parser.Block
let markdown = """
# 标题
### 小标题
- 一条 <mark class="highlight">高亮</mark>
* 第二条
2. **编号**
4) 另一条
第一行
第二行

<b>段落</b><br>续行
"""
precondition(Parser.blocks(markdown) == [
    Block(style: .heading(1), text: "标题"),
    Block(style: .heading(3), text: "小标题"),
    Block(style: .bullet, text: "一条 **高亮**"),
    Block(style: .bullet, text: "第二条"),
    Block(style: .numbered("2"), text: "**编号**"),
    Block(style: .numbered("4"), text: "另一条"),
    Block(style: .paragraph, text: "第一行 第二行"),
    Block(style: .paragraph, text: "段落 续行")
])
precondition(Parser.blocks("## 标题\r\n- 正文<mark>仍在生成", streaming: true).last?.text == "正文**仍在生成**")
precondition(Parser.blocks("- **半截加粗<mar", streaming: true).last?.text == "**半截加粗**")
precondition(Parser.blocks("文本**未结束*", streaming: true).last?.text == "文本**未结束**")
precondition(Parser.blocks("文本<", streaming: true).last?.text == "文本")
precondition(Parser.blocks("文本<mark>", streaming: true).last?.text == "文本")
precondition(Parser.blocks("文本**", streaming: true).last?.text == "文本")
precondition(Parser.blocks("<https://example.test>") == [Block(style: .paragraph, text: "<https://example.test>")])

func links(_ text: String, duration: Double) throws -> [(String, URL)] {
    let inline = try AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    let linked = Parser.linkTimecodes(in: inline, duration: duration)
    return linked.runs.compactMap { run in
        run.link.map { (String(linked[run.range].characters), $0) }
    }
}
let fixture = try links("从**0:00**起，1:05介绍，结尾 1:02:03。超出 1:02:04；错误 1:99、1:99:01、-0:05、0:01.25。", duration: 3723)
precondition(fixture.map(\.0) == ["0:00", "1:05", "1:02:03"])
precondition(fixture.compactMap { Parser.seekSeconds(for: $0.1, duration: 3723) } == [0, 65, 3723])
precondition(Parser.seekSeconds(for: fixture[1].1, duration: 64) == nil)
let ranges = try links("0:10-0:20、0:25–0:30、0:40～0:45、0:50 -0:55、-1:00、-1:10-1:20", duration: 120)
precondition(ranges.map(\.0) == ["0:10", "0:20", "0:25", "0:30", "0:40", "0:45", "0:50", "0:55"])
let untrusted = try links("[1:00](douduo-ai://seek/90) [外链](https://example.test) https://example.test/0:30 + 0:02", duration: 120)
precondition(untrusted.map(\.0) == ["0:02"])
for duration in [Double.nan, Double.infinity, -1, 0] {
    let invalid = try links("0:00", duration: duration)
    precondition(invalid.isEmpty)
}
for url in ["https://example.test/seek/2", "douduo-ai://seek/2?x=3", "douduo-ai://seek/-1", "douduo-ai://seek/1.5"] {
    precondition(Parser.seekSeconds(for: URL(string: url)!, duration: 10) == nil)
}

let old = DYAIRequestIdentity(document: 4, account: 7, navigation: 10)
let newAccount = DYAIRequestIdentity(document: 4, account: 8, navigation: 10)
let newDocument = DYAIRequestIdentity(document: 5, account: 7, navigation: 11)
let siteNavigation = DYAIRequestIdentity(document: 4, account: 7, navigation: 11)
precondition(old.accepts(old, accountChanging: false))
precondition(!old.accepts(old, accountChanging: true))
precondition(!old.accepts(newAccount, accountChanging: false))
precondition(!old.accepts(newDocument, accountChanging: false))
precondition(!old.accepts(siteNavigation, accountChanging: false))
print("PASS Swift markdown blocks, partial markers, untrusted links, bounded timecode actions, request identity")
'''



def verify_integration():
    bridge = (APP / "DouyinBridge+AI.swift").read_text(encoding="utf-8")
    state = (APP / "DYAIAssistant.swift").read_text(encoding="utf-8")
    feed = (APP / "DouyinFeedView.swift").read_text(encoding="utf-8")
    stage = (APP / "DYCommentStage.swift").read_text(encoding="utf-8")
    layout = (APP / "DouyinDuoLayout.swift").read_text(encoding="utf-8")
    list_player = (APP / "DouyinExtras.swift").read_text(encoding="utf-8")
    player = (APP / "ShortVideoPlayer.swift").read_text(encoding="utf-8")
    accounts = (APP / "DYAccounts.swift").read_text(encoding="utf-8")

    assert "weak var transport: DYAITransport?" in bridge
    assert "controller.add(relay, name: Self.handler)" in bridge
    assert "controller.removeScriptMessageHandler(forName: Self.handler)" in bridge
    assert "if hostsAI, startURL.host ==" in feed and "let bridge = DouyinBridge(hostsAI: true)" in feed
    assert feed.count("aiTransport = DYAITransport(bridge: self)") == 1
    assert "forMainFrameOnly: true" in bridge
    assert all(check in bridge for check in ("message.webView === bridge.web", "message.frameInfo.isMainFrame",
        'origin.protocol == "https"', 'origin.host == "www.douyin.com"', "let request = requests[id]",
        "page == request.page", "Double(request.nextSequence)", "boundIdentity.accepts",
        "value.utf16.count <= 32_768", "value.count <= 8", "CFBooleanGetTypeID()"))
    assert "DYLoginState.hasSession()" in bridge
    preflight = bridge.split("private func prepareRequest", 1)[1].split("private func launch", 1)[0]
    assert "armDeadline(id, request, seconds: 25, error: .signing)" in bridge
    assert preflight.index("for await publishedReady in bridge.$signReady.values") < preflight.index("await bridge.waitWriteHooks(seconds: 3)")
    assert preflight.index("await bridge.waitWriteHooks(seconds: 3)") < preflight.index("request.identity = identity")
    assert preflight.index("request.identity = identity") < preflight.index("launch(id, request")
    probe = preflight.split("let probe = Task { await bridge.waitWriteHooks(seconds: 3) }", 1)[1]
    assert probe.index("let hooksReady = await probe.value") < probe.index("guard acceptsPreflight(id, request)")
    assert probe.index("guard acceptsPreflight(id, request)") < probe.index("guard self.identity == identity, hooksReady")
    assert "navigationGeneration += 1" in bridge and "navigation: navigationGeneration" in bridge
    for path in [*APP.glob("DYAI*.swift"), APP / "DouyinBridge+AI.swift"]:
        source = path.read_text(encoding="utf-8")
        assert not re.search(r"\b(?:ensureWriteReady|DYAISignerRecovery)\b", source), path
        assert not re.search(r"\b(?:reload|markSignPending|loadSignerDocument)\s*\(|\bweb\s*\??\.\s*load\s*\(", source), path
    signer = feed.split("final class DouyinBridge:", 1)[1].split("private struct DouyinBridgeHost:", 1)[0]
    assert "webViewWebContentProcessDidTerminate" not in signer
    signature = next(line for line in signer.splitlines()
                     if line.startswith("    func webView") and "didStartProvisionalNavigation" in line)
    handler = signer.split(signature, 1)[1].split("\n    }", 1)[0].strip()
    assert handler == "aiTransport?.invalidateDocument()"
    login_request = state.split("struct LoginRequest:", 1)[1].split("let usesAppLogin: Bool", 1)[0]
    for check in ("host.id == hostID", "host.isVisible", "host.selectedID == awemeID",
                  "DYAIStore.shared.accountGeneration == accountGeneration", "!DYAIStore.shared.accountChanging",
                  "UIApplication.shared.applicationState == .active"):
        assert check in login_request
    login = state.split("struct DYAIHostLogin:", 1)[1].split("struct DYAIMenuButton:", 1)[0]
    dismiss = login.split(".onReceive(host.bottomCommentsDidDismiss)", 1)[1].split(".task(id: phase)", 1)[0]
    assert "finishDismissingComments(for: request)" in dismiss
    timeout = login.split(".task(id: phase)", 1)[1].split(".onChange(of: showAppLogin)", 1)[0]
    assert "Task.sleep(for: .seconds(2))" in timeout and "finishDismissingComments(for: request)" in timeout
    assert "await presentLoginIfCurrent(request)" in timeout
    assert re.search(r"catch\s*\{\s*if phase == \.dismissingComments\(request\) \{ phase = nil \}\s*return", timeout)
    login_close = login.split(".onChange(of: showAppLogin)", 1)[1].split("private func finishDismissingComments", 1)[0]
    assert "if !shown, phase == .showingLogin { phase = nil }" in login_close
    assert ".onDisappear { phase = nil }" in login_close
    for removed in ("presentedLogin", "appLoginDidDismiss", "showingLoginAfterComments"):
        assert removed not in state + feed
    assert "showComments = true" not in login
    assert "if request.fromBottomSheet" in login and "showComments = false" in login
    assert login.count("Task.sleep") == 1
    handoff = login.split("private func finishDismissingComments", 1)[1].split("private func presentLoginIfCurrent", 1)[0]
    assert handoff.index("guard phase == .dismissingComments(request)") < handoff.index("phase = .checkingSession(request)")
    present = login.split("private func presentLoginIfCurrent", 1)[1]
    assert present.index("await DYLoginState.hasSession()") < present.index("guard phase == .checkingSession(request)")
    assert present.index("guard !Task.isCancelled, request.isCurrent(for: host), isHostActive(), !hasSession, !showAppLogin") < present.index("showAppLogin = true")
    assert present.index("phase = nil") < present.index("loginPresentationUnavailable(request)") < present.index("showAppLogin = true")
    assert login.count("showAppLogin = true") == 1
    assert feed.count(".modifier(DYAIHostLogin(host: aiHost") == 2
    assert "isHostActive: { mainTab == .home" in feed
    assert feed.count(".sheet(isPresented: $showAppLogin, onDismiss: { reloadAfterLogin() }) { DYAppLoginScreen() }") == 2
    request = state.split("private func presentLogin(for reason:", 1)[1].split("private func error", 1)[0]
    assert "LoginRequest(hostID: host.id, awemeID: aweme.id," in request
    assert "accountGeneration: store.accountGeneration, reason: reason" in request
    assert "pendingLogin = request" in request
    assert request.index("await DYLoginState.hasSession()") < request.index("guard pendingLogin == request")
    assert "guard !Task.isCancelled, request.isCurrent(for: host), !showRelogin" in request
    assert "!hasSession || request.reason == .loginExpired" in request
    assert re.search(r"if host.usesAppLogin, !hasSession\s*\{\s*host.loginRequests.send\(request\)\s*\} else \{\s*DYRelogin.start", request)
    assert "store.loginPresentationUnavailable(request)" in request
    unavailable = state.split("func loginPresentationUnavailable", 1)[1].split("private func loadSuggestions", 1)[0]
    assert "conversation.replaceTurn { $0.state = .failed(.interrupted) }" in unavailable
    assert "conversation.finishSuggestions(nil, error: .interrupted)" in unavailable
    assert re.search(r'else if failure != nil \{\s*HStack \{\s*Text\("暂不可用"\)\s*Button\("重试"\)', state)
    assert re.search(r"\.onDisappear\s*\{\s*inputFocused = false\s*pendingLogin = nil", state)
    assert re.search(r"\.onChange\(of: showRelogin\) \{ _, shown in\s*if !shown \{ pendingLogin = nil \}", state)
    assert ".dyReloginSheet(isPresented: $showRelogin" in state
    assert "var needsLogin: Bool { self == .login || self == .loginExpired }" in bridge
    assert "guard loggedIn else { self.finish(id, error: DYAIError.login); return }" in bridge
    assert "reloginAwemeID = request.awemeID" in request
    relogin_completion = state.split(".dyReloginSheet(isPresented: $showRelogin", 1)[1].split("private func presentLogin(for reason:", 1)[0]
    assert re.search(r"\{ verified in\s*let awemeID = reloginAwemeID\s*reloginAwemeID = nil\s*guard verified, let awemeID else \{ return \}\s*host.recheckLogin\(awemeID: awemeID\)", relogin_completion)
    assert state.count("host.recheckLogin(awemeID:") == 1
    login_refresh = state.split("func recheckLogin(_ awemeID: String, host: DYAIHost)", 1)[1].split("func loginPresentationUnavailable", 1)[0]
    assert login_refresh.index("DYLoginState.hasSession()") < login_refresh.index("if hasSession")
    assert "let answerNeedsLogin = conversation?.turns.last?.state.error?.needsLogin == true" in login_refresh
    assert "let suggestionsNeedLogin = conversation?.initial.error?.needsLogin == true" in login_refresh
    assert re.search(r"if answerNeedsLogin \{\s*conversation\?.replaceTurn \{ \$0.state = .failed\(\.interrupted\) \}", login_refresh)
    assert re.search(r"if suggestionsNeedLogin \{\s*conversation\?.finishSuggestions\(nil, error: .interrupted\)", login_refresh)
    assert re.search(r"if !answerNeedsLogin, !suggestionsNeedLogin \{\s*loadSuggestions\(awemeID, host: host, refresh: true\)", login_refresh)
    assert "guard request.page == nil else { return }" in bridge
    receive = bridge.split("func receive(_ message:", 1)[1].split("func cancel(_ id:", 1)[0]
    assert receive.index("Double(request.nextSequence)") < receive.index("guard body.count == 5")
    assert receive.count("finish(id, error: DYAIError.malformed)") == 6
    assert "continuation.onTermination" in bridge and "self?.cancel(id)" in bridge
    finish = bridge.split("private func finish(_ id:", 1)[1].split("extension DouyinBridge", 1)[0]
    assert finish.index("requests.removeValue") < finish.index("window.__ddAI?.abort") < finish.index("continuation.finish")
    assert "xhr.onprogress = xhr.onload = xhr.onerror = xhr.ontimeout = xhr.onabort = null" in bridge

    assert not re.search(r'\b(?:print|debugPrint|NSLog|DDLog|ddWrite|os_log|console\.\w+|log)\s*\(', bridge + state)
    assert not re.search(r'\b(?:UserDefaults|AppStorage|SceneStorage|Keychain|localStorage|sessionStorage|FileManager)\b', bridge + state)
    assert "static let shared = DYAIStore()" in state and "var tab = DYAssistantTab.comments" in state
    assert "fileprivate let id = UUID()" in state and "conversation.rank += 1" in state
    assert "turns.count > 12" in state and "recentIDs.count > 24" in state
    clear = accounts.split("static func clearDouyinSession() async", 1)[1].split("static func clearAccountCaches()", 1)[0]
    assert clear.index(".dySessionWillChange") < clear.index("DYCookieJar.dropNativeSession") < clear.index("await store.httpCookieStore.deleteCookie")
    assert ".dyAccountSessionDidChange" in accounts and ".dySessionLost" in state
    assert 'conversations.removeAll()' in state and 'conversation.draft = ""' in state
    for job in ("suggestionsJob", "answerJob"):
        assert state.count(f"{job}?.id == id") == 2
    assert state.count("self?.accountGeneration == generation") == 4
    assert state.count("guard response.isCurrent() else { throw DYAIError.interrupted }") == 4
    stop = state.split("func stop(_ awemeID:", 1)[1].split("func leave", 1)[0]
    assert "host.selectedID == awemeID" in stop and "conversation.stopAnswer()" in stop
    ask = state.split("func ask(_ input:", 1)[1].split("#if DEBUG", 1)[0]
    assert ask.index("conversation.stopAnswer()") < ask.index("conversation.beginTurn")
    assert "answerJob?.owner != hostID" in state
    assert "focus: commentFocus?.awemeID == current?.id ? commentFocus : nil" in list_player
    assert "focus: panelFocus" not in layout and r".environment(\.dyAIExplicitEntry, openedFromAIMenu)" in layout
    sheet = layout.split("struct DYCommentSheet:", 1)[1].split("struct DYCommentPaneMetrics", 1)[0]
    assert ".id(aweme.id)" not in sheet

    panel = feed.split("struct DYCommentPanel: View", 1)[1].split("struct DYCommentMedia:", 1)[0]
    assert "if showsAI, aweme.live == nil, let aiHost" in panel
    assert ".opacity(showsAI ? 0 : 1)" in panel and ".allowsHitTesting(!showsAI)" in panel
    assert ".accessibilityHidden(showsAI)" in panel and "guard !showsAI, !Task.isCancelled" in panel
    assert stage.count("!isLive, let cur = aweme, cur.live == nil") == 2
    assert "item.live == nil else { return nil }" in layout
    assert feed.count("DYAIHostLifetime(host:") == 2 and "DYAIHostLifetime(host:" in list_player
    assert "DYAIStore.shared.leave(self)" in state
    assert re.search(r"\.onDisappear\s*\{\s*host.isVisible = false\s*host.select\(nil\)", state)

    seek = player.split("private func seekFromAI", 1)[1].split("private func seekTo", 1)[0]
    assert all(check in seek for check in ("request.hostID == aiHost.id", "aiHost.selectedID == id",
        "request.awemeID == id", "isActive", "canControlPlayback", "DDPlayback.shared.appIsActive",
        "UIApplication.shared.applicationState == .active", "isUncovered(level: coverLevel)",
        "player != nil || vlc != nil", "request.seconds.isFinite", "duration - 1", "request.consume()", "seekTo("))
    assert "isPlaying" not in seek
    assert "OpenURLAction" in state and "host.seek(awemeID: aweme.id, seconds: seconds)" in state
    assert "DOUDUO_AI_TIMECODE_FIXTURE" in state
    print("PASS source integration for signer lifecycle, privacy, account boundaries, live guards and scoped seek")


def verify_classic_controls():
    feed = (APP / "DouyinFeedView.swift").read_text(encoding="utf-8")
    dock = (APP / "DYNavigationDock.swift").read_text(encoding="utf-8")
    close = feed.split("private struct DYHorizontalCommentCloseButton:", 1)[1].split("struct DYCommentPanel:", 1)[0]
    panel = feed.split("struct DYCommentPanel:", 1)[1].split("struct DYCommentMedia:", 1)[0]
    header = panel.split("private var commentHeading:", 1)[1].split("var body:", 1)[0]
    assert "if horizontalStatus && !showsCaption" in header
    assert "DYHorizontalCommentCloseButton(" in header
    geometry, representable = close.split("private struct DYWindowCommentCloseButton:", 1)
    assert "DYCommentHeaderInset.closeTarget" in geometry
    assert "DYWindowCommentCloseButton(tint: tint, onClose: onClose, globalFrame: globalFrame)" in geometry
    assert ".onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { globalFrame = $0 }" in geometry
    assert "anchor.resync(globalFrame: globalFrame)" in representable.split("func updateUIView", 1)[1]
    assert 'button.accessibilityIdentifier = "douyin.comments.close"' in close
    assert "window.addSubview(button)" in close
    assert "weak var anchor: Anchor?" in close
    assert "func sample() { anchor?.sampleFrame() }" in close
    move = close.split("override func didMoveToWindow()", 1)[1].split("deinit", 1)[0]
    assert "CADisplayLink(" not in move and move.index("stopSampling()") < move.index("resync()")
    layout = close.split("override func layoutSubviews()", 1)[1].split("func resync(", 1)[0]
    assert "resync()" in layout
    resync = close.split("func resync(", 1)[1].split("func sampleFrame()", 1)[0]
    assert "positionButton()" in resync and "globalFrame != lastGlobalFrame" in resync
    assert "modelFrame != lastModelFrame" in resync
    assert resync.index("guard let window, onClose != nil") < resync.index("guard geometryChanged || positionChanged")
    assert resync.index("guard geometryChanged || positionChanged") < resync.index("lastChange = CACurrentMediaTime()")
    assert resync.index("guard displayLink == nil") < resync.index("CADisplayLink(") and close.count("CADisplayLink(") == 1
    assert "#selector(FrameObserver.sample)" in resync and "link.add(to: .main, forMode: .common)" in resync
    assert "link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)" in resync
    sample = close.split("func sampleFrame()", 1)[1].split("func positionButton()", 1)[0]
    assert "if positionButton() {\n                lastChange = now" in sample
    assert "else if now - lastChange >= 0.3 {\n                stopSampling()" in sample
    position = close.split("func positionButton()", 1)[1].split("func stopSampling()", 1)[0]
    assert "guard let window, onClose != nil else {\n                button.removeFromSuperview()" in position
    assert "presentation.convert(presentation.bounds, to: windowLayer)" in position
    assert "convert(bounds, to: window)" in position and "guard button.frame != frame else { return false }" in position
    assert "anchor.stopTracking()" in close.split("static func dismantleUIView", 1)[1]
    stop = close.split("func stopSampling()", 1)[1].split("func stopTracking()", 1)[0]
    assert "displayLink?.invalidate()" in stop and "displayLink = nil" in stop
    assert "stopSampling()" in close.split("func stopTracking()", 1)[1].split("func makeUIView", 1)[0]

    classic = feed.split("struct DYClassicFeedScreen:", 1)[1].split("private extension Double", 1)[0]
    assert re.search(r"chromeModeRaw == DDChromeMode\.duoClassic\.rawValue\s*\{\s*DYClassicFeedScreen\(", feed)
    assert feed.count("DYAIBubbleOverlay(anchors: aiBubbleAnchors, onOpenAI: openAIAction)") == 1
    assert re.search(r"Tab\(\"首页\"[^\n]*\{[\s\S]*?DYNativeVideoActions\(actions: hidesVideoChrome \? nil : actions,", classic)
    assert "if !hidesVideoChrome, !cleanScreen, let openAIAction" in classic
    assert "onDockResolved: { aiBubbleAnchors.dock = $0 }" in classic
    assert "onDockResolved?(tabs.tabBar)" in dock
    system_bar = dock.split("struct DYSystemTabBar:", 1)[1].split("struct DYActiveVideoActionsKey:", 1)[0]
    assert ".toolbarVisibility(hidden ? .hidden : .visible, for: .tabBar)" in system_bar
    assert ".toolbarVerticalCompressionBehavior(.prefersToolbarItems)" in system_bar
    assert ".modifier(DYSystemTabBar(hidden: hidesVideoChrome || cleanScreen))" in classic
    assert "DYClassicBottomBarHost" not in classic
    standalone = (APP / "DouyinDuoLayout.swift").read_text(encoding="utf-8")
    assert all(name not in standalone for name in ("DYAIBubbleOverlay", "bubbleAnchors:", "measureAIBubbleAnchor"))
    assert feed.count("bubbleAnchors: currentBubbleAnchors") == 1 and "bubbleAnchors: currentBubbleAnchors" in classic
    assert "!hidesVideoChrome && !cleanScreen && aiEntryWork != nil ? aiBubbleAnchors : nil" in classic
    assert feed.count(r".environment(\.dyAIBubbleAnchors,") == 1
    assert r".environment(\.dyAIBubbleAnchors, channel == tab ? currentBubbleAnchors : nil)" in classic
    entry = classic.split("private var aiEntryWork:", 1)[1].split("private var moreExtrasMenu:", 1)[0]
    assert "guard mainTab == .home, !feed.offlinePlayback," in entry
    assert "let item = selectedCommentWork, item.live == nil else { return nil }" in entry
    assert "case .live: nil" in classic.split("private var selectedCommentWork:", 1)[1].split("private var commentAweme:", 1)[0]
    assert all(check in entry for check in ("guard let itemID = aiEntryWork?.id", "guard aiEntryWork?.id == itemID",
        "authorTarget = nil", "captionItem = nil", "DYAIStore.shared.tab = .ai", "showComments = true"))
    assert "DYAIMenuButton(action: openAIAction)" in classic.split("private var moreExtrasMenu:", 1)[1]

    classic_page = feed.split("struct DYClassicVideoPage:", 1)[1].split("private struct DYHorizontalCommentCloseButton:", 1)[0]
    assert re.search(r"let rail = actionCapsule\(fg\)\s*\.measureAIBubbleAnchor\(systemBars && isCurrent \? bubbleAnchors : nil, "
                     r"role: \\.capsule, path: \.inline\)\s*\.modifier\(DYRailReservedNudge\(\)\)", classic_page)
    capsule = classic_page.split("private func actionCapsule(", 1)[1].split("private func toolbarActions", 1)[0]
    assert capsule.index(".padding(.vertical, 8)") < capsule.index(".ddMediaGlassCapsule()")
    assert capsule.index(".frame(width: DYRailCapsule.columnWidth)") < capsule.index(".modifier(DYHoldBoostArea")
    native = dock.split("struct DYNativeVideoActions:", 1)[1].split("extension EnvironmentValues", 1)[0]
    assert "private var railHeight: CGFloat { capsuleDensity.capsuleHeight }" in native
    assert "private var availableBelowControls: CGFloat { max(0, windowHeight - anchorFrame.maxY) }" in native
    layout = native.split("private var bubbleLayout:", 1)[1].split("private var standaloneBottomClearance:", 1)[0]
    assert "guard hostsNativeBubble, !anchorFrame.isEmpty else { return nil }" in layout
    assert "DYClassicRailDensity.toolbarLayout(" in layout
    assert "cleanBottom: DYAIBubbleFit.cleanBottom(anchorFrame), controlsBottom: anchorFrame.maxY," in layout
    assert "windowHeight: windowHeight, dockClearance: dockClearance, previous: density," in layout
    assert "minimumGap: DYAIBubbleFit.minimumCapsuleGap, restoreGap: DYAIBubbleFit.restoreCapsuleGap)" in layout
    slot = native.split("private var slotHeight: CGFloat {", 1)[1].split("private var cleanButton:", 1)[0]
    assert slot.strip() == """let minimum = railHeight + standaloneBottomClearance
        guard !anchorFrame.isEmpty else { return minimum }
        let preferred = (availableBelowControls - 112 + standaloneBottomClearance).rounded(.down)
        return max(minimum, min(preferred, (availableBelowControls - dockClearance).rounded(.down)))
    }"""
    assert "private var dockClearance: CGFloat { onBack == nil ? 90 : 66 }" in native
    cache_height = native.split("private var toolbarSlotHeight:", 1)[1].split("private var slotHeight:", 1)[0]
    assert "bubbleLayout?.slotHeight ?? slotHeight" in cache_height
    assert r'ToolbarItem(id: "video-actions-\(Int(toolbarSlotHeight))-\(Int(standaloneBottomClearance))-\(capsuleDensity.rawValue)", placement: .bottomBar)' in native
    assert ".frame(height: toolbarSlotHeight, alignment: .bottom)" in native
    assert "DYAIBubbleOverlay" not in native and "aiButton" not in native and "onOpenAI" not in native
    assert "var bubbleAnchors: DYAIBubbleAnchors? = nil" in native
    assert r".measureAIBubbleAnchor(bubbleAnchors, role: \.clean, path: .inline" in native
    assert "cleanButton.measureAIBubbleAnchor(actions != nil && verticalEdge != nil ? bubbleAnchors : nil," in native
    assert r".measureAIBubbleAnchor(onBack == nil && !isClean ? bubbleAnchors : nil, role: \.capsule, path: .native)" in native
    marker_modifier = dock.split("func measureAIBubbleAnchor(", 1)[1].split("struct DYAIBubbleAnchor:", 1)[0]
    assert re.search(r"some View \{\s*background \{\s*if let anchors \{\s*DYAIBubbleAnchor\([^)]+\)\s*\}\s*\}"
                     r"\s*\.onGeometryChange\(for: CGRect.self\) \{ \$0.frame\(in: \.global\) \}"
                     r" action: \{ _ in anchors\?\.geometryChanged\(\) \}\s*\}\s*\}\s*$", marker_modifier)
    assert "if let bubbleAnchors" not in native and "if let bubbleAnchors" not in classic_page

    overlay = dock.split("struct DYAIBubbleOverlay:", 1)[1].split("private struct DYAIBubblePositionReader:", 1)[0]
    assert '.accessibilityIdentifier("douyin.ai.bubble")' in overlay and "onOpenAI()" in overlay
    assert ".position(x: placement.frame.midX, y: placement.frame.midY)" in overlay
    assert ".onGeometryChange(for: CGRect.self)" in overlay and ".onHingeChange { _, _ in anchors.geometryChanged() }" in overlay
    probe = dock.split("private struct DYAIBubblePositionReader:", 1)[1].split("/// Keep the same avatar footprint", 1)[0]
    assert r"anchors.clean.matchingPair(with: anchors.capsule, path: \.path," in probe
    assert "visibleFrame: { measuredFrame(of: $0, in: window)?.visible })" in probe
    assert "dock.window === window" in probe and "guard view.window === window," in probe
    assert "$0.isHidden || ($0.layer.presentation()?.opacity ?? Float($0.alpha)) < 0.01" in probe
    assert ".dropFirst()" in probe and r".filter(\.clipsToBounds).map(windowFrame)" in probe
    assert "presentation.convert(presentation.bounds, to: windowLayer)" in probe
    assert "let dockFrame = measuredFrame(of: dock, in: window)" in probe
    assert "return (raw, visible)" in probe
    assert "DYAIBubbleFit.frame(clean: pair.cleanFrame, capsule: pair.capsuleFrame, dock: dockFrame," in probe
    assert "usesNativeBar: pair.clean.path == .native" in probe
    assert "Placement(frame: localFrame, boost: pair.clean.boost)" in probe
    assert re.search(r"var reserved = \(window.reservedRegions\(kind: \.division\) \+ window.reservedRegions\(kind: \.occlusion\)\)"
                     r"\s*\.filter\(\\.isActive\).map\(\\.frame\)", probe)
    assert "window: window.bounds, reserved: reserved," in probe
    assert "wasVisible: placement != nil" in probe
    assert "DYAIBubbleVisibility" not in dock
    publish = probe.split("private func refresh()", 1)[1].split("private func measure()", 1)[0]
    assert re.search(r"DispatchQueue.main.async \{ \[weak self\] in\s*"
                     r"guard let self, let onChange = self.onChange else \{ return \}\s*"
                     r"let next = self.measure\(\)\s*guard next != self.placement else \{ return \}\s*"
                     r"self.placement = next\s*onChange\(next\)", publish)
    assert "Timer" not in probe and "repeats: true" not in probe
    assert "if view.anchors !== anchors { view.attach(to: anchors) }" in probe
    assert r"dock.layer.observe(\.bounds)" in probe and r"dock.layer.observe(\.position)" in probe
    resample = probe.split("func resync()", 1)[1].split("private func sample()", 1)[0]
    first_trigger = "if displayLink == nil { sampleStartedAt = now }"
    extend = "sampleUntil = min(now + 0.4, sampleStartedAt + 0.6)"
    assert resample.index(first_trigger) < resample.index(extend) < resample.index("guard displayLink == nil") < resample.index("CADisplayLink(")
    assert "CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)" in resample
    sample_bubble = probe.split("private func sample()", 1)[1].split("private func stopSampling()", 1)[0]
    assert re.fullmatch(r"\s*\{\s*if CACurrentMediaTime\(\) >= sampleUntil \{ stopSampling\(\) \}\s*refresh\(\)\s*\}\s*", sample_bubble)
    assert "displayLink?.invalidate()" in probe and "view.stopTracking()" in probe
    fit = dock.split("private enum DYAIBubbleFit", 1)[1].split("struct DYAIBubbleOverlay:", 1)[0]
    assert all(value not in fit + probe for value in ("262", "90", "slotHeight", "dockClearance", "availableBelowControls"))
    assert "placement.boost?.blocksTap != true" in overlay
    marker = dock.split("struct DYAIBubbleAnchor:", 1)[1].split("private enum DYAIBubbleFit", 1)[0]
    assert "if window == nil { unregister() }" in marker
    assert "override func layoutSubviews()" in marker and "guard frame != lastFrame" in marker
    assert "anchors?.geometryChanged()" in marker.split("override func layoutSubviews()", 1)[1].split("func unregister()", 1)[0]
    register = marker.split("func register(needsResync:", 1)[1].split("func makeUIView", 1)[0]
    assert register.index("guard window != nil, let anchors, let role") < register.index("anchors[keyPath: role].insert(self)")
    assert "anchors[keyPath: role].remove(self)" in marker
    assert "view.unregister()" in marker.split("static func dismantleUIView", 1)[1]
    assert "view.register(needsResync: changed)" in marker
    print("PASS on-demand window close button tracking and classic-only AI dock action")


def bubble_fit_test():
    dock = (APP / "DYNavigationDock.swift").read_text(encoding="utf-8")
    fit = dock.split("private enum DYAIBubbleFit {", 1)[1].split("\n@available", 1)[0]
    candidates = dock.split("struct DYAIBubbleCandidates<", 1)[1].split("\nextension View", 1)[0]
    return "\nstruct DYAIBubbleCandidates<" + candidates + "\nprivate enum DYAIBubbleFit {" + fit + r'''
let clean = CGRect(x: 240, y: 8, width: 44, height: 44)
let window = CGRect(x: 0, y: 0, width: 300, height: 400)
let candidate = CGRect(x: 240, y: 56, width: 44, height: 44)
func fit(clean: CGRect, capsule: CGRect, dock: CGRect?, window: CGRect,
         reserved: [CGRect], wasVisible: Bool, usesNativeBar: Bool) -> CGRect? {
    let dockFrames = dock.flatMap { raw in
        DYAIBubbleFit.visibleFrame(raw, window: window, clipping: []).map { (raw: raw, visible: $0) }
    }
    return DYAIBubbleFit.frame(clean: clean, capsule: capsule, dock: dockFrames, window: window,
                              reserved: reserved, wasVisible: wasVisible, usesNativeBar: usesNativeBar)
}
func bubble(capsule: CGFloat, dock: CGFloat, visible: Bool = false, reserved: [CGRect] = [],
            bounds: CGRect = window) -> CGRect? {
    fit(clean: clean,
                       capsule: CGRect(x: 240, y: capsule, width: 44, height: 120),
                       dock: CGRect(x: 240, y: dock, width: 44, height: 50),
                       window: bounds, reserved: reserved, wasVisible: visible, usesNativeBar: false)
}
precondition(bubble(capsule: 112, dock: 330) == candidate)
precondition(bubble(capsule: 111, dock: 330) == nil)
precondition(bubble(capsule: 104, dock: 330, visible: true) == candidate)
precondition(bubble(capsule: 103, dock: 330, visible: true) == nil)
precondition(bubble(capsule: 200, dock: 111) == nil)
precondition(bubble(capsule: 200, dock: 104, visible: true) == candidate)
let topDock = CGRect(x: 0, y: 8, width: 300, height: 44)
let cleanBelowTopDock = CGRect(x: 240, y: 64, width: 44, height: 44)
let bottomDock = CGRect(x: 240, y: 330, width: 44, height: 50)
let rail = CGRect(x: 240, y: 200, width: 44, height: 120)
precondition(fit(clean: cleanBelowTopDock, capsule: rail, dock: topDock, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: false) == CGRect(x: 240, y: 112, width: 44, height: 44))
precondition(fit(clean: clean, capsule: rail, dock: nil, window: window,
                 reserved: [], wasVisible: true, usesNativeBar: false) == candidate)
let sharedColumn = CGRect(x: 235, y: 0, width: 65, height: 400)
let fullWidthOverlay = CGRect(x: 0, y: 0, width: 300, height: 320)
let topAtTolerance = CGRect(x: 235, y: clean.minY + 2, width: 65, height: 350)
let topOutsideTolerance = topAtTolerance.offsetBy(dx: 0, dy: 1)
let bottomAtTolerance = CGRect(x: 235, y: 0, width: 65, height: rail.maxY - 2)
let bottomOutsideTolerance = CGRect(x: 235, y: 0, width: 65, height: rail.maxY - 3)
let wideColumn = CGRect(x: 211, y: 0, width: 89, height: 400)
let dockInGap = CGRect(x: 240, y: clean.minY, width: 44, height: 80)
let bottomHorizontalBar = CGRect(x: 0, y: 111, width: 300, height: 50)
let overlappingTopBar = CGRect(x: 0, y: 8, width: 300, height: 130)
let railInGap = CGRect(x: 240, y: 102, width: 44, height: 120)
precondition(fit(clean: clean, capsule: rail, dock: sharedColumn, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == candidate)
precondition(fit(clean: clean, capsule: rail, dock: sharedColumn, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: false) == nil)
precondition(fit(clean: clean, capsule: rail, dock: fullWidthOverlay, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == nil)
precondition(fit(clean: clean, capsule: rail, dock: topAtTolerance, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == candidate)
precondition(fit(clean: clean, capsule: rail, dock: topOutsideTolerance, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == nil)
precondition(fit(clean: clean, capsule: rail, dock: bottomAtTolerance, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == candidate)
precondition(fit(clean: clean, capsule: rail, dock: bottomOutsideTolerance, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == nil)
precondition(fit(clean: clean, capsule: rail, dock: wideColumn, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == nil)
precondition(fit(clean: clean, capsule: rail.offsetBy(dx: -110, dy: 0), dock: sharedColumn, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == nil)
let duoClean = CGRect(x: 395, y: 180, width: 46, height: 36)
let duoCapsule = CGRect(x: 393, y: 327, width: 50, height: 262)
let duoWindow = CGRect(x: 0, y: 0, width: 466, height: 678)
let duoColumn = CGRect(x: 397, y: 0, width: 69, height: 678)
let unclippedWideDock = CGRect(x: 397, y: 0, width: 101, height: 678)
precondition(unclippedWideDock.intersection(duoWindow) == duoColumn)
precondition(fit(clean: duoClean, capsule: duoCapsule, dock: duoColumn, window: duoWindow,
                                reserved: [], wasVisible: false, usesNativeBar: true) == CGRect(x: 396, y: 225, width: 44, height: 44))
let wideClean = CGRect(x: 240, y: 13, width: 44, height: 34)
precondition(fit(clean: wideClean, capsule: rail, dock: sharedColumn, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == candidate)
precondition(fit(clean: duoClean, capsule: duoCapsule, dock: unclippedWideDock, window: duoWindow,
                                reserved: [], wasVisible: false, usesNativeBar: true) == nil)
precondition(fit(clean: clean, capsule: rail, dock: dockInGap, window: window,
                                reserved: [], wasVisible: true, usesNativeBar: true) == nil)
precondition(fit(clean: clean, capsule: rail, dock: bottomHorizontalBar, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == nil)
precondition(fit(clean: clean, capsule: rail, dock: bottomHorizontalBar, window: window,
                                reserved: [], wasVisible: true, usesNativeBar: true) == candidate)
precondition(fit(clean: cleanBelowTopDock, capsule: rail, dock: topDock, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == CGRect(x: 240, y: 112, width: 44, height: 44))
precondition(fit(clean: cleanBelowTopDock, capsule: rail, dock: overlappingTopBar, window: window,
                                reserved: [], wasVisible: false, usesNativeBar: true) == nil)
precondition(fit(clean: clean, capsule: rail, dock: sharedColumn, window: window,
                                reserved: [CGRect(x: 0, y: 80, width: 300, height: 0)],
                                wasVisible: false, usesNativeBar: true) == nil)
precondition(fit(clean: clean, capsule: railInGap, dock: sharedColumn, window: window,
                                reserved: [], wasVisible: true, usesNativeBar: true) == nil)
precondition(bubble(capsule: 200, dock: 330, reserved: [CGRect(x: 0, y: 80, width: 300, height: 0)]) == nil)
precondition(bubble(capsule: 200, dock: 330, bounds: CGRect(x: 0, y: 0, width: 270, height: 400)) == nil)
// An off-axis tab bar does not constrain the gap. An intersecting edge does.
let adjacentBar = CGRect(x: 0, y: 96, width: 239, height: 50)
let overlappingBar = CGRect(x: 0, y: 96, width: 245, height: 50)
precondition(fit(clean: clean, capsule: rail, dock: adjacentBar, window: window,
                 reserved: [], wasVisible: false, usesNativeBar: false) == candidate)
precondition(fit(clean: clean, capsule: rail, dock: overlappingBar, window: window,
                 reserved: [], wasVisible: false, usesNativeBar: false) == nil)
let occlusion = CGRect(x: 280, y: 60, width: 20, height: 20)
precondition(fit(clean: clean, capsule: rail, dock: nil, window: window,
                 reserved: [occlusion], wasVisible: true, usesNativeBar: false) == nil)
precondition(fit(clean: clean, capsule: rail, dock: nil, window: CGRect(x: 0, y: 0, width: 300, height: 99),
                 reserved: [], wasVisible: true, usesNativeBar: false) == nil)

let clippingPane = CGRect(x: 0, y: 0, width: 446, height: 210)
precondition(DYAIBubbleFit.visibleFrame(unclippedWideDock, window: duoWindow, clipping: []) == duoColumn)
precondition(DYAIBubbleFit.visibleFrame(duoClean, window: duoWindow, clipping: [clippingPane])?.maxY == 210)
precondition(DYAIBubbleFit.visibleFrame(duoClean, window: duoWindow,
                                      clipping: [clippingPane.offsetBy(dx: -100, dy: 0)]) == nil)
print("PASS measured AI bubble fit: capsule, dock, hinge, window and hysteresis")

final class CandidateFixture {
    let path: String
    let frame: CGRect?
    let window: Int

    init(_ path: String, _ frame: CGRect?, window: Int = 1) {
        self.path = path
        self.frame = frame
        self.window = window
    }
}

var cleanCandidates = DYAIBubbleCandidates<CandidateFixture>()
var capsuleCandidates = DYAIBubbleCandidates<CandidateFixture>()
let validClean = CandidateFixture("native", clean)
let oldCapsule = CandidateFixture("native", rail)
let newRail = rail.offsetBy(dx: 0, dy: 10)
let newCapsule = CandidateFixture("native", newRail)
let foreignClean = CandidateFixture("native", clean.offsetBy(dx: 0, dy: 30), window: 2)
let hiddenClean = CandidateFixture("native", nil)
let staleClean = CandidateFixture("inline", clean.offsetBy(dx: 0, dy: 10))
let foreignCapsule = CandidateFixture("native", rail.offsetBy(dx: 0, dy: 30), window: 2)
let hiddenCapsule = CandidateFixture("native", nil)

func selectPair() -> (clean: CandidateFixture, cleanFrame: CGRect, capsuleFrame: CGRect)? {
    cleanCandidates.matchingPair(with: capsuleCandidates, path: \.path,
                                 visibleFrame: { $0.window == 1 ? $0.frame : nil })
}

precondition(cleanCandidates.insert(validClean))
precondition(cleanCandidates.insert(staleClean))
precondition(cleanCandidates.insert(foreignClean))
precondition(cleanCandidates.insert(hiddenClean))
precondition(capsuleCandidates.insert(oldCapsule))
precondition(capsuleCandidates.insert(newCapsule))
precondition(capsuleCandidates.insert(foreignCapsule))
precondition(capsuleCandidates.insert(hiddenCapsule))
precondition(!capsuleCandidates.insert(oldCapsule))
precondition(selectPair()?.clean === validClean && selectPair()?.capsuleFrame == newRail)
precondition(capsuleCandidates.remove(newCapsule))
precondition(selectPair()?.capsuleFrame == rail)
var temporaryCapsule: CandidateFixture? = CandidateFixture("native", newRail)
weak var weakCapsule = temporaryCapsule
precondition(capsuleCandidates.insert(temporaryCapsule!))
precondition(selectPair()?.capsuleFrame == newRail)
temporaryCapsule = nil
precondition(weakCapsule == nil && selectPair()?.capsuleFrame == rail)
precondition(cleanCandidates.remove(validClean))
precondition(selectPair() == nil)
precondition(cleanCandidates.insert(validClean))
precondition(selectPair()?.capsuleFrame == rail)
precondition(capsuleCandidates.remove(oldCapsule))
precondition(selectPair() == nil)
print("PASS weak bubble candidates: stale path, hidden/foreign windows and fallback after removal")
'''


def main():
    bridge = APP / "DouyinBridge+AI.swift"
    subprocess.run(["node", "-e", NODE_TEST, str(bridge)], check=True)
    with tempfile.TemporaryDirectory(prefix="ai-douyin-") as directory:
        harness = Path(directory) / "main.swift"
        harness.write_text(SWIFT_TEST + bubble_fit_test(), encoding="utf-8")
        executable = harness.with_name("verify")
        subprocess.run(["swiftc", str(APP / "DYAIAssistParse.swift"), str(harness), "-o", str(executable)], check=True)
        subprocess.run([str(executable)], check=True)
    verify_integration()
    verify_classic_controls()


if __name__ == "__main__":
    main()

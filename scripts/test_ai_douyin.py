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
    clear = accounts.split("static func clearDouyinSession() async", 1)[1]
    assert clear.index(".dySessionWillChange") < clear.index("await store.httpCookieStore.deleteCookie")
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


def main():
    bridge = APP / "DouyinBridge+AI.swift"
    subprocess.run(["node", "-e", NODE_TEST, str(bridge)], check=True)
    with tempfile.TemporaryDirectory(prefix="ai-douyin-") as directory:
        harness = Path(directory) / "main.swift"
        harness.write_text(SWIFT_TEST, encoding="utf-8")
        executable = harness.with_name("verify")
        subprocess.run(["swiftc", str(APP / "DYAIAssistParse.swift"), str(harness), "-o", str(executable)], check=True)
        subprocess.run([str(executable)], check=True)
    verify_integration()


if __name__ == "__main__":
    main()

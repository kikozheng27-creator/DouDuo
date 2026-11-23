import Combine
import WebKit

enum DYAIError: String, Error {
    case login, loginExpired, signing, http, mediaType, empty, malformed, interrupted, network, timeout

    var needsLogin: Bool { self == .login || self == .loginExpired }
}

enum DYAIEvent {
    case delta(String)
    case suggestions([String])
    case done
}

enum DYAIOperation {
    case suggestions(awemeID: String)
    case answer(awemeID: String, query: String, conversation: UUID, rank: Int)

    var arguments: [String: Any] {
        switch self {
        case .suggestions(let id):
            return ["itemID": id]
        case .answer(let id, let query, let conversation, let rank):
            return ["params": [
                "count": 5, "cursor": 0, "token": "search", "ai_page_type": "ai_chat",
                "ai_search_enter_from_group_id": id, "search_channel": "aweme_ai_chat",
                "enable_ai_tab_new_framework": 1, "need_integration_card": 1, "ai_chat_message_use_lynx": 1,
                "enter_method": "video_summary", "enter_from": "comment_ai_analysis",
                "search_type": "ai_chat_search", "aid": "6383", "keyword": query, "query": query,
                "search_source": "comment_ai_analysis", "use_container_protocol": 1,
                "conversation_id": conversation.uuidString.lowercased(), "conversation_rank": rank,
                "use_a2ui_protocol": 1,
                "extra": ["appId": "6383", "itemId": id, "query": query, "yumme_scene": "video_summary"],
                "page_name": "comment_ai_analysis", "related_gid": id, "pre_search_id": "",
                "is_user_triggered": 1, "scene": "comment_2tab", "need_personal_recommend": 1,
                "device_platform": "web"
            ]]
        }
    }

    var isAnswer: Bool {
        if case .answer = self { return true }
        return false
    }
}

@MainActor
final class DYAIWeakRelay: NSObject, WKScriptMessageHandler {
    weak var transport: DYAITransport?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        transport?.receive(message)
    }
}

@MainActor
final class DYAITransport {
    static let handler = "ddAIStream"
    typealias Stream = AsyncThrowingStream<DYAIEvent, Error>

    struct Response {
        let events: Stream
        let isCurrent: @MainActor () -> Bool
    }

    @MainActor
    private final class Request {
        let account: Int
        var identity: DYAIRequestIdentity?
        let operation: DYAIOperation
        let continuation: Stream.Continuation
        var prep: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var page: String?
        var nextSequence = 1
        var hasAnswer = false
        var hasSuggestions = false

        init(account: Int, operation: DYAIOperation, continuation: Stream.Continuation) {
            self.account = account
            self.operation = operation
            self.continuation = continuation
        }
    }

    private weak var bridge: DouyinBridge?
    private weak var web: WKWebView?
    private let controller: WKUserContentController
    private var requests: [UUID: Request] = [:]
    private var navigationGeneration = 0

    init(bridge: DouyinBridge) {
        self.bridge = bridge
        web = bridge.web
        controller = bridge.web.configuration.userContentController
        let relay = DYAIWeakRelay()
        relay.transport = self
        controller.add(relay, name: Self.handler)
        controller.addUserScript(WKUserScript(source: DouyinBridge.aiStreamJS,
                                              injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    isolated deinit {
        invalidate()
        controller.removeScriptMessageHandler(forName: Self.handler)
    }

    private var identity: DYAIRequestIdentity? {
        guard let bridge, bridge === DouyinBridge.aiSigner else { return nil }
        return DYAIRequestIdentity(document: bridge.signGen, account: DYAIStore.shared.accountGeneration,
                                   navigation: navigationGeneration)
    }

    func stream(id: UUID, operation: DYAIOperation) -> Response {
        let (stream, continuation) = Stream.makeStream(bufferingPolicy: .bufferingNewest(3))
        guard let identity else {
            continuation.finish(throwing: DYAIError.signing)
            return Response(events: stream, isCurrent: { false })
        }

        let request = Request(account: identity.account, operation: operation, continuation: continuation)
        requests[id] = request
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.cancel(id) }
        }
        armDeadline(id, request, seconds: 25, error: .signing)
        request.prep = Task { [weak self, weak request] in
            let loggedIn = await DYLoginState.hasSession()
            guard let self, let request, self.acceptsPreflight(id, request) else { return }
            guard loggedIn else { self.finish(id, error: DYAIError.login); return }
            await self.prepareRequest(id, request)
        }
        // The consumer can still validate buffered events after the request was removed.
        return Response(events: stream, isCurrent: { [weak self] in self?.isCurrent(request) == true })
    }

    private func acceptsPreflight(_ id: UUID, _ request: Request) -> Bool {
        !Task.isCancelled && requests[id] === request && identity?.account == request.account
            && !DYAIStore.shared.accountChanging
    }

    private func prepareRequest(_ id: UUID, _ request: Request) async {
        guard let bridge else { finish(id, error: DYAIError.signing); return }
        if !bridge.signReady {
            for await publishedReady in bridge.$signReady.values {
                guard acceptsPreflight(id, request) else { return }
                if publishedReady, bridge.signReady { break }
            }
        }
        guard acceptsPreflight(id, request) else { return }
        let web = bridge.web
        guard let identity, bridge.signReady, !web.isLoading, Self.isSigner(web.url),
              DYAIStore.shared.previousAccountDocument != identity.document else {
            finish(id, error: DYAIError.signing)
            return
        }
        let page = (try? await web.evaluateJavaScript("window.__ddAI?.page")) as? String
        guard acceptsPreflight(id, request) else { return }
        guard self.identity == identity, let page, !page.isEmpty, page.utf16.count <= 80,
              bridge.signReady, !web.isLoading, Self.isSigner(web.url) else {
            finish(id, error: DYAIError.signing)
            return
        }
        if request.operation.isAnswer {
            // The legacy probe swallows cancellation. Keep its sleep independent of this request.
            let probe = Task { await bridge.waitWriteHooks(seconds: 3) }
            let hooksReady = await probe.value
            guard acceptsPreflight(id, request) else { return }
            guard self.identity == identity, hooksReady, bridge.signReady, !web.isLoading, Self.isSigner(web.url) else {
                finish(id, error: DYAIError.signing)
                return
            }
        }
        request.identity = identity
        launch(id, request, page: page, web: web)
    }

    private func launch(_ id: UUID, _ request: Request, page: String, web: WKWebView) {
        guard request.page == nil else { return }
        request.page = page
        let operation = request.operation
        armDeadline(id, request, seconds: operation.isAnswer ? 125 : 18, error: .timeout)
        var args = operation.arguments
        args["id"] = id.uuidString
        args["page"] = page
        let script = operation.isAnswer
            ? "return window.__ddAI?.start(id, page, params) === true"
            : DouyinBridge.requestJS + "\nreturn window.__ddAI?.suggest(id, page, itemID, base) === true"
        web.callAsyncJavaScript(script, arguments: args, in: nil, in: .page) { [weak self, weak request] result in
            guard let self, let request, self.accepts(id, request) else { return }
            guard case .success(let value) = result, (value as? Bool) == true else {
                self.finish(id, error: DYAIError.signing)
                return
            }
        }
    }

    private func armDeadline(_ id: UUID, _ request: Request, seconds: Int, error: DYAIError) {
        request.deadline?.cancel()
        request.deadline = Task { [weak self, weak request] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, let request, self.requests[id] === request, !Task.isCancelled else { return }
            self.finish(id, error: error)
        }
    }

    private static func isSigner(_ url: URL?) -> Bool {
        url?.scheme == "https" && url?.host == "www.douyin.com" && (url?.port == nil || url?.port == 443)
    }

    private func accepts(_ id: UUID, _ request: Request) -> Bool {
        requests[id] === request && isCurrent(request)
    }

    private func isCurrent(_ request: Request) -> Bool {
        guard let identity, let boundIdentity = request.identity else { return false }
        return boundIdentity.accepts(identity, accountChanging: DYAIStore.shared.accountChanging)
    }

    func receive(_ message: WKScriptMessage) {
        let origin = message.frameInfo.securityOrigin
        guard message.name == Self.handler, let bridge, bridge === DouyinBridge.aiSigner,
              message.webView === bridge.web, message.frameInfo.isMainFrame, Self.isSigner(bridge.web.url),
              origin.protocol == "https", origin.host == "www.douyin.com", origin.port == 0 || origin.port == 443,
              let body = message.body as? [String: Any],
              let rawID = body["id"] as? String, rawID.utf8.count == 36, let id = UUID(uuidString: rawID),
              let request = requests[id], accepts(id, request),
              let page = body["page"] as? String, page == request.page,
              let sequence = body["seq"] as? NSNumber,
              CFGetTypeID(sequence) != CFBooleanGetTypeID(), sequence.doubleValue == Double(request.nextSequence)
        else { return }

        guard body.count == 5, let kind = body["kind"] as? String, kind.utf8.count <= 12 else {
            finish(id, error: DYAIError.malformed)
            return
        }
        switch kind {
        case "delta":
            guard request.operation.isAnswer, !request.hasSuggestions, let value = body["value"] as? String,
                  value.utf16.count <= 32_768 else {
                finish(id, error: DYAIError.malformed)
                return
            }
            request.hasAnswer = !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            request.continuation.yield(.delta(value))
        case "suggest":
            guard !request.hasSuggestions, !request.operation.isAnswer || request.hasAnswer,
                  let value = body["value"] as? [String], value.count <= 8,
                  value.allSatisfy({ !$0.isEmpty && $0.utf16.count <= 160 }) else {
                finish(id, error: DYAIError.malformed)
                return
            }
            request.hasSuggestions = true
            request.continuation.yield(.suggestions(value))
        case "done":
            guard body["value"] is NSNull,
                  request.operation.isAnswer ? request.hasAnswer : request.hasSuggestions else {
                finish(id, error: DYAIError.malformed)
                return
            }
            request.continuation.yield(.done)
            finish(id, abort: false)
        case "error":
            guard let value = body["value"] as? String, value.utf8.count <= 16,
                  let error = DYAIError(rawValue: value) else {
                finish(id, error: DYAIError.malformed)
                return
            }
            finish(id, error: error, abort: false)
        default:
            finish(id, error: DYAIError.malformed)
        }
        request.nextSequence += 1
    }

    func cancel(_ id: UUID) { finish(id, error: CancellationError()) }

    func invalidateDocument() {
        // Site navigation does not advance the legacy signer generation.
        navigationGeneration += 1
        for (id, request) in Array(requests) where request.identity != nil {
            finish(id, error: DYAIError.interrupted)
        }
    }

    func invalidate() {
        for id in Array(requests.keys) { finish(id, error: DYAIError.interrupted) }
    }

    private func finish(_ id: UUID, error: Error? = nil, abort: Bool = true) {
        guard let request = requests.removeValue(forKey: id) else { return }
        request.prep?.cancel()
        request.deadline?.cancel()
        if abort, let page = request.page, let web {
            web.callAsyncJavaScript("window.__ddAI?.abort(id, page)", arguments: ["id": id.uuidString, "page": page],
                                    in: nil, in: .page, completionHandler: nil)
        }
        request.continuation.finish(throwing: error)
    }
}

extension DouyinBridge {
    // The signer runs in the page world so the existing SDK wraps XMLHttpRequest.
    static let aiStreamJS = #"""
    (() => {
      if (location.origin !== "https://www.douyin.com") return;
      const page = crypto.randomUUID();
      const active = new Map();
      const list = value => Array.isArray(value) ? value : [];
      const parse = text => { try { return JSON.parse(text); } catch (_) { return null; } };
      const suggestions = items => [...new Set(list(items)
        .map(item => typeof item?.content === "string" ? item.content.trim() : "")
        .filter(text => text.length > 0 && text.length <= 160))].slice(0, 8);
      const isLoggedOut = payload => payload.status_code === 8 ||
        [payload.status_msg, payload.message].some(message =>
          ["用户未登录", "未登录", "请先登录", "登录已失效"].includes(message));
      const mime = xhr => (xhr.getResponseHeader("Content-Type") || "").split(";")[0].trim().toLowerCase();

      function connect(id, expectedPage, method, path, body, consume) {
        if (expectedPage !== page || active.has(id)) return false;
        let sequence = 0, idle, deadline;
        const xhr = new XMLHttpRequest();
        const send = (kind, value) => window.webkit.messageHandlers.ddAIStream.postMessage({
          id, page, seq: ++sequence, kind, value
        });
        const close = (kind, value = null) => {
          if (active.get(id) !== close) return;
          active.delete(id);
          xhr.onprogress = xhr.onload = xhr.onerror = xhr.ontimeout = xhr.onabort = null;
          clearTimeout(idle);
          clearTimeout(deadline);
          try { xhr.abort(); } catch (_) {}
          if (kind) send(kind, value);
        };
        const fail = code => close("error", code);
        const touch = () => {
          clearTimeout(idle);
          idle = setTimeout(() => fail("timeout"), 30000);
        };
        const read = final => {
          if (active.get(id) !== close) return;
          try {
            if (xhr.status !== 200) {
              if (final || xhr.status !== 0) fail(xhr.status === 0 ? "network" : "http");
              return;
            }
            consume(xhr, final, send, close, fail);
          } catch (_) {
            fail("malformed");
          }
        };
        active.set(id, close);
        try {
          xhr.open(method, path);
          xhr.withCredentials = true;
          xhr.setRequestHeader("Accept", method === "POST" ? "text/event-stream" : "application/json");
          if (method === "POST") xhr.setRequestHeader("Content-Type", "application/json");
          xhr.onprogress = () => {
            if (active.get(id) !== close) return;
            touch();
            if (method === "POST") read(false);
          };
          xhr.onload = () => read(true);
          xhr.onerror = () => fail("network");
          xhr.onabort = () => fail("interrupted");
          xhr.ontimeout = () => fail("timeout");
          touch();
          deadline = setTimeout(() => fail("timeout"), method === "POST" ? 120000 : 14000);
          xhr.send(body);
        } catch (_) {
          fail("network");
        }
        return true;
      }

      function start(id, expectedPage, params) {
        const query = new URLSearchParams();
        for (const [key, value] of Object.entries(params)) {
          if (key === "extra") {
            for (const [name, field] of Object.entries(value)) query.set("extra[" + name + "]", field);
          } else query.set(key, value);
        }
        let offset = 0, pending = "", dataLines = [], blockSize = 0;
        let latest = "", published = "", nextSuggestions = null, ended = false, sawPayload = false;
        let skipLF = false, discardBlock = false;
        const bodyLimit = 8388608, blockLimit = 1048576;

        function block() {
          if (dataLines.length === 0) return null;
          const payload = parse(dataLines.join("\n"));
          dataLines = [];
          blockSize = 0;
          if (!payload || typeof payload !== "object" || Array.isArray(payload)) return "malformed";
          sawPayload = true;
          if (isLoggedOut(payload)) return "loginExpired";
          if (Object.hasOwn(payload, "status_code") && payload.status_code !== 0 && payload.status_code !== 200) return "http";
          let blockContent = latest, blockSuggestions = nextSuggestions, blockEnded = ended;
          for (const item of list(payload.data)) {
            for (const node of list(item?.display?.display?.data)) {
              const model = node?.updateDataModel;
              if (model?.path !== "/content" || typeof model.value !== "string") continue;
              if (model.value.length > 32768) return "malformed";
              blockContent = model.value;
            }
            for (const entry of list(item?.container_info?.business_data)) {
              const raw = entry?.data?.raw_data;
              const queries = typeof raw === "string" ? parse(raw)?.display?.query_list : null;
              if (Array.isArray(queries)) blockSuggestions = suggestions(queries);
            }
            blockEnded ||= item?.is_end === true;
          }
          latest = blockContent;
          nextSuggestions = blockSuggestions;
          ended = blockEnded;
          return null;
        }

        function line(text) {
          if (text === "") {
            if (discardBlock) {
              discardBlock = false;
              return null;
            }
            return block();
          }
          if (discardBlock) return null;
          if (text.startsWith("data:") && blockSize + text.length <= blockLimit) {
            blockSize += text.length;
            dataLines.push(text.slice(5).replace(/^ /, ""));
            return null;
          }
          if (/^(?:event:|type:|id:|retry:|:)/.test(text)) return null;
          if (!ended) return "malformed";
          // Keep scanning after a bad trailing block for any complete suggestions.
          discardBlock = true;
          dataLines = [];
          blockSize = 0;
          return null;
        }

        return connect(id, expectedPage, "POST", "/aweme/v1/flower/stream/?" + query,
                       JSON.stringify(params), (xhr, final, send, close, fail) => {
          if (mime(xhr) !== "text/event-stream") {
            if (xhr.responseText.length > 8192) return fail("mediaType");
            if (!final) return;
            const payload = parse(xhr.responseText);
            return fail(payload && isLoggedOut(payload) ? "loginExpired" : "mediaType");
          }
          const text = xhr.responseText;
          const overflow = text.length > bodyLimit;
          const chunk = text.slice(offset, bodyLimit);
          offset = Math.min(text.length, bodyLimit);
          if (chunk.length) {
            pending += skipLF && chunk.startsWith("\n") ? chunk.slice(1) : chunk;
            skipLF = false;
          }
          let lineStart = 0, error = null;
          const newlines = /\r\n|\r|\n/g;
          for (const match of pending.matchAll(newlines)) {
            error = line(pending.slice(lineStart, match.index));
            lineStart = match.index + match[0].length;
            // CR terminates a line now. If the next chunk starts with its LF, consume that LF once.
            if (match[0] === "\r" && lineStart === pending.length) skipLF = true;
            if (error && !ended) break;
            if (ended) error = null;
          }
          pending = pending.slice(lineStart);
          if (!error && final && !overflow) {
            error = (pending ? line(pending) : null) || (discardBlock ? null : block());
          }
          if (!ended && (overflow || pending.length > blockLimit)) error = "malformed";
          if (latest !== published) {
            published = latest;
            send("delta", latest);
          }
          if (error && !ended) return fail(error);
          if (ended && latest.trim()) {
            if (nextSuggestions !== null) send("suggest", nextSuggestions);
            close("done");
          } else if (ended || final) {
            fail(!sawPayload || (ended && !latest.trim()) ? "empty" : "interrupted");
          }
        });
      }

      function suggest(id, expectedPage, itemID, base) {
        const query = new URLSearchParams({ ...base, item_id: itemID });
        return connect(id, expectedPage, "GET", "/douyin/select/study/ai_assistant/watch/sug/get?" + query,
                       null, (xhr, _, send, close, fail) => {
          if (xhr.responseText.length > 131072) return fail("malformed");
          const payload = parse(xhr.responseText);
          if (!payload || typeof payload !== "object" || Array.isArray(payload)) return fail("malformed");
          if (isLoggedOut(payload)) return fail("loginExpired");
          const status = payload.status_code;
          if (status !== undefined && status !== 0 && status !== 200) return fail("http");
          if (!Array.isArray(payload.question_list) && !(status === 0 || status === 200)) return fail("malformed");
          send("suggest", suggestions(payload.question_list));
          close("done");
        });
      }

      Object.defineProperty(window, "__ddAI", {
        value: Object.freeze({ page, start, suggest, abort(id, expectedPage) {
          if (expectedPage === page) active.get(id)?.();
        } }),
        writable: false, configurable: false
      });
    })();
    """#
}

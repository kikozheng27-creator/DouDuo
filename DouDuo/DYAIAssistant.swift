import Combine
import SwiftUI

extension Notification.Name {
    static let dySessionWillChange = Notification.Name("douduo.sessionWillChange")
    static let dyAccountSessionDidChange = Notification.Name("douduo.accountSessionDidChange")
}

enum DYAssistantTab {
    case comments, ai
}

@MainActor
@Observable
final class DYAIStore {
    static let shared = DYAIStore()
    static let summaryQuery = "总结当前视频内容"
    static let queryLimit = 160

    var tab = DYAssistantTab.comments
    private(set) var accountGeneration = 0
    private(set) var accountChanging = false
    private(set) var previousAccountDocument: Int?
    private var conversations: [String: Conversation] = [:]
    @ObservationIgnored private var recentIDs: [String] = []
    @ObservationIgnored private var accountChanges: AnyCancellable?

    enum State: Equatable {
        case idle, loading, done, stopped, failed(DYAIError)

        var error: DYAIError? {
            if case .failed(let error) = self { return error }
            return nil
        }
    }

    struct Turn: Identifiable {
        let id: UUID
        let query: String
        var answer = ""
        var state = State.loading
    }

    @MainActor
    fileprivate struct Job {
        let id: UUID
        let owner: UUID
        weak var transport: DYAITransport?
        let task: Task<Void, Never>

        func cancel() {
            transport?.cancel(id)
            task.cancel()
        }
    }

    @MainActor
    @Observable
    final class Conversation {
        fileprivate let id = UUID()
        fileprivate var rank = 0
        fileprivate var answerJob: Job?
        fileprivate var suggestionsJob: Job?
        private(set) var turns: [Turn] = []
        fileprivate(set) var initial = State.idle
        private(set) var suggestions: [String] = []
        fileprivate var hasFollowUps = false
        var draft = ""

        fileprivate func replaceTurn(_ update: (inout Turn) -> Void) {
            guard let index = turns.indices.last else { return }
            update(&turns[index])
        }

        fileprivate func canAsk(from hostID: UUID) -> Bool { answerJob?.owner != hostID }

        fileprivate func stopAnswer() {
            guard let job = answerJob else { return }
            answerJob = nil
            job.cancel()
            replaceTurn { $0.state = .stopped }
        }

        fileprivate func stopSuggestions() {
            guard let job = suggestionsJob else { return }
            suggestionsJob = nil
            job.cancel()
            initial = .idle
        }

        fileprivate func beginTurn(id: UUID, query: String, replacing: Bool) {
            if replacing { turns.removeLast() }
            turns.append(Turn(id: id, query: query))
            if turns.count > 12 { turns.removeFirst() }
        }

        fileprivate func finishSuggestions(_ next: [String]?, error: DYAIError? = nil) {
            initial = error.map(State.failed) ?? .done
            if !hasFollowUps, let next { suggestions = next }
        }

        fileprivate func setFollowUps(_ next: [String]) {
            suggestions = next
            hasFollowUps = true
        }
    }

    private init() {
        let notifications = NotificationCenter.default
        accountChanges = Publishers.Merge3(notifications.publisher(for: .dySessionWillChange),
                                            notifications.publisher(for: .dyAccountSessionDidChange),
                                            notifications.publisher(for: .dySessionLost))
            .sink { [weak self] notification in
                // Both the account store and the session watcher post on the main actor.
                MainActor.assumeIsolated {
                    self?.invalidateAccount(changing: notification.name == .dySessionWillChange)
                }
            }
    }

    private func invalidateAccount(changing: Bool) {
        accountGeneration += 1
        accountChanging = changing
        previousAccountDocument = DouyinBridge.aiSigner?.signGen
        for conversation in conversations.values {
            conversation.stopAnswer()
            conversation.stopSuggestions()
            conversation.draft = ""
        }
        conversations.removeAll()
        recentIDs.removeAll()
        DouyinBridge.aiSigner?.aiTransport?.invalidate()
    }

    func existing(_ awemeID: String) -> Conversation? { conversations[awemeID] }

    private func conversation(for awemeID: String) -> Conversation {
        recentIDs.removeAll { $0 == awemeID }
        recentIDs.append(awemeID)
        if let conversation = conversations[awemeID] { return conversation }

        if recentIDs.count > 24, let evicted = conversations.removeValue(forKey: recentIDs.removeFirst()) {
            evicted.stopAnswer()
            evicted.stopSuggestions()
        }

        let conversation = Conversation()
        conversations[awemeID] = conversation
        return conversation
    }

    func prepare(_ awemeID: String, host: DYAIHost, retry: Bool = false) {
        loadSuggestions(awemeID, host: host, refresh: retry)
    }

    func recheckLogin(_ awemeID: String, host: DYAIHost) async {
        let generation = accountGeneration
        let hasSession = await DYLoginState.hasSession()
        guard accountGeneration == generation, !accountChanging else { return }
        if hasSession {
            let conversation = existing(awemeID)
            let answerNeedsLogin = conversation?.turns.last?.state.error?.needsLogin == true
            let suggestionsNeedLogin = conversation?.initial.error?.needsLogin == true
            if answerNeedsLogin {
                conversation?.replaceTurn { $0.state = .failed(.interrupted) }
            }
            if suggestionsNeedLogin {
                conversation?.finishSuggestions(nil, error: .interrupted)
            }
            if !answerNeedsLogin, !suggestionsNeedLogin {
                loadSuggestions(awemeID, host: host, refresh: true)
            }
        } else if host.selectedID == awemeID {
            let conversation = conversation(for: awemeID)
            conversation.stopSuggestions()
            conversation.finishSuggestions(nil, error: .login)
        }
    }

    func loginPresentationUnavailable(_ request: DYAIHost.LoginRequest) {
        guard accountGeneration == request.accountGeneration, !accountChanging,
              let conversation = existing(request.awemeID) else { return }
        if conversation.turns.last?.state.error == request.reason {
            conversation.replaceTurn { $0.state = .failed(.interrupted) }
        } else if conversation.initial.error == request.reason {
            conversation.finishSuggestions(nil, error: .interrupted)
        }
    }

    private func loadSuggestions(_ awemeID: String, host: DYAIHost, refresh: Bool) {
        guard host.selectedID == awemeID, !accountChanging else { return }
        let conversation = conversation(for: awemeID)
        guard conversation.initial == .idle || (refresh && conversation.initial != .loading) else { return }
        #if DEBUG
        if Self.usesTimecodeFixture {
            conversation.finishSuggestions([])
            return
        }
        #endif
        guard let transport = DouyinBridge.aiSigner?.aiTransport else {
            conversation.finishSuggestions(nil, error: .signing)
            return
        }
        let id = UUID()
        let generation = accountGeneration
        let response = transport.stream(id: id, operation: .suggestions(awemeID: awemeID))
        conversation.initial = .loading
        let task = Task { [weak self, weak conversation] in
            var values: [String]?
            var failure: DYAIError?
            do {
                for try await event in response.events {
                    guard !Task.isCancelled, self?.accountGeneration == generation,
                          conversation?.suggestionsJob?.id == id else { return }
                    guard response.isCurrent() else { throw DYAIError.interrupted }
                    if case .suggestions(let next) = event { values = next }
                }
                guard response.isCurrent() else { throw DYAIError.interrupted }
            } catch {
                failure = (error as? DYAIError) ?? .interrupted
            }
            guard !Task.isCancelled, self?.accountGeneration == generation,
                  let conversation, conversation.suggestionsJob?.id == id else { return }
            conversation.suggestionsJob = nil
            conversation.finishSuggestions(failure == nil ? values : nil, error: failure)
        }
        conversation.suggestionsJob = Job(id: id, owner: host.id, transport: transport, task: task)
    }

    func ask(_ input: String, awemeID: String, host: DYAIHost, retry: Bool = false) {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard host.selectedID == awemeID, !accountChanging,
              !query.isEmpty, query.utf16.count <= Self.queryLimit else { return }
        let conversation = conversation(for: awemeID)
        guard conversation.canAsk(from: host.id),
              !retry || conversation.turns.last?.state.error != nil else { return }
        conversation.stopAnswer()
        let id = UUID()
        conversation.beginTurn(id: id, query: query, replacing: retry)
        let transport = DouyinBridge.aiSigner?.aiTransport
        conversation.rank += 1
        let generation = accountGeneration
        let operation = DYAIOperation.answer(awemeID: awemeID, query: query,
                                             conversation: conversation.id, rank: conversation.rank)
        guard let response = answerStream(id: id, transport: transport, operation: operation) else {
            conversation.replaceTurn { $0.state = .failed(.signing) }
            return
        }
        let task = Task { [weak self, weak conversation] in
            var outcome = State.done
            var followUps: [String]?
            do {
                for try await event in response.events {
                    guard !Task.isCancelled, self?.accountGeneration == generation,
                          let conversation, conversation.answerJob?.id == id else { return }
                    guard response.isCurrent() else { throw DYAIError.interrupted }
                    switch event {
                    case .delta(let snapshot): conversation.replaceTurn { $0.answer = snapshot }
                    case .suggestions(let next): followUps = next
                    case .done: break
                    }
                }
                guard response.isCurrent() else { throw DYAIError.interrupted }
            } catch {
                outcome = .failed((error as? DYAIError) ?? .interrupted)
            }
            guard !Task.isCancelled, self?.accountGeneration == generation,
                  let conversation, conversation.answerJob?.id == id else { return }
            conversation.answerJob = nil
            if outcome == .done { conversation.setFollowUps(followUps ?? []) }
            conversation.replaceTurn { $0.state = outcome }
        }
        conversation.answerJob = Job(id: id, owner: host.id, transport: transport, task: task)
    }

    #if DEBUG
    private static var usesTimecodeFixture: Bool {
        ProcessInfo.processInfo.environment["DOUDUO_AI_TIMECODE_FIXTURE"] == "1"
    }
    #endif

    private func answerStream(id: UUID, transport: DYAITransport?, operation: DYAIOperation) -> DYAITransport.Response? {
        #if DEBUG
        if Self.usesTimecodeFixture {
            let events = DYAITransport.Stream { continuation in
                continuation.yield(.delta("### 合成时间点\n- 0:03\n- 0:08"))
                continuation.yield(.done)
                continuation.finish()
            }
            return DYAITransport.Response(events: events, isCurrent: { true })
        }
        #endif
        return transport?.stream(id: id, operation: operation)
    }

    func stop(_ awemeID: String, host: DYAIHost) {
        guard host.selectedID == awemeID, !accountChanging, let conversation = conversations[awemeID] else { return }
        conversation.stopAnswer()
    }

    func leave(_ host: DYAIHost) {
        guard let awemeID = host.selectedID, let conversation = conversations[awemeID] else { return }
        if conversation.answerJob?.owner == host.id { conversation.stopAnswer() }
        if conversation.suggestionsJob?.owner == host.id { conversation.stopSuggestions() }
    }
}

@MainActor
@Observable
final class DYAIHost {
    struct Selection: Equatable {
        var channel: DYTab? = nil
        let awemeID: String?
    }

    struct LoginRequest: Equatable {
        let id = UUID()
        let hostID: UUID
        let awemeID: String
        let accountGeneration: Int
        let reason: DYAIError
        let fromBottomSheet: Bool

        @MainActor
        func isCurrent(for host: DYAIHost) -> Bool {
            host.id == hostID && host.isVisible && host.selectedID == awemeID
                && DYAIStore.shared.accountGeneration == accountGeneration
                && !DYAIStore.shared.accountChanging
                && UIApplication.shared.applicationState == .active
        }
    }

    let id = UUID()
    let usesAppLogin: Bool
    private(set) var selectedID: String?
    fileprivate(set) var isVisible = false
    let loginRequests = PassthroughSubject<LoginRequest, Never>()
    let bottomCommentsDidDismiss = PassthroughSubject<Void, Never>()

    init(usesAppLogin: Bool = false) {
        self.usesAppLogin = usesAppLogin
    }

    func recheckLogin(awemeID: String) {
        Task { await DYAIStore.shared.recheckLogin(awemeID, host: self) }
    }

    let openAI = PassthroughSubject<String, Never>()
    let seeks = PassthroughSubject<Seek, Never>()

    @MainActor
    final class Seek {
        let hostID: UUID
        let awemeID: String
        let seconds: Double
        private var consumed = false

        init(hostID: UUID, awemeID: String, seconds: Double) {
            self.hostID = hostID
            self.awemeID = awemeID
            self.seconds = seconds
        }

        func consume() -> Bool {
            guard !consumed else { return false }
            consumed = true
            return true
        }
    }

    func select(_ id: String?) {
        DYAIStore.shared.leave(self)
        selectedID = id
    }

    func seek(awemeID: String, seconds: Double) {
        guard selectedID == awemeID else { return }
        seeks.send(Seek(hostID: id, awemeID: awemeID, seconds: seconds))
    }
}

extension EnvironmentValues {
    @Entry var dyAIHost: DYAIHost? = nil
    @Entry var dyAIExplicitEntry = false
    @Entry var dyAIBottomCommentSheet = false
    /// Classic root: AI for the feed's current work, nil when unavailable (offline, live, other tabs).
    @Entry var dyAIEntry: DYAIEntryAction? = nil
}

struct DYAIEntryAction {
    let workID: String
    let open: () -> Void
}

struct DYAIHostLifetime: ViewModifier {
    let host: DYAIHost
    let selection: DYAIHost.Selection

    func body(content: Content) -> some View {
        content
            .environment(\.dyAIHost, host)
            .onChange(of: selection, initial: true) { _, selection in host.select(selection.awemeID) }
            .onAppear {
                host.isVisible = true
                if host.selectedID != selection.awemeID { host.select(selection.awemeID) }
            }
            .onDisappear {
                host.isVisible = false
                host.select(nil)
            }
    }
}

/// The feed already owns the login sheet. Present it after the comment cover has dismissed.
struct DYAIHostLogin: ViewModifier {
    let host: DYAIHost
    @Binding var showComments: Bool
    @Binding var showAppLogin: Bool
    let isHostActive: () -> Bool
    @State private var phase: Phase?

    private enum Phase: Equatable {
        case dismissingComments(DYAIHost.LoginRequest)
        case checkingSession(DYAIHost.LoginRequest)
        case showingLogin
    }

    func body(content: Content) -> some View {
        content
            .onReceive(host.loginRequests) { request in
                guard phase == nil, !showAppLogin else { return }
                guard request.isCurrent(for: host), isHostActive() else {
                    DYAIStore.shared.loginPresentationUnavailable(request)
                    return
                }
                if request.fromBottomSheet {
                    phase = .dismissingComments(request)
                    showComments = false
                } else {
                    phase = .checkingSession(request)
                }
            }
            .onReceive(host.bottomCommentsDidDismiss) { _ in
                guard case .dismissingComments(let request) = phase else { return }
                finishDismissingComments(for: request)
            }
            .task(id: phase) {
                switch phase {
                case .dismissingComments(let request):
                    do { try await Task.sleep(for: .seconds(2)) } catch {
                        if phase == .dismissingComments(request) { phase = nil }
                        return
                    }
                    guard !Task.isCancelled else {
                        if phase == .dismissingComments(request) { phase = nil }
                        return
                    }
                    finishDismissingComments(for: request)
                case .checkingSession(let request):
                    await presentLoginIfCurrent(request)
                default:
                    break
                }
            }
            .onChange(of: showAppLogin) { _, shown in
                if !shown, phase == .showingLogin { phase = nil }
            }
            .onDisappear { phase = nil }
    }

    private func finishDismissingComments(for request: DYAIHost.LoginRequest) {
        guard phase == .dismissingComments(request) else { return }
        phase = .checkingSession(request)
    }

    private func presentLoginIfCurrent(_ request: DYAIHost.LoginRequest) async {
        let hasSession = await DYLoginState.hasSession()
        guard phase == .checkingSession(request) else { return }
        guard !Task.isCancelled, request.isCurrent(for: host), isHostActive(), !hasSession, !showAppLogin else {
            phase = nil
            DYAIStore.shared.loginPresentationUnavailable(request)
            return
        }
        phase = .showingLogin
        showAppLogin = true
    }
}

struct DYAIMenuButton: View {
    let action: () -> Void

    var body: some View {
        Button("AI 抖音", systemImage: "sparkles", action: action)
            .accessibilityIdentifier("douyin.more.ai")
    }
}

struct DYAIPanel: View {
    let bridge: DouyinBridge
    let aweme: DYAweme
    let host: DYAIHost
    let onClose: (() -> Void)?
    let bottomInset: CGFloat
    private let store = DYAIStore.shared

    @Environment(\.dyAIBottomCommentSheet) private var bottomCommentSheet
    @Environment(\.dyHingeClosed) private var hingeClosed
    @Environment(\.dyStacksLandscapeComments) private var stacksComments
    @Environment(\.dyDuoLandscapeWindow) private var duoLandscape
    @Environment(\.horizontalSizeClass) private var width
    @FocusState private var inputFocused: Bool
    @State private var showRelogin = false
    @State private var pendingLogin: DYAIHost.LoginRequest?
    @State private var reloginAwemeID: String?
    @State private var listAtTop = true

    private var conversation: DYAIStore.Conversation? { store.existing(aweme.id) }

    private struct LoadKey: Equatable {
        let selection: String?
        let account: Int
        let needsSuggestions: Bool
    }

    var body: some View {
        let load = LoadKey(selection: host.selectedID, account: store.accountGeneration,
                           needsSuggestions: (conversation?.initial ?? .idle) == .idle)
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let abstract = aweme.chapterAbstract, !abstract.isEmpty {
                            Text(abstract).font(.subheadline)
                                .accessibilityIdentifier("douyin.ai.abstract")
                        }
                        if let conversation { discussion(conversation) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
                .onChange(of: conversation?.turns.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .top) }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .modifier(DYScrollTopObserver(atTop: $listAtTop))
            .modifier(DYPanelDismissGesture(isAtTop: listAtTop, allowsSwipeRight: true, onClose: onClose))
            if let conversation, !store.accountChanging, error(conversation)?.needsLogin != true {
                Divider()
                if conversation.turns.last?.state == .loading {
                    stopBar(padsBottom: !conversation.canAsk(from: host.id))
                }
                if conversation.canAsk(from: host.id) {
                    inputBar(conversation)
                }
            }
        }
        .foregroundStyle(.themeTextPrimary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.ai.panel")
        .task(id: load) {
            guard !Task.isCancelled, !showRelogin, load.needsSuggestions else { return }
            store.prepare(aweme.id, host: host)
        }
        .onChange(of: hingeClosed) { _, _ in inputFocused = false }
        .onChange(of: stacksComments) { _, _ in inputFocused = false }
        .onChange(of: duoLandscape) { _, _ in inputFocused = false }
        .onChange(of: width) { _, _ in inputFocused = false }
        .onChange(of: store.accountGeneration) { _, _ in inputFocused = false }
        .onDisappear {
            inputFocused = false
            pendingLogin = nil
        }
        .onChange(of: showRelogin) { _, shown in
            if !shown { pendingLogin = nil }
        }
        .task(id: pendingLogin) {
            guard let request = pendingLogin else { return }
            await presentLoginIfCurrent(request)
        }
        .dyReloginSheet(isPresented: $showRelogin, bridge: DouyinBridge.aiSigner ?? bridge) { verified in
            let awemeID = reloginAwemeID
            reloginAwemeID = nil
            guard verified, let awemeID else { return }
            host.recheckLogin(awemeID: awemeID)
        }
    }

    private func presentLogin(for reason: DYAIError) {
        inputFocused = false
        let request = DYAIHost.LoginRequest(hostID: host.id, awemeID: aweme.id,
                                            accountGeneration: store.accountGeneration, reason: reason,
                                            fromBottomSheet: bottomCommentSheet)
        guard request.isCurrent(for: host) else {
            store.loginPresentationUnavailable(request)
            return
        }
        pendingLogin = request
    }

    private func presentLoginIfCurrent(_ request: DYAIHost.LoginRequest) async {
        let hasSession = await DYLoginState.hasSession()
        guard pendingLogin == request else { return }
        pendingLogin = nil
        guard !Task.isCancelled, request.isCurrent(for: host), !showRelogin,
              !hasSession || request.reason == .loginExpired else {
            store.loginPresentationUnavailable(request)
            return
        }
        if host.usesAppLogin, !hasSession {
            host.loginRequests.send(request)
        } else {
            DYRelogin.start {
                reloginAwemeID = request.awemeID
                showRelogin = true
            }
        }
    }

    private func error(_ conversation: DYAIStore.Conversation) -> DYAIError? {
        if let turn = conversation.turns.last, turn.state != .stopped { return turn.state.error }
        return conversation.initial.error
    }

    @ViewBuilder
    private func discussion(_ conversation: DYAIStore.Conversation) -> some View {
        let canAsk = conversation.canAsk(from: host.id)
        let failure = error(conversation)
        let needsLogin = failure?.needsLogin == true
        if !needsLogin {
            Button("一键总结", systemImage: "sparkles") { ask(DYAIStore.summaryQuery) }
                .buttonStyle(.borderedProminent)
                .disabled(!canAsk)
                .accessibilityIdentifier("douyin.ai.summary")
        }
        ForEach(conversation.turns) { turn in
            VStack(alignment: .leading, spacing: 8) {
                Text(turn.query).font(.subheadline.weight(.semibold))
                if !turn.answer.isEmpty {
                    DYAIMarkdown(answer: turn.answer, streaming: turn.state != .done, aweme: aweme, host: host)
                }
                if turn.state == .stopped {
                    Text("已停止").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .id(turn.id)
        }
        if let failure, needsLogin {
            HStack {
                Text("登录后可使用 AI 抖音")
                Button("登录") { presentLogin(for: failure) }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("douyin.ai.login")
            }
            .font(.subheadline)
        } else if failure != nil {
            HStack {
                Text("暂不可用")
                Button("重试") {
                    if let turn = conversation.turns.last, turn.state.error != nil { ask(turn.query, retry: true) }
                    else { store.prepare(aweme.id, host: host, retry: true) }
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("douyin.ai.retry")
            }
            .font(.subheadline)
        }
        if !needsLogin, canAsk {
            ForEach(conversation.suggestions.filter { $0 != "视频总结" && $0 != DYAIStore.summaryQuery }, id: \.self) { query in
                Button(query, systemImage: "arrow.up.left") { ask(query) }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("douyin.ai.suggestion")
            }
        }
    }

    private func stopBar(padsBottom: Bool) -> some View {
        HStack(spacing: 12) {
            ProgressView().accessibilityLabel("正在生成")
            Spacer()
            Button("停止") { store.stop(aweme.id, host: host) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("douyin.ai.stop")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .padding(.bottom, padsBottom ? bottomInset : 0)
    }

    private func inputBar(_ conversation: DYAIStore.Conversation) -> some View {
        @Bindable var conversation = conversation
        let canSend = !conversation.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && conversation.draft.utf16.count <= DYAIStore.queryLimit && conversation.canAsk(from: host.id)
        return HStack(spacing: 12) {
            TextField("问问 AI…", text: $conversation.draft)
                .textFieldStyle(.roundedBorder)
                .focused($inputFocused)
                .submitLabel(.send)
                .accessibilityIdentifier("douyin.ai.input")
                .onSubmit { if canSend { sendDraft(conversation) } }
                .onChange(of: conversation.draft) { _, draft in
                    guard draft.utf16.count > DYAIStore.queryLimit else { return }
                    var trimmed = ""
                    for character in draft {
                        guard trimmed.utf16.count + String(character).utf16.count <= DYAIStore.queryLimit else { break }
                        trimmed.append(character)
                    }
                    conversation.draft = trimmed
                }
            Button("发送", systemImage: "arrow.up.circle.fill") { sendDraft(conversation) }
                .font(.title2)
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .disabled(!canSend)
                .accessibilityIdentifier("douyin.ai.send")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .padding(.bottom, inputFocused ? 0 : bottomInset)
    }

    private func sendDraft(_ conversation: DYAIStore.Conversation) {
        guard !store.accountChanging, host.selectedID == aweme.id else { return }
        ask(conversation.draft)
        conversation.draft = ""
    }

    private func ask(_ query: String, retry: Bool = false) {
        inputFocused = false
        store.ask(query, awemeID: aweme.id, host: host, retry: retry)
    }
}

private struct DYAIMarkdown: View {
    let answer: String
    let streaming: Bool
    let aweme: DYAweme
    let host: DYAIHost

    var body: some View {
        let blocks = DYAIAssistParse.blocks(answer, streaming: streaming)
        VStack(alignment: .leading, spacing: 7) {
            // Block identity is its position in the cumulative snapshot.
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block.style {
                case .heading(let level):
                    line(block.text).font(level <= 2 ? .headline : .subheadline.weight(.semibold))
                case .bullet:
                    listRow("•", block.text)
                case .numbered(let number):
                    listRow(number + ".", block.text)
                case .paragraph:
                    line(block.text)
                }
            }
        }
        .font(.subheadline)
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            guard let seconds = DYAIAssistParse.seekSeconds(for: url, duration: aweme.duration) else { return .discarded }
            host.seek(awemeID: aweme.id, seconds: seconds)
            return .handled
        })
        .accessibilityIdentifier("douyin.ai.answer")
    }

    private func line(_ text: String) -> Text {
        Text(DYAIAssistParse.linkTimecodes(in: DDReleaseNotes.inline(text), duration: aweme.duration))
    }

    private func listRow(_ marker: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(marker).accessibilityHidden(true)
            line(text)
        }
    }
}

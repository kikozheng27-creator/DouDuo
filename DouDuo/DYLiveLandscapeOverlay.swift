import SwiftUI

struct DYLiveSystemBarsKey: PreferenceKey {
    static let defaultValue: Bool? = nil

    static func reduce(value: inout Bool?, nextValue: () -> Bool?) {
        if let next = nextValue() { value = next }
    }
}

struct DYLiveLandscapeOverlay<HeaderObstacle: View, PlaybackState: View>: View {
    @ObservedObject var model: DYLiveModel
    let owner: String
    let messages: [DYLiveMsg]
    let safeInsets: EdgeInsets
    let keyboardOverlap: CGFloat
    let input: (_ onInteraction: @escaping () -> Void) -> AnyView
    let inputFocused: Bool
    let dialogOpen: Bool
    let headerObstacle: HeaderObstacle
    let playbackState: (_ onInteraction: @escaping () -> Void) -> PlaybackState
    let exit: () -> Void
    let changeQuality: () -> Void

    @AppStorage("douyin_danmaku_v1") private var danmakuOn = true
    @Environment(\.scenePhase) private var scenePhase
    @State private var controlsShown = true
    @State private var menuOpen = false
    @State private var controlRevision = 0

    private var editing: Bool { inputFocused || keyboardOverlap > 1 }
    private var holdsControls: Bool { editing || menuOpen || dialogOpen || model.manualPiPNotice != nil }
    private var controlsVisible: Bool { controlsShown || holdsControls }
    private var autoHideRevision: Int? {
        scenePhase == .active && controlsShown && !holdsControls ? controlRevision : nil
    }

    var body: some View {
        GeometryReader { geo in
            let roomForHeader = geo.size.height - safeInsets.top - max(safeInsets.bottom, keyboardOverlap) >= 132
            let showHeader = controlsVisible && (!editing || roomForHeader)
            ZStack {
                Button(action: toggleControls) {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(controlsVisible ? "隐藏直播控件" : "显示直播控件")
                .allowsHitTesting(!editing && !dialogOpen && model.manualPiPNotice == nil)

                if danmakuOn {
                    DYLiveLandscapeDanmaku(messages: messages, topInset: safeInsets.top + (showHeader ? 56 : 8))
                        .opacity(editing && !roomForHeader ? 0 : 1)
                        .padding(.leading, safeInsets.leading)
                        .padding(.trailing, safeInsets.trailing)
                }
                if !editing, !model.usesAVPlayerSurface, model.playbackOverlay != .none {
                    playbackState(noteInteraction).padding(safeInsets)
                }
                if controlsVisible {
                    VStack(spacing: 0) {
                        if showHeader {
                            header
                                .padding(.top, safeInsets.top + 8)
                        }
                        Spacer(minLength: 0)
                        if menuOpen && !editing {
                            moreOptions
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .padding(.bottom, 8)
                        }
                        HStack(spacing: 12) {
                            input(noteInteraction).frame(maxWidth: 420)
                            Spacer(minLength: 0)
                            if !editing {
                                Button {
                                    noteInteraction()
                                    menuOpen.toggle()
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .font(.title2)
                                        .frame(width: 44, height: 44)
                                        .ddMediaGlassCircle()
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("更多")
                                .accessibilityIdentifier("live.landscape.more")
                            }
                        }
                        .padding(.bottom, keyboardOverlap > 1 ? keyboardOverlap + 4 : safeInsets.bottom + 8)
                    }
                    .padding(.leading, safeInsets.leading + 12)
                    .padding(.trailing, safeInsets.trailing + 12)
                }
            }
        }
        .preference(key: DYLiveSystemBarsKey.self, value: controlsVisible)
        .onChange(of: holdsControls) { noteInteraction() }
        .onChange(of: editing) { _, editing in
            if editing { menuOpen = false }
        }
        .task(id: autoHideRevision) { [revision = autoHideRevision] in
            guard let revision else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled, autoHideRevision == revision else { return }
            controlsShown = false
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button {
                noteInteraction()
                exit()
            } label: {
                Label("返回", systemImage: "chevron.backward")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .ddMediaGlassCapsule()
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("live.landscape.back")
            Text(owner).font(.headline).lineLimit(1)
                .themeShadow(.mediaLabel)
        }
        .background { headerObstacle }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var moreOptions: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("静音", systemImage: "speaker.slash", isOn: renewing($model.muted))
            Toggle("显示弹幕", systemImage: "text.bubble", isOn: renewing($danmakuOn))
            Button("换清晰度", systemImage: "sparkles.tv") {
                noteInteraction()
                menuOpen = false
                changeQuality()
            }
            .disabled(!model.canChooseLandscapeQuality)
            Button(model.pipSession.manualRequestInProgress ? "画中画启动中…" : "画中画", systemImage: "pip") {
                noteInteraction()
                menuOpen = false
                model.requestLivePiP()
            }
            .disabled(model.pipSession.manualRequestInProgress || model.pipSession.pipActive)
        }
        .buttonStyle(.borderless)
        .padding(16)
        .frame(width: 206)
        .background(.black.opacity(0.86), in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) {
            noteInteraction()
            menuOpen = false
        }
    }

    private func renewing(_ setting: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { setting.wrappedValue }, set: {
            guard setting.wrappedValue != $0 else { return }
            noteInteraction()
            setting.wrappedValue = $0
        })
    }

    private func noteInteraction() {
        controlsShown = true
        controlRevision &+= 1
    }

    private func toggleControls() {
        if menuOpen {
            noteInteraction()
            menuOpen = false
        } else if controlsShown {
            controlsShown = false
        } else {
            noteInteraction()
        }
    }
}

private struct DYLiveLandscapeDanmaku: View {
    let messages: [DYLiveMsg]
    let topInset: CGFloat
    @Environment(\.scenePhase) private var scenePhase
    @State private var baseline = DYLiveDanmakuBaseline()
    private struct Snapshot: Equatable {
        let phase: ScenePhase
        let messages: [DYLiveMsg]
    }
    @State private var batch: [DYDanmaku] = []

    var body: some View {
        Group {
            if scenePhase == .active {
                DYDanmakuLayer(items: batch, clock: .live, topInset: topInset, liveChat: true)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: Snapshot(phase: scenePhase, messages: messages), initial: true) { previous, current in
            guard current.phase == .active, previous.phase == current.phase else {
                baseline.reset(to: current.messages.last?.id)
                batch = []
                return
            }
            let fresh = baseline.receive(current.messages, id: \.id)
            guard !fresh.isEmpty else { return }
            let offset = DYDanmakuClock.liveTime()
            batch = fresh.map {
                DYDanmaku(id: String($0.id), text: $0.text, offset: offset)
            }
        }
    }
}

import SwiftUI

struct DYLandscapeSystemBarsKey: PreferenceKey {
    static let defaultValue: [DYLandscapeRegistration.Owner: Bool] = [:]

    static func reduce(value: inout [DYLandscapeRegistration.Owner: Bool],
                       nextValue: () -> [DYLandscapeRegistration.Owner: Bool]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

struct DYLiveLandscapeOverlay<PlaybackState: View>: View {
    @ObservedObject var model: DYLiveModel
    let owner: String
    let landscapeOwner: DYLandscapeRegistration.Owner
    let messages: [DYLiveIMEvent]
    let safeInsets: EdgeInsets
    let keyboardOverlap: CGFloat
    let input: (_ onInteraction: @escaping () -> Void) -> AnyView
    let inputFocused: Bool
    let pipStatus: DYLivePiPIndicator?
    let playbackState: (_ onInteraction: @escaping () -> Void, _ openQuality: @escaping () -> Void) -> PlaybackState
    let exit: () -> Void
    let selectQuality: (String?) -> Void

    @AppStorage("douyin_danmaku_v1") private var danmakuOn = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @State private var controlsShown = true
    @State private var menuOpen = false
    @State private var controlRevision = 0

    private var editing: Bool { inputFocused || keyboardOverlap > 1 }
    private var holdsControls: Bool { editing || menuOpen || model.manualPiPNotice != nil }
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
                .accessibilityLabel(menuOpen ? "关闭播放设置" : (controlsVisible ? "隐藏直播控件" : "显示直播控件"))
                .keyboardShortcut(menuOpen ? .cancelAction : nil)
                .allowsHitTesting(!editing && model.manualPiPNotice == nil)

                if danmakuOn {
                    DYLiveLandscapeDanmaku(messages: messages.filter { $0.kind == .chat }, topInset: safeInsets.top + (showHeader ? 56 : 8))
                        .opacity(editing && !roomForHeader ? 0 : 1)
                        .padding(.leading, safeInsets.leading)
                        .padding(.trailing, safeInsets.trailing)
                }
                if !editing, !model.usesAVPlayerSurface, model.playbackOverlay != .none {
                    playbackState(noteInteraction) { menuOpen = true }
                        .padding(safeInsets)
                        .allowsHitTesting(!menuOpen)
                        .accessibilityHidden(menuOpen)
                }
                if controlsVisible {
                    VStack(spacing: 0) {
                        if showHeader {
                            header
                                .padding(.top, safeInsets.top + 8)
                        }
                        Spacer(minLength: 0)
                        HStack(alignment: .bottom, spacing: 12) {
                            input(noteInteraction).frame(maxWidth: editing ? 420 : 240, alignment: .leading)
                            Spacer(minLength: 0)
                            if !editing {
                                Button {
                                    noteInteraction()
                                    menuOpen.toggle()
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .font(.body.weight(.semibold))
                                        .frame(width: 36, height: 36)
                                        .ddMediaGlassCircle()
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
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
                    .allowsHitTesting(!menuOpen)
                    .accessibilityHidden(menuOpen)
                }
            }
            .overlay(alignment: .trailing) {
                ZStack(alignment: .trailing) {
                    if menuOpen && !editing {
                        settingsDrawer
                            .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .animation(reduceMotion ? .easeOut(duration: 0.15) : .easeInOut(duration: 0.24),
                           value: menuOpen && !editing)
            }
            .clipped()
        }
        .preference(key: DYLandscapeSystemBarsKey.self, value: [landscapeOwner: controlsVisible])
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
        HStack(alignment: .center, spacing: 12) {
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
            DYLivePiPStatusBadge(status: pipStatus)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var settingsDrawer: some View {
        let pipStarting = model.pipSession.manualRequestInProgress
        let pipActive = model.pipSession.pipActive

        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("播放设置")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                HStack(alignment: .top, spacing: 8) {
                    Toggle("静音", isOn: renewing($model.muted))
                        .toggleStyle(DYLiveLandscapeTileToggleStyle(systemImage: "speaker.slash"))
                        .accessibilityIdentifier("live.landscape.tile.mute")
                    Toggle("弹幕", isOn: renewing($danmakuOn))
                        .toggleStyle(DYLiveLandscapeTileToggleStyle(systemImage: "text.bubble"))
                        .accessibilityIdentifier("live.landscape.tile.danmaku")
                    Button {
                        closeSettings()
                        model.requestLivePiP()
                    } label: {
                        DYLiveLandscapeTile(systemImage: "pip", isOn: pipActive,
                                            label: Text(pipStarting ? "启动中…" : "画中画"))
                    }
                    .disabled(pipStarting || pipActive)
                    .accessibilityLabel(pipStarting ? "画中画启动中…" : "画中画")
                    .accessibilityAddTraits(pipActive ? .isSelected : [])
                    .accessibilityIdentifier("live.landscape.tile.pip")
                }
                .frame(maxWidth: .infinity)
                Rectangle()
                    .fill(.white.opacity(0.14))
                    .frame(height: 1 / displayScale)
                    .accessibilityHidden(true)
                Text("清晰度")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .accessibilityAddTraits(.isHeader)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(model.qualityDialogOptions, id: \.self) { quality in
                        qualityChip(DYLiveModel.qualityName(quality), quality: quality, selected: quality == model.quality)
                    }
                    qualityChip(model.automaticQualityTitle, quality: nil, selected: model.quality == nil)
                }
                .disabled(!model.canChooseLandscapeQuality)
                .opacity(model.canChooseLandscapeQuality ? 1 : 0.45)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.trailing, safeInsets.trailing)
            .padding(.top, safeInsets.top + 12)
            .padding(.bottom, safeInsets.bottom + 12)
        }
        .environment(\.isScrollEnabled, true)
        .scrollIndicators(.hidden)
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .frame(width: 236 + safeInsets.trailing)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background {
            Color.black.opacity(0.9)
                .onTapGesture {}
                .accessibilityHidden(true)
        }
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(.white.opacity(0.14))
                .frame(width: 1 / displayScale)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live.landscape.drawer")
        .accessibilityAction(.escape) { closeSettings() }
    }

    private func qualityChip(_ title: String, quality: String?, selected: Bool) -> some View {
        Button {
            closeSettings()
            guard quality != model.quality else { return }
            selectQuality(quality)
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background {
                    Capsule().fill(selected ? Color.accentColor.opacity(0.5) : Color.white.opacity(0.08))
                        .frame(height: 32)
                }
                .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("live.quality.option.\(quality ?? "auto")")
    }

    private func closeSettings() {
        noteInteraction()
        menuOpen = false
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
            closeSettings()
        } else if controlsShown {
            controlsShown = false
        } else {
            noteInteraction()
        }
    }
}

private struct DYLiveLandscapeTile<Label: View>: View {
    let systemImage: String
    let isOn: Bool
    let label: Label

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isOn ? Color.black : Color.white)
                .frame(width: 62, height: 62)
                .background(isOn ? Color.white.opacity(0.92) : Color.white.opacity(0.08),
                            in: .rect(cornerRadius: 14))
                .accessibilityHidden(true)
            label
                .font(.caption)
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(width: 62)
        .contentShape(Rectangle())
    }
}

private struct DYLiveLandscapeTileToggleStyle: ToggleStyle {
    let systemImage: String

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            DYLiveLandscapeTile(systemImage: systemImage, isOn: configuration.isOn, label: configuration.label)
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) {
                configuration.label
            }
            .toggleStyle(.switch)
        }
    }
}

private struct DYLiveLandscapeDanmaku: View {
    let messages: [DYLiveIMEvent]
    let topInset: CGFloat
    @Environment(\.scenePhase) private var scenePhase
    @State private var baseline = DYLiveDanmakuBaseline()
    private struct Snapshot: Equatable {
        let phase: ScenePhase
        let messages: [DYLiveIMEvent]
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
                DYDanmaku(id: $0.id, text: $0.text, offset: offset)
            }
        }
    }
}

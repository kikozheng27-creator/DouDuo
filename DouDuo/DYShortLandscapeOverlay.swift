import SwiftUI

enum DYShortCommentLayout {
    static func width(for viewportWidth: CGFloat) -> CGFloat { viewportWidth * 0.4 }

    static func videoPlacement(viewport: CGSize, videoAspect: Double,
                               drawerOnLeft: Bool) -> (scale: CGFloat, offset: CGSize) {
        let drawerWidth = width(for: viewport.width)
        let width = viewport.width - drawerWidth
        guard width > 0, viewport.height > 0 else { return (1, .zero) }
        let x = drawerOnLeft ? drawerWidth : 0
        let fitted = DYVideoFit.contentSize(container: viewport, videoAspect: videoAspect, fillWidth: false)
        let target = CGRect(x: x, y: 0, width: width, height: viewport.height)
        let placement = DYVideoFit.commentPlacement(viewport: CGRect(origin: .zero, size: viewport),
                                                    fitted: fitted, target: target)
        // The original helper top-aligns above portrait comments. The drawer keeps video vertically centered.
        return (placement.scale, CGSize(width: placement.offset.width, height: 0))
    }

    static func keyboardOverlap(in viewport: CGRect, frame: CGRect) -> CGFloat {
        let intersection = viewport.intersection(frame)
        // Allow the keyboard to leave the side safe areas clear.
        guard !intersection.isNull, !intersection.isEmpty, frame.maxY >= viewport.maxY - 1,
              intersection.width >= viewport.width * 0.85 else { return 0 }
        return viewport.maxY - intersection.minY
    }

    static func composerLines(aboveKeyboard availableHeight: CGFloat) -> Int {
        if availableHeight >= 130 { return 3 }
        return availableHeight >= 100 ? 2 : 1
    }

    static func composerTop(viewportHeight: CGFloat, height: CGFloat,
                            overlap: CGFloat, headerBottom: CGFloat) -> CGFloat {
        max(headerBottom, viewportHeight - overlap - height)
    }

    struct KeyboardDock: Equatable {
        private var focused = false
        private var overlap: CGFloat = 0
        private(set) var dockedOverlap: CGFloat = 0

        mutating func focusChanged(_ focused: Bool) {
            self.focused = focused
            if focused { dockedOverlap = overlap }
        }

        mutating func frameChanged(overlap: CGFloat) {
            self.overlap = overlap
            // Focus allows docking. Once docked, the keyboard frame drives the return home.
            if focused || dockedOverlap > 0 { dockedOverlap = overlap }
        }
    }
}

struct DYShortCommentDrawerLayout: Layout {
    let drawerWidth: CGFloat
    let headerBottom: CGFloat
    let docked: Bool
    var composerWidth: CGFloat
    var overlap: CGFloat

    struct Cache {
        var drawerHomeComposerHeight: CGFloat?
    }

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(composerWidth, overlap) }
        set { (composerWidth, overlap) = (newValue.first, newValue.second) }
    }

    func makeCache(subviews: Subviews) -> Cache { .init() }

    // Focus and page changes keep the same three children and the previous home measurement.
    func updateCache(_ cache: inout Cache, subviews: Subviews) {}

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let scrim = subviews[0], pages = subviews[1], composer = subviews[2]
        let homeProposal = ProposedViewSize(width: drawerWidth, height: nil)
        if !docked || cache.drawerHomeComposerHeight == nil {
            cache.drawerHomeComposerHeight = composer.sizeThatFits(homeProposal).height
        }
        let pageHeight = max(0, bounds.height - (cache.drawerHomeComposerHeight ?? 0))
        scrim.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        pages.place(at: CGPoint(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing,
                    proposal: ProposedViewSize(width: drawerWidth, height: pageHeight))

        let composerProposal = ProposedViewSize(width: composerWidth, height: nil)
        let height = composer.sizeThatFits(composerProposal).height
        let top = DYShortCommentLayout.composerTop(viewportHeight: bounds.height, height: height, overlap: overlap,
                                                   headerBottom: overlap > 0 ? headerBottom : 0)
        composer.place(at: CGPoint(x: bounds.maxX, y: bounds.minY + top), anchor: .topTrailing,
                       proposal: composerProposal)
    }
}

enum DYShortLandscapePresentation {
    case share
    case comment(DYCommentPanel.PortraitRequest)
}

struct DYShortLandscapeActions {
    let owner: DYLandscapeRegistration.Owner
    let bridge: DouyinBridge
    let enter: () -> Void
    let present: (DYShortLandscapePresentation, DYShortLandscapeDrawer?) -> Void
    let pendingAdvance: () -> DYRecommendationAdvance?
}

struct DYShortLandscapeVideo {
    let actions: DYShortLandscapeActions
    let item: DYAweme
    let liked: Bool
    let collected: Bool
    let hasInput: Bool
    let toggleLike: () -> Void
    let toggleCollect: () -> Void
}

@MainActor @Observable
final class DYShortLandscapeControlsState {
    private(set) var shown = true
    private(set) var revision = 0

    func show() {
        shown = true
        revision += 1
    }

    func hide() { shown = false }

    func toggle() {
        if shown { hide() } else { show() }
    }
}

struct DYShortLandscapeOverlay: View {
    let video: DYShortLandscapeVideo
    let drawerWidth: CGFloat
    let safeInsets: EdgeInsets
    let controls: DYShortLandscapeControlsState
    let clock: DDPlaybackClock
    let duration: Double
    let playing: Bool
    let seeking: Bool
    let zoomed: Bool
    let resetZoom: () -> Void
    let exit: () -> Void
    let togglePlay: () -> Void
    let seek: (Double) -> Void

    @AppStorage("douyin_danmaku_v1") private var danmakuOn = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dyLandscapeSession) private var landscapeSession
    @State private var dragging = false

    private var drawer: DYShortLandscapeDrawer? { landscapeSession?.shortDrawer(for: video.actions.owner) }

    private var autoHideRevision: Int? {
        scenePhase == .active && landscapeSession?.orientation != nil &&
            controls.shown && !dragging && !seeking && drawer == nil ? controls.revision : nil
    }

    var body: some View {
        chrome
            .opacity(drawer == nil ? 1 : 0)
            .allowsHitTesting(drawer == nil)
            .accessibilityHidden(drawer != nil)
            .overlay {
                if let drawer {
                    DYShortCommentDrawer(drawer: drawer, video: video, width: drawerWidth,
                                         safeInsets: safeInsets, close: { landscapeSession?.closeShortDrawer(drawer) })
                }
            }
            .overlay(alignment: .topLeading) {
                if controls.shown || drawer != nil {
                    button("返回", "chevron.backward", renewsControls: false, action: exit)
                        .padding(8)
                        .padding(safeInsets)
                }
            }
            .foregroundStyle(.white)
            .ignoresSafeArea(.keyboard)
            .preference(key: DYLandscapeSystemBarsKey.self, value: [video.actions.owner: controls.shown])
            .onChange(of: dragging) { _, active in if !active { controls.show() } }
            .onChange(of: drawer) { controls.show() }
            .task(id: autoHideRevision) { [revision = autoHideRevision] in
                guard let revision else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard !Task.isCancelled, autoHideRevision == revision else { return }
                controls.hide()
            }
    }

    private var chrome: some View {
        ZStack {
            if controls.shown {
                VStack(spacing: 2) {
                    button(video.liked ? "取消点赞" : "点赞", video.liked ? "heart.fill" : "heart",
                           selected: video.liked, action: video.toggleLike)
                    button(video.collected ? "取消收藏" : "收藏", video.collected ? "star.fill" : "star",
                           selected: video.collected, action: video.toggleCollect)
                    button("评论", "ellipsis.bubble",
                           count: video.item.stats.comment > 0 ? DYFormat.count(video.item.stats.comment) : nil) {
                        landscapeSession?.openShortDrawer(for: video.actions.owner)
                    }
                    .accessibilityIdentifier("douyin.landscape.comments")
                    button("分享", "arrowshape.turn.up.right") { video.actions.present(.share, nil) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                HStack(spacing: 8) {
                    button(playing ? "暂停" : "播放", playing ? "pause.fill" : "play.fill", action: togglePlay)
                    DYShortLandscapeProgress(clock: clock, duration: duration, dragging: $dragging) { position in
                        if drawer == nil { seek(position) }
                    }
                    button(danmakuOn ? "关闭弹幕" : "开启弹幕", danmakuOn ? "text.bubble.fill" : "text.bubble",
                           selected: danmakuOn) { danmakuOn.toggle() }
                }
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
            if drawer == nil, zoomed {
                Button(action: resetZoom) {
                    Label("还原", systemImage: "arrow.counterclockwise")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(height: 36)
                        .ddMediaGlassCapsule()
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.landscape.resetZoom")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .padding(8)
        .padding(safeInsets)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func button(_ label: String, _ icon: String, selected: Bool = false, count: String? = nil,
                        renewsControls: Bool = true, action: @escaping () -> Void) -> some View {
        Button {
            if renewsControls { controls.show() }
            action()
        } label: {
            VStack(spacing: 0) {
                Image(systemName: icon)
                    .font((count == nil ? Font.body : .subheadline).weight(.semibold))
                if let count { Text(count).font(.system(size: 9, weight: .semibold)).lineLimit(1) }
            }
                .frame(width: 36, height: 36)
                .ddMediaGlassCircle(selected ? .accentColor : nil)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(count ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct DYShortCommentDrawer: View {
    let drawer: DYShortLandscapeDrawer
    let video: DYShortLandscapeVideo
    let width: CGFloat
    let safeInsets: EdgeInsets
    let close: () -> Void

    var body: some View {
        DYCommentPanel(bridge: video.actions.bridge, aweme: video.item, onClose: close, fillsPane: true,
                       landscapeDrawer: drawer, drawerWidth: width, drawerSafeInsets: safeInsets,
                       presentFromDrawer: { video.actions.present(.comment($0), drawer) })
            .id(drawer.id)
            .environment(\.dyCommentTrailingCleared, true)
            .environment(\.dyAIHost, nil)
            .accessibilityIdentifier("douyin.landscape.commentDrawer")
    }
}

struct DYPortraitCommentContinuation: View {
    let bridge: DouyinBridge
    let item: DYAweme
    let continuation: DYCommentPanel.Continuation
    let status: () -> DYShortPortraitActionStatus
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        DYCommentPanel(bridge: bridge, aweme: item, onClose: { dismiss() }, fillsPane: true,
                       continuation: continuation)
            .afterPortraitAppearance(status, dismiss: { dismiss() })
            .environment(\.dyAIHost, nil)
    }
}

@MainActor
final class DYPortraitCommentPresenter {
    weak var appeared: UIViewController?

    var isIdle: Bool {
        guard let appeared, appeared.viewIfLoaded?.window != nil else { return false }
        var host = appeared
        while let parent = host.parent { host = parent }
        return !host.isBeingDismissed && host.presentedViewController == nil
    }
}

// Wait for UIKit to finish presenting the portrait sheet before opening its child.
struct DYPortraitCommentPresenterReady: UIViewControllerRepresentable {
    let presenter: DYPortraitCommentPresenter

    func makeUIViewController(context: Context) -> Controller { Controller(presenter: presenter) }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        let presenter: DYPortraitCommentPresenter

        init(presenter: DYPortraitCommentPresenter) {
            self.presenter = presenter
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { return nil }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            presenter.appeared = self
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if presenter.appeared === self { presenter.appeared = nil }
        }
    }
}

@MainActor @Observable
final class DYShortCommentKeyboard {
    var dock = DYShortCommentLayout.KeyboardDock()
    private(set) var animation: Animation?

    fileprivate func update(overlap: CGFloat, animation: Animation?) {
        var next = dock
        next.frameChanged(overlap: overlap)
        guard next != dock else { return }
        self.animation = animation
        dock = next
    }
}

struct DYShortCommentKeyboardReader: UIViewRepresentable {
    let keyboard: DYShortCommentKeyboard

    func makeUIView(context: Context) -> Reader { Reader(keyboard: keyboard) }
    func updateUIView(_ view: Reader, context: Context) {}

    final class Reader: UIView {
        private let keyboard: DYShortCommentKeyboard
        private var pendingFrame: (screen: UIScreen?, frame: CGRect, animation: Animation?)?
        private var geometryObservation: NSKeyValueObservation?
        private var orientation: UIInterfaceOrientation?

        init(keyboard: DYShortCommentKeyboard) {
            self.keyboard = keyboard
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                                   name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                                   name: UIResponder.keyboardWillHideNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(sceneWillDeactivate(_:)),
                                                   name: UIScene.willDeactivateNotification, object: nil)
        }

        required init?(coder: NSCoder) { return nil }

        @objc private func keyboardWillChangeFrame(_ note: Notification) {
            guard note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool != false,
                  let screen = activeScreen() else { return }
            let source = note.object as? UIScreen
            if let source, source !== screen { return }
            let hidden = note.name == UIResponder.keyboardWillHideNotification
            guard let frame = hidden ? CGRect.null : note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            pendingFrame = (source, frame, keyboardAnimation(note))
            scheduleOverlapUpdate()
        }

        @objc private func sceneWillDeactivate(_ note: Notification) {
            guard let scene = window?.windowScene, note.object as? UIScene === scene else { return }
            pendingFrame = nil
            scheduleOverlapUpdate()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            pendingFrame = nil
            orientation = nil
            geometryObservation = window?.windowScene?.observe(\.effectiveGeometry, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.updateOverlap() }
            }
            scheduleOverlapUpdate()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            scheduleOverlapUpdate()
        }

        private func scheduleOverlapUpdate() {
            DispatchQueue.main.async { [weak self] in self?.updateOverlap() }
        }

        private func updateOverlap() {
            guard let screen = activeScreen(), !bounds.isEmpty, let pendingFrame,
                  pendingFrame.screen == nil || pendingFrame.screen === screen else {
                keyboard.update(overlap: 0, animation: nil)
                return
            }
            let frame = pendingFrame.frame.isNull ? CGRect.null : convert(pendingFrame.frame, from: screen.coordinateSpace)
            let overlap = DYShortCommentLayout.keyboardOverlap(in: bounds, frame: frame)
            keyboard.update(overlap: overlap, animation: pendingFrame.animation)
        }

        private func activeScreen() -> UIScreen? {
            guard let scene = window?.windowScene, scene.activationState == .foregroundActive else {
                pendingFrame = nil
                return nil
            }
            let current = scene.effectiveGeometry.interfaceOrientation
            if orientation != current {
                pendingFrame = nil
                orientation = current
            }
            return scene.screen
        }

        private func keyboardAnimation(_ note: Notification) -> Animation? {
            let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0
            guard duration > 0 else { return nil }
            let rawCurve = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int ?? 0
            let curve = UICubicTimingParameters(animationCurve: UIView.AnimationCurve(rawValue: rawCurve) ?? .easeInOut)
            return .timingCurve(curve.controlPoint1.x, curve.controlPoint1.y,
                                curve.controlPoint2.x, curve.controlPoint2.y, duration: duration)
        }
    }
}

private struct DYShortLandscapeProgress: View {
    let clock: DDPlaybackClock
    let duration: Double
    @Binding var dragging: Bool
    let seek: (Double) -> Void

    @State private var preview: Double?
    @GestureState private var fingerDown = false

    private var total: Double { duration.isFinite ? max(0, duration) : 0 }

    var body: some View {
        DDClockReader(clock: clock) { current in
            let elapsed = preview ?? (current.isFinite ? min(max(0, current), total) : 0)
            HStack(spacing: 8) {
                Text(DYFormat.clock(elapsed))
                GeometryReader { geometry in
                    let fraction = total > 0 ? elapsed / total : 0
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.3))
                        Capsule().fill(.white).frame(width: geometry.size.width * fraction)
                        Circle().fill(.white)
                            .frame(width: 10, height: 10)
                            .offset(x: max(0, geometry.size.width - 10) * fraction)
                    }
                    .frame(height: 4)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .updating($fingerDown) { _, active, _ in active = true }
                        .onChanged { value in
                            dragging = true
                            preview = seconds(at: value.location.x, width: geometry.size.width)
                        }
                        .onEnded { value in
                            seek(seconds(at: value.location.x, width: geometry.size.width))
                            resetDrag()
                        }, isEnabled: total > 0)
                }
                Text(DYFormat.clock(total))
            }
            .font(.caption.monospacedDigit())
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background { Color.clear.frame(height: 36).ddMediaGlassCapsule().allowsHitTesting(false) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("视频进度")
            .accessibilityValue("\(DYFormat.clock(elapsed)) / \(DYFormat.clock(total))")
            .accessibilityAdjustableAction { direction in
                guard total > 0 else { return }
                switch direction {
                case .increment: seek(min(total, elapsed + 5))
                case .decrement: seek(max(0, elapsed - 5))
                @unknown default: break
                }
            }
        }
        .onChange(of: fingerDown) { _, active in if !active { resetDrag() } }
    }

    private func seconds(at x: CGFloat, width: CGFloat) -> Double {
        min(1, max(0, x / max(1, width))) * total
    }

    private func resetDrag() {
        preview = nil
        dragging = false
    }
}

struct DYShortLandscapeEntry: View {
    let videoAspect: Double
    let fillWidth: Bool
    let bottomControls: CGFloat
    let windowSafeFrame: CGRect?
    let enter: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let fitted = DYVideoFit.contentSize(container: geometry.size, videoAspect: videoAspect, fillWidth: fillWidth)
            let viewport = geometry.frame(in: .global)
            let safeBottom = max(geometry.safeAreaInsets.bottom, viewport.maxY - (windowSafeFrame?.maxY ?? viewport.maxY))
            let videoBottom = geometry.size.height / 2 + fitted.height / 2
            let available = geometry.size.height - max(bottomControls, safeBottom)
            if available >= videoBottom + 44 {
                Button(action: enter) {
                    Label("全屏观看", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .ddMediaGlassCapsule()
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .position(x: geometry.size.width / 2, y: min(videoBottom + 26, available - 22))
                .accessibilityIdentifier("douyin.landscape.enter")
            }
        }
    }
}

import SwiftUI
import UIKit

/// Declaration order is also the system vertical tab bar's order.
enum DYMainTab: String, CaseIterable, Hashable {
    /// 当前大页的持久化键（重启恢复要和代码状态一致）
    static let storageKey = "duoduomain_tab_v1"
    case mine = "我的", messages = "消息", home = "首页"
}

/// Reject Home reselection at the native tab controller, before the system
/// can scroll the feed to the top. Keep SwiftUI's delegate for other events.
/// 单击已选中的「首页」什么都不做（不让系统把推荐流拉回首条）；**双击**（0.4 秒内连点两下）= 刷新视频。
struct DYHomeReselectionGuard: UIViewControllerRepresentable {
    var onDoubleTap: () -> Void = {}
    var onDockResolved: ((UITabBar) -> Void)? = nil
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onDoubleTap = onDoubleTap
        controller.onDockResolved = onDockResolved
        controller.install()
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.uninstall()
    }

    final class Controller: UIViewController, UITabBarControllerDelegate {
        private weak var installedOn: UITabBarController?
        var onDoubleTap: () -> Void = {}
        var onDockResolved: ((UITabBar) -> Void)?
        private var lastReselect: CFTimeInterval = 0
        static let doubleTapWindow: CFTimeInterval = 0.4
        private nonisolated(unsafe) weak var previousDelegate: (any UITabBarControllerDelegate)?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            install()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil { uninstall() }
            else { install() }
        }

        func install() {
            guard let tabs = tabBarController else { return }
            onDockResolved?(tabs.tabBar)
            if installedOn !== tabs { uninstall() }
            guard tabs.delegate !== self else { return }
            previousDelegate = tabs.delegate
            installedOn = tabs
            tabs.delegate = self
        }

        func uninstall() {
            if let installedOn, installedOn.delegate === self {
                installedOn.delegate = previousDelegate
            }
            installedOn = nil
            previousDelegate = nil
        }

        func tabBarController(_ controller: UITabBarController, shouldSelectTab tab: UITab) -> Bool {
            if tab === controller.selectedTab && tab.title == DYMainTab.home.rawValue { return rejectHomeReselection() }
            return previousDelegate?.tabBarController?(controller, shouldSelectTab: tab) ?? true
        }

        func tabBarController(_ controller: UITabBarController, shouldSelect viewController: UIViewController) -> Bool {
            if viewController === controller.selectedViewController &&
                viewController.tabBarItem.title == DYMainTab.home.rawValue { return rejectHomeReselection() }
            return previousDelegate?.tabBarController?(controller, shouldSelect: viewController) ?? true
        }

        private func rejectHomeReselection() -> Bool {
            let now = CACurrentMediaTime()
            if now - lastReselect <= Self.doubleTapWindow {
                lastReselect = 0
                DYLiveModel.log("DDDOCK Home double tap → refresh")
                onDoubleTap()
            } else {
                lastReselect = now
                DYLiveModel.log("DDDOCK ignored Home reselection")
            }
            return false
        }

        override nonisolated func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || previousDelegate?.responds(to: selector) == true
        }

        override nonisolated func forwardingTarget(for selector: Selector!) -> Any? {
            if let previousDelegate, previousDelegate.responds(to: selector) { return previousDelegate }
            return super.forwardingTarget(for: selector)
        }
    }
}

/// Let the system compress tabs before video actions when its shared vertical
/// column runs out of room. The expanded selector remains a native TabView.
struct DYSystemTabBar: ViewModifier {
    var hidden = false
    @AppStorage(DDChromeMode.key) private var mode = DDChromeMode.classic.rawValue
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 27.1, *), mode == DDChromeMode.duoClassic.rawValue {
            content.toolbarVisibility(hidden ? .hidden : .visible, for: .tabBar)
                .toolbarVerticalCompressionBehavior(.prefersToolbarItems)
                .toolbarBackgroundVisibility(.hidden, for: .bottomBar)
                .tabBarMinimizeBehavior(.never)
        } else { content }
    }
}

/// The current video supplies its existing controls and callbacks; moving
/// these views into the toolbar must not create another player or data model.
struct DYActiveVideoActionsKey: PreferenceKey {
    static var defaultValue: DYVideoToolbarActions? { nil }

    static func reduce(value: inout DYVideoToolbarActions?, nextValue: () -> DYVideoToolbarActions?) {
        if let next = nextValue() { value = next }
    }
}

struct DYVideoToolbarActions {
    let avatarImage: UIImage?
    let authorName: String
    let onAuthor: () -> Void
    let follow: AnyView?
    let rows: (DYClassicRailDensity) -> AnyView
    /// 当前视频的长按加速；图集没有播放器，为 nil。
    var boost: DYBoostControl? = nil
}

@available(iOS 27.1, *)
struct DYNativeVideoActions: View {
    @Environment(\.toolbarVerticalEdge) private var verticalEdge
    @Environment(\.dyStacksLandscapeComments) private var stacksLandscapeComments
    @Environment(\.dyHingeClosed) private var hingeClosed
    let actions: DYVideoToolbarActions?
    let isClean: Bool
    let onToggleClean: () -> Void
    var onBack: (() -> Void)? = nil
    var backIdentifier = "douyin.list.back"
    var inlineTopInset: CGFloat? = nil
    var bubbleAnchors: DYAIBubbleAnchors? = nil
    @State private var anchorFrame: CGRect = .zero
    @State private var windowHeight: CGFloat = 0
    @State private var density: DYClassicRailDensity?

    private var hostsNativeBubble: Bool {
        onBack == nil && !isClean && actions != nil && verticalEdge != nil && bubbleAnchors != nil
    }
    private var capsuleDensity: DYClassicRailDensity { hostsNativeBubble ? (density ?? .full) : .full }
    private var railHeight: CGFloat { capsuleDensity.capsuleHeight }
    private var dockClearance: CGFloat { onBack == nil ? 90 : 66 }
    private var availableBelowControls: CGFloat { max(0, windowHeight - anchorFrame.maxY) }
    // The clean control and the dock allowance are independent of the capsule's current size.
    private var capsuleAndBubbleBudget: CGFloat? {
        guard hostsNativeBubble, !anchorFrame.isEmpty else { return nil }
        return (windowHeight - dockClearance - DYAIBubbleFit.cleanBottom(anchorFrame)).rounded(.down)
    }
    private var standaloneBottomClearance: CGFloat {
        guard onBack != nil, !anchorFrame.isEmpty else { return 0 }
        return min(60, max(0, availableBelowControls - railHeight - 70)).rounded(.down)
    }
    private var showsInlineCleanControl: Bool {
        onBack == nil && verticalEdge == nil
            && (!DYDuoMetrics.isDuoHardware || (stacksLandscapeComments && !hingeClosed))
    }
    private var toolbarSlotHeight: CGFloat {
        guard hostsNativeBubble else { return slotHeight }
        // Keep the rendered size and the native cache key in the same four-point steps.
        return max(railHeight, (slotHeight / 4).rounded(.down) * 4)
    }
    private var slotHeight: CGFloat {
        let minimum = railHeight + standaloneBottomClearance
        guard !anchorFrame.isEmpty else { return minimum }
        let preferred = (availableBelowControls - 112 + standaloneBottomClearance).rounded(.down)
        return max(minimum, min(preferred, (availableBelowControls - dockClearance).rounded(.down)))
    }

    private var cleanButton: some View {
        Button(action: { if actions?.boost?.blocksTap != true { onToggleClean() } }) {
            Image(systemName: isClean ? "eye" : "eye.slash")
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(isClean ? "退出清屏" : "清屏")
        .accessibilityIdentifier("douyin.cleanScreen")
        .modifier(DYHoldBoostArea(control: actions?.boost))
    }

    private func backButton(_ onBack: @escaping () -> Void) -> some View {
        Button("返回", systemImage: "chevron.backward", action: { if actions?.boost?.blocksTap != true { onBack() } })
            .labelStyle(.iconOnly)
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .accessibilityIdentifier(backIdentifier)
            .modifier(DYHoldBoostArea(control: actions?.boost))
    }

    private func standaloneControls(_ onBack: @escaping () -> Void) -> some View {
        VStack(spacing: 4) {
            backButton(onBack)
            if actions != nil { cleanButton }
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if verticalEdge == nil, let onBack {
                standaloneControls(onBack)
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.leading, 8)
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else if showsInlineCleanControl, actions != nil {
                cleanButton
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .circle)
                    .measureAIBubbleAnchor(bubbleAnchors, role: \.clean, path: .inline, boost: actions?.boost)
                    .padding(.trailing, 17)
                    .padding(.top, DYDuoMetrics.isDuoHardware ? 8 : max(inlineTopInset ?? DYDuoMetrics.windowSafeTop, 8) + 52)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .ignoresSafeArea(.container, edges: DYDuoMetrics.isDuoHardware ? [] : .top)
            } else {
                Color.clear.frame(width: 0, height: 0).allowsHitTesting(false)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Group {
                    if let onBack { standaloneControls(onBack) }
                    else {
                        cleanButton.measureAIBubbleAnchor(actions != nil && verticalEdge != nil ? bubbleAnchors : nil,
                                                          role: \.clean, path: .native, boost: actions?.boost)
                    }
                }
                .background(DYToolbarFrameReader { frame, height in
                    withTransaction(Transaction(animation: nil)) {
                        anchorFrame = frame
                        windowHeight = height
                    }
                    if onBack == nil { bubbleAnchors?.geometryChanged() }
                })
            }
            .axisBehavior(.verticalPreferred)
            .visibilityPriority(.high)
            .hidden(onBack == nil ? actions == nil || showsInlineCleanControl : verticalEdge == nil)

            // The stable controls anchor is independent of this group's size.
            // A new item identity invalidates the native cached fitting size.
            ToolbarItem(id: "video-actions-\(Int(toolbarSlotHeight))-\(Int(standaloneBottomClearance))-\(capsuleDensity.rawValue)", placement: .bottomBar) {
                if verticalEdge != nil, let actions {
                    VStack(spacing: DYClassicRailDensity.spacing) {
                        DYAuthorAvatarControl(image: actions.avatarImage, name: actions.authorName,
                                              onAuthor: actions.onAuthor, follow: actions.follow)
                        actions.rows(capsuleDensity)
                    }
                    .padding(.vertical, DYClassicRailDensity.verticalPadding)
                    .glassEffect(.regular, in: .capsule)
                    .environment(\.colorScheme, .dark)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("douyin.video.actions")
                    .measureAIBubbleAnchor(onBack == nil && !isClean ? bubbleAnchors : nil, role: \.capsule, path: .native)
                    .padding(.bottom, standaloneBottomClearance)
                    .frame(height: toolbarSlotHeight, alignment: .bottom)
                    .modifier(DYHoldBoostArea(control: actions.boost))
                }
            }
            .sharedBackgroundVisibility(.hidden)
            .axisBehavior(.verticalPreferred)
            .visibilityPriority(.high)
            .hidden(actions == nil || verticalEdge == nil || isClean)
        }
        // Retain the last measured slot across navigation and sheets.
        .onChange(of: capsuleAndBubbleBudget, initial: true) { _, budget in
            guard let budget else { return }
            // The first measurement also needs room for the bubble to appear.
            density = (density ?? .compact).fitting(availableHeight: budget, minimumGap: DYAIBubbleFit.minimumCapsuleGap,
                                                    restoreGap: DYAIBubbleFit.restoreCapsuleGap)
        }
    }
}

extension EnvironmentValues {
    @Entry var dyAIBubbleAnchors: DYAIBubbleAnchors? = nil
}

@MainActor
final class DYAIBubbleAnchors {
    var clean = DYAIBubbleCandidates<DYAIBubbleAnchor.Marker>()
    var capsule = DYAIBubbleCandidates<DYAIBubbleAnchor.Marker>()
    weak var dock: UITabBar? {
        didSet { if dock !== oldValue { geometryChanged() } }
    }
    fileprivate weak var probe: DYAIBubblePositionReader.Probe?

    func geometryChanged() { probe?.resync() }
}

struct DYAIBubbleCandidates<Marker: AnyObject> {
    private final class Entry {
        weak var marker: Marker?
        init(_ marker: Marker) { self.marker = marker }
    }

    private var entries: [Entry] = []

    mutating func insert(_ marker: Marker) -> Bool {
        entries.removeAll { $0.marker == nil }
        guard !entries.contains(where: { $0.marker === marker }) else { return false }
        entries.append(Entry(marker))
        return true
    }

    mutating func remove(_ marker: Marker) -> Bool {
        let contained = entries.contains { $0.marker === marker }
        entries.removeAll { $0.marker == nil || $0.marker === marker }
        return contained
    }

    func matchingPair<Path: Equatable>(with capsules: Self, path: (Marker) -> Path,
                                       visibleFrame: (Marker) -> CGRect?)
        -> (clean: Marker, cleanFrame: CGRect, capsuleFrame: CGRect)? {
        let visibleCapsules = capsules.entries.reversed().compactMap { entry -> (path: Path, frame: CGRect)? in
            guard let marker = entry.marker, let frame = visibleFrame(marker) else { return nil }
            return (path(marker), frame)
        }
        for entry in entries.reversed() {
            guard let clean = entry.marker, let cleanFrame = visibleFrame(clean),
                  let capsule = visibleCapsules.first(where: { $0.path == path(clean) }) else { continue }
            return (clean, cleanFrame, capsule.frame)
        }
        return nil
    }
}

extension View {
    func measureAIBubbleAnchor(_ anchors: DYAIBubbleAnchors?,
                               role: DYAIBubbleAnchor.Role,
                               path: DYAIBubbleAnchor.Path, boost: DYBoostControl? = nil) -> some View {
        background {
            if let anchors {
                DYAIBubbleAnchor(anchors: anchors, role: role, path: path, boost: boost)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { _ in anchors?.geometryChanged() }
    }
}

struct DYAIBubbleAnchor: UIViewRepresentable {
    enum Path { case inline, native }
    typealias Role = ReferenceWritableKeyPath<DYAIBubbleAnchors, DYAIBubbleCandidates<Marker>>
    let anchors: DYAIBubbleAnchors
    let role: Role
    let path: Path
    var boost: DYBoostControl? = nil

    final class Marker: UIView {
        var path: Path = .inline
        weak var boost: DYBoostControl?
        weak var anchors: DYAIBubbleAnchors?
        var role: Role?
        private var lastFrame: CGRect?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            lastFrame = window.map { convert(bounds, to: $0) }
            if window == nil { unregister() }
            else { register(needsResync: true) }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let frame = window.map { convert(bounds, to: $0) }
            guard frame != lastFrame else { return }
            lastFrame = frame
            anchors?.geometryChanged()
        }

        func unregister() {
            if let anchors, let role, anchors[keyPath: role].remove(self) {
                anchors.geometryChanged()
            }
        }

        func register(needsResync: Bool) {
            guard window != nil, let anchors, let role else { return }
            let changed = anchors[keyPath: role].insert(self)
            if changed || needsResync {
                anchors.geometryChanged()
            }
        }
    }

    func makeUIView(context: Context) -> Marker {
        let view = Marker()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Marker, context: Context) {
        if view.anchors !== anchors || view.role != role { view.unregister() }
        let changed = view.path != path || view.boost !== boost
        view.path = path
        view.boost = boost
        view.anchors = anchors
        view.role = role
        view.register(needsResync: changed)
    }

    static func dismantleUIView(_ view: Marker, coordinator: ()) {
        view.unregister()
        view.anchors = nil
        view.role = nil
    }
}

private enum DYAIBubbleFit {
    static let side: CGFloat = 44
    private static let gap: CGFloat = 4
    private static let showBuffer: CGFloat = 8
    private static let columnTolerance: CGFloat = 2
    static var minimumCapsuleGap: CGFloat { side + 2 * gap }
    static var restoreCapsuleGap: CGFloat { minimumCapsuleGap + showBuffer }

    static func cleanBottom(_ clean: CGRect) -> CGFloat {
        // Toolbar glass draws a circle around the shorter measured content.
        max(clean.maxY, clean.midY + max(clean.width, clean.height) / 2)
    }

    static func visibleFrame(_ frame: CGRect, window: CGRect, clipping: [CGRect]) -> CGRect? {
        let visible = clipping.reduce(frame.intersection(window)) { $0.intersection($1) }
        return visible.isEmpty ? nil : visible
    }

    static func frame(clean: CGRect, capsule: CGRect, dock: (raw: CGRect, visible: CGRect)?,
                      window: CGRect, reserved: [CGRect], wasVisible: Bool, usesNativeBar: Bool) -> CGRect? {
        let candidate = CGRect(x: clean.midX - side / 2, y: cleanBottom(clean) + gap, width: side, height: side)
        let requiredGap = gap + (wasVisible ? 0 : showBuffer)
        guard capsule.minY - candidate.maxY >= requiredGap,
              window.contains(candidate), !reserved.contains(where: candidate.intersects) else { return nil }

        if let dock, !isSharedColumn(dock.raw, clean: clean, capsule: capsule, usesNativeBar: usesNativeBar),
           dock.visible.minX < candidate.maxX && dock.visible.maxX > candidate.minX {
            guard !candidate.intersects(dock.visible) else { return nil }
            if dock.visible.minY >= candidate.maxY && dock.visible.minY - candidate.maxY < requiredGap { return nil }
        }
        return candidate
    }

    private static func isSharedColumn(_ dock: CGRect, clean: CGRect, capsule: CGRect, usesNativeBar: Bool) -> Bool {
        // UITabBar can report the full shared vertical column. Classify its original width before clipping.
        usesNativeBar && dock.width <= max(clean.width, capsule.width) * 2
            && dock.minX < clean.maxX && dock.maxX > clean.minX
            && dock.minX < capsule.maxX && dock.maxX > capsule.minX
            && dock.minY <= clean.minY + columnTolerance && dock.maxY >= capsule.maxY - columnTolerance
    }
}

@available(iOS 27.1, *)
struct DYAIBubbleOverlay: View {
    let anchors: DYAIBubbleAnchors
    let onOpenAI: () -> Void
    @State private var placement: DYAIBubblePositionReader.Placement?

    var body: some View {
        GeometryReader { _ in
            Color.clear.background {
                DYAIBubblePositionReader(anchors: anchors) { placement = $0 }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            if let placement {
                Button(action: { if placement.boost?.blocksTap != true { onOpenAI() } }) {
                    Image(systemName: "sparkles")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: DYAIBubbleFit.side, height: DYAIBubbleFit.side)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .circle)
                .accessibilityLabel("AI 抖音")
                .accessibilityIdentifier("douyin.ai.bubble")
                .modifier(DYHoldBoostArea(control: placement.boost))
                .position(x: placement.frame.midX, y: placement.frame.midY)
            }
        }
        .ignoresSafeArea()
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { _ in anchors.geometryChanged() }
        .onHingeChange { _, _ in anchors.geometryChanged() }
    }
}

private struct DYAIBubblePositionReader: UIViewRepresentable {
    struct Placement: Equatable {
        let frame: CGRect
        let boost: DYBoostControl?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.frame == rhs.frame && lhs.boost === rhs.boost }
    }

    let anchors: DYAIBubbleAnchors
    let onChange: (Placement?) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.onChange = onChange
        if view.anchors !== anchors { view.attach(to: anchors) }
    }

    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.stopTracking() }

    final class Probe: UIView {
        private(set) weak var anchors: DYAIBubbleAnchors?
        var onChange: ((Placement?) -> Void)?
        private var placement: Placement?
        private var lastFrame: CGRect?
        private weak var observedDock: UITabBar?
        private var dockObservations: [NSKeyValueObservation] = []
        private var displayLink: CADisplayLink?
        private var sampleStartedAt: CFTimeInterval = 0
        private var sampleUntil: CFTimeInterval = 0
        private lazy var sampleTarget = SampleTarget(probe: self)

        private final class SampleTarget {
            weak var probe: Probe?
            init(probe: Probe) { self.probe = probe }
            @objc func tick() { probe?.sample() }
        }

        func attach(to anchors: DYAIBubbleAnchors) {
            if self.anchors?.probe === self { self.anchors?.probe = nil }
            self.anchors = anchors
            anchors.probe = self
            resync()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stopSampling()
            lastFrame = window.map { convert(bounds, to: $0) }
            resync()
        }

        deinit { displayLink?.invalidate() }

        override func layoutSubviews() {
            super.layoutSubviews()
            let frame = window.map { convert(bounds, to: $0) }
            guard frame != lastFrame else { return }
            lastFrame = frame
            resync()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            resync()
        }

        func resync() {
            observeDock(window == nil ? nil : anchors?.dock)
            refresh()
            guard window != nil, anchors != nil else { return }
            let now = CACurrentMediaTime()
            if displayLink == nil { sampleStartedAt = now }
            // Follow late geometry events without letting one burst run indefinitely.
            sampleUntil = min(now + 0.4, sampleStartedAt + 0.6)
            guard displayLink == nil else { return }
            let link = CADisplayLink(target: sampleTarget, selector: #selector(SampleTarget.tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        private func sample() {
            if CACurrentMediaTime() >= sampleUntil { stopSampling() }
            refresh()
        }

        private func stopSampling() {
            displayLink?.invalidate()
            displayLink = nil
        }

        func stopTracking() {
            stopSampling()
            observeDock(nil)
            if anchors?.probe === self { anchors?.probe = nil }
            anchors = nil
            onChange = nil
        }

        private func observeDock(_ dock: UITabBar?) {
            if let dock, observedDock === dock { return }
            dockObservations.removeAll()
            observedDock = dock
            guard let dock else { return }
            dockObservations = [
                dock.layer.observe(\.bounds) { [weak self] _, _ in DispatchQueue.main.async { self?.resync() } },
                dock.layer.observe(\.position) { [weak self] _, _ in DispatchQueue.main.async { self?.resync() } },
                dock.layer.observe(\.isHidden) { [weak self] _, _ in DispatchQueue.main.async { self?.resync() } }
            ]
        }

        private func refresh() {
            // Measure when publishing so an unpublished fit cannot lower the next threshold.
            DispatchQueue.main.async { [weak self] in
                guard let self, let onChange = self.onChange else { return }
                let next = self.measure()
                guard next != self.placement else { return }
                self.placement = next
                onChange(next)
            }
        }

        private func measure() -> Placement? {
            guard #available(iOS 27.1, *), let window, !bounds.isEmpty, let anchors, let dock = anchors.dock,
                  dock.window === window,
                  let pair = anchors.clean.matchingPair(with: anchors.capsule, path: \.path,
                                                        visibleFrame: { measuredFrame(of: $0, in: window)?.visible })
            else { return nil }
            let dockFrame = measuredFrame(of: dock, in: window)
            var reserved = (window.reservedRegions(kind: .division) + window.reservedRegions(kind: .occlusion))
                .filter(\.isActive).map(\.frame)
            #if DEBUG
            if let fakeIsland = DYFakeIsland.frame { reserved.append(fakeIsland) }
            #endif
            guard let frame = DYAIBubbleFit.frame(clean: pair.cleanFrame, capsule: pair.capsuleFrame, dock: dockFrame,
                                                 window: window.bounds, reserved: reserved,
                                                 wasVisible: placement != nil, usesNativeBar: pair.clean.path == .native) else { return nil }
            let localFrame = convert(frame, from: window)
            guard bounds.contains(localFrame) else { return nil }
            return Placement(frame: localFrame, boost: pair.clean.boost)
        }

        private func measuredFrame(of view: UIView, in window: UIWindow) -> (raw: CGRect, visible: CGRect)? {
            guard view.window === window,
                  !sequence(first: view, next: \.superview).contains(where: {
                      $0.isHidden || ($0.layer.presentation()?.opacity ?? Float($0.alpha)) < 0.01
                  }) else { return nil }
            func windowFrame(_ view: UIView) -> CGRect {
                if let presentation = view.layer.presentation(), let windowLayer = window.layer.presentation() {
                    return presentation.convert(presentation.bounds, to: windowLayer)
                }
                return view.convert(view.bounds, to: window)
            }
            let clipping = sequence(first: view, next: \.superview).dropFirst()
                .filter(\.clipsToBounds).map(windowFrame)
            let raw = windowFrame(view)
            guard let visible = DYAIBubbleFit.visibleFrame(raw, window: window.bounds, clipping: clipping) else { return nil }
            return (raw, visible)
        }
    }
}

/// Keep the same avatar footprint before and after following, so changing
/// relationship state cannot resize the native toolbar or its collapsed tabs.
struct DYAuthorAvatarControl: View {
    let image: UIImage?
    let name: String
    let onAuthor: () -> Void
    let follow: AnyView?

    var body: some View {
        ZStack(alignment: .top) {
            Button(action: onAuthor) {
                Group {
                    if let image { Image(uiImage: image).renderingMode(.original) }
                    else { Image(systemName: "person.crop.circle").font(.title) }
                }
                .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("作者，" + name)
            .accessibilityIdentifier("douyin.author.avatar")
            if let follow {
                follow.frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
        .frame(width: 44, height: DYClassicRailDensity.avatarHeight)
    }
}

/// Measure our own toolbar host in window coordinates. SwiftUI's `.global`
/// space inside a toolbar is local to its separate hosting view.
private struct DYToolbarFrameReader: UIViewRepresentable {
    let onChange: (CGRect, CGFloat) -> Void
    func makeUIView(context: Context) -> FrameView {
        let view = FrameView()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }
    func updateUIView(_ view: FrameView, context: Context) {
        view.onChange = onChange
    }

    final class FrameView: UIView {
        var onChange: ((CGRect, CGFloat) -> Void)?
        private var lastFrame: CGRect = .zero
        private var lastHeight: CGFloat = 0
        private var candidateFrame: CGRect = .zero
        private var displayLink: CADisplayLink?
        private lazy var observer = FrameObserver(view: self)

        override func didMoveToWindow() {
            super.didMoveToWindow()
            displayLink?.invalidate()
            displayLink = nil
            guard window != nil else { return }
            let link = CADisplayLink(target: observer, selector: #selector(FrameObserver.sample))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 5, maximum: 10, preferred: 5)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        deinit { displayLink?.invalidate() }

        // A native toolbar can move its host without laying out our child.
        // Sample only this view's public window rectangle and publish changes
        // after it settles, not the intermediate frames of navigation animation.
        fileprivate func reportFrame() {
            guard let window else { return }
            let frame = convert(bounds, to: window)
            guard !frame.isEmpty, frame.minY >= 0, frame.maxY < window.bounds.height else { return }
            guard frame == candidateFrame else { candidateFrame = frame; return }
            let height = window.bounds.height
            guard frame != lastFrame || height != lastHeight else { return }
            lastFrame = frame
            lastHeight = height
            DispatchQueue.main.async { [weak self] in self?.onChange?(frame, height) }
        }
    }

    private final class FrameObserver {
        weak var view: FrameView?
        init(view: FrameView) { self.view = view }
        @objc func sample() { view?.reportFrame() }
    }
}

/// Shared author status mark. Classic hides followed badges at its call site.
struct DYAuthorFollowMark: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    let followed: Bool
    var busy = false
    var diameter: CGFloat = 14
    var symbolSize: CGFloat = 8
    var body: some View {
        ZStack {
            Circle().fill(followed ? theme.status.success.color(for: scheme) : theme.status.danger.color(for: scheme))
            if !busy { Image(systemName: followed ? "checkmark" : "plus")
                .font(.system(size: symbolSize, weight: .heavy)).foregroundStyle(.white) }
        }
        .frame(width: diameter, height: diameter)
        .overlay(Circle().stroke(.black.opacity(0.35), lineWidth: 0.5))
        // Flatten the solid badge before the native toolbar applies its glass
        // foreground treatment. The red fill must remain opaque over video.
        .drawingGroup()
        .overlay {
            if busy { ProgressView().controlSize(.mini).tint(.white) }
        }
    }
}

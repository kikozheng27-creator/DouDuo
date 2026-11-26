#if DEBUG
import UIKit
import Combine
import CoreMotion
import SwiftUI

@MainActor
final class DYOrientationController {
    static let shared = DYOrientationController()

    func mask(for window: UIWindow?) -> UIInterfaceOrientationMask {
        let idiom = window?.traitCollection.userInterfaceIdiom ?? UIDevice.current.userInterfaceIdiom
        let session: DYLandscapeSession?
        if let window {
            session = registeredSession(for: window.windowScene)
        } else {
            session = foregroundSession
        }
        return mask(idiom: idiom, session: session)
    }

    private func mask(idiom: UIUserInterfaceIdiom, session: DYLandscapeSession?) -> UIInterfaceOrientationMask {
        let eligibility = session?.eligibility ?? .forDisplay(isDuo: DYDuoMetrics.isDuoHardware, hingeClosed: nil)
        return Self.uiMask(isPad: idiom == .pad, mode: idiom == .phone ? mode : .off,
                           eligibility: eligibility, orientation: session?.orientation)
    }

    private static func uiMask(isPad: Bool, mode: DYLandscapeMode, eligibility: DYLandscapeEligibility,
                               orientation: DYLandscapeSide?) -> UIInterfaceOrientationMask {
        let orientations = DYLandscapePolicy.orientations(isPad: isPad, mode: mode, eligibility: eligibility,
                                                         orientation: orientation)
        return orientations.reduce(into: []) { mask, value in
            switch value {
            case .portrait: mask.insert(.portrait)
            case .portraitUpsideDown: mask.insert(.portraitUpsideDown)
            case .landscapeLeft: mask.insert(.landscapeLeft)
            case .landscapeRight: mask.insert(.landscapeRight)
            }
        }
    }

    static let modeKey = "dd_outer_landscape_mode_debug"
    @Published private(set) var mode = UserDefaults.standard.string(forKey: modeKey)
        .flatMap(DYLandscapeMode.init(rawValue:)) ?? .off

    private let sessions = NSMapTable<UIWindowScene, DYLandscapeSession>.weakToStrongObjects()
    private let motion = CMMotionManager()
    private weak var motionSubscriber: DYLandscapeSession?
    private var motionGeneration = 0
    private var motionReportedError = false
    private var classifier = DYGravityClassifier()
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        for name in [UIApplication.didBecomeActiveNotification, UIScene.didActivateNotification,
                     UIWindow.didBecomeKeyNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // Read activation state after UIKit finishes delivering the notification.
                DispatchQueue.main.async { self?.refreshForeground() }
            })
        }
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stopMotion(reason: "inactive")
                }
            })
        }
        observers.append(center.addObserver(forName: UIScene.willDeactivateNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let scene = note.object as? UIWindowScene, self?.motionSubscriber?.scene === scene else { return }
                self?.stopMotion(reason: "inactive")
            }
        })
        observers.append(center.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let scene = note.object as? UIWindowScene,
                      let session = self.registeredSession(for: scene) else { return }
                self.bind(session, to: nil)
            }
        })
    }

    private var foregroundSession: DYLandscapeSession? {
        let active = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        let subscribers = active.compactMap { sessions.object(forKey: $0) }
        return subscribers.first(where: { $0.scene?.keyWindow != nil }) ?? subscribers.first
    }

    func registeredSession(for scene: UIWindowScene?) -> DYLandscapeSession? {
        scene.flatMap { sessions.object(forKey: $0) }
    }

    private func canRotate(_ session: DYLandscapeSession) -> Bool {
        session.scene?.traitCollection.userInterfaceIdiom == .phone && session.eligibility.allowsLandscape
    }

    func bind(_ session: DYLandscapeSession, to scene: UIWindowScene?) {
        guard let scene, scene.activationState != .unattached else {
            unbind(session)
            refreshForeground()
            return
        }
        guard session.scene !== scene else { return }
        // A hinge callback can arrive before the first window attaches.
        if session.geometryObservation != nil { unbind(session) }
        session.scene = scene
        sessions.setObject(session, forKey: scene)
        session.effective = scene.effectiveGeometry.interfaceOrientation
        session.geometryObservation = scene.observe(\.effectiveGeometry, options: [.new]) { [weak self, weak session, weak scene] _, _ in
            DispatchQueue.main.async {
                guard let session, let scene, session.scene === scene else { return }
                self?.geometryDidChange(session)
            }
        }
        // UIKit may have asked the app delegate before the SwiftUI root had a window.
        if mode != .off && canRotate(session) { invalidateOrientations(in: scene) }
        refreshForeground()
    }

    private func unbind(_ session: DYLandscapeSession) {
        let scene = session.scene
        let idiom = scene?.keyWindow?.traitCollection.userInterfaceIdiom ?? scene?.traitCollection.userInterfaceIdiom
        let previousMask = idiom.map { mask(idiom: $0, session: registeredSession(for: scene)) }
        if let scene, registeredSession(for: scene) === session {
            sessions.removeObject(forKey: scene)
        }
        session.scene = nil
        session.geometryObservation = nil
        cancelRequest(session)
        if motionSubscriber === session { stopMotion(reason: "unbind") }
        if session.freezeWide { session.armed = false }
        session.manualBaseline = nil
        session.hingeClosed = nil
        session.requiresPortraitOnClose = false
        session.effective = .unknown
        session.updateRotation(DYLandscapeRotation())

        if let scene, let idiom, let previousMask, scene.activationState != .unattached,
           UIApplication.shared.connectedScenes.contains(scene),
           previousMask != mask(idiom: idiom, session: registeredSession(for: scene)) {
            invalidateOrientations(in: scene)
        }
    }

    func setMode(_ mode: DYLandscapeMode) {
        guard self.mode != mode else { return }
        self.mode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
        ddWrite("DDLAND mode=\(mode.rawValue)")
        for session in sessions.objectEnumerator()?.allObjects.compactMap({ $0 as? DYLandscapeSession }) ?? [] {
            let ending = session.orientation != nil || session.freezeWide
            session.manualBaseline = nil
            if let scene = session.scene, mode != .off && canRotate(session),
               scene.activationState == .foregroundActive,
               ending || scene.effectiveGeometry.interfaceOrientation.isLandscape {
                request(nil, in: session, reason: "mode")
            } else {
                cancelRequest(session)
                session.updateRotation(DYLandscapeRotation())
                if let scene = session.scene, scene.traitCollection.userInterfaceIdiom == .phone {
                    invalidateOrientations(in: scene)
                }
            }
        }
        refreshForeground()
    }

    func hingeChanged(closed: Bool, observed: Bool, in session: DYLandscapeSession) {
        let previous = session.hingeClosed
        let next = observed ? closed : nil
        guard DYDuoMetrics.isDuoHardware, previous != next else { return }
        session.hingeClosed = next
        ddWrite("DDLAND hinge scene=\(session.number) eligibility=\(session.eligibility.rawValue)")
        if previous == true && next != true {
            exitForUnfold(session)
        } else if next == true {
            session.armed = false
            if previous != nil || session.requiresPortraitOnClose {
                session.requiresPortraitOnClose = true
            }
            if let scene = session.scene { invalidateOrientations(in: scene) }
        }
        refreshForeground()
    }

    private func exitForUnfold(_ session: DYLandscapeSession) {
        session.requiresPortraitOnClose = true
        // The inner screen can remain landscape. The outer rotation no longer owns this feed.
        resetRotation(session)
    }

    func manual(_ side: DYLandscapeSide?, in session: DYLandscapeSession) {
        let allowed = mode == .experiment && canRotate(session) &&
            session.scene?.activationState == .foregroundActive
        ddWrite("DDLAND manual scene=\(session.number) target=\(side?.rawValue ?? "portrait") eligibility=\(session.eligibility.rawValue) allowed=\(allowed)")
        guard allowed else { return }
        // A stationary device must not immediately undo a manual UIKit probe.
        session.manualBaseline = side == nil ? nil : session.attitude
        if side == nil {
            session.armed = false
            classifier = DYGravityClassifier()
        }
        request(side, in: session, reason: "manual")
    }

    private func refreshForeground() {
        guard UIApplication.shared.applicationState == .active, let session = foregroundSession else {
            stopMotion(reason: "no-active-subscriber")
            return
        }
        guard canRotate(session) else {
            if session.freezeWide || session.orientation != nil { exitForUnfold(session) }
            stopMotion(reason: "no-eligible-subscriber")
            return
        }
        geometryDidChange(session)
        if session.requiresPortraitOnClose {
            session.requiresPortraitOnClose = false
            if mode != .off, session.scene?.effectiveGeometry.interfaceOrientation != .portrait {
                request(nil, in: session, reason: "reclose")
            }
        }
        guard mode == .experiment else {
            stopMotion(reason: "no-eligible-subscriber")
            return
        }
        guard motionSubscriber !== session else { return }
        stopMotion(reason: "subscriber-changed")
        startMotion(for: session)
    }

    static var motionAuthorization: String {
        guard #available(iOS 27.2, *) else { return "iOS < 27.2" }
        switch CMMotionManager.authorizationStatus {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        @unknown default: return "unknown"
        }
    }

    private func startMotion(for session: DYLandscapeSession) {
        motionSubscriber = session
        motionGeneration += 1
        let generation = motionGeneration
        session.motionSamples = 0
        session.attitude = .unknown
        let available = motion.isDeviceMotionAvailable
        ddWrite("DDLAND motion-start scene=\(session.number) authorizationStatus=\(Self.motionAuthorization) available=\(available)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak session] in
            guard let self, let session, self.motionGeneration == generation else { return }
            ddWrite("DDLAND motion-samples scene=\(session.number) count=\(session.motionSamples) noSamples=\(session.motionSamples == 0) authorizationStatus=\(Self.motionAuthorization)")
        }
        guard available else { return }
        motion.deviceMotionUpdateInterval = 0.1
        motionReportedError = false
        motion.startDeviceMotionUpdates(to: .main) { [weak self, weak session] sample, error in
            MainActor.assumeIsolated {
                guard let self, let session, self.motionGeneration == generation,
                      UIApplication.shared.applicationState == .active,
                      session.scene?.activationState == .foregroundActive, self.canRotate(session),
                      self.mode == .experiment else { return }
                if let error, !self.motionReportedError {
                    self.motionReportedError = true
                    ddWrite("DDLAND motion-error scene=\(session.number) code=\((error as NSError).code)")
                }
                if let sample { self.handleGravity(sample, in: session) }
            }
        }
    }

    private func stopMotion(reason: String) {
        guard motionSubscriber != nil || motion.isDeviceMotionActive else { return }
        ddWrite("DDLAND motion-stop scene=\(motionSubscriber?.number ?? 0) count=\(motionSubscriber?.motionSamples ?? 0) reason=\(reason)")
        motionGeneration += 1
        motion.stopDeviceMotionUpdates()
        motionSubscriber = nil
        classifier = DYGravityClassifier()
    }

    private func handleGravity(_ sample: CMDeviceMotion, in session: DYLandscapeSession) {
        session.motionSamples += 1
        let gravity = sample.gravity
        let attitude = classifier.sample(x: gravity.x, y: gravity.y, z: gravity.z, timestamp: sample.timestamp)
        if session.attitude != attitude { session.attitude = attitude }
        session.armed = DYLandscapePolicy.rearmed(session.armed, after: attitude)
        if let baseline = session.manualBaseline {
            guard attitude == .portrait || attitude.interfaceSide != nil else { return }
            if baseline == .unknown || baseline == .flat {
                session.manualBaseline = attitude
                return
            }
            guard attitude != baseline else { return }
            session.manualBaseline = nil
        }
        switch DYLandscapePolicy.decision(mode: mode, eligibility: session.eligibility, orientation: session.orientation,
                                          attitude: attitude, armed: session.armed) {
        case .none: break
        case .enter(let side), .flip(let side): request(side, in: session, reason: "gravity")
        case .exit: request(nil, in: session, reason: "gravity")
        }
    }

    private func cancelRequest(_ session: DYLandscapeSession) {
        if session.rotation.isRequesting {
            ddWrite("DDLAND superseded scene=\(session.number) gen=\(session.requestGeneration)")
        }
        session.requestGeneration += 1
        cancelGeometryCheck(session)
    }

    private func resetRotation(_ session: DYLandscapeSession) {
        cancelRequest(session)
        session.manualBaseline = nil
        session.armed = false
        if motionSubscriber === session { classifier = DYGravityClassifier() }
        session.updateRotation(DYLandscapeRotation())
        if let scene = session.scene { invalidateOrientations(in: scene) }
    }

    private func request(_ side: DYLandscapeSide?, in session: DYLandscapeSession, reason: String) {
        guard let scene = session.scene, canRotate(session) else { return }
        cancelRequest(session)
        let generation = session.requestGeneration
        var rotation = DYLandscapeRotation()
        let target = rotation.begin(side).interfaceOrientation
        session.freezeToken += 1
        session.updateRotation(rotation)
        let mask = Self.uiMask(isPad: false, mode: mode, eligibility: session.eligibility, orientation: side)
        ddWrite("DDLAND request scene=\(session.number) gen=\(generation) key=\(scene.keyWindow != nil) reason=\(reason) target=\(target.rawValue) mask=\(mask.rawValue)")
        DYLandscapeTrace.rotation("before", in: session)
        invalidateOrientations(in: scene)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { [weak self, weak session] error in
            let code = (error as NSError).code
            DispatchQueue.main.async {
                guard let self, let session else { return }
                self.requestFailed(session, generation: generation, reason: "code=\(code)")
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak session] in
            guard let session, session.requestGeneration == generation,
                  let scene = session.scene else { return }
            let effective = scene.effectiveGeometry.interfaceOrientation
            ddWrite("DDLAND effective scene=\(session.number) gen=\(generation) requested=\(target.rawValue) actual=\(effective.rawValue)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak session] in
            guard let self, let session, session.rotation.isRequesting, session.requestGeneration == generation else { return }
            self.requestFailed(session, generation: generation, reason: "geometry-timeout")
        }
        geometryDidChange(session)
    }

    private func requestFailed(_ session: DYLandscapeSession, generation: Int, reason: String) {
        guard session.requestGeneration == generation else {
            ddWrite("DDLAND stale-error scene=\(session.number) gen=\(generation) \(reason)")
            return
        }
        // The scene can have arrived while its KVO callback is still queued.
        if session.rotation.isRequesting,
           let target = session.rotation.target?.interfaceOrientation,
           session.scene?.effectiveGeometry.interfaceOrientation == target {
            geometryDidChange(session)
        }
        guard session.rotation.isRequesting else {
            ddWrite("DDLAND late-error scene=\(session.number) gen=\(generation) \(reason)")
            return
        }
        ddWrite("DDLAND request-error scene=\(session.number) gen=\(generation) \(reason)")
        resetRotation(session)
        DYLandscapeTrace.rotation("error", in: session)
    }

    private func geometryDidChange(_ session: DYLandscapeSession) {
        guard let scene = session.scene else { return }
        let effective = scene.effectiveGeometry.interfaceOrientation
        if session.effective != effective {
            session.effective = effective
            DYLandscapeTrace.rotation("effective", in: session)
            DYLandscapeTrace.traceAfterRotation(in: session)
        }
        guard let target = session.rotation.target?.interfaceOrientation else { return }

        let now = ProcessInfo.processInfo.systemUptime
        var rotation = session.rotation
        switch rotation.observe(matchesTarget: effective == target, at: now) {
        case .none:
            session.updateRotation(rotation)
            cancelGeometryCheck(session)
        case .check(let deadline):
            session.updateRotation(rotation)
            scheduleGeometryCheck(session, deadline: deadline, now: now)
        case .portraitSettled:
            session.updateRotation(rotation)
            cancelGeometryCheck(session)
            DYLandscapeTrace.rotation("portrait-settled", in: session)
        case .diverged:
            ddWrite("DDLAND diverged scene=\(session.number) gen=\(session.requestGeneration) expected=\(target.rawValue) actual=\(effective.rawValue)")
            resetRotation(session)
        }
    }

    private func scheduleGeometryCheck(_ session: DYLandscapeSession, deadline: TimeInterval, now: TimeInterval) {
        guard session.geometryDeadline != deadline else { return }
        cancelGeometryCheck(session)
        session.geometryDeadline = deadline
        let generation = session.requestGeneration
        session.geometryCheck = Task { @MainActor [weak self, weak session] in
            do { try await Task.sleep(for: .seconds(deadline - now)) } catch { return }
            guard let session, session.requestGeneration == generation, session.geometryDeadline == deadline else { return }
            session.geometryDeadline = nil
            session.geometryCheck = nil
            self?.geometryDidChange(session)
        }
    }

    private func cancelGeometryCheck(_ session: DYLandscapeSession) {
        session.geometryCheck?.cancel()
        session.geometryCheck = nil
        session.geometryDeadline = nil
    }

    private func invalidateOrientations(in scene: UIWindowScene) {
        guard let window = scene.keyWindow ?? scene.windows.first(where: { $0.rootViewController != nil }),
              let root = window.rootViewController else { return }
        root.setNeedsUpdateOfSupportedInterfaceOrientations()
        var cursor = root
        var fullWindow: UIViewController?
        while let presented = cursor.presentedViewController {
            if presented.modalPresentationStyle == .fullScreen || presented.modalPresentationStyle == .overFullScreen ||
                presented.viewIfLoaded.map({ $0.convert($0.bounds, to: window).integral.contains(window.bounds.integral) }) == true {
                fullWindow = presented
            }
            cursor = presented
        }
        fullWindow?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

private extension DYLandscapeRotation.Target {
    var interfaceOrientation: UIInterfaceOrientation {
        switch self {
        case .portrait: .portrait
        case .landscape(.left): .landscapeLeft
        case .landscape(.right): .landscapeRight
        }
    }
}

extension DYOrientationController: ObservableObject {}

@MainActor
final class DYLandscapeSession: ObservableObject {
    let number = DYLandscapeTrace.nextNumber()
    weak var scene: UIWindowScene?
    var hingeClosed: Bool?
    var armed = true
    var manualBaseline: DYDeviceAttitude?
    var requiresPortraitOnClose = false
    var geometryObservation: NSKeyValueObservation?
    var requestGeneration = 0
    var geometryCheck: Task<Void, Never>?
    var geometryDeadline: TimeInterval?

    @Published private(set) var rotation = DYLandscapeRotation()
    var orientation: DYLandscapeSide? { rotation.orientation }
    var freezeWide: Bool { rotation.freezeWide }
    fileprivate(set) var freezeToken = 0
    @Published fileprivate(set) var effective = UIInterfaceOrientation.unknown
    @Published fileprivate(set) var attitude = DYDeviceAttitude.unknown
    @Published fileprivate(set) var motionSamples = 0

    var isActive: Bool { orientation != nil }
    var eligibility: DYLandscapeEligibility {
        .forDisplay(isDuo: DYDuoMetrics.isDuoHardware, hingeClosed: hingeClosed)
    }

    fileprivate func updateRotation(_ next: DYLandscapeRotation) {
        guard rotation != next else { return }
        let thawed = freezeWide && !next.freezeWide
        rotation = next
        if thawed { DYLandscapeTrace.feedDidThaw(self) }
    }
}

private struct DYLandscapeSessionKey: EnvironmentKey {
    static let defaultValue: DYLandscapeSession? = nil
}

extension EnvironmentValues {
    var dyLandscapeSession: DYLandscapeSession? {
        get { self[DYLandscapeSessionKey.self] }
        set { self[DYLandscapeSessionKey.self] = newValue }
    }
}

struct DYLandscapeSceneScope: ViewModifier {
    @State private var session = DYLandscapeSession()

    func body(content: Content) -> some View {
        content
            .environment(\.dyLandscapeSession, session)
            .background {
                DYLandscapeSceneHost(session: session)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct DYLandscapeSceneHost: UIViewRepresentable {
    let session: DYLandscapeSession

    func makeUIView(context: Context) -> WindowReader {
        let reader = WindowReader()
        reader.session = session
        return reader
    }

    func updateUIView(_ uiView: WindowReader, context: Context) {}

    static func dismantleUIView(_ uiView: WindowReader, coordinator: ()) {
        guard let session = uiView.session else { return }
        uiView.session = nil
        DispatchQueue.main.async { DYOrientationController.shared.bind(session, to: nil) }
    }

    final class WindowReader: UIView {
        weak var session: DYLandscapeSession?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let session else { return }
                DYOrientationController.shared.bind(session, to: self.window?.windowScene)
            }
        }
    }
}

@MainActor
enum DYLandscapeTrace {
    static let rotationNotification = Notification.Name("DDLAND.rotation")
    static let rotationEvents = NotificationCenter.default.publisher(for: rotationNotification)
    private static let feedThawNotification = Notification.Name("DDLAND.feedThaw")
    // Reuse one publisher across body evaluations and deliver after the model has thawed.
    static let feedThawed = NotificationCenter.default.publisher(for: feedThawNotification)
        .receive(on: DispatchQueue.main)
    private static var counter = 0
    private static let objects = NSMapTable<AnyObject, NSNumber>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )

    static var isEnabled: Bool { DYOrientationController.shared.mode == .experiment }

    static func nextNumber() -> Int {
        counter += 1
        return counter
    }

    static func number(for object: AnyObject?) -> Int {
        guard let object else { return 0 }
        if let number = objects.object(forKey: object) { return number.intValue }
        let number = nextNumber()
        objects.setObject(NSNumber(value: number), forKey: object)
        return number
    }

    static func feedDidThaw(_ session: DYLandscapeSession) {
        NotificationCenter.default.post(name: feedThawNotification, object: session)
    }

    static func traceAfterRotation(in session: DYLandscapeSession) {
        guard isEnabled else { return }
        let generation = session.requestGeneration
        let effective = session.effective
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak session] in
            guard let session, session.requestGeneration == generation,
                  session.scene?.effectiveGeometry.interfaceOrientation == effective else { return }
            rotation("after-1s", in: session)
        }
    }

    static func rotation(_ phase: String, in session: DYLandscapeSession) {
        guard isEnabled else { return }
        ddWrite("DDLAND rotation scene=\(session.number) gen=\(session.requestGeneration) phase=\(phase) actual=\(session.scene?.effectiveGeometry.interfaceOrientation.rawValue ?? 0)")
        NotificationCenter.default.post(name: rotationNotification, object: session,
                                        userInfo: ["phase": phase])
        DYPagingSpeedHost.traceRotation(phase, in: session)
        guard phase != "before" else { return }
        DispatchQueue.main.async { [weak session] in
            guard let session, let window = session.scene?.keyWindow else { return }
            let cached = DYWindowInsets.shared.insets
            let actual = window.safeAreaInsets
            if actual != cached { ddWrite("DDLAND insets scene=\(session.number) cached=\(cached) window=\(actual)") }
        }
    }

    static func phase(of note: Notification, in session: DYLandscapeSession?) -> String? {
        guard let session, note.object as? DYLandscapeSession === session else { return nil }
        return note.userInfo?["phase"] as? String
    }
}
#endif

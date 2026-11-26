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

    static let enabledKey = "douyin_outer_landscape_v1"
    @Published private(set) var enabled = UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    #if DEBUG
    private static let modeKey = "dd_outer_landscape_mode_debug"
    @Published private(set) var debugMode = UserDefaults.standard.string(forKey: modeKey)
        .flatMap(DYLandscapeMode.init(rawValue:)) ?? .experiment
    #endif

    private var mode: DYLandscapeMode {
        guard enabled else { return .off }
        #if DEBUG
        return debugMode
        #else
        return .experiment
        #endif
    }

    private let sessions = NSMapTable<UIWindowScene, DYLandscapeSession>.weakToStrongObjects()
    private var motion: CMMotionManager?
    private weak var motionSubscriber: DYLandscapeSession?
    private var motionGeneration = 0
    #if DEBUG
    private var motionReportedError = false
    #endif
    private var classifier = DYGravityClassifier()
    private var observers: [NSObjectProtocol] = []
    private let playbackCoverToken = UUID()
    private let presentationIDs = NSMapTable<UIViewController, NSUUID>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )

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
        observers.append(center.addObserver(forName: DDPlayback.coverChanged, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let covered = note.userInfo?["covered"] as? Bool else { return }
                for session in self.registeredSessions {
                    self.setCover(self.playbackCoverToken, presented: covered, in: session)
                }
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

    private var registeredSessions: [DYLandscapeSession] {
        sessions.objectEnumerator()?.allObjects.compactMap { $0 as? DYLandscapeSession } ?? []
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

    func bind(_ session: DYLandscapeSession, to window: UIWindow?) {
        guard let window, let scene = window.windowScene, scene.activationState != .unattached else {
            unbind(session)
            refreshForeground()
            return
        }
        if session.scene === scene {
            session.window = window
            refreshForeground()
            return
        }
        // A hinge callback can arrive before the first window attaches.
        if session.geometryObservation != nil { unbind(session) }
        session.scene = scene
        session.window = window
        sessions.setObject(session, forKey: scene)
        setCover(playbackCoverToken, presented: DDPlayback.shared.coverHold, in: session)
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
        let idiom = session.window?.traitCollection.userInterfaceIdiom ?? scene?.traitCollection.userInterfaceIdiom
        let previousMask = idiom.map { mask(idiom: $0, session: registeredSession(for: scene)) }
        if let scene, registeredSession(for: scene) === session {
            sessions.removeObject(forKey: scene)
        }
        session.scene = nil
        session.window = nil
        session.geometryObservation = nil
        session.presentationCheck?.cancel()
        session.presentationCheck = nil
        cancelRequest(session)
        if motionSubscriber === session { stopMotion(reason: "unbind") }
        if session.freezeWide { session.armed = false }
        #if DEBUG
        session.manualBaseline = nil
        session.manualProbe = false
        #endif
        session.hingeClosed = nil
        session.requiresPortraitOnClose = false
        session.clearRotation()
        session.updateCoordinator { _ = $0.presentationChanged([], liveDialog: nil) }
        geometryDidChange(session)

        if let scene, let idiom, let previousMask, scene.activationState != .unattached,
           UIApplication.shared.connectedScenes.contains(scene),
           previousMask != mask(idiom: idiom, session: registeredSession(for: scene)) {
            invalidateOrientations(in: scene)
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        if !enabled {
            stopMotion(reason: "setting-off")
            motion = nil
            for session in registeredSessions {
                session.presentationCheck?.cancel()
                session.presentationCheck = nil
            }
        }
        modeChanged()
    }

    #if DEBUG
    func setDebugMode(_ mode: DYLandscapeMode) {
        guard debugMode != mode else { return }
        debugMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
        ddWrite("DDLAND mode=\(mode.rawValue)")
        if enabled { modeChanged() }
    }
    #endif

    private func modeChanged() {
        for session in registeredSessions {
            cancelRequest(session)
            #if DEBUG
            session.manualBaseline = nil
            session.manualProbe = false
            #endif
            let actual = session.scene?.effectiveGeometry.interfaceOrientation.landscapeTarget
            let eligible = canRotate(session)
            let effect = session.updateCoordinator { $0.modeChanged(mode, actual: actual, eligible: eligible) }
            apply(effect, in: session, reason: "mode")
            if effect == .none, let scene = session.scene, scene.traitCollection.userInterfaceIdiom == .phone {
                invalidateOrientations(in: scene)
            }
        }
        refreshForeground()
    }

    func setCover(_ token: UUID, presented: Bool, in session: DYLandscapeSession) {
        let wasCovered = session.hasExternalCover
        let effect = session.updateCoordinator { $0.setCover(token, presented: presented) }
        guard wasCovered != session.hasExternalCover || effect != .none else { return }
        apply(effect, in: session, reason: "cover")
        refreshForeground()
    }

    func registerLive(_ snapshot: DYLiveLandscapeContext, token: UUID, in session: DYLandscapeSession) {
        if session.liveContext.register(snapshot, token: token) { reconcileLiveContext(session) }
    }

    func updateLive(_ snapshot: DYLiveLandscapeContext, token: UUID, in session: DYLandscapeSession) {
        if session.liveContext.update(snapshot, token: token) { reconcileLiveContext(session) }
    }

    func clearLive(token: UUID, in session: DYLandscapeSession) {
        if session.liveContext.clear(token: token) { reconcileLiveContext(session) }
    }

    func exitLiveManually(token: UUID, roomID: String, in session: DYLandscapeSession) {
        let effect = session.updateCoordinator { $0.pressBack(token: token, roomID: roomID) }
        apply(effect, in: session, reason: "back")
        refreshForeground()
    }

    private func reconcileLiveContext(_ session: DYLandscapeSession) {
        let live = session.liveContext
        let effect = session.updateCoordinator { $0.contextChanged(live) }
        apply(effect, in: session, reason: "live-context")
        refreshForeground()
    }

    func hingeChanged(closed: Bool, observed: Bool, in session: DYLandscapeSession) {
        let previous = session.hingeClosed
        let next = observed ? closed : nil
        guard DYDuoMetrics.isDuoHardware, previous != next else { return }
        session.hingeClosed = next
        #if DEBUG
        ddWrite("DDLAND hinge scene=\(session.number) eligibility=\(session.eligibility.rawValue)")
        #endif
        if previous == true && next != true {
            exitForUnfold(session)
        } else if next == true {
            let reclosing = previous != nil || session.requiresPortraitOnClose
            session.updateCoordinator { $0.confirmedOuterDisplay(reclosing: reclosing) }
            if reclosing {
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

    #if DEBUG
    func manual(_ side: DYLandscapeSide?, in session: DYLandscapeSession) {
        let allowed = mode == .experiment && canRotate(session) &&
            session.scene?.activationState == .foregroundActive
        ddWrite("DDLAND manual scene=\(session.number) target=\(side?.rawValue ?? "portrait") eligibility=\(session.eligibility.rawValue) allowed=\(allowed)")
        guard allowed else { return }
        session.clearRotation()
        session.manualProbe = side != nil
        // A stationary device must not immediately undo a manual UIKit probe.
        session.manualBaseline = side == nil ? nil : session.attitude
        if side == nil {
            session.armed = false
            classifier = DYGravityClassifier()
        }
        request(side, in: session, reason: "manual")
    }
    #endif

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
        reconcilePresentedCover(in: session)
        if session.needsGeometryRequest, let pending = session.updateCoordinator({ $0.resumeRequest() }) {
            issue(pending, in: session, reason: "foreground")
            // A deferred portrait request already owns the reclose transition.
            if pending.target == .portrait { session.requiresPortraitOnClose = false }
        }
        geometryDidChange(session)
        if session.requiresPortraitOnClose {
            session.requiresPortraitOnClose = false
            if mode != .off, session.scene?.effectiveGeometry.interfaceOrientation != .portrait {
                request(nil, in: session, reason: "reclose")
            }
        }
        guard shouldSample(session) else {
            #if DEBUG
            if mode == .experiment, motionSubscriber !== session {
                let presented = presentedController(in: session) != nil
                if presented || session.coordinator.isCovered || DDPlayback.shared.coverHold {
                    traceBlockedGravity(nil, in: session, stage: presented ? "presented" : "ineligible")
                }
            }
            #endif
            stopMotion(reason: "no-eligible-subscriber")
            return
        }
        guard motionSubscriber !== session else { return }
        stopMotion(reason: "subscriber-changed")
        startMotion(for: session)
    }

    private func presentedController(in session: DYLandscapeSession) -> UIViewController? {
        session.window?.rootViewController?.presentedViewController
    }

    private func presentationChain(startingAt first: UIViewController?) -> [UUID] {
        var chain: [UUID] = []
        var controller = first
        while let presented = controller {
            let id = presentationIDs.object(forKey: presented) ?? NSUUID()
            presentationIDs.setObject(id, forKey: presented)
            chain.append(id as UUID)
            controller = presented.presentedViewController
        }
        return chain
    }

    private func shouldSample(_ session: DYLandscapeSession) -> Bool {
        mode == .experiment && !DDPlayback.shared.coverHold &&
            session.coordinator.shouldSample(mode: mode, live: session.liveContext,
                                             presented: presentedController(in: session) != nil)
    }

    private func reconcilePresentedCover(in session: DYLandscapeSession) {
        let presented = presentedController(in: session)
        guard presented != nil || session.coordinator.hasPresentedController else { return }
        DYLiveLandscapeCoordinator.reconcilePresentedCover(
            presentationChain(startingAt: presented), liveDialog: session.liveContext.liveDialog,
            update: session.updateCoordinator,
            apply: { effect in self.apply(effect, in: session, reason: "presented-cover") }
        )

        // Unwrapped UIKit presentations have no SwiftUI dismissal callback.
        guard presented != nil, session.presentationCheck == nil,
              mode == .experiment, session.liveFullscreenOwner != nil || session.liveContext.hasEnteredRoom else { return }
        session.presentationCheck = Task { @MainActor [weak self, weak session] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, let session else { return }
            session.presentationCheck = nil
            self.refreshForeground()
        }
    }

    #if DEBUG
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
    #endif

    private func startMotion(for session: DYLandscapeSession) {
        motionSubscriber = session
        motionGeneration += 1
        let generation = motionGeneration
        let motion = self.motion ?? CMMotionManager()
        self.motion = motion
        let available = motion.isDeviceMotionAvailable
        #if DEBUG
        session.motionSamples = 0
        session.attitude = .unknown
        ddWrite("DDLAND motion-start scene=\(session.number) authorizationStatus=\(Self.motionAuthorization) available=\(available)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak session] in
            guard let self, let session, self.motionGeneration == generation else { return }
            ddWrite("DDLAND motion-samples scene=\(session.number) count=\(session.motionSamples) noSamples=\(session.motionSamples == 0) authorizationStatus=\(Self.motionAuthorization)")
        }
        motionReportedError = false
        #endif
        guard available else { return }
        motion.deviceMotionUpdateInterval = 0.1
        motion.startDeviceMotionUpdates(to: .main) { [weak self, weak session] sample, error in
            MainActor.assumeIsolated {
                guard let self, let session, self.motionGeneration == generation,
                      UIApplication.shared.applicationState == .active,
                      session.scene?.activationState == .foregroundActive, self.canRotate(session) else { return }
                if self.presentedController(in: session) != nil {
                    self.refreshForeground()
                    #if DEBUG
                    self.traceBlockedGravity(sample, in: session, stage: "presented")
                    #endif
                    return
                }
                guard self.shouldSample(session) else {
                    #if DEBUG
                    self.traceBlockedGravity(sample, in: session, stage: "ineligible")
                    #endif
                    return
                }
                #if DEBUG
                if let error, !self.motionReportedError {
                    self.motionReportedError = true
                    ddWrite("DDLAND motion-error scene=\(session.number) code=\((error as NSError).code)")
                }
                #endif
                if let sample { self.handleGravity(sample, in: session) }
            }
        }
    }

    private func stopMotion(reason: String) {
        guard motionSubscriber != nil || motion?.isDeviceMotionActive == true else { return }
        #if DEBUG
        ddWrite("DDLAND motion-stop scene=\(motionSubscriber?.number ?? 0) count=\(motionSubscriber?.motionSamples ?? 0) reason=\(reason)")
        #endif
        motionGeneration += 1
        motion?.stopDeviceMotionUpdates()
        motionSubscriber = nil
        classifier = DYGravityClassifier()
    }

    private func handleGravity(_ sample: CMDeviceMotion, in session: DYLandscapeSession) {
        let gravity = sample.gravity
        let attitude = classifier.sample(x: gravity.x, y: gravity.y, z: gravity.z, timestamp: sample.timestamp)
        #if DEBUG
        session.motionSamples += 1
        if session.attitude != attitude { session.attitude = attitude }
        if let baseline = session.manualBaseline {
            guard attitude == .portrait || attitude.interfaceSide != nil else {
                traceGravityDecision(attitude, in: session, stage: "manual-baseline")
                return
            }
            if baseline == .unknown || baseline == .flat {
                session.manualBaseline = attitude
                traceGravityDecision(attitude, in: session, stage: "manual-baseline")
                return
            }
            guard attitude != baseline else {
                traceGravityDecision(attitude, in: session, stage: "manual-baseline")
                return
            }
            session.manualBaseline = nil
        }
        #endif
        let presented = presentedController(in: session) != nil
        let eligibility = session.eligibility
        let live = session.liveContext
        let effect = session.updateCoordinator {
            $0.sample(attitude, mode: mode, eligibility: eligibility, live: live, presented: presented)
        }
        #if DEBUG
        traceGravityDecision(attitude, in: session, effect: effect)
        #endif
        apply(effect, in: session, reason: "gravity")
        if effect != .none { refreshForeground() }
    }

    #if DEBUG
    private func traceBlockedGravity(_ sample: CMDeviceMotion?, in session: DYLandscapeSession, stage: String) {
        let attitude = sample.map {
            let gravity = $0.gravity
            return classifier.instantaneousAttitude(x: gravity.x, y: gravity.y, z: gravity.z)
        } ?? .unknown
        traceGravityDecision(attitude, in: session, stage: stage)
    }

    private func traceGravityDecision(_ attitude: DYDeviceAttitude, in session: DYLandscapeSession,
                                      effect: DYLiveLandscapeCoordinator.Effect = .none, stage: String = "sample") {
        let state = session.coordinator
        let rotation = state.rotation
        let target = rotation.target?.interfaceOrientation.rawValue ?? 0
        let effective = session.scene?.effectiveGeometry.interfaceOrientation.rawValue ?? 0
        let canEnter = session.liveContext.entryOwner != nil
        let presented = presentedController(in: session) != nil
        let covered = state.isCovered || DDPlayback.shared.coverHold
        let decision = "scene=\(session.number) stage=\(stage) attitude=\(attitude.rawValue) armed=\(state.armed) "
            + "actedOnAttitude=\(state.actedOnAttitude?.rawValue ?? "none") phase=\(rotation.phase) target=\(target) "
            + "freezeWide=\(rotation.freezeWide) effective=\(effective) canEnter=\(canEnter) presented=\(presented) covered=\(covered) effect=\(effect)"
        let now = ProcessInfo.processInfo.systemUptime
        if effect == .none, let previous = session.gravityTraceByStage[stage] {
            guard decision != previous.decision, now - previous.time >= 1 else { return }
        }
        session.gravityTraceByStage[stage] = (decision, now)
        ddWrite("DDLAND gravity \(decision)")
    }
    #endif

    private func cancelRequest(_ session: DYLandscapeSession) {
        #if DEBUG
        if session.rotation.isRequesting {
            ddWrite("DDLAND superseded scene=\(session.number) gen=\(session.requestGeneration)")
        }
        #endif
        session.needsGeometryRequest = false
        session.invalidateRotationRequest()
        cancelGeometryCheck(session)
    }

    private func resetRotation(_ session: DYLandscapeSession) {
        cancelRequest(session)
        #if DEBUG
        session.manualBaseline = nil
        session.manualProbe = false
        #endif
        session.armed = false
        if motionSubscriber === session { classifier = DYGravityClassifier() }
        session.clearRotation()
        if let scene = session.scene { invalidateOrientations(in: scene) }
        if motionSubscriber === session, !shouldSample(session) { stopMotion(reason: "rotation-reset") }
    }

    private func request(_ side: DYLandscapeSide?, in session: DYLandscapeSession, reason: String) {
        guard canRotate(session) else { return }
        let request = session.updateCoordinator { $0.begin(side) }
        issue(request, in: session, reason: reason)
    }

    private func apply(_ effect: DYLiveLandscapeCoordinator.Effect, in session: DYLandscapeSession, reason: String) {
        switch effect {
        case .none:
            break
        case .request(let request):
            issue(request, in: session, reason: reason)
        case .check(let deadline):
            scheduleGeometryCheck(session, deadline: deadline, now: ProcessInfo.processInfo.systemUptime)
        case .refreshMask(let retryAt):
            cancelGeometryCheck(session)
            if let scene = session.scene { invalidateOrientations(in: scene) }
            if let retryAt {
                scheduleGeometryCheck(session, deadline: retryAt, now: ProcessInfo.processInfo.systemUptime)
            }
        case .portraitSettled:
            #if DEBUG
            session.manualProbe = false
            #endif
            cancelGeometryCheck(session)
            #if DEBUG
            DYLandscapeTrace.rotation("portrait-settled", in: session)
            #endif
        }
    }

    private func issue(_ request: DYLiveLandscapeCoordinator.Request, in session: DYLandscapeSession, reason: String) {
        guard let scene = session.scene, canRotate(session) else {
            resetRotation(session)
            return
        }
        cancelGeometryCheck(session)
        session.freezeToken += 1
        let mask = Self.uiMask(isPad: false, mode: mode, eligibility: session.eligibility, orientation: session.orientation)
        let generation = request.generation
        let active = scene.activationState == .foregroundActive && UIApplication.shared.applicationState == .active
        #if DEBUG
        let target = request.target.interfaceOrientation.rawValue
        if generation > session.lastTracedRequestGeneration {
            session.lastTracedRequestGeneration = generation
            ddWrite("DDLAND request scene=\(session.number) gen=\(generation) key=\(scene.keyWindow != nil) reason=\(reason) target=\(target) mask=\(mask.rawValue) submit=\(active)")
            DYLandscapeTrace.rotation("before", in: session)
        }
        #endif
        guard active else {
            session.needsGeometryRequest = true
            return
        }
        session.needsGeometryRequest = false
        invalidateOrientations(in: scene)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { [weak self, weak session] error in
            let code = (error as NSError).code
            DispatchQueue.main.async {
                guard let self, let session else { return }
                self.requestFailed(session, request: request, reason: "code=\(code)")
            }
        }

        #if DEBUG
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak session] in
            guard let session, session.requestGeneration == generation,
                  let scene = session.scene else { return }
            let effective = scene.effectiveGeometry.interfaceOrientation
            ddWrite("DDLAND effective scene=\(session.number) gen=\(generation) requested=\(target) actual=\(effective.rawValue)")
        }
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak session] in
            guard let self, let session, session.rotation.isRequesting, session.requestGeneration == generation else { return }
            self.requestFailed(session, request: request, reason: "geometry-timeout")
        }
        geometryDidChange(session, generation: generation)
    }

    private func requestFailed(_ session: DYLandscapeSession, request: DYLiveLandscapeCoordinator.Request, reason: String) {
        #if DEBUG
        let target = request.target.interfaceOrientation.rawValue
        #endif
        guard session.rotation.accepts(request: request.generation) else {
            #if DEBUG
            ddWrite("DDLAND stale-error scene=\(session.number) gen=\(request.generation) target=\(target) reason=\(reason)")
            #endif
            return
        }
        guard session.scene?.activationState == .foregroundActive, UIApplication.shared.applicationState == .active else {
            #if DEBUG
            ddWrite("DDLAND deferred-error scene=\(session.number) gen=\(request.generation) target=\(target) reason=\(reason)")
            #endif
            if session.rotation.isRequesting { session.needsGeometryRequest = true }
            return
        }
        guard session.rotation.isRequesting else {
            #if DEBUG
            ddWrite("DDLAND late-error scene=\(session.number) gen=\(request.generation) target=\(target) reason=\(reason)")
            #endif
            return
        }
        let actual = session.scene?.effectiveGeometry.interfaceOrientation.landscapeTarget
        let live = session.liveContext
        let enforcePortrait = shouldEnforcePortrait(in: session)
        let effect = session.updateCoordinator {
            $0.requestFailed(request, actual: actual, at: ProcessInfo.processInfo.systemUptime,
                             enforcePortrait: enforcePortrait, live: live)
        }
        #if DEBUG
        ddWrite("DDLAND request-error scene=\(session.number) gen=\(request.generation) target=\(target) reason=\(reason) effect=\(effect)")
        DYLandscapeTrace.rotation("error", in: session)
        #endif
        apply(effect, in: session, reason: "geometry-error")
    }

    private func shouldEnforcePortrait(in session: DYLandscapeSession) -> Bool {
        #if DEBUG
        if session.manualProbe { return false }
        #endif
        return canRotate(session) && mode != .off
    }

    private func geometryDidChange(_ session: DYLandscapeSession, generation: Int? = nil) {
        if let generation, !session.rotation.accepts(request: generation) { return }
        let scene = session.scene
        let effective = scene?.effectiveGeometry.interfaceOrientation ?? .unknown
        #if DEBUG
        if session.effective != effective {
            session.effective = effective
            DYLandscapeTrace.rotation("effective", in: session)
            DYLandscapeTrace.traceAfterRotation(in: session)
        }
        #endif
        let process = scene?.activationState == .foregroundActive &&
            UIApplication.shared.applicationState == .active && !session.needsGeometryRequest
        let enforcePortrait = shouldEnforcePortrait(in: session)
        let live = session.liveContext
        let effect = session.updateCoordinator {
            $0.observe(effective.landscapeTarget, at: ProcessInfo.processInfo.systemUptime,
                       process: process, enforcePortrait: enforcePortrait, live: live)
        }
        guard process else { return }
        if effect == .none { cancelGeometryCheck(session) }
        apply(effect, in: session, reason: "geometry")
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
            self?.geometryDidChange(session, generation: generation)
        }
    }

    private func cancelGeometryCheck(_ session: DYLandscapeSession) {
        session.geometryCheck?.cancel()
        session.geometryCheck = nil
        session.geometryDeadline = nil
    }

    private func invalidateOrientations(in scene: UIWindowScene) {
        guard let window = registeredSession(for: scene)?.window ?? scene.keyWindow ??
                scene.windows.first(where: { $0.rootViewController != nil }),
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

private extension UIInterfaceOrientation {
    var landscapeTarget: DYLandscapeRotation.Target? {
        switch self {
        case .portrait: .portrait
        case .landscapeLeft: .landscape(.left)
        case .landscapeRight: .landscape(.right)
        default: nil
        }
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

@MainActor @Observable
final class DYLandscapeSession {
    private static let feedThawNotification = Notification.Name("DYLandscapeSession.feedThaw")
    // Deliver after the rotation state has been updated.
    static let feedThawed = NotificationCenter.default.publisher(for: feedThawNotification)
        .receive(on: DispatchQueue.main)

    #if DEBUG
    let number = DYLandscapeTrace.nextNumber()
    fileprivate(set) var effective = UIInterfaceOrientation.unknown
    fileprivate(set) var attitude = DYDeviceAttitude.unknown
    fileprivate(set) var motionSamples = 0
    @ObservationIgnored fileprivate var lastTracedRequestGeneration = -1
    @ObservationIgnored fileprivate var gravityTraceByStage: [String: (decision: String, time: TimeInterval)] = [:]
    var manualBaseline: DYDeviceAttitude?
    fileprivate var manualProbe = false
    #endif
    fileprivate var liveContext = DYLiveLandscapeRegistration()
    fileprivate private(set) var coordinator = DYLiveLandscapeCoordinator()
    fileprivate var presentationCheck: Task<Void, Never>?
    var hasExternalCover: Bool { coordinator.hasExternalCover }
    fileprivate var liveFullscreenOwner: DYLiveLandscapeRegistration.Owner? { coordinator.owner }
    fileprivate var needsGeometryRequest = false

    func displaysLiveFullscreen(token: UUID, roomID: String?) -> Bool {
        coordinator.displaysLiveFullscreen(token: token, roomID: roomID)
    }

    weak var scene: UIWindowScene?
    fileprivate weak var window: UIWindow?
    var hingeClosed: Bool?
    var armed: Bool {
        get { coordinator.armed }
        set { coordinator.armed = newValue }
    }
    var requiresPortraitOnClose = false
    var geometryObservation: NSKeyValueObservation?
    var requestGeneration: Int { rotation.requestGeneration }
    var geometryCheck: Task<Void, Never>?
    var geometryDeadline: TimeInterval?

    var rotation: DYLandscapeRotation { coordinator.rotation }
    var orientation: DYLandscapeSide? { rotation.orientation }
    var freezeWide: Bool { rotation.freezeWide }
    fileprivate(set) var freezeToken = 0

    var eligibility: DYLandscapeEligibility {
        .forDisplay(isDuo: DYDuoMetrics.isDuoHardware, hingeClosed: hingeClosed)
    }

    fileprivate func clearRotation() {
        updateCoordinator { $0.clearRotation() }
    }

    fileprivate func invalidateRotationRequest() {
        updateCoordinator { $0.invalidateRequest() }
    }

    fileprivate func updateCoordinator<Result>(_ update: (inout DYLiveLandscapeCoordinator) -> Result) -> Result {
        let wasFrozen = freezeWide
        var next = coordinator
        let result = update(&next)
        if next != coordinator { coordinator = next }
        if wasFrozen && !freezeWide {
            NotificationCenter.default.post(name: Self.feedThawNotification, object: self)
        }
        return result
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

// SwiftUI can set the request before it calls the presented view's onAppear.
@MainActor private final class DYLandscapeCoverLease {
    private let token = UUID()
    private weak var session: DYLandscapeSession?

    func update(_ covered: Bool, in session: DYLandscapeSession?) {
        if self.session !== session, let previous = self.session {
            DYOrientationController.shared.setCover(token, presented: false, in: previous)
        }
        self.session = session
        if let session { DYOrientationController.shared.setCover(token, presented: covered, in: session) }
    }

    deinit {
        let token = token
        Task { @MainActor [weak session] in
            if let session { DYOrientationController.shared.setCover(token, presented: false, in: session) }
        }
    }
}

private struct DYLandscapeCoverSignal: ViewModifier {
    @Environment(\.dyLandscapeSession) private var session
    @State private var lease = DYLandscapeCoverLease()
    let requested: Bool

    func body(content: Content) -> some View {
        content.onChange(of: requested, initial: true) { _, covered in
            lease.update(covered, in: session)
        }
    }
}

private struct DYLandscapeCoverPresentation<Item: Identifiable, Page: View>: ViewModifier {
    @State private var displayed = false
    @Binding var item: Item?
    let fullScreen: Bool
    let onDismiss: (() -> Void)?
    let page: (Item) -> Page

    func body(content: Content) -> some View {
        let dismissed = {
            displayed = false
            onDismiss?()
        }
        Group {
            if fullScreen {
                content.fullScreenCover(item: $item, onDismiss: dismissed, content: presentedPage)
            } else {
                content.sheet(item: $item, onDismiss: dismissed, content: presentedPage)
            }
        }
        .dyLandscapeCoverSignal(item != nil || displayed)
    }

    private func presentedPage(_ item: Item) -> some View {
        page(item).onAppear { displayed = true }
    }
}

private struct DYLandscapeBooleanCover: Identifiable {
    var id: Bool { true }
}

extension View {
    func dyLandscapeCoverSignal(_ requested: Bool) -> some View {
        modifier(DYLandscapeCoverSignal(requested: requested))
    }

    func dyLandscapeSheet<Item: Identifiable, Page: View>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> Page
    ) -> some View {
        modifier(DYLandscapeCoverPresentation(item: item, fullScreen: false, onDismiss: onDismiss, page: content))
    }

    func dyLandscapeSheet<Page: View>(
        isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Page
    ) -> some View {
        dyLandscapeSheet(item: landscapeCoverItem(isPresented), onDismiss: onDismiss) { _ in content() }
    }

    func dyLandscapeFullScreenCover<Item: Identifiable, Page: View>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> Page
    ) -> some View {
        modifier(DYLandscapeCoverPresentation(item: item, fullScreen: true, onDismiss: onDismiss, page: content))
    }

    func dyLandscapeFullScreenCover<Page: View>(
        isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Page
    ) -> some View {
        dyLandscapeFullScreenCover(item: landscapeCoverItem(isPresented), onDismiss: onDismiss) { _ in content() }
    }

    private func landscapeCoverItem(_ visible: Binding<Bool>) -> Binding<DYLandscapeBooleanCover?> {
        Binding(get: { visible.wrappedValue ? DYLandscapeBooleanCover() : nil },
                set: { visible.wrappedValue = $0 != nil })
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
                guard let self, let session, let window else { return }
                DYOrientationController.shared.bind(session, to: window)
            }
        }
    }
}

#if DEBUG
@MainActor
enum DYLandscapeTrace {
    static let rotationNotification = Notification.Name("DDLAND.rotation")
    static let rotationEvents = NotificationCenter.default.publisher(for: rotationNotification)
    private static var counter = 0
    private static let objects = NSMapTable<AnyObject, NSNumber>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )

    static var isEnabled: Bool { DYOrientationController.shared.enabled && DYOrientationController.shared.debugMode == .experiment }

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

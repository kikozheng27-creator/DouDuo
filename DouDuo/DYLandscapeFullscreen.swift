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
        return Self.uiMask(isPad: idiom == .pad, mode: idiom == .phone ? maskMode(in: session) : .off,
                           eligibility: eligibility, orientation: session?.orientation)
    }

    private func maskMode(in session: DYLandscapeSession?) -> DYLandscapeMode {
        if mode == .off, session?.shortPagingOwner != nil, session?.rotation.target == .portrait { return .portraitLock }
        return mode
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
                    guard let self else { return }
                    for session in self.registeredSessions { self.shortPresentationBecameInactive(in: session) }
                    self.stopMotion(reason: "inactive")
                }
            })
        }
        observers.append(center.addObserver(forName: UIScene.willDeactivateNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let scene = note.object as? UIWindowScene else { return }
                if let session = self.registeredSession(for: scene) { self.shortPresentationBecameInactive(in: session) }
                if self.motionSubscriber?.scene === scene { self.stopMotion(reason: "inactive") }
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

    fileprivate func canRotate(_ session: DYLandscapeSession) -> Bool {
        session.scene?.traitCollection.userInterfaceIdiom == .phone && session.eligibility.allowsLandscape
    }

    private func refreshShortEntryAvailability(in session: DYLandscapeSession) {
        session.allowsShortEntry = mode == .experiment && canRotate(session)
    }

    func bind(_ session: DYLandscapeSession, to window: UIWindow?) {
        guard let window, let scene = window.windowScene, scene.activationState != .unattached else {
            unbind(session)
            refreshForeground()
            return
        }
        if session.scene === scene {
            session.window = window
            refreshShortEntryAvailability(in: session)
            refreshForeground()
            return
        }
        // A hinge callback can arrive before the first window attaches.
        if session.geometryObservation != nil { unbind(session) }
        session.scene = scene
        session.window = window
        sessions.setObject(session, forKey: scene)
        refreshShortEntryAvailability(in: session)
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
        session.sceneIdentity = UUID()
        session.scene = nil
        session.window = nil
        session.geometryObservation = nil
        session.windowSafeFrame = nil
        refreshShortEntryAvailability(in: session)
        session.resetShortChrome()
        #if DEBUG
        session.shortFrameProbe?.finish(reason: "unbind")
        #endif
        session.presentationCheck?.cancel()
        session.presentationCheck = nil
        session.abandonShortCommentSends()
        session.cancelPresentationDismissalCheck()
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
            refreshShortEntryAvailability(in: session)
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
        let hadCoverTokens = session.coordinator.hasCoverTokens
        let effect = session.updateCoordinator { $0.setCover(token, presented: presented) }
        let tokensChanged = hadCoverTokens != session.coordinator.hasCoverTokens
        guard wasCovered != session.hasExternalCover || tokensChanged || effect != .none else { return }
        apply(effect, in: session, reason: "cover")
        if tokensChanged {
            if presented { session.cancelPresentationDismissalCheck() }
            else { checkPresentationDismissal(in: session) }
        }
        refreshForeground()
    }

    func register(_ snapshot: DYLandscapeRegistration.Snapshot, token: UUID, in session: DYLandscapeSession) {
        if session.registration.register(snapshot, token: token) { reconcileContext(session) }
    }

    func update(_ snapshot: DYLandscapeRegistration.Snapshot, replacing owner: DYLandscapeRegistration.Owner,
                in session: DYLandscapeSession) {
        if session.registration.update(snapshot, replacing: owner) { reconcileContext(session) }
    }

    func clear(_ owner: DYLandscapeRegistration.Owner, in session: DYLandscapeSession) {
        if session.registration.clear(owner) { reconcileContext(session) }
    }

    func pressBack(_ owner: DYLandscapeRegistration.Owner, in session: DYLandscapeSession) {
        #if DEBUG
        let tracesShortExit = owner.kind == .shortVideo && session.displaysFullscreen(owner) &&
            session.shortDrawer(for: owner) == nil
        if tracesShortExit {
            DYLandscapeTrace.startShortRotation(entering: false, in: session)
        }
        #endif
        let effect = session.updateCoordinator { $0.pressBack(owner) }
        #if DEBUG
        if tracesShortExit, effect == .none { session.shortFrameProbe?.finish(reason: "denied") }
        #endif
        apply(effect, in: session, reason: "back")
        refreshForeground()
    }

    private func reconcileContext(_ session: DYLandscapeSession) {
        let registration = session.registration
        let effect = session.updateCoordinator { $0.contextChanged(registration) }
        apply(effect, in: session, reason: "context")
        refreshForeground()
    }

    func enterShort(_ owner: DYLandscapeRegistration.Owner, in session: DYLandscapeSession,
                    onAccepted: () -> Void) {
        #if DEBUG
        var accepted = false
        defer {
            if !accepted { session.shortFrameProbe?.finishEntry(reason: "denied") }
        }
        #endif
        guard canRotate(session), session.actualPortrait,
              let scene = session.scene, registeredSession(for: scene) === session else { return }
        let registration = session.registration
        let foreground = scene.activationState == .foregroundActive && UIApplication.shared.applicationState == .active
        let presented = presentedController(in: session) != nil || DDPlayback.shared.coverHold
        let effect = session.updateCoordinator {
            $0.enterShort(owner, mode: mode, eligibility: session.eligibility, registration: registration,
                          foreground: foreground, presented: presented)
        }
        guard effect != .none else { return }
        #if DEBUG
        accepted = true
        #endif
        onAccepted()
        apply(effect, in: session, reason: "short-button")
        refreshForeground()
    }

    func exitShort(_ owner: DYLandscapeRegistration.Owner, in session: DYLandscapeSession) {
        let effect = session.updateCoordinator { $0.exitShort(owner) }
        apply(effect, in: session, reason: "short-feed-change")
        refreshForeground()
    }

    func exitShortForPresentation(_ owner: DYLandscapeRegistration.Owner, in session: DYLandscapeSession,
                                  from drawer: DYShortLandscapeDrawer?,
                                  onAccepted: (DYShortLandscapePresentationIntent) -> Void) {
        guard session.isPresenterIdle, session.registration.canEnterShort(owner) else { return }
        let identity = session.sceneIdentity
        let effect = session.updateCoordinator { $0.beginShortPresentation(owner, scene: identity, from: drawer) }
        guard effect != .none, let exit = session.shortPresentationExit else { return }
        onAccepted(exit.intent)
        apply(effect, in: session, reason: "short-presentation")
        refreshForeground()
    }

    func hingeChanged(closed: Bool, observed: Bool, in session: DYLandscapeSession) {
        let previous = session.hingeClosed
        let next = observed ? closed : nil
        guard DYDuoMetrics.isDuoHardware, previous != next else { return }
        session.hingeClosed = next
        refreshShortEntryAvailability(in: session)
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

    fileprivate func presentedController(in session: DYLandscapeSession) -> UIViewController? {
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
            (session.shortPagingOwner == nil || session.shortChromeOwner == session.shortPagingOwner) &&
            session.coordinator.shouldSample(mode: mode, registration: session.registration,
                                             presented: presentedController(in: session) != nil)
    }

    private func reconcilePresentedCover(in session: DYLandscapeSession) {
        let presented = presentedController(in: session)
        guard presented != nil || session.coordinator.hasPresentedController else { return }
        DYLandscapeCoordinator.reconcilePresentedCover(
            presentationChain(startingAt: presented), liveDialog: session.registration.liveDialog,
            update: session.updateCoordinator,
            apply: { effect in self.apply(effect, in: session, reason: "presented-cover") }
        )

        // Unwrapped UIKit presentations have no SwiftUI dismissal signal.
        guard presented != nil, session.presentationCheck == nil, mode == .experiment,
              session.needsPresentationPolling else { return }
        session.presentationCheck = Task { @MainActor [weak self, weak session] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, let session else { return }
            session.presentationCheck = nil
            self.refreshForeground()
        }
    }

    fileprivate func coverPresentationDidDismiss(in session: DYLandscapeSession) {
        guard !session.coordinator.hasCoverTokens else { return }
        checkPresentationDismissal(in: session)
        refreshForeground()
    }

    private func checkPresentationDismissal(in session: DYLandscapeSession) {
        session.cancelPresentationDismissalCheck()
        // Reconcile this scene even when it isn't the one chosen by refreshForeground().
        reconcilePresentedCover(in: session)
        guard session.scene != nil, presentedController(in: session) != nil else { return }
        let generation = session.presentationDismissalGeneration
        session.presentationDismissalCheck = Task { @MainActor [weak self, weak session] in
            // The last real cover ended, but UIKit may still be animating the dismissal.
            // Bound the follow-up to six seconds if an unrelated presenter remains.
            for _ in 0..<120 {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, let session, session.presentationDismissalGeneration == generation else { return }
                self.reconcilePresentedCover(in: session)
                if self.presentedController(in: session) == nil {
                    session.presentationDismissalCheck = nil
                    self.refreshForeground()
                    return
                }
            }
            guard let session, session.presentationDismissalGeneration == generation else { return }
            session.presentationDismissalCheck = nil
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
        let registration = session.registration
        let effect = session.updateCoordinator {
            $0.sample(attitude, mode: mode, eligibility: eligibility, registration: registration, presented: presented)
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
                                      effect: DYLandscapeCoordinator.Effect = .none, stage: String = "sample") {
        let state = session.coordinator
        let rotation = state.rotation
        let target = rotation.target?.interfaceOrientation.rawValue ?? 0
        let effective = session.scene?.effectiveGeometry.interfaceOrientation.rawValue ?? 0
        let canEnter = session.registration.entryOwner != nil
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
        session.resetShortChrome()
        #if DEBUG
        session.shortFrameProbe?.finish(reason: "reset")
        #endif
        session.clearRotation()
        if let scene = session.scene { invalidateOrientations(in: scene) }
        if motionSubscriber === session, !shouldSample(session) { stopMotion(reason: "rotation-reset") }
    }

    private func request(_ side: DYLandscapeSide?, in session: DYLandscapeSession, reason: String) {
        guard canRotate(session) else { return }
        let request = session.updateCoordinator { $0.begin(side) }
        issue(request, in: session, reason: reason)
    }

    private func apply(_ effect: DYLandscapeCoordinator.Effect, in session: DYLandscapeSession, reason: String) {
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
            if mode == .off || session.shortEntryResolution?.outcome == .denied, let scene = session.scene {
                invalidateOrientations(in: scene)
            }
            #if DEBUG
            DYLandscapeTrace.rotation("portrait-settled", in: session)
            #endif
        }
    }

    private func issue(_ request: DYLandscapeCoordinator.Request, in session: DYLandscapeSession, reason: String) {
        guard let scene = session.scene, canRotate(session) else {
            resetRotation(session)
            return
        }
        cancelGeometryCheck(session)
        session.freezeToken += 1
        let mask = Self.uiMask(isPad: false, mode: maskMode(in: session), eligibility: session.eligibility, orientation: session.orientation)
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
        #if DEBUG
        DYLandscapeTrace.shortRotationRequest(request, in: session)
        #endif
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

    private func requestFailed(_ session: DYLandscapeSession, request: DYLandscapeCoordinator.Request, reason: String) {
        #if DEBUG
        let target = request.target.interfaceOrientation.rawValue
        #endif
        guard session.rotation.accepts(request: request.generation) else {
            #if DEBUG
            ddWrite("DDLAND stale-error scene=\(session.number) gen=\(request.generation) target=\(target) reason=\(reason)")
            #endif
            return
        }
        #if DEBUG
        if session.rotation.isRequesting { session.shortFrameProbe?.failure(generation: request.generation) }
        #endif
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
        let registration = session.registration
        let enforcePortrait = shouldEnforcePortrait(in: session)
        let wasShort = session.shortPagingOwner != nil
        let effect = session.updateCoordinator {
            $0.requestFailed(request, actual: actual, at: ProcessInfo.processInfo.systemUptime,
                             enforcePortrait: enforcePortrait, registration: registration)
        }
        #if DEBUG
        ddWrite("DDLAND request-error scene=\(session.number) gen=\(request.generation) target=\(target) reason=\(reason) effect=\(effect)")
        DYLandscapeTrace.rotation("error", in: session)
        #endif
        apply(effect, in: session, reason: "geometry-error")
        reconcileShortChrome(in: session)
        if wasShort { stopMotionAfterShortExit(in: session) }
    }

    private func stopMotionAfterShortExit(in session: DYLandscapeSession) {
        if motionSubscriber === session, session.shortPagingOwner == nil, !shouldSample(session) {
            stopMotion(reason: "short-exit")
        }
    }

    private func shouldEnforcePortrait(in session: DYLandscapeSession) -> Bool {
        #if DEBUG
        if session.manualProbe { return false }
        #endif
        return canRotate(session) && (mode != .off || session.shortPagingOwner != nil)
    }

    private func geometryDidChange(_ session: DYLandscapeSession, generation: Int? = nil) {
        if let generation, !session.rotation.accepts(request: generation) { return }
        let scene = session.scene
        session.syncWindowSafeFrame()
        let effective = scene?.effectiveGeometry.interfaceOrientation ?? .unknown
        #if DEBUG
        DYLandscapeTrace.shortRotationEffective(effective, in: session)
        if session.effective != effective {
            session.effective = effective
            DYLandscapeTrace.rotation("effective", in: session)
            DYLandscapeTrace.traceAfterRotation(in: session)
        }
        #endif
        let process = scene?.activationState == .foregroundActive &&
            UIApplication.shared.applicationState == .active && !session.needsGeometryRequest
        let enforcePortrait = shouldEnforcePortrait(in: session)
        let registration = session.registration
        let wasShort = session.shortPagingOwner != nil
        let effect = session.updateCoordinator {
            $0.observe(effective.landscapeTarget, at: ProcessInfo.processInfo.systemUptime,
                       process: process, enforcePortrait: enforcePortrait, registration: registration)
        }
        guard process else {
            reconcileShortChrome(in: session)
            return
        }
        if effect == .none { cancelGeometryCheck(session) }
        apply(effect, in: session, reason: "geometry")
        reconcileShortChrome(in: session)
        if wasShort { stopMotionAfterShortExit(in: session) }
    }

    private func shortPresentationBecameInactive(in session: DYLandscapeSession) {
        session.cancelShortChromeUpdate()
        #if DEBUG
        session.shortFrameProbe?.finish(reason: "inactive")
        #endif
    }

    private func shortChromeIsActive(in session: DYLandscapeSession) -> Bool {
        session.scene?.activationState == .foregroundActive &&
            UIApplication.shared.applicationState == .active && !session.needsGeometryRequest
    }

    private func desiredShortChrome(in session: DYLandscapeSession) -> DYLandscapeRegistration.Owner? {
        guard let owner = session.shortPagingOwner,
              session.scene?.effectiveGeometry.interfaceOrientation.isLandscape == true,
              session.displaysFullscreen(owner) else { return nil }
        // Keep mounted chrome during the return animation, but never mount it while exiting.
        guard session.orientation != nil || session.shortChromeOwner == owner else { return nil }
        return owner
    }

    private func reconcileShortChrome(in session: DYLandscapeSession) {
        let target = desiredShortChrome(in: session)
        guard shortChromeIsActive(in: session) else {
            session.cancelShortChromeUpdate()
            if target == nil { session.shortChromeOwner = nil }
            return
        }
        guard session.shortChromeOwner != target else {
            session.cancelShortChromeUpdate()
            return
        }
        let generation = session.requestGeneration
        if session.shortChromeUpdate?.owner == target,
           session.shortChromeUpdate?.generation == generation { return }
        session.cancelShortChromeUpdate()
        let update = DYLandscapeSession.ShortChromeUpdate(owner: target, generation: generation)
        session.shortChromeUpdate = update

        // Effective geometry can change while UIKit is still animating the resized feed.
        DispatchQueue.main.async { [weak self, weak session] in
            guard let self, let session, session.shortChromeUpdate == update else { return }
            let finish: @MainActor () -> Void = { [weak self, weak session] in
                guard let self, let session else { return }
                self.completeShortChrome(update, in: session)
            }
            let transition = session.window?.rootViewController?.transitionCoordinator
            if transition?.animate(alongsideTransition: nil, completion: { _ in finish() }) == true { return }
            // UIKit does not expose a coordinator for every window resize.
            session.shortChromeFallback = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                finish()
            }
        }
    }

    private func completeShortChrome(_ update: DYLandscapeSession.ShortChromeUpdate, in session: DYLandscapeSession) {
        guard session.shortChromeUpdate == update else { return }
        session.cancelShortChromeUpdate()
        guard session.requestGeneration == update.generation, shortChromeIsActive(in: session),
              desiredShortChrome(in: session) == update.owner else {
            reconcileShortChrome(in: session)
            return
        }
        session.shortChromeOwner = update.owner
        if update.owner != nil { refreshForeground() }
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
    private static let shortExitNotification = Notification.Name("DYLandscapeSession.shortExit")
    static let shortExitRequested = NotificationCenter.default.publisher(for: shortExitNotification)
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
    @ObservationIgnored fileprivate var shortFrameProbe: DYShortRotationFrameProbe?
    @ObservationIgnored fileprivate var gravityTraceByStage: [String: (decision: String, time: TimeInterval)] = [:]
    var manualBaseline: DYDeviceAttitude?
    fileprivate var manualProbe = false
    #endif
    fileprivate var registration = DYLandscapeRegistration()
    fileprivate private(set) var coordinator = DYLandscapeCoordinator()
    fileprivate var presentationCheck: Task<Void, Never>?
    @ObservationIgnored fileprivate var presentationDismissalCheck: Task<Void, Never>?
    @ObservationIgnored fileprivate var presentationDismissalGeneration = 0
    var hasExternalCover: Bool { coordinator.hasExternalCover }
    fileprivate var needsGeometryRequest = false

    fileprivate func cancelPresentationDismissalCheck() {
        presentationDismissalGeneration += 1
        presentationDismissalCheck?.cancel()
        presentationDismissalCheck = nil
    }

    fileprivate(set) var sceneIdentity = UUID()
    fileprivate(set) var allowsShortEntry = false
    fileprivate(set) var shortChromeOwner: DYLandscapeRegistration.Owner?
    struct ShortChromeUpdate: Equatable {
        let owner: DYLandscapeRegistration.Owner?
        let generation: Int
        private let token = UUID()
    }

    @ObservationIgnored fileprivate var shortChromeUpdate: ShortChromeUpdate?
    @ObservationIgnored fileprivate var shortChromeFallback: Task<Void, Never>?

    fileprivate func cancelShortChromeUpdate() {
        shortChromeFallback?.cancel()
        shortChromeFallback = nil
        shortChromeUpdate = nil
    }

    fileprivate func resetShortChrome() {
        cancelShortChromeUpdate()
        shortChromeOwner = nil
    }

    var fullscreenOwner: DYLandscapeRegistration.Owner? { coordinator.owner }
    fileprivate(set) var windowSafeFrame: CGRect?

    fileprivate func syncWindowSafeFrame() {
        let next = window?.safeAreaLayoutGuide.layoutFrame
        if windowSafeFrame != next { windowSafeFrame = next }
    }

    var actualPortrait: Bool { coordinator.effective == .portrait }
    var shortPagingOwner: DYLandscapeRegistration.Owner? { coordinator.shortPagingOwner }
    var shortEntryGeneration: Int { coordinator.shortEntryGeneration }
    var shortEntryResolution: DYLandscapeCoordinator.ShortEntryResolution? { coordinator.shortEntryResolution }
    var shortPresentationExit: DYLandscapeCoordinator.ShortPresentationExit? { coordinator.shortPresentationExit }
    @ObservationIgnored private var shortShareExpiry: Task<Void, Never>?
    @ObservationIgnored private var shortShareDeadline: ContinuousClock.Instant?

    var needsPresentationPolling: Bool {
        coordinator.owner?.kind == .live || coordinator.tracksShortPresentationCover ||
            shortPresentationExit != nil || registration.hasEnteredRoom
    }

    func scheduleShortShareExpiry(_ intent: DYShortLandscapePresentationIntent, timeout: Duration = .seconds(6)) {
        shortShareExpiry?.cancel()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        shortShareDeadline = deadline
        shortShareExpiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, shortPresentationExit?.intent == intent else { return }
            clearShortPresentation(intent)
        }
    }

    private struct ShortCommentSend {
        let generation: UUID
        let timeout: Task<Void, Never>
        let onAbandoned: () -> Void
    }
    private var shortCommentSends: [DYLandscapeRegistration.Owner: ShortCommentSend] = [:]

    func isShortCommentSending(for owner: DYLandscapeRegistration.Owner) -> Bool {
        shortCommentSends[owner] != nil
    }

    func beginShortCommentSend(from drawer: DYShortLandscapeDrawer, timeout: Duration = .seconds(30),
                               onAbandoned: @escaping () -> Void) -> UUID? {
        let owner = drawer.owner
        guard coordinator.shortDrawer == drawer, shortCommentSends[owner] == nil else { return nil }
        let generation = UUID()
        let expiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.endShortCommentSend(for: owner, generation: generation, abandoned: true)
        }
        shortCommentSends[owner] = .init(generation: generation, timeout: expiry, onAbandoned: onAbandoned)
        return generation
    }

    func isCurrentShortCommentSend(for owner: DYLandscapeRegistration.Owner, generation: UUID) -> Bool {
        shortCommentSends[owner]?.generation == generation
    }

    func endShortCommentSend(for owner: DYLandscapeRegistration.Owner, generation: UUID, abandoned: Bool = false) {
        guard let send = shortCommentSends[owner], send.generation == generation else { return }
        shortCommentSends[owner] = nil
        send.timeout.cancel()
        if abandoned { send.onAbandoned() }
    }

    func abandonShortCommentSend(for owner: DYLandscapeRegistration.Owner) {
        guard let generation = shortCommentSends[owner]?.generation else { return }
        endShortCommentSend(for: owner, generation: generation, abandoned: true)
    }

    func abandonShortCommentSends() {
        for owner in Array(shortCommentSends.keys) { abandonShortCommentSend(for: owner) }
    }

    func shortDrawer(for owner: DYLandscapeRegistration.Owner) -> DYShortLandscapeDrawer? {
        coordinator.shortDrawer.flatMap { $0.owner == owner ? $0 : nil }
    }

    func openShortDrawer(for owner: DYLandscapeRegistration.Owner) {
        guard shortChromeOwner == owner, rotation.target != .portrait,
              registration.canEnterShort(owner), isPresenterIdle else { return }
        updateCoordinator { $0.openShortDrawer(for: owner) }
    }

    func closeShortDrawer(_ drawer: DYShortLandscapeDrawer) {
        guard coordinator.shortDrawer == drawer else { return }
        updateCoordinator { _ = $0.closeShortDrawer(for: drawer.owner) }
    }

    func shortCapsule(for owner: DYLandscapeRegistration.Owner, hasInput: Bool) -> DYShortLandscapeCapsuleDecision {
        .init(context: registration.shortContext(for: owner), allowsEntry: allowsShortEntry,
              actualPortrait: actualPortrait, rotating: freezeWide || shortChromeOwner == owner,
              sceneCovered: coordinator.isCovered, hasInput: hasInput)
    }

    var isPresenterIdle: Bool {
        !coordinator.isCovered && window?.rootViewController?.presentedViewController == nil &&
            !DDPlayback.shared.coverHold
    }

    var isForegroundPortrait: Bool {
        scene?.effectiveGeometry.interfaceOrientation == .portrait &&
            scene?.activationState == .foregroundActive && UIApplication.shared.applicationState == .active
    }

    func displaysFullscreen(_ owner: DYLandscapeRegistration.Owner) -> Bool {
        coordinator.displaysFullscreen(owner)
    }

    func isShortPagingLocked(for token: UUID?) -> Bool {
        guard let token else { return false }
        return shortPagingOwner?.token == token
    }

    func presentationStatus(_ intent: DYShortLandscapePresentationIntent,
                     currentOwner: DYLandscapeRegistration.Owner?) -> DYShortLandscapePresentationIntent.Status {
        if !intent.fromDrawer, let shortShareDeadline, ContinuousClock.now >= shortShareDeadline { return .invalid }
        return intent.status(scene: sceneIdentity, currentOwner: currentOwner, exit: shortPresentationExit,
                             actualPortrait: isForegroundPortrait,
                             presenterIdle: isPresenterIdle)
    }

    func clearShortPresentation(_ intent: DYShortLandscapePresentationIntent) {
        updateCoordinator { $0.clearShortPresentation(intent) }
    }

    @ObservationIgnored private var shortUnlockWaiters: [UUID: AsyncStream<DYLandscapeCoordinator.ShortExitOutcome>.Continuation] = [:]

    func waitForShortPagingUnlock(owner: DYLandscapeRegistration.Owner,
                                  generation: Int) async -> DYLandscapeCoordinator.ShortExitOutcome {
        guard generation == shortEntryGeneration, !Task.isCancelled else { return .failed }
        if let outcome = coordinator.shortExitOutcome { return outcome }
        guard shortPagingOwner == owner else { return .failed }
        let id = UUID()
        let (updates, continuation) = AsyncStream<DYLandscapeCoordinator.ShortExitOutcome>.makeStream()
        shortUnlockWaiters[id] = continuation
        defer { shortUnlockWaiters[id] = nil }
        for await outcome in updates { return outcome }
        return .failed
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

    fileprivate func updateCoordinator<Result>(_ update: (inout DYLandscapeCoordinator) -> Result) -> Result {
        let wasFrozen = freezeWide
        let previousShortOwner = shortPagingOwner
        let previousIntent = shortPresentationExit?.intent
        let previousTarget = rotation.target
        let previousDrawer = coordinator.shortDrawer
        var next = coordinator
        let result = update(&next)
        if next != coordinator { coordinator = next }
        if previousIntent != shortPresentationExit?.intent {
            shortShareExpiry?.cancel()
            shortShareExpiry = nil
            shortShareDeadline = nil
            if let intent = shortPresentationExit?.intent, !intent.fromDrawer {
                scheduleShortShareExpiry(intent)
            }
            if !needsPresentationPolling {
                presentationCheck?.cancel()
                presentationCheck = nil
            }
        }
        let rotatesAwayFromDrawer = previousDrawer != nil && next.shortDrawer == nil && previousTarget != rotation.target
        if let previousShortOwner, previousTarget != .portrait,
           rotation.target == .portrait || previousShortOwner != shortPagingOwner || rotatesAwayFromDrawer {
            cancelShortChromeUpdate()
            // Drop the drawer placement and zoom before UIKit rotates the window.
            #if DEBUG
            if rotation.target == .portrait || previousShortOwner != shortPagingOwner {
                shortFrameProbe?.finishEntry(reason: "exit")
            }
            #endif
            NotificationCenter.default.post(name: Self.shortExitNotification, object: self,
                                            userInfo: ["owner": previousShortOwner])
        }
        if let outcome = next.shortExitOutcome, !shortUnlockWaiters.isEmpty {
            for waiter in shortUnlockWaiters.values {
                waiter.yield(outcome)
                waiter.finish()
            }
            shortUnlockWaiters.removeAll()
        }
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
    @Environment(\.dyLandscapeSession) private var session
    @State private var lease = DYLandscapeCoverLease()
    @State private var displayed = false
    @Binding var item: Item?
    let fullScreen: Bool
    let onDismiss: (() -> Void)?
    let page: (Item) -> Page

    func body(content: Content) -> some View {
        let dismissed = {
            displayed = false
            lease.update(item != nil, in: session)
            onDismiss?()
            if let session { DYOrientationController.shared.coverPresentationDidDismiss(in: session) }
        }
        Group {
            if fullScreen {
                content.fullScreenCover(item: $item, onDismiss: dismissed, content: presentedPage)
            } else {
                content.sheet(item: $item, onDismiss: dismissed, content: presentedPage)
            }
        }
        .onChange(of: item != nil || displayed, initial: true) { _, covered in
            lease.update(covered, in: session)
        }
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
                session.syncWindowSafeFrame()
            }
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            DispatchQueue.main.async { [weak self] in self?.session?.syncWindowSafeFrame() }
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

    static func startShortRotation(entering: Bool, in session: DYLandscapeSession) {
        guard isEnabled else { return }
        session.shortFrameProbe?.finish(reason: "superseded")
        session.shortFrameProbe = DYShortRotationFrameProbe(scene: session.number, entering: entering)
    }

    static func shortRotationRequest(_ request: DYLandscapeCoordinator.Request, in session: DYLandscapeSession) {
        session.shortFrameProbe?.request(request)
    }

    static func shortRotationEffective(_ orientation: UIInterfaceOrientation, in session: DYLandscapeSession) {
        session.shortFrameProbe?.effective(orientation)
    }

    static func shortOverlayChanged(visible: Bool, in session: DYLandscapeSession?) {
        session?.shortFrameProbe?.overlay(visible: visible)
    }

    struct ShortCapsuleSnapshot: Equatable {
        let decision: DYShortLandscapeCapsuleDecision
        let presentationsCovered: Bool
        let tokenCovered: Bool
        let coverHold: Bool
        let uikitPresented: Bool

        @MainActor init(_ decision: DYShortLandscapeCapsuleDecision, in session: DYLandscapeSession) {
            self.decision = decision
            presentationsCovered = session.coordinator.hasPresentedController
            tokenCovered = session.coordinator.hasCoverTokens
            coverHold = DDPlayback.shared.coverHold
            uikitPresented = DYOrientationController.shared.presentedController(in: session) != nil
        }
    }

    static func shortCapsuleChanged(_ snapshot: ShortCapsuleSnapshot, in session: DYLandscapeSession) {
        let decision = snapshot.decision
        let context = decision.context
        let controller = DYOrientationController.shared
        ddWrite("DDLAND short-capsule scene=\(session.number) offered=\(decision.offered) "
                + "setting=\(controller.enabled) experiment=\(controller.debugMode == .experiment) eligible=\(controller.canRotate(session)) "
                + "allowsEntry=\(decision.allowsEntry) portrait=\(decision.actualPortrait) rotating=\(decision.rotating) "
                + "current=\(context != nil) active=\(context?.active == true) interactive=\(context?.interactive == true) "
                + "hostCovered=\(context?.covered == true) sceneCovered=\(decision.sceneCovered) "
                + "presentationsCovered=\(snapshot.presentationsCovered) tokenCovered=\(snapshot.tokenCovered) "
                + "coverHold=\(snapshot.coverHold) uikitPresented=\(snapshot.uikitPresented) "
                + "clean=\(context?.cleanScreen == true) comments=\(context?.commentsOpen == true) input=\(decision.hasInput) "
                + "landscapeVideo=\(context?.isLandscape == true) images=\(context?.hasImages == true) live=\(context?.isLive == true)")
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
        if session.shortFrameProbe?.isMeasuring != true {
            DYPagingSpeedHost.traceRotation(phase, in: session)
        }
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

@MainActor
private final class DYShortRotationFrameProbe {
    private let scene: Int
    private let entering: Bool
    private let tapped = CACurrentMediaTime()
    private var requested: CFTimeInterval?
    private var effectiveAt: CFTimeInterval?
    private var overlayAt: CFTimeInterval?
    private var generation: Int?
    private var lastFrame: CFTimeInterval
    private var maxGap: CFTimeInterval = 0
    private var over33ms = 0
    private var link: CADisplayLink?

    var isMeasuring: Bool { link != nil }

    @MainActor
    private final class DisplayTarget: NSObject {
        weak var probe: DYShortRotationFrameProbe?

        @objc func tick(_ link: CADisplayLink) {
            guard let probe else { link.invalidate(); return }
            probe.frame()
        }
    }

    init(scene: Int, entering: Bool) {
        self.scene = scene
        self.entering = entering
        lastFrame = tapped
        let target = DisplayTarget()
        target.probe = self
        let link = CADisplayLink(target: target, selector: #selector(DisplayTarget.tick(_:)))
        self.link = link
        link.add(to: .main, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(15)) { [weak self] in
            self?.finish(reason: "timeout")
        }
    }

    private func frame() {
        let now = CACurrentMediaTime()
        let gap = now - lastFrame
        lastFrame = now
        maxGap = max(maxGap, gap)
        if gap > 0.033 { over33ms += 1 }
    }

    func request(_ request: DYLandscapeCoordinator.Request) {
        guard isMeasuring, requested == nil, request.target.isLandscape == entering else { return }
        requested = CACurrentMediaTime()
        generation = request.generation
    }

    func effective(_ orientation: UIInterfaceOrientation) {
        guard isMeasuring, requested != nil, effectiveAt == nil,
              entering ? orientation.isLandscape : orientation == .portrait else { return }
        effectiveAt = CACurrentMediaTime()
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            self?.finish(reason: "settled")
        }
    }

    func overlay(visible: Bool) {
        guard isMeasuring, visible == entering, overlayAt == nil else { return }
        overlayAt = CACurrentMediaTime()
    }

    func failure(generation: Int) {
        if self.generation == generation { finish(reason: "request-failed") }
    }

    func finishEntry(reason: String) {
        if entering { finish(reason: reason) }
    }

    func finish(reason: String) {
        guard let link else { return }
        frame()
        link.invalidate()
        self.link = nil
        func timestamp(_ value: CFTimeInterval?) -> String {
            value.map { String(format: "%.4f", $0) } ?? "-"
        }
        let direction = entering ? "enter" : "back"
        let overlayEvent = entering ? "overlayShown" : "overlayHidden"
        let maxGapMs = String(format: "%.2f", maxGap * 1_000)
        ddWrite("DDLAND short-frames scene=\(scene) direction=\(direction) gen=\(generation.map(String.init) ?? "-") "
                + "tap=\(timestamp(tapped)) request=\(timestamp(requested)) effective=\(timestamp(effectiveAt)) "
                + "\(overlayEvent)=\(timestamp(overlayAt)) maxGapMs=\(maxGapMs) over33ms=\(over33ms) reason=\(reason)")
    }
}

#endif

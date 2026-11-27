import Foundation

enum DYDeviceAttitude: String {
    case portrait, landscapeLeft, landscapeRight, flat, unknown

    var interfaceSide: DYLandscapeSide? {
        switch self {
        case .landscapeLeft: .right
        case .landscapeRight: .left
        default: nil
        }
    }
}

enum DYLandscapeSide: String {
    case left, right
}

enum DYLandscapeMode: String, CaseIterable {
    case off, portraitLock, experiment
}

enum DYLandscapeEligibility: String {
    case outerConfirmed, notDuo, innerOrUnknownDuo

    var allowsLandscape: Bool { self != .innerOrUnknownDuo }

    static func forDisplay(isDuo: Bool, hingeClosed: Bool?) -> Self {
        if !isDuo { return .notDuo }
        return hingeClosed == true ? .outerConfirmed : .innerOrUnknownDuo
    }
}

struct DYGravityClassifier {
    private static let debounce: TimeInterval = 0.4
    private static let longestSampleGap: TimeInterval = 0.35
    private static let enterAngle = 35.0 * Double.pi / 180
    private static let leaveAngle = 25.0 * Double.pi / 180

    private var stable = DYDeviceAttitude.unknown
    private var candidate = DYDeviceAttitude.unknown
    private var candidateSince: TimeInterval = 0
    private var lastTimestamp: TimeInterval?

    mutating func sample(x: Double, y: Double, z: Double, timestamp: TimeInterval) -> DYDeviceAttitude {
        guard timestamp.isFinite else { return .unknown }
        if let lastTimestamp {
            guard timestamp > lastTimestamp else { return .unknown }
            if timestamp - lastTimestamp > Self.longestSampleGap { self = Self() }
        }
        lastTimestamp = timestamp
        let next = classify(x: x, y: y, z: z)
        if next != candidate {
            candidate = next
            candidateSince = timestamp
        }
        // During a transition, never act on the old stable attitude.
        guard timestamp - candidateSince >= Self.debounce else { return .unknown }
        stable = candidate
        return stable
    }

    #if DEBUG
    // Report the current pose when a sample cannot enter the decision path.
    func instantaneousAttitude(x: Double, y: Double, z: Double) -> DYDeviceAttitude {
        classify(x: x, y: y, z: z)
    }
    #endif

    private func classify(x: Double, y: Double, z: Double) -> DYDeviceAttitude {
        guard x.isFinite, y.isFinite, z.isFinite else { return .unknown }
        if abs(z) > 0.8 { return .flat }
        guard hypot(x, y) >= 0.5 else { return .unknown }

        // Core Motion's +x points toward the phone's right edge in portrait and +y toward the top.
        // With the camera on the left (device landscapeLeft), the original left edge faces down,
        // so gravity is -x. UIKit names the corresponding interface rotation landscapeRight.
        let side: DYDeviceAttitude = x < 0 ? .landscapeLeft : .landscapeRight
        let threshold = stable == side ? Self.leaveAngle : Self.enterAngle
        if atan2(abs(x), abs(y)) >= threshold { return side }
        return y < 0 ? .portrait : .unknown
    }
}

enum DYLandscapePolicy {
    enum Action: Equatable {
        case none, enter(DYLandscapeSide), flip(DYLandscapeSide), exit
    }

    enum Orientation: Hashable {
        case portrait, portraitUpsideDown, landscapeLeft, landscapeRight
    }

    static func decision(mode: DYLandscapeMode, eligibility: DYLandscapeEligibility,
                         orientation: DYLandscapeSide?, attitude: DYDeviceAttitude, armed: Bool) -> Action {
        guard mode == .experiment, eligibility.allowsLandscape else {
            return orientation == nil ? .none : .exit
        }
        if let orientation {
            if attitude == .portrait { return .exit }
            if let side = attitude.interfaceSide, side != orientation { return .flip(side) }
        } else if armed, let side = attitude.interfaceSide {
            return .enter(side)
        }
        return .none
    }

    static func rearmed(_ armed: Bool, after attitude: DYDeviceAttitude) -> Bool {
        armed || attitude == .portrait
    }

    static func isLandscape(width: CGFloat, height: CGFloat) -> Bool {
        width.isFinite && height.isFinite && width > 0 && height > 0 && width >= height * 1.2
    }

    static func orientations(isPad: Bool, mode: DYLandscapeMode, eligibility: DYLandscapeEligibility,
                             orientation: DYLandscapeSide?) -> Set<Orientation> {
        if isPad { return [.portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight] }
        if mode == .off || !eligibility.allowsLandscape { return [.portrait, .landscapeLeft, .landscapeRight] }
        guard mode == .experiment else { return [.portrait] }
        switch orientation {
        case .left: return [.landscapeLeft]
        case .right: return [.landscapeRight]
        case nil: return [.portrait]
        }
    }
}

// Geometry owns the freeze from request through arrival, including the return to portrait.
struct DYLandscapeRotation: Equatable {
    enum Target: Equatable {
        case portrait, landscape(DYLandscapeSide)

        var isLandscape: Bool {
            if case .landscape = self { return true }
            return false
        }
    }

    enum Phase: Equatable {
        case idle, requesting(Target), arrived(Target), waitingForPortrait
    }

    private(set) var phase = Phase.idle
    private(set) var requestGeneration = 0

    var target: Target? {
        switch phase {
        case .idle: nil
        case .waitingForPortrait: .portrait
        case .requesting(let target), .arrived(let target): target
        }
    }

    var orientation: DYLandscapeSide? {
        guard case .landscape(let side) = target else { return nil }
        return side
    }

    var freezeWide: Bool { target != nil }

    // Once UIKit has reported arrival, delayed request errors cannot end this session.
    var isRequesting: Bool {
        if case .requesting = phase { return true }
        return false
    }

    @discardableResult
    mutating func begin(_ side: DYLandscapeSide?) -> Target {
        let target = side.map(Target.landscape) ?? .portrait
        invalidateRequest()
        phase = .requesting(target)
        return target
    }

    mutating func invalidateRequest() { requestGeneration += 1 }

    func accepts(request generation: Int) -> Bool { requestGeneration == generation }

    mutating func clear() {
        phase = .idle
    }

    mutating func stayLandscape(_ side: DYLandscapeSide) {
        guard phase != .arrived(.landscape(side)) else { return }
        invalidateRequest()
        phase = .arrived(.landscape(side))
    }

    mutating func waitForPortrait() {
        invalidateRequest()
        phase = .waitingForPortrait
    }
}

struct DYShortLandscapeZoom: Equatable {
    let scale: CGFloat
    let x: CGFloat
    let y: CGFloat

    static let identity = Self(scale: 1, x: 0, y: 0)

    func transformed(magnification: CGFloat, anchor: CGPoint, centroid: CGPoint,
                     video: CGSize, viewport: CGSize) -> Self {
        guard magnification.isFinite, magnification > 0,
              anchor.x.isFinite, anchor.y.isFinite, centroid.x.isFinite, centroid.y.isFinite,
              video.width.isFinite, video.height.isFinite, video.width > 0, video.height > 0,
              viewport.width.isFinite, viewport.height.isFinite, viewport.width > 0, viewport.height > 0 else { return self }
        let next = min(3, max(1, scale * magnification))
        guard next > 1 else { return .identity }
        let ratio = next / scale
        let centerX = viewport.width / 2
        let centerY = viewport.height / 2
        let deltaX = centroid.x - centerX - (anchor.x - centerX - x) * ratio
        let deltaY = centroid.y - centerY - (anchor.y - centerY - y) * ratio
        let limitX = max(0, (video.width * next - viewport.width) / 2)
        let limitY = max(0, (video.height * next - viewport.height) / 2)
        return Self(scale: next, x: min(limitX, max(-limitX, deltaX)), y: min(limitY, max(-limitY, deltaY)))
    }
}

struct DYLandscapeSize: Equatable {
    let width: CGFloat
    let height: CGFloat

    static let zero = Self(width: 0, height: 0)
}

enum DYLiveLandscapeDialog: Equatable {
    case pictureInPicture
}

// A feed lends its scene the current room and load, without lending its model.
struct DYLiveLandscapeContext: Equatable {
    struct Load: Equatable {
        let generation: UUID
        let id: Int
    }

    let roomID: String?
    let selected: Bool
    let entered: Bool
    let visible: Bool
    let covered: Bool
    let pipOwnsPlayback: Bool
    let ready: Bool
    let currentLoad: Load?
    let measuredLoad: Load?
    let videoSize: DYLandscapeSize
    var liveDialog: DYLiveLandscapeDialog? = nil

    private var hasReadySize: Bool { ready && currentLoad != nil && currentLoad == measuredLoad }
    var canEnter: Bool {
        selected && entered && visible && !covered && !pipOwnsPlayback && hasReadySize &&
            DYLandscapePolicy.isLandscape(width: videoSize.width, height: videoSize.height)
    }
    var hasPortraitStream: Bool {
        !pipOwnsPlayback && hasReadySize &&
            DYLandscapePolicy.isLandscape(width: videoSize.height, height: videoSize.width)
    }
}

struct DYShortLandscapeContext: Equatable {
    let itemID: String?
    let active: Bool
    let covered: Bool
    let interactive: Bool
    let hasImages: Bool
    let isLive: Bool
    let videoSize: DYLandscapeSize
    var cleanScreen = false
    var commentsOpen = false

    var isLandscape: Bool {
        DYLandscapePolicy.isLandscape(width: videoSize.width, height: videoSize.height)
    }

    var canEnter: Bool {
        active && !covered && interactive && !hasImages && !isLive && isLandscape
    }
}

struct DYShortLandscapeCapsuleDecision: Equatable {
    let context: DYShortLandscapeContext?
    let allowsEntry: Bool
    let actualPortrait: Bool
    let rotating: Bool
    let sceneCovered: Bool
    let hasInput: Bool

    var offered: Bool {
        guard let context else { return false }
        return context.canEnter && !context.cleanScreen && !context.commentsOpen &&
            allowsEntry && actualPortrait && !rotating && !sceneCovered && !hasInput
    }
}

struct DYLandscapeRegistration: Equatable {
    enum Kind: Hashable { case live, shortVideo }

    struct Owner: Hashable {
        let token: UUID
        let id: String?
        let kind: Kind
    }

    enum Snapshot: Equatable {
        case live(DYLiveLandscapeContext)
        case shortVideo(DYShortLandscapeContext)

        func owner(token: UUID) -> Owner {
            switch self {
            case .live(let context): Owner(token: token, id: context.roomID, kind: .live)
            case .shortVideo(let context): Owner(token: token, id: context.itemID, kind: .shortVideo)
            }
        }

        var selected: Bool {
            switch self {
            case .live(let context): context.selected
            case .shortVideo(let context): context.active
            }
        }
    }

    enum Retention: Equatable {
        case keep, covered, itemChanged, portraitStream
    }

    private struct Entry: Equatable {
        let owner: Owner
        let snapshot: Snapshot
    }

    private var entries: [Kind: Entry] = [:]

    mutating func register(_ snapshot: Snapshot, token: UUID) -> Bool {
        let owner = snapshot.owner(token: token)
        guard snapshot.selected else { return false }
        let entry = Entry(owner: owner, snapshot: snapshot)
        guard entries[owner.kind] != entry else { return false }
        entries[owner.kind] = entry
        return true
    }

    mutating func update(_ snapshot: Snapshot, replacing owner: Owner) -> Bool {
        guard let previous = entries[owner.kind], previous.owner == owner, previous.snapshot != snapshot else { return false }
        let next = snapshot.owner(token: owner.token)
        guard next.kind == owner.kind else { return false }
        entries[owner.kind] = Entry(owner: next, snapshot: snapshot)
        return true
    }

    mutating func clear(_ owner: Owner) -> Bool {
        guard entries[owner.kind]?.owner == owner else { return false }
        entries[owner.kind] = nil
        return true
    }

    private var live: DYLiveLandscapeContext? {
        guard case .live(let context) = entries[.live]?.snapshot else { return nil }
        return context
    }

    var liveDialog: DYLiveLandscapeDialog? { live?.liveDialog }
    var hasEnteredRoom: Bool { live?.selected == true && live?.entered == true }

    func shortContext(for owner: Owner) -> DYShortLandscapeContext? {
        guard owner.id != nil, let entry = entries[.shortVideo], entry.owner == owner,
              case .shortVideo(let context) = entry.snapshot else { return nil }
        return context
    }

    var entryOwner: Owner? {
        guard live?.canEnter == true, let owner = entries[.live]?.owner, owner.id != nil else { return nil }
        return owner
    }

    func canEnterShort(_ owner: Owner) -> Bool {
        owner.kind == .shortVideo && owner.id != nil && retention(for: owner) == .keep
    }

    func retention(for owner: Owner) -> Retention {
        guard let entry = entries[owner.kind], entry.owner == owner else { return .itemChanged }
        switch entry.snapshot {
        case .live(let snapshot):
            guard snapshot.selected, snapshot.entered else { return .itemChanged }
            if snapshot.covered { return .covered }
            if !snapshot.visible { return .itemChanged }
            if snapshot.hasPortraitStream { return .portraitStream }
        case .shortVideo(let snapshot):
            guard snapshot.active else { return .itemChanged }
            if snapshot.covered { return .covered }
            if !snapshot.canEnter { return .itemChanged }
        }
        return .keep
    }

    func shouldSample(fullscreen: Owner?) -> Bool {
        if let fullscreen { return retention(for: fullscreen) == .keep }
        return entryOwner != nil
    }
}

struct DYShortLandscapePresentationIntent: Equatable {
    let scene: UUID
    let owner: DYLandscapeRegistration.Owner
    let exitGeneration: Int
    let fromDrawer: Bool

    enum Status { case waiting, ready, invalid }

    func status(scene: UUID, currentOwner: DYLandscapeRegistration.Owner?,
                exit: DYLandscapeCoordinator.ShortPresentationExit?, actualPortrait: Bool,
                presenterIdle: Bool) -> Status {
        guard scene == self.scene, currentOwner == owner, exit?.intent == self else { return .invalid }
        guard exit?.settled == true, actualPortrait, presenterIdle else { return .waiting }
        return .ready
    }
}

enum DYShortPortraitActionStatus {
    case waiting, ready, invalid

    enum Decision { case retry, present, dismiss, offerRetry }

    func decision(presenterIdle: Bool, timedOut: Bool) -> Decision {
        if self == .invalid { return .dismiss }
        if self == .ready && presenterIdle { return .present }
        return timedOut ? .offerRetry : .retry
    }

    @MainActor
    static func waitForDecision(status: () -> Self, presenterIdle: () -> Bool,
                                timeout: Duration = .seconds(6)) async -> Decision? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !Task.isCancelled {
            let next = status().decision(presenterIdle: presenterIdle(), timedOut: clock.now >= deadline)
            if next != .retry { return next }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        return nil
    }
}

struct DYShortLandscapeDrawer: Equatable, Identifiable {
    let owner: DYLandscapeRegistration.Owner
    let id = UUID()
}

// All cover sources share these rules. A cover transition is processed once even
// when several presenters and the playback hold overlap.
struct DYLandscapeInputGate: Equatable {
    var armed = true
    private var covers: Set<UUID> = []
    private(set) var actedOnAttitude: DYDeviceAttitude?
    var isCovered: Bool { !covers.isEmpty }

    func hasCover(excluding token: UUID) -> Bool { covers.contains { $0 != token } }

    mutating func setCover(_ token: UUID, presented: Bool) -> Bool {
        let wasCovered = isCovered
        if presented { covers.insert(token) } else { covers.remove(token) }
        return isCovered != wasCovered
    }

    mutating func reachedPortrait() { actedOnAttitude = nil }

    mutating func sample(_ attitude: DYDeviceAttitude, mode: DYLandscapeMode, eligibility: DYLandscapeEligibility,
                         rotation: DYLandscapeRotation) -> DYLandscapePolicy.Action {
        guard !isCovered, mode == .experiment, eligibility.allowsLandscape else { return .none }
        armed = DYLandscapePolicy.rearmed(armed, after: attitude)
        guard attitude == .portrait || attitude.interfaceSide != nil,
              attitude != actedOnAttitude else { return .none }
        actedOnAttitude = nil
        guard !rotation.freezeWide || rotation.orientation != nil else { return .none }
        let action = DYLandscapePolicy.decision(mode: mode, eligibility: eligibility,
                                                orientation: rotation.orientation, attitude: attitude, armed: armed)
        if action != .none { actedOnAttitude = attitude }
        return action
    }
}

// Owns the fullscreen item, request generation and effective geometry. The scene adapter
// supplies UIKit events and executes the resulting geometry requests.
struct DYLandscapeCoordinator: Equatable {
    typealias Owner = DYLandscapeRegistration.Owner
    typealias Target = DYLandscapeRotation.Target

    struct Request: Equatable {
        let target: Target
        let generation: Int
    }

    enum Effect: Equatable {
        case none, request(Request), check(TimeInterval), refreshMask(retryAt: TimeInterval?), portraitSettled
    }

    struct ShortEntryResolution: Equatable {
        enum Outcome: Equatable { case arrived, denied }

        let owner: Owner
        let generation: Int
        let outcome: Outcome
    }

    enum ShortExitOutcome: Equatable {
        case portrait, failed
    }

    struct ShortPresentationExit: Equatable {
        let intent: DYShortLandscapePresentationIntent
        var settled = false
    }

    private(set) var shortPresentationExit: ShortPresentationExit?
    private(set) var shortDrawer: DYShortLandscapeDrawer?
    private(set) var tracksShortPresentationCover = false
    private(set) var shortEntryGeneration = 0
    private var resolvedShortEntry: ShortEntryResolution?
    private(set) var shortExitOutcome: ShortExitOutcome?
    private var shortSawPhysicalLandscape = false
    private var shortArrived = false
    private(set) var rotation = DYLandscapeRotation()
    private(set) var owner: Owner?
    private(set) var effective: Target?
    private var input = DYLandscapeInputGate()
    private static let portraitBackoff: [TimeInterval] = [0.5, 1, 2]
    private var portraitFailures = 0
    private var portraitRetryAt: TimeInterval?
    private var lastKnownGeometry: Target?
    private var presentations = DYLandscapePresentations()
    private let presentedCoverToken = UUID()

    var hasPresentedController: Bool { !presentations.chain.isEmpty }

    var armed: Bool {
        get { input.armed }
        set { input.armed = newValue }
    }

    var hasExternalCover: Bool { input.isCovered }
    var hasCoverTokens: Bool { input.hasCover(excluding: presentedCoverToken) }
    var isCovered: Bool { hasExternalCover || hasPresentedController }
    private var canRequestPortrait: Bool { rotation.target != .portrait }

    #if DEBUG
    var actedOnAttitude: DYDeviceAttitude? { input.actedOnAttitude }
    #endif

    func displaysFullscreen(_ owner: Owner) -> Bool {
        self.owner == owner && effective?.isLandscape == true
    }

    func canEnterShort(_ owner: Owner, mode: DYLandscapeMode, eligibility: DYLandscapeEligibility,
                       registration: DYLandscapeRegistration, foreground: Bool, presented: Bool) -> Bool {
        mode == .experiment && eligibility.allowsLandscape && foreground && !presented && !isCovered &&
            effective == .portrait && !rotation.freezeWide && registration.canEnterShort(owner)
    }

    mutating func enterShort(_ owner: Owner, mode: DYLandscapeMode, eligibility: DYLandscapeEligibility,
                             registration: DYLandscapeRegistration, foreground: Bool, presented: Bool) -> Effect {
        guard canEnterShort(owner, mode: mode, eligibility: eligibility, registration: registration,
                            foreground: foreground, presented: presented) else { return .none }
        shortEntryGeneration += 1
        resolvedShortEntry = nil
        shortPresentationExit = nil
        shortExitOutcome = nil
        shortSawPhysicalLandscape = false
        shortArrived = false
        return .request(begin(.right, owner: owner))
    }

    var shortPagingOwner: Owner? { owner?.kind == .shortVideo ? owner : nil }

    var shortEntryResolution: ShortEntryResolution? {
        guard let resolution = resolvedShortEntry else { return nil }
        switch resolution.outcome {
        case .arrived:
            guard displaysFullscreen(resolution.owner), rotation.orientation != nil else { return nil }
        case .denied:
            guard effective == .portrait, owner == nil, !rotation.freezeWide else { return nil }
        }
        return resolution
    }

    func shouldSample(mode: DYLandscapeMode, registration: DYLandscapeRegistration, presented: Bool) -> Bool {
        mode == .experiment && !presented && !isCovered &&
            (shortPagingOwner == nil || rotation.orientation != nil) &&
            registration.shouldSample(fullscreen: owner)
    }

    mutating func setCover(_ token: UUID, presented: Bool) -> Effect {
        guard input.setCover(token, presented: presented), presented, owner != nil else { return .none }
        if shortPagingOwner == nil { armed = false }
        return canRequestPortrait ? exit(disarm: false) : .none
    }

    // Deliver the same effect to UIKit and to the controllable test adapter.
    static func reconcilePresentedCover(_ chain: [UUID], liveDialog: DYLiveLandscapeDialog?,
                                        update: ((inout Self) -> Effect) -> Effect,
                                        apply: (Effect) -> Void) {
        let effect = update { $0.presentationChanged(chain, liveDialog: liveDialog) }
        apply(effect)
    }

    mutating func presentationChanged(_ chain: [UUID], liveDialog: DYLiveLandscapeDialog?) -> Effect {
        let wasPresenting = hasPresentedController
        let covered = presentations.update(chain, liveDialog: liveDialog)
        if covered, (!wasPresenting && shortPagingOwner != nil && shortPresentationExit == nil) ||
            shortPresentationExit?.intent.fromDrawer == true {
            tracksShortPresentationCover = true
            if shortPresentationExit?.intent.fromDrawer == true { shortPresentationExit = nil }
        } else if chain.isEmpty {
            tracksShortPresentationCover = false
        }
        return setCover(presentedCoverToken, presented: covered)
    }

    mutating func sample(_ attitude: DYDeviceAttitude, mode: DYLandscapeMode, eligibility: DYLandscapeEligibility,
                         registration: DYLandscapeRegistration, presented: Bool) -> Effect {
        guard shouldSample(mode: mode, registration: registration, presented: presented) else { return .none }
        if shortPagingOwner != nil {
            guard let orientation = rotation.orientation, eligibility.allowsLandscape else { return .none }
            if let side = attitude.interfaceSide {
                shortSawPhysicalLandscape = true
                return side == orientation ? .none : .request(begin(side))
            }
            return attitude == .portrait && shortSawPhysicalLandscape ? exit(disarm: false) : .none
        }
        switch input.sample(attitude, mode: mode, eligibility: eligibility, rotation: rotation) {
        case .none: return .none
        case .enter(let side):
            guard let owner = registration.entryOwner else { return .none }
            return .request(begin(side, owner: owner))
        case .flip(let side): return .request(begin(side))
        case .exit: return exit(disarm: false)
        }
    }

    mutating func contextChanged(_ registration: DYLandscapeRegistration) -> Effect {
        if let presentation = shortPresentationExit, registration.retention(for: presentation.intent.owner) != .keep {
            shortPresentationExit = nil
        }
        guard let owner else { return .none }
        let retention = registration.retention(for: owner)
        guard rotation.orientation != nil else { return .none }
        switch retention {
        case .keep: return .none
        case .covered: return exit(disarm: true)
        case .itemChanged, .portraitStream: return exit(disarm: false)
        }
    }

    mutating func exit(disarm: Bool) -> Effect {
        if disarm, shortPagingOwner == nil { armed = false }
        return .request(begin(nil))
    }

    mutating func pressBack(_ owner: Owner) -> Effect {
        guard displaysFullscreen(owner) else { return .none }
        if closeShortDrawer(for: owner) { return .none }
        if shortPresentationExit?.intent.owner == owner { shortPresentationExit = nil }
        guard canRequestPortrait || rotation.phase == .waitingForPortrait else { return .none }
        clearPortraitBackoff()
        return exit(disarm: true)
    }

    mutating func exitShort(_ owner: Owner) -> Effect {
        guard shortPagingOwner == owner, canRequestPortrait else { return .none }
        return exit(disarm: false)
    }

    mutating func openShortDrawer(for owner: Owner) {
        guard owner == shortPagingOwner, displaysFullscreen(owner), canRequestPortrait, rotation.orientation != nil,
              !isCovered, shortDrawer == nil else { return }
        shortDrawer = .init(owner: owner)
    }

    @discardableResult
    mutating func closeShortDrawer(for owner: Owner) -> Bool {
        guard shortDrawer?.owner == owner else { return false }
        shortDrawer = nil
        return true
    }

    mutating func beginShortPresentation(_ owner: Owner, scene: UUID, from drawer: DYShortLandscapeDrawer? = nil) -> Effect {
        guard owner.kind == .shortVideo, displaysFullscreen(owner), !isCovered,
              canRequestPortrait || shortPresentationExit?.intent.owner == owner else { return .none }
        if let drawer {
            guard drawer.owner == owner, shortDrawer == drawer else { return .none }
        }
        clearPortraitBackoff()
        let request = begin(nil)
        shortPresentationExit = ShortPresentationExit(intent: .init(scene: scene, owner: owner,
                                                                   exitGeneration: request.generation, fromDrawer: drawer != nil))
        return .request(request)
    }

    mutating func clearShortPresentation(_ intent: DYShortLandscapePresentationIntent) {
        if shortPresentationExit?.intent == intent { shortPresentationExit = nil }
    }

    mutating func confirmedOuterDisplay(reclosing: Bool) {
        // On cold launch motion may first start after the user has tilted.
        if reclosing { armed = false }
    }

    mutating func modeChanged(_ mode: DYLandscapeMode, actual: Target?, eligible: Bool) -> Effect {
        let ending = rotation.freezeWide
        if shortPagingOwner != nil, eligible {
            shortPresentationExit = nil
            recordGeometry(actual)
            return exit(disarm: true)
        }
        invalidateRequest()
        clearRotation()
        if ending || actual?.isLandscape == true { armed = false }
        recordGeometry(actual)
        if mode != .off, eligible, ending || actual?.isLandscape == true { return .request(begin(nil)) }
        return .none
    }

    mutating func begin(_ side: DYLandscapeSide?, owner: Owner? = nil) -> Request {
        if side == nil || side != rotation.orientation { shortDrawer = nil }
        let target = rotation.begin(side)
        if let owner { self.owner = owner }
        if shortPagingOwner != nil, target == .portrait { shortExitOutcome = nil }
        return Request(target: target, generation: rotation.requestGeneration)
    }

    mutating func resumeRequest() -> Request? {
        guard let target = rotation.target, rotation.isRequesting else { return nil }
        rotation.invalidateRequest()
        return Request(target: target, generation: rotation.requestGeneration)
    }

    mutating func reset() {
        invalidateRequest()
        clearRotation()
        armed = false
    }

    mutating func invalidateRequest() { rotation.invalidateRequest() }

    mutating func clearRotation() {
        if shortPagingOwner != nil { shortExitOutcome = .failed }
        rotation.clear()
        owner = nil
        resolvedShortEntry = nil
        shortPresentationExit = nil
        shortDrawer = nil
        shortSawPhysicalLandscape = false
        shortArrived = false
        clearPortraitBackoff()
    }

    mutating func observe(_ actual: Target?, at now: TimeInterval, process: Bool,
                          enforcePortrait: Bool, registration: DYLandscapeRegistration) -> Effect {
        recordGeometry(actual)
        guard process else { return .none }
        return reconcile(actual, at: now, enforcePortrait: enforcePortrait, registration: registration, requestFailed: false)
    }

    mutating func requestFailed(_ request: Request, actual: Target?, at now: TimeInterval,
                                enforcePortrait: Bool, registration: DYLandscapeRegistration) -> Effect {
        guard rotation.accepts(request: request.generation), rotation.isRequesting else { return .none }
        recordGeometry(actual)
        if request.target == .portrait, actual != .portrait { shortPresentationExit = nil }
        if let owner = shortPagingOwner, !shortArrived, request.target.isLandscape,
           actual == .portrait || (actual == nil && lastKnownGeometry?.isLandscape != true) {
            invalidateRequest()
            clearRotation()
            resolvedShortEntry = .init(owner: owner, generation: shortEntryGeneration, outcome: .denied)
            if actual == .portrait {
                shortExitOutcome = .portrait
                return .portraitSettled
            }
            return .refreshMask(retryAt: nil)
        }
        let lastLandscape = lastKnownGeometry?.isLandscape == true ? lastKnownGeometry : nil
        return reconcile(actual ?? lastLandscape, at: now, enforcePortrait: enforcePortrait,
                         registration: registration, requestFailed: true)
    }

    private mutating func recordGeometry(_ actual: Target?) {
        effective = actual
        if let actual { lastKnownGeometry = actual }
    }

    private mutating func reconcile(_ actual: Target?, at now: TimeInterval, enforcePortrait: Bool,
                                    registration: DYLandscapeRegistration, requestFailed: Bool) -> Effect {
        // A request just issued is observed before UIKit moves the window. A
        // different orientation is only decisive once that request has ended.
        if !requestFailed, rotation.isRequesting, rotation.target != actual { return .none }

        switch actual {
        case .portrait:
            guard rotation.freezeWide else { return .none }
            // A rejected landscape request has not changed the user's physical pose.
            let wasShort = shortPagingOwner != nil
            if !wasShort, !requestFailed || rotation.orientation == nil { input.reachedPortrait() }
            var presentation = shortPresentationExit
            presentation?.settled = true
            invalidateRequest()
            clearRotation()
            if wasShort { shortExitOutcome = .portrait }
            shortPresentationExit = presentation
            return .portraitSettled
        case .landscape(let side):
            if shortPagingOwner != nil { shortArrived = true }
            let validOwner = owner.map { registration.retention(for: $0) == .keep } == true && !hasExternalCover &&
                (shortPagingOwner == nil || rotation.orientation != nil)
            if validOwner || (!enforcePortrait && rotation.freezeWide) {
                if let owner = shortPagingOwner, validOwner, effective?.isLandscape == true {
                    resolvedShortEntry = .init(owner: owner, generation: shortEntryGeneration, outcome: .arrived)
                }
                let maskChanged = rotation.orientation != side
                if maskChanged { shortDrawer = nil }
                clearPortraitBackoff()
                rotation.stayLandscape(side)
                return maskChanged ? .refreshMask(retryAt: nil) : .none
            }
            guard enforcePortrait else { return .none }
            return recoverPortrait(at: now, requestFailed: requestFailed)
        case nil:
            // Unknown geometry is never evidence that the feed can thaw.
            guard enforcePortrait, rotation.freezeWide, requestFailed || portraitRetryAt != nil else { return .none }
            return recoverPortrait(at: now, requestFailed: requestFailed)
        }
    }

    private mutating func recoverPortrait(at now: TimeInterval, requestFailed: Bool) -> Effect {
        if requestFailed {
            rotation.waitForPortrait()
            if portraitFailures < Self.portraitBackoff.count {
                portraitRetryAt = now + Self.portraitBackoff[portraitFailures]
                portraitFailures += 1
            } else {
                portraitRetryAt = nil
                if shortPagingOwner != nil { shortExitOutcome = .failed }
            }
            return .refreshMask(retryAt: portraitRetryAt)
        }

        if let deadline = portraitRetryAt {
            guard now >= deadline else { return .check(deadline) }
            portraitRetryAt = nil
            return .request(begin(nil))
        }
        if rotation.phase == .waitingForPortrait { return .none }
        return .request(begin(nil))
    }

    private mutating func clearPortraitBackoff() {
        portraitFailures = 0
        portraitRetryAt = nil
    }
}

private struct DYLandscapePresentations: Equatable {
    private(set) var chain: [UUID] = []
    private var exempt: UUID?
    private var registeredDialog: DYLiveLandscapeDialog?
    private var claimedDialog = false

    mutating func update(_ next: [UUID], liveDialog: DYLiveLandscapeDialog?) -> Bool {
        if registeredDialog != liveDialog {
            registeredDialog = liveDialog
            claimedDialog = false
        }
        if let exempt, !next.contains(exempt) { self.exempt = nil }
        // The binding can turn off before UIKit finishes dismissing this instance.
        // An existing presenter or a second presenter cannot inherit the exemption.
        if liveDialog != nil, !claimedDialog, exempt == nil,
           let newController = next.first(where: { !chain.contains($0) }) {
            exempt = newController
            claimedDialog = true
        }
        chain = next
        return next.contains { $0 != exempt }
    }
}

struct DYLiveDanmakuBaseline {
    private var receivedID: String?

    mutating func reset(to id: String?) { receivedID = id }

    mutating func receive<Message>(_ messages: [Message], id: (Message) -> String) -> [Message] {
        let previous = receivedID
        receivedID = messages.last.map(id)
        guard let previous, previous != receivedID else { return [] }
        // The chat feed keeps the most recent messages in arrival order. IDs are opaque.
        guard let previousIndex = messages.lastIndex(where: { id($0) == previous }) else { return messages }
        return Array(messages.dropFirst(previousIndex + 1))
    }
}

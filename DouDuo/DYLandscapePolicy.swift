import Foundation
import CoreGraphics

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
    let videoSize: CGSize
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

struct DYLiveLandscapeRegistration {
    struct Owner: Equatable {
        let token: UUID
        let roomID: String
    }

    enum Retention: Equatable {
        case keep, covered, roomChanged, portraitStream
    }

    private var token: UUID?
    private var snapshot: DYLiveLandscapeContext?

    mutating func register(_ snapshot: DYLiveLandscapeContext, token: UUID) -> Bool {
        guard snapshot.selected else { return false }
        self.token = token
        self.snapshot = snapshot
        return true
    }

    mutating func update(_ snapshot: DYLiveLandscapeContext, token: UUID) -> Bool {
        guard self.token == token, self.snapshot != snapshot else { return false }
        self.snapshot = snapshot
        return true
    }

    mutating func clear(token: UUID) -> Bool {
        guard self.token == token else { return false }
        self = Self()
        return true
    }

    var liveDialog: DYLiveLandscapeDialog? { snapshot?.liveDialog }
    var hasEnteredRoom: Bool { snapshot?.selected == true && snapshot?.entered == true }

    var entryOwner: Owner? {
        guard let token, let snapshot, snapshot.canEnter, let roomID = snapshot.roomID else { return nil }
        return Owner(token: token, roomID: roomID)
    }

    func retention(for owner: Owner) -> Retention {
        guard token == owner.token, let snapshot, snapshot.selected, snapshot.entered,
              snapshot.roomID == owner.roomID else { return .roomChanged }
        if snapshot.covered { return .covered }
        if !snapshot.visible { return .roomChanged }
        if snapshot.hasPortraitStream { return .portraitStream }
        return .keep
    }

    func shouldSample(fullscreen: Owner?) -> Bool {
        if let fullscreen { return retention(for: fullscreen) == .keep }
        return entryOwner != nil
    }
}


// All cover sources share these rules. A cover transition is processed once even
// when several presenters and the playback hold overlap.
struct DYLandscapeInputGate: Equatable {
    var armed = true
    private var covers: Set<UUID> = []
    private(set) var actedOnAttitude: DYDeviceAttitude?
    var isCovered: Bool { !covers.isEmpty }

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

// Owns the room, request generation and effective geometry. The scene adapter
// supplies UIKit events and executes the resulting geometry requests.
struct DYLiveLandscapeCoordinator: Equatable {
    typealias Owner = DYLiveLandscapeRegistration.Owner
    typealias Target = DYLandscapeRotation.Target

    struct Request: Equatable {
        let target: Target
        let generation: Int
    }

    enum Effect: Equatable {
        case none, request(Request), check(TimeInterval), refreshMask(retryAt: TimeInterval?), portraitSettled
    }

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
    var isCovered: Bool { hasExternalCover || hasPresentedController }
    private var canRequestPortrait: Bool { rotation.target != .portrait }

    #if DEBUG
    var actedOnAttitude: DYDeviceAttitude? { input.actedOnAttitude }
    #endif

    func displaysLiveFullscreen(token: UUID, roomID: String?) -> Bool {
        guard let owner else { return false }
        return owner.token == token && owner.roomID == roomID && effective?.isLandscape == true
    }

    func shouldSample(mode: DYLandscapeMode, live: DYLiveLandscapeRegistration, presented: Bool) -> Bool {
        mode == .experiment && !presented && !isCovered && live.shouldSample(fullscreen: owner)
    }

    mutating func setCover(_ token: UUID, presented: Bool) -> Effect {
        guard input.setCover(token, presented: presented), presented, owner != nil else { return .none }
        armed = false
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
        let covered = presentations.update(chain, liveDialog: liveDialog)
        return setCover(presentedCoverToken, presented: covered)
    }

    mutating func sample(_ attitude: DYDeviceAttitude, mode: DYLandscapeMode, eligibility: DYLandscapeEligibility,
                         live: DYLiveLandscapeRegistration, presented: Bool) -> Effect {
        guard shouldSample(mode: mode, live: live, presented: presented) else { return .none }
        switch input.sample(attitude, mode: mode, eligibility: eligibility, rotation: rotation) {
        case .none: return .none
        case .enter(let side):
            guard let owner = live.entryOwner else { return .none }
            return .request(begin(side, owner: owner))
        case .flip(let side): return .request(begin(side))
        case .exit: return exit(disarm: false)
        }
    }

    mutating func contextChanged(_ live: DYLiveLandscapeRegistration) -> Effect {
        guard let owner else { return .none }
        let retention = live.retention(for: owner)
        guard rotation.orientation != nil else { return .none }
        switch retention {
        case .keep: return .none
        case .covered: return exit(disarm: true)
        case .roomChanged, .portraitStream: return exit(disarm: false)
        }
    }

    mutating func exit(disarm: Bool) -> Effect {
        if disarm { armed = false }
        return .request(begin(nil))
    }

    mutating func pressBack(token: UUID, roomID: String) -> Effect {
        guard canRequestPortrait || rotation.phase == .waitingForPortrait,
              displaysLiveFullscreen(token: token, roomID: roomID) else { return .none }
        clearPortraitBackoff()
        return exit(disarm: true)
    }

    mutating func confirmedOuterDisplay(reclosing: Bool) {
        // On cold launch motion may first start after the user has tilted.
        if reclosing { armed = false }
    }

    mutating func modeChanged(_ mode: DYLandscapeMode, actual: Target?, eligible: Bool) -> Effect {
        let ending = rotation.freezeWide
        invalidateRequest()
        clearRotation()
        if ending || actual?.isLandscape == true { armed = false }
        recordGeometry(actual)
        if mode != .off, eligible, ending || actual?.isLandscape == true { return .request(begin(nil)) }
        return .none
    }

    mutating func begin(_ side: DYLandscapeSide?, owner: Owner? = nil) -> Request {
        let target = rotation.begin(side)
        if let owner { self.owner = owner }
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
        rotation.clear()
        owner = nil
        clearPortraitBackoff()
    }

    mutating func observe(_ actual: Target?, at now: TimeInterval, process: Bool,
                          enforcePortrait: Bool, live: DYLiveLandscapeRegistration) -> Effect {
        recordGeometry(actual)
        guard process else { return .none }
        return reconcile(actual, at: now, enforcePortrait: enforcePortrait, live: live, requestFailed: false)
    }

    mutating func requestFailed(_ request: Request, actual: Target?, at now: TimeInterval,
                                enforcePortrait: Bool, live: DYLiveLandscapeRegistration) -> Effect {
        guard rotation.accepts(request: request.generation), rotation.isRequesting else { return .none }
        recordGeometry(actual)
        let lastLandscape = lastKnownGeometry?.isLandscape == true ? lastKnownGeometry : nil
        return reconcile(actual ?? lastLandscape, at: now, enforcePortrait: enforcePortrait,
                         live: live, requestFailed: true)
    }

    private mutating func recordGeometry(_ actual: Target?) {
        effective = actual
        if let actual { lastKnownGeometry = actual }
    }

    private mutating func reconcile(_ actual: Target?, at now: TimeInterval, enforcePortrait: Bool,
                                    live: DYLiveLandscapeRegistration, requestFailed: Bool) -> Effect {
        // A request just issued is observed before UIKit moves the window. A
        // different orientation is only decisive once that request has ended.
        if !requestFailed, rotation.isRequesting, rotation.target != actual { return .none }

        switch actual {
        case .portrait:
            guard rotation.freezeWide else { return .none }
            // A rejected landscape request has not changed the user's physical pose.
            if !requestFailed || rotation.orientation == nil { input.reachedPortrait() }
            invalidateRequest()
            clearRotation()
            return .portraitSettled
        case .landscape(let side):
            let validOwner = owner.map { live.retention(for: $0) == .keep } == true && !hasExternalCover
            if validOwner || (!enforcePortrait && rotation.freezeWide) {
                let maskChanged = rotation.orientation != side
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

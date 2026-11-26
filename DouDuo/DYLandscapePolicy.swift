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
        width > 0 && height > 0 && width >= height * 1.2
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
    }

    enum Phase: Equatable {
        case idle, requesting(Target), arrived(Target)
    }

    enum Update: Equatable {
        case none, check(at: TimeInterval), portraitSettled, diverged
    }

    private(set) var phase = Phase.idle
    private var portraitSince: TimeInterval?
    private var mismatchSince: TimeInterval?

    var target: Target? {
        switch phase {
        case .idle: nil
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
        self = Self()
        phase = .requesting(target)
        return target
    }

    mutating func observe(matchesTarget: Bool, at now: TimeInterval) -> Update {
        guard let target else { return .none }
        if isRequesting {
            guard matchesTarget else { return .none }
            phase = .arrived(target)
        }
        if !matchesTarget {
            portraitSince = nil
            let since = mismatchSince ?? now
            mismatchSince = since
            let deadline = since + 1
            guard now >= deadline else { return .check(at: deadline) }
            self = Self()
            return .diverged
        }
        mismatchSince = nil
        guard target == .portrait else { return .none }
        let since = portraitSince ?? now
        portraitSince = since
        let deadline = since + 0.5
        guard now >= deadline else { return .check(at: deadline) }
        self = Self()
        return .portraitSettled
    }
}

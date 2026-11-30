import Foundation

struct DYLiveAdaptiveQuality {
    enum Reason: String, Equatable {
        case continuous
        case window
        case network
    }

    enum Decision: Equatable {
        case none
        case downgrade(Reason)
    }

    private static let ladder = ["FULL_HD1", "HD1", "SD2", "SD1"]

    static func tiers(from ceiling: String) -> ArraySlice<String> {
        guard let index = ladder.firstIndex(of: ceiling) else { return [] }
        return ladder[index...]
    }

    static func lowerTiers(after tier: String, available: Set<String>) -> [String] {
        tiers(from: tier).dropFirst().filter(available.contains)
    }

    enum NetworkClass {
        case unknown, cellular, wifi

        init(cellular: Bool?) {
            switch cellular {
            case nil: self = .unknown
            case true?: self = .cellular
            case false?: self = .wifi
            }
        }

        var ceiling: String {
            switch self {
            case .wifi: return "FULL_HD1"
            case .cellular: return "SD2"
            case .unknown: return "HD1"
            }
        }
    }

    static func networkCapTiers(from current: String, network: NetworkClass) -> [String] {
        let cappedTiers = tiers(from: network.ceiling)
        guard network == .cellular, !cappedTiers.contains(current) else { return [] }
        let firstLowerIndex = ladder.firstIndex(of: current).map { $0 + 1 } ?? ladder.startIndex
        let fallbackTiers = ladder[firstLowerIndex...].prefix { !cappedTiers.contains($0) }
        return Array(cappedTiers) + fallbackTiers.reversed()
    }

    static func startOrder(available: Set<String>, network: NetworkClass, tail: [String]) -> [String] {
        let preferred = network == .wifi ? "HD1" : "SD2"
        let lower = tiers(from: preferred).dropFirst().filter(available.contains)
        let higher = higherTiers(than: preferred, available: available)
        let withinCeiling = higher.first { tiers(from: network.ceiling).contains($0) }
        guard let start = (available.contains(preferred) ? preferred : lower.first)
                ?? withinCeiling ?? higher.first else { return tail }
        return [start] + lowerTiers(after: start, available: available)
            + higherTiers(than: start, available: available) + tail.filter { !ladder.contains($0) }
    }

    static func higherTiers(than tier: String, available: Set<String>) -> [String] {
        guard let index = ladder.firstIndex(of: tier) else { return [] }
        return ladder[..<index].reversed().filter(available.contains)
    }

    private var previous: (time: TimeInterval, pictures: Int32)?
    private var graceEnds: TimeInterval?
    private var stallStarted: TimeInterval?
    private var frozenIntervals: [(start: TimeInterval, end: TimeInterval)] = []
    private var waitingForReplacement = false

    mutating func pauseForReplacement() {
        waitingForReplacement = true
    }

    // The caller supplies monotonic sample time. Missing samples and long scheduling gaps
    // break continuity, so an interval we did not observe cannot count as a stall.
    mutating func sample(at time: TimeInterval, displayedPictures: Int32?, eligible: Bool) -> Decision {
        guard eligible, let pictures = displayedPictures, pictures >= 0 else {
            self = Self()
            return .none
        }
        guard let previous, time > previous.time, pictures >= previous.pictures,
              waitingForReplacement || time - previous.time <= 2.5 else {
            self = Self()
            self.previous = (time, pictures)
            return .none
        }
        let observedFrom = waitingForReplacement ? time : previous.time
        let pausedDuration = observedFrom - previous.time
        waitingForReplacement = false
        self.previous = (time, pictures)
        let cutoff = time - 30
        frozenIntervals.removeAll { $0.end <= cutoff }
        // Preserve continuous stall evidence. Window intervals keep their original timestamps.
        if let graceEnds, graceEnds > previous.time { self.graceEnds = graceEnds + pausedDuration }
        if let stallStarted { self.stallStarted = stallStarted + pausedDuration }

        if pictures > previous.pictures {
            if graceEnds == nil { graceEnds = time + 10 }
            stallStarted = nil
            return .none
        }
        guard let graceEnds, time >= graceEnds else { return .none }
        let intervalStart = max(observedFrom, graceEnds)
        let start = stallStarted ?? intervalStart
        stallStarted = start

        if intervalStart < time { frozenIntervals.append((intervalStart, time)) }
        if time - start >= 8 { return .downgrade(.continuous) }
        let frozenTime = frozenIntervals.reduce(0.0) { total, interval in
            total + (interval.end - max(interval.start, cutoff))
        }
        if frozenTime >= 8 { return .downgrade(.window) }
        return .none
    }
}

/// Credits only intervals with observed picture growth on the same media load.
struct DYLiveUpgradeGate {
    enum Decision: Equatable {
        case none
        case upgrade(String)
    }

    private(set) var credit: TimeInterval = 0
    private var load: Int?
    private var previous: (time: TimeInterval, pictures: Int32)?
    private var freezeStarted: TimeInterval?
    private var frozenIntervals: [(start: TimeInterval, end: TimeInterval)] = []

    mutating func breakContinuity() {
        previous = nil
        freezeStarted = nil
    }

    mutating func sample(at now: TimeInterval, load: Int, displayedPictures: Int32?, eligible: Bool,
                         current: String, ceiling: String, available: @autoclosure () -> Set<String>,
                         history: DYLiveAutomaticSources, threshold: TimeInterval = 180) -> Decision {
        if self.load != load {
            self = Self()
            self.load = load
        }
        guard eligible, let pictures = displayedPictures, pictures >= 0 else {
            breakContinuity()
            return .none
        }
        let prior = previous
        previous = (now, pictures)
        guard let prior, now > prior.time, now - prior.time <= 2.5, pictures >= prior.pictures else {
            freezeStarted = nil
            return .none
        }

        let cutoff = now - 30
        frozenIntervals.removeAll { $0.end <= cutoff }
        if pictures == prior.pictures {
            let started = freezeStarted ?? prior.time
            freezeStarted = started
            frozenIntervals.append((prior.time, now))
            let frozen = frozenIntervals.reduce(0.0) { $0 + ($1.end - max($1.start, cutoff)) }
            if now - started >= 2 || frozen >= 3 { credit = 0 }
            return .none
        }

        freezeStarted = nil
        credit += now - prior.time
        let cappedTiers = DYLiveAdaptiveQuality.tiers(from: ceiling)
        guard credit >= threshold, current != ceiling, cappedTiers.contains(current),
              let next = DYLiveAdaptiveQuality.higherTiers(than: current, available: available())
                .first(where: cappedTiers.contains),
              !history.isBlocked(tier: next, at: now) else { return .none }
        return .upgrade(next)
    }
}

struct DYLiveAdaptiveTrialOutcome {
    let tier: String
    private var settled = false

    init(tier: String) {
        self.tier = tier
    }

    static func canConfirm(ready: Bool, displayedPictures: Int32?) -> Bool {
        ready && (displayedPictures ?? 0) > 0
    }

    mutating func finishFailure(at now: TimeInterval, history: inout DYLiveAutomaticSources) -> Bool {
        guard !settled else { return false }
        settled = true
        history.recordTierFailure(tier, at: now)
        return true
    }
}

/// Automatic playback history belongs to one room visit. The saved feed keeps its snapshot
/// when a followed room temporarily replaces it.
struct DYLiveAutomaticSources {
    private(set) var tier: String?
    private var failedURLs: Set<URL> = []
    private var downgradedURLs: Set<URL> = []

    private var backoff: [String: (failures: Int, blockedUntil: TimeInterval)] = [:]
    private var failedNetworkCaps: Set<String> = []

    func isBlocked(tier: String, at now: TimeInterval) -> Bool {
        backoff[tier].map { now < $0.blockedUntil } ?? false
    }

    mutating func recordTierFailure(_ tier: String, at now: TimeInterval) {
        let failures = (backoff[tier]?.failures ?? 0) + 1
        let delay = 600 * Double(1 << min(failures - 1, 2))
        backoff[tier] = (failures, now + delay)
    }

    mutating func setRecoveryCeilingIfNeeded(_ current: String) {
        if tier == nil { tier = current }
    }

    func permitsNetworkCap(from tier: String) -> Bool { !failedNetworkCaps.contains(tier) }

    mutating func recordFailedNetworkCap(from tier: String) {
        failedNetworkCaps.insert(tier)
    }

    mutating func recordDowngrade(from tier: String, url: URL, to target: String,
                                  reason: DYLiveAdaptiveQuality.Reason, at now: TimeInterval) {
        accept(tier: target, downgradedFrom: url)
        if reason != .network { recordTierFailure(tier, at: now) }
    }

    mutating func confirmUpgrade(to tier: String, urls: [URL]) {
        self.tier = tier
        downgradedURLs.subtract(urls)
    }

    var excludedURLs: Set<URL> { failedURLs.union(downgradedURLs) }

    mutating func recordFailure(_ url: URL) {
        failedURLs.insert(url)
    }

    mutating func accept(tier: String, downgradedFrom url: URL? = nil) {
        if let url { downgradedURLs.insert(url) }
        if self.tier != nil || url != nil { self.tier = tier }
    }

    mutating func retryFailedSources() {
        failedURLs.removeAll()
    }

    func permits(tier: String, url: URL) -> Bool {
        guard !failedURLs.contains(url), !downgradedURLs.contains(url) else { return false }
        return self.tier.map { DYLiveAdaptiveQuality.tiers(from: $0).contains(tier) } ?? true
    }

    func permitsUpgradeCandidate(url: URL, previousURL: URL) -> Bool {
        url != previousURL && !failedURLs.contains(url)
    }
}

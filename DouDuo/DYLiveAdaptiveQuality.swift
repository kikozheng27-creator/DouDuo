import Foundation

struct DYLiveAdaptiveQuality {
    enum Reason: String, Equatable {
        case continuous
        case window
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

/// Automatic playback history belongs to one room visit. The saved feed keeps its snapshot
/// when a followed room temporarily replaces it.
struct DYLiveAutomaticSources {
    private(set) var tier: String?
    private var failedURLs: Set<URL> = []
    private var downgradedURLs: Set<URL> = []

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
}

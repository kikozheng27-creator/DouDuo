import Foundation
import Testing

struct DYLiveAdaptiveQualityTests {
    @Test func continuousStallTriggersAtEightSeconds() {
        var policy = DYLiveAdaptiveQuality()
        establishGrace(&policy)
        expectNoStall(&policy, times: 12...18)
        #expect(policy.sample(at: 19, displayedPictures: 2, eligible: true) == .downgrade(.continuous))
    }

    @Test(arguments: [7, 8])
    func oneSecondFreezesAccumulateInTheWindow(count: Int) {
        var policy = DYLiveAdaptiveQuality()
        establishGrace(&policy)
        var pictures: Int32 = 2

        for index in 1...count {
            let time = Double(10 + index * 2)
            let expected: DYLiveAdaptiveQuality.Decision = index == 8 ? .downgrade(.window) : .none
            #expect(policy.sample(at: time, displayedPictures: pictures, eligible: true) == expected)
            pictures += 1
            #expect(policy.sample(at: time + 1, displayedPictures: pictures, eligible: true) == .none)
        }
    }

    @Test func freezesOutsideTheWindowDoNotAccumulate() {
        var policy = DYLiveAdaptiveQuality()
        establishGrace(&policy)
        let frozenSampleTimes: Set<Int> = [12, 14, 16, 18, 48, 50, 52, 54, 56, 58, 60]
        var pictures: Int32 = 2

        for time in 12...60 {
            if !frozenSampleTimes.contains(time) { pictures += 1 }
            #expect(policy.sample(at: Double(time), displayedPictures: pictures, eligible: true) == .none)
        }
    }

    @Test(arguments: [1.0, 1.5])
    func windowCountsOnlyThePartOfAnIntervalAfterTheCutoff(lastDuration: Double) {
        var policy = DYLiveAdaptiveQuality()
        establishGrace(&policy)
        expectNoStall(&policy, times: 12...12)

        for time in 13...28 {
            #expect(policy.sample(at: Double(time), displayedPictures: Int32(time), eligible: true) == .none)
        }
        for index in 0..<6 {
            let time = 28.5 + Double(index * 2)
            let pictures = Int32(29 + index)
            #expect(policy.sample(at: time, displayedPictures: pictures, eligible: true) == .none)
            #expect(policy.sample(at: time + 1, displayedPictures: pictures, eligible: true) == .none)
        }
        // At 41.5, only half of the interval from 11 to 12 is still inside the window.
        #expect(policy.sample(at: 41.5 - lastDuration, displayedPictures: 35, eligible: true) == .none)
        let expected: DYLiveAdaptiveQuality.Decision = lastDuration == 1.5 ? .downgrade(.window) : .none
        #expect(policy.sample(at: 41.5, displayedPictures: 35, eligible: true) == expected)
    }

    @Test(arguments: [28, 50])
    func busyPauseAddsNoFrozenTimeAndLetsOldIntervalsExpire(resumeAt: Int) {
        var policy = DYLiveAdaptiveQuality()
        establishGrace(&policy)
        var pictures: Int32 = 2
        for time in 12...18 {
            if time.isMultiple(of: 2) == false { pictures += 1 }
            #expect(policy.sample(at: Double(time), displayedPictures: pictures, eligible: true) == .none)
        }
        policy.pauseForReplacement()
        #expect(policy.sample(at: Double(resumeAt), displayedPictures: pictures, eligible: true) == .none)
        for offset in 1...8 {
            if offset.isMultiple(of: 2) == false { pictures += 1 }
            let expected: DYLiveAdaptiveQuality.Decision = resumeAt == 28 && offset == 8 ? .downgrade(.window) : .none
            #expect(policy.sample(at: Double(resumeAt + offset), displayedPictures: pictures, eligible: true) == expected)
        }
    }

    @Test func graceRequiresPictureIncreaseAndDoesNotCreditEarlierStallTime() {
        var policy = DYLiveAdaptiveQuality()
        expectNoStall(&policy, times: 0...20, pictures: 0)
        #expect(policy.sample(at: 21, displayedPictures: 1, eligible: true) == .none)
        expectNoStall(&policy, times: 22...38, pictures: 1)
        #expect(policy.sample(at: 39, displayedPictures: 1, eligible: true) == .downgrade(.continuous))
    }

    @Test(arguments: [false, true])
    func ineligibleOrMissingSamplesResetEvidence(eligible: Bool) {
        var policy = DYLiveAdaptiveQuality()
        establishGrace(&policy)
        expectNoStall(&policy, times: 12...18)
        let pictures: Int32? = eligible ? nil : 2
        #expect(policy.sample(at: 19, displayedPictures: pictures, eligible: eligible) == .none)
        expectNoStall(&policy, times: 20...29)
        #expect(policy.sample(at: 30, displayedPictures: 3, eligible: true) == .none)
        expectNoStall(&policy, times: 31...47, pictures: 3)
        #expect(policy.sample(at: 48, displayedPictures: 3, eligible: true) == .downgrade(.continuous))
    }

    @Test func unobservedGapAndCounterResetBreakContinuity() {
        var policy = DYLiveAdaptiveQuality()
        establishGrace(&policy)
        expectNoStall(&policy, times: 12...18)
        expectNoStall(&policy, times: 22...35)
        #expect(policy.sample(at: 36, displayedPictures: 1, eligible: true) == .none)
        expectNoStall(&policy, times: 37...55, pictures: 1)
    }

    @Test func ladderSkipsUnavailableAndUnsupportedTiers() {
        let available: Set<String> = ["ORIGION", "FULL_HD1", "SD1", "custom"]
        #expect(DYLiveAdaptiveQuality.lowerTiers(after: "FULL_HD1", available: available) == ["SD1"])
        #expect(DYLiveAdaptiveQuality.lowerTiers(after: "HD1", available: ["SD2", "SD1"]) == ["SD2", "SD1"])
        #expect(DYLiveAdaptiveQuality.lowerTiers(after: "SD1", available: available).isEmpty)
        #expect(DYLiveAdaptiveQuality.lowerTiers(after: "ORIGION", available: available).isEmpty)
        #expect(DYLiveAdaptiveQuality.lowerTiers(after: "custom", available: available).isEmpty)
        #expect(DYLiveAdaptiveQuality.lowerTiers(after: "HD1", available: ["ORIGION", "custom"]).isEmpty)
        #expect(Array(DYLiveAdaptiveQuality.tiers(from: "HD1")) == ["HD1", "SD2", "SD1"])
    }

    @Test func unavailableFreshPlayerPreservesMeasuredStallWithoutCountingTheGap() {
        var policy = DYLiveAdaptiveQuality()
        establishGrace(&policy)
        expectNoStall(&policy, times: 12...18)
        policy.pauseForReplacement()
        expectNoStall(&policy, times: 40...40)
        #expect(policy.sample(at: 41, displayedPictures: 2, eligible: true) == .downgrade(.continuous))
    }

    @Test func pictureGrowthWhileWaitingClearsThePreviousStall() {
        var policy = DYLiveAdaptiveQuality()
        establishGrace(&policy)
        expectNoStall(&policy, times: 12...18)
        policy.pauseForReplacement()
        // Resume after the earlier window evidence expires to isolate continuous stall recovery.
        expectNoStall(&policy, times: 50...57, pictures: 3)
        #expect(policy.sample(at: 58, displayedPictures: 3, eligible: true) == .downgrade(.continuous))
    }

    private func establishGrace(_ policy: inout DYLiveAdaptiveQuality) {
        #expect(policy.sample(at: 0, displayedPictures: 1, eligible: true) == .none)
        expectNoStall(&policy, times: 1...11)
    }

    private func expectNoStall(_ policy: inout DYLiveAdaptiveQuality, times: ClosedRange<Int>, pictures: Int32 = 2) {
        for time in times {
            #expect(policy.sample(at: Double(time), displayedPictures: pictures, eligible: true) == .none)
        }
    }
}

struct DYLiveAutomaticSourcesTests {
    @Test func recoveryExcludesFailuresAliasesAndHigherTiers() {
        let timedOut = URL(string: "https://example.test/timeout.flv")!
        let decoderFailure = URL(string: "https://example.test/decoder.m3u8")!
        let downgraded = URL(string: "https://example.test/slow.flv")!
        let fallback = URL(string: "https://example.test/fallback.m3u8")!
        var session = DYLiveAutomaticSources()

        session.recordFailure(timedOut)
        session.recordFailure(decoderFailure)
        #expect(session.tier == nil)
        #expect(session.permits(tier: "FULL_HD1", url: timedOut) == false)
        #expect(session.permits(tier: "HD1", url: fallback))

        session.accept(tier: "SD2", downgradedFrom: downgraded)
        #expect(session.excludedURLs == [timedOut, decoderFailure, downgraded])
        #expect(session.permits(tier: "SD1", url: timedOut) == false)
        #expect(session.permits(tier: "SD2", url: decoderFailure) == false)
        #expect(session.permits(tier: "SD1", url: downgraded) == false)
        #expect(session.permits(tier: "HD1", url: fallback) == false)
        #expect(session.permits(tier: "ORIGION", url: fallback) == false)
        #expect(session.permits(tier: "SD2", url: fallback))

        session.accept(tier: "SD1")
        #expect(session.tier == "SD1")
        #expect(session.permits(tier: "SD2", url: fallback) == false)
        #expect(session.permits(tier: "SD1", url: fallback))
    }

    @Test func explicitRetryClearsFailuresAndKeepsTheAdaptiveCeiling() {
        let failed = URL(string: "https://example.test/failed.m3u8")!
        let downgraded = URL(string: "https://example.test/slow.flv")!
        var session = DYLiveAutomaticSources()
        session.recordFailure(failed)
        session.accept(tier: "SD2", downgradedFrom: downgraded)

        let savedRoom = session
        session.retryFailedSources()
        #expect(session.excludedURLs == [downgraded])
        #expect(session.permits(tier: "SD2", url: failed))
        #expect(session.permits(tier: "HD1", url: failed) == false)
        #expect(savedRoom.permits(tier: "SD2", url: failed) == false)

        let newRoom = DYLiveAutomaticSources()
        #expect(newRoom.excludedURLs.isEmpty)
        #expect(newRoom.permits(tier: "HD1", url: downgraded))
    }
}

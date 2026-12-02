import Foundation
import Testing

struct DYLiveAdaptiveQualityTests {
    @Test func freezeAfterTheFirstTrialPictureUsesTheOrdinaryGraceAndStallThreshold() {
        var policy = DYLiveAdaptiveQuality()
        #expect(policy.sample(at: 0, displayedPictures: 0, eligible: true) == .none)
        #expect(policy.sample(at: 1, displayedPictures: 1, eligible: true) == .none)
        #expect(DYLiveAdaptiveTrialOutcome.canConfirm(ready: true, displayedPictures: 1))
        expectNoStall(&policy, times: 2...18, pictures: 1)
        #expect(policy.sample(at: 19, displayedPictures: 1, eligible: true) == .downgrade(.continuous))
    }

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

struct DYLiveAdaptiveStartTests {
    @Test(arguments: [true, false, nil] as [Bool?])
    func startOrderFollowsNetwork(cellular: Bool?) {
        let network = DYLiveAdaptiveQuality.NetworkClass(cellular: cellular)
        let tail = ["ORIGION", "DEFAULT", "OTHER"]
        let available: Set<String> = ["FULL_HD1", "HD1", "SD2", "SD1"]
        let ladder = cellular == false ? ["HD1", "SD2", "SD1", "FULL_HD1"] : ["SD2", "SD1", "HD1", "FULL_HD1"]

        #expect(DYLiveAdaptiveQuality.startOrder(available: available, network: network, tail: tail) == ladder + tail)
    }

    @Test func ceilingsFollowNetwork() {
        #expect(DYLiveAdaptiveQuality.NetworkClass.cellular.ceiling == "SD2")
        #expect(DYLiveAdaptiveQuality.NetworkClass.unknown.ceiling == "HD1")
        #expect(DYLiveAdaptiveQuality.NetworkClass.wifi.ceiling == "FULL_HD1")
    }

    @Test func cellularWithOnlyHighTiersStartsAtHD1AndCanCapDownToIt() {
        let available: Set<String> = ["HD1", "FULL_HD1"]
        let order = DYLiveAdaptiveQuality.startOrder(available: available, network: .cellular, tail: [])
        #expect(order.first == "HD1")
        let cappedTiers = DYLiveAdaptiveQuality.networkCapTiers(from: "HD1", network: .cellular)
        #expect(available.isDisjoint(with: cappedTiers))
        let cappedFromBluRay = DYLiveAdaptiveQuality.networkCapTiers(from: "FULL_HD1", network: .cellular)
        #expect(cappedFromBluRay.filter(available.contains) == ["HD1"])
    }

    @Test func sparseTiersPreferLowerThenHigherAndPreserveLegacyTail() {
        let tail = ["ORIGION", "FULL_HD1", "DEFAULT"]
        #expect(DYLiveAdaptiveQuality.startOrder(available: ["SD1", "HD1", "FULL_HD1"], network: .cellular, tail: tail)
                == ["SD1", "HD1", "FULL_HD1", "ORIGION", "DEFAULT"])
        #expect(DYLiveAdaptiveQuality.startOrder(available: ["HD1", "FULL_HD1"], network: .unknown, tail: tail)
                == ["HD1", "FULL_HD1", "ORIGION", "DEFAULT"])
        #expect(DYLiveAdaptiveQuality.startOrder(available: ["FULL_HD1"], network: .cellular, tail: tail)
                == ["FULL_HD1", "ORIGION", "DEFAULT"])
        #expect(DYLiveAdaptiveQuality.startOrder(available: ["SD1", "FULL_HD1"], network: .wifi, tail: tail)
                == ["SD1", "FULL_HD1", "ORIGION", "DEFAULT"])
        #expect(DYLiveAdaptiveQuality.startOrder(available: ["ORIGION"], network: .wifi, tail: ["ORIGION"])
                == ["ORIGION"])
    }
}

struct DYLiveUpgradeGateTests {
    @Test func creditsOnlyObservedIntervalsAndResetsOnNewLoad() {
        var policy = DYLiveUpgradeGate()
        #expect(sample(&policy, at: 0, pictures: 0) == .none)
        #expect(sample(&policy, at: 2.5, pictures: 1) == .none)
        #expect(sample(&policy, at: 3, pictures: nil) == .none)
        #expect(sample(&policy, at: 4, pictures: 2) == .none)
        #expect(sample(&policy, at: 7, pictures: 3) == .none)
        #expect(sample(&policy, at: 8, pictures: 4, eligible: false) == .none)
        #expect(sample(&policy, at: 9, pictures: 5) == .none)
        #expect(policy.credit == 2.5)
        #expect(sample(&policy, at: 9.5, pictures: 6) == .upgrade("SD2"))
        #expect(sample(&policy, at: 10, pictures: 1, load: 2) == .none)
        #expect(policy.credit == 0)
    }

    @Test func continuousFreezeResetsAtTwoSeconds() {
        var policy = DYLiveUpgradeGate()
        _ = sample(&policy, at: 0, pictures: 0)
        _ = sample(&policy, at: 1, pictures: 5)
        _ = sample(&policy, at: 2.5, pictures: 5)
        #expect(policy.credit == 1)
        _ = sample(&policy, at: 3, pictures: 5)
        #expect(policy.credit == 0)
    }

    @Test func threeSecondsOfSeparateFreezesResetWithinWindow() {
        var policy = DYLiveUpgradeGate()
        _ = sample(&policy, at: 0, pictures: 0)
        _ = sample(&policy, at: 1, pictures: 1)
        _ = sample(&policy, at: 2, pictures: 1)
        _ = sample(&policy, at: 3, pictures: 2)
        _ = sample(&policy, at: 4, pictures: 2)
        _ = sample(&policy, at: 5, pictures: 3)
        #expect(policy.credit == 3)
        _ = sample(&policy, at: 6, pictures: 3)
        #expect(policy.credit == 0)
    }

    @Test func expiredFreezeDoesNotResetCredit() {
        var policy = DYLiveUpgradeGate()
        _ = sample(&policy, at: 0, pictures: 0)
        _ = sample(&policy, at: 1, pictures: 0)
        _ = sample(&policy, at: 30, pictures: 1)
        _ = sample(&policy, at: 31, pictures: 2)
        _ = sample(&policy, at: 32, pictures: 2)
        _ = sample(&policy, at: 33, pictures: 3)
        _ = sample(&policy, at: 34, pictures: 3)
        #expect(policy.credit == 2)
    }

    @Test func nearestTierMustBeWithinCeilingAndOutOfBackoff() {
        var policy = DYLiveUpgradeGate()
        var history = DYLiveAutomaticSources()
        history.recordTierFailure("SD2", at: 0)
        _ = sample(&policy, at: 0, pictures: 0)
        _ = sample(&policy, at: 2, pictures: 1)
        #expect(sample(&policy, at: 3, pictures: 2, history: history) == .none)
        #expect(sample(&policy, at: 599, pictures: 3, history: history) == .none)
        #expect(sample(&policy, at: 600, pictures: 4, history: history) == .upgrade("SD2"))
        #expect(sample(&policy, at: 601, pictures: 5, current: "HD1") == .none)
        #expect(sample(&policy, at: 602, pictures: 6, current: "HD1", ceiling: "FULL_HD1") == .upgrade("FULL_HD1"))
        #expect(sample(&policy, at: 603, pictures: 7, available: ["HD1", "FULL_HD1"]) == .upgrade("HD1"))
    }

    @Test(arguments: [true, false])
    func cellularUpgradeFromSD1RequiresSD2(sd2Available: Bool) {
        var policy = DYLiveUpgradeGate()
        let ceiling = DYLiveAdaptiveQuality.NetworkClass.cellular.ceiling
        let available: Set<String> = sd2Available ? ["SD1", "SD2", "HD1"] : ["SD1", "HD1"]
        _ = sample(&policy, at: 0, pictures: 0, ceiling: ceiling, available: available)
        _ = sample(&policy, at: 2, pictures: 1, ceiling: ceiling, available: available)
        let decision = sample(&policy, at: 3, pictures: 2, ceiling: ceiling, available: available)
        #expect(policy.credit == 3)
        #expect(decision == (sd2Available ? .upgrade("SD2") : .none))
    }

    private func sample(_ policy: inout DYLiveUpgradeGate, at time: TimeInterval, pictures: Int32?,
                        load: Int = 1, eligible: Bool = true, current: String = "SD1",
                        ceiling: String = "HD1", available: Set<String> = ["SD2", "HD1", "FULL_HD1"],
                        history: DYLiveAutomaticSources = DYLiveAutomaticSources()) -> DYLiveUpgradeGate.Decision {
        policy.sample(at: time, load: load, displayedPictures: pictures, eligible: eligible, current: current,
                      ceiling: ceiling, available: available, history: history, threshold: 3)
    }
}

extension DYLiveAutomaticSourcesTests {
    @Test func backoffStartsWithFirstStallAndCapsPerTier() {
        let previous = URL(string: "https://example.test/previous.m3u8")!
        var history = DYLiveAutomaticSources()
        history.recordDowngrade(from: "HD1", url: previous, to: "SD2", reason: .continuous, at: 0)
        #expect(history.isBlocked(tier: "HD1", at: 599))
        #expect(history.isBlocked(tier: "HD1", at: 600) == false)
        #expect(history.isBlocked(tier: "SD2", at: 0) == false)

        for (start, duration) in [(600.0, 1200.0), (1800.0, 2400.0), (4200.0, 2400.0)] {
            history.recordTierFailure("HD1", at: start)
            #expect(history.isBlocked(tier: "HD1", at: start + duration - 1))
            #expect(history.isBlocked(tier: "HD1", at: start + duration) == false)
        }
        let snapshot = history
        history.retryFailedSources()
        #expect(history.isBlocked(tier: "HD1", at: 4201))
        #expect(snapshot.isBlocked(tier: "HD1", at: 4201))
    }

    @Test func networkMoveHasNoBackoffAndFailedCapIsScopedToSourceTier() {
        let previous = URL(string: "https://example.test/previous.m3u8")!
        var history = DYLiveAutomaticSources()
        history.recordDowngrade(from: "FULL_HD1", url: previous, to: "HD1", reason: .network, at: 0)
        #expect(history.tier == "HD1")
        #expect(history.isBlocked(tier: "FULL_HD1", at: 0) == false)
        history.recordFailedNetworkCap(from: "FULL_HD1")
        history.retryFailedSources()
        #expect(history.permitsNetworkCap(from: "FULL_HD1") == false)
        #expect(history.permitsNetworkCap(from: "HD1"))
    }

    @Test func upgradeCandidateMayRevisitDowngradedURLButRejectsFailuresAndCurrentAlias() {
        let downgraded = URL(string: "https://example.test/downgraded.m3u8")!
        let current = URL(string: "https://example.test/current.m3u8")!
        let failed = URL(string: "https://example.test/failed.m3u8")!
        var history = DYLiveAutomaticSources()
        history.recordDowngrade(from: "HD1", url: downgraded, to: "SD2", reason: .window, at: 0)
        history.recordFailure(failed)
        let saved = history

        #expect(history.permits(tier: "HD1", url: downgraded) == false)
        #expect(history.permitsUpgradeCandidate(url: downgraded, previousURL: current))
        #expect(history.permits(tier: "SD2", url: downgraded) == false)
        #expect(history.permits(tier: "FULL_HD1", url: downgraded) == false)
        #expect(history.permitsUpgradeCandidate(url: current, previousURL: current) == false)
        #expect(history.permitsUpgradeCandidate(url: failed, previousURL: current) == false)

        #expect(saved.tier == "SD2")
        #expect(saved.excludedURLs == [downgraded, failed])
        history.confirmUpgrade(to: "HD1", urls: [downgraded])
        #expect(history.tier == "HD1")
        #expect(history.permits(tier: "HD1", url: downgraded))
        #expect(history.permits(tier: "HD1", url: failed) == false)
    }
}

struct DYLiveAdaptiveTrialOutcomeTests {
    @Test func confirmationRequiresReadinessAndPositivePictureCount() {
        #expect(DYLiveAdaptiveTrialOutcome.canConfirm(ready: false, displayedPictures: 1) == false)
        #expect(DYLiveAdaptiveTrialOutcome.canConfirm(ready: true, displayedPictures: nil) == false)
        #expect(DYLiveAdaptiveTrialOutcome.canConfirm(ready: true, displayedPictures: 0) == false)
        #expect(DYLiveAdaptiveTrialOutcome.canConfirm(ready: true, displayedPictures: 1))
    }

    @Test func singleTargetFailureChargesOnceAndLeavesTheOtherURLForALaterTrial() {
        let flv = URL(filePath: "/target.flv")
        let hls = URL(filePath: "/target.m3u8")
        let previous = URL(filePath: "/playing")
        var trial = DYLiveAdaptiveTrialOutcome(tier: "HD1")
        var history = DYLiveAutomaticSources()
        history.setRecoveryCeilingIfNeeded("SD2")

        history.recordFailure(flv)
        let settled = trial.finishFailure(at: 10, history: &history)
        let duplicate = trial.finishFailure(at: 11, history: &history)

        #expect(settled)
        #expect(duplicate == false)
        #expect(history.excludedURLs == [flv])
        #expect(history.tier == "SD2")
        #expect(history.permits(tier: "SD2", url: previous))
        #expect(history.permits(tier: "HD1", url: hls) == false)
        #expect(history.isBlocked(tier: "HD1", at: 609))
        #expect(history.isBlocked(tier: "HD1", at: 610) == false)
        let nextTarget = [flv, hls].first { history.permitsUpgradeCandidate(url: $0, previousURL: previous) }
        #expect(nextTarget == hls)
    }

    @Test func protocolRetryKeepsTheTrialOpenUntilTheSameCandidateIsExhausted() throws {
        let original = try #require(URL(string: "http://example.test/trial.flv"))
        var transport = DYLiveTransportPolicy.Attempt(url: original, isFLV: true, preferHTTPS: true)
        var trial = DYLiveAdaptiveTrialOutcome(tier: "HD1")
        var history = DYLiveAutomaticSources()
        history.setRecoveryCeilingIfNeeded("SD2")

        func fail(at time: TimeInterval) {
            if transport.consumeFallback(for: transport.id, reason: .timeout) != nil { return }
            history.recordFailure(transport.originalURL)
            _ = trial.finishFailure(at: time, history: &history)
        }

        fail(at: 6)
        #expect(transport.url == original)
        #expect(history.excludedURLs.isEmpty)
        #expect(!history.isBlocked(tier: "HD1", at: 6))

        fail(at: 12)
        fail(at: 13)
        #expect(history.excludedURLs == [original])
        #expect(history.tier == "SD2")
        #expect(history.isBlocked(tier: "HD1", at: 611))
        #expect(!history.isBlocked(tier: "HD1", at: 612))
    }

    @Test func trialMakesNilRecoveryCeilingExplicitUntilConfirmation() {
        var history = DYLiveAutomaticSources()
        let previous = URL(filePath: "/playing")
        let target = URL(filePath: "/target")
        #expect(history.tier == nil)
        history.setRecoveryCeilingIfNeeded("SD2")
        history.setRecoveryCeilingIfNeeded("HD1")
        #expect(history.tier == "SD2")
        #expect(history.permits(tier: "SD2", url: previous))
        #expect(history.permits(tier: "HD1", url: target) == false)
        history.confirmUpgrade(to: "HD1", urls: [target])
        #expect(history.permits(tier: "HD1", url: target))
    }

    @Test func cellularCapPrefersWithinCeilingThenFallsBackToLowerTiers() {
        #expect(DYLiveAdaptiveQuality.networkCapTiers(from: "ORIGION", network: .cellular) == ["SD2", "SD1", "HD1", "FULL_HD1"])
        #expect(DYLiveAdaptiveQuality.networkCapTiers(from: "OTHER", network: .cellular) == ["SD2", "SD1", "HD1", "FULL_HD1"])
        #expect(DYLiveAdaptiveQuality.networkCapTiers(from: "FULL_HD1", network: .cellular) == ["SD2", "SD1", "HD1"])
        #expect(DYLiveAdaptiveQuality.networkCapTiers(from: "HD1", network: .cellular) == ["SD2", "SD1"])
        #expect(DYLiveAdaptiveQuality.networkCapTiers(from: "SD2", network: .cellular).isEmpty)
        #expect(DYLiveAdaptiveQuality.networkCapTiers(from: "SD1", network: .cellular).isEmpty)
        #expect(DYLiveAdaptiveQuality.networkCapTiers(from: "ORIGION", network: .wifi).isEmpty)
        #expect(DYLiveAdaptiveQuality.networkCapTiers(from: "ORIGION", network: .unknown).isEmpty)
        #expect(DYLiveAdaptiveQuality.lowerTiers(after: "ORIGION", available: ["HD1", "SD2", "SD1"]).isEmpty)
    }
}

extension DYLiveUpgradeGateTests {
    @Test func resolvesCandidateAvailabilityOnlyAfterEnoughCredit() {
        var policy = DYLiveUpgradeGate()
        let history = DYLiveAutomaticSources()
        var candidateLookups = 0
        func resolveCandidates() -> Set<String> {
            candidateLookups += 1
            return ["HD1"]
        }

        for time in 0..<3 {
            #expect(policy.sample(at: Double(time), load: 1, displayedPictures: Int32(time), eligible: true,
                                  current: "SD2", ceiling: "HD1", available: resolveCandidates(),
                                  history: history, threshold: 3) == .none)
        }
        #expect(candidateLookups == 0)
        #expect(policy.sample(at: 3, load: 1, displayedPictures: 3, eligible: true,
                              current: "SD2", ceiling: "HD1", available: resolveCandidates(),
                              history: history, threshold: 3) == .upgrade("HD1"))
        #expect(candidateLookups == 1)
    }
}

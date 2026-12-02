#!/usr/bin/env python3
"""Source checks for adaptive quality ownership and DEBUG/Release boundaries."""
import re
import subprocess
import unittest

from live_stall_report import ADAPTIVE_REASONS
from test_live_stall_report import ROOT, release_source


def swift(filename):
    return (ROOT / "DouDuo" / filename).read_text(encoding="utf-8")


# Baseline = the auto-downgrade commit, looked up by subject so the check survives rebases onto new upstream tags.
BASELINE_SUBJECT = "清晰度「自动」在持续卡顿时自动降档"


def baseline_source(filename):
    commits = subprocess.check_output(
        ["git", "log", "--format=%H", "--fixed-strings", "--grep", BASELINE_SUBJECT, "HEAD"],
        cwd=ROOT, text=True).split()
    if len(commits) != 1:
        raise AssertionError(f"expected exactly one baseline commit, found {len(commits)}")
    return subprocess.check_output(["git", "show", f"{commits[0]}:DouDuo/{filename}"], cwd=ROOT, text=True)


class AdaptiveQualityIntegrationTests(unittest.TestCase):
    def test_only_automatic_foreground_vlc_can_downgrade(self):
        model = swift("DouyinLiveRoom.swift")
        gate = model.split("private var canObserveVLCPicture: Bool {", 1)[1].split(
            "private func startPlaybackSampling()", 1)[0]
        for condition in (
            "quality == nil", "ready", "playbackError == nil", "entered", "visible", "!browsing",
            "loadedRoom != nil", "loadedRoom == currentID", "roomRef?.id == currentID",
            "UIApplication.shared.applicationState == .active", "!DDPlayback.shared.coverHold",
            "!suspended", "!audioInterrupted", "!isPausedAfterPiPReturn", "!pipSession.hasTakenOver",
            "!pipSession.isAudibleOwner", "vlc.mediaPlayer?.hasVideoOut == true", "!vlc.stallSwitching",
            "!vlc.hasPendingStart",
            "vlc.acceptsReplacement", "!pipSession.manualRequestInProgress", "vlc.canReplaceWithFreshPlayer",
            "!pipSession.startupPending", "!pipSession.pipActive", "!pipSession.pictureInPictureController.starting",
            "!pipSession.pictureInPictureController.ending",
            "returnToVLCObserver == nil",
            "closedPiPResumeObserver == nil", "retryTask == nil", "vlc.isPlaying", "stallProbe.blocksAdaptation",
        ):
            with self.subTest(condition=condition):
                self.assertIn(condition, gate)
        self.assertNotIn("pipSession.phase == .idle", gate)
        self.assertNotIn("!pipRetryPending", gate)
        downgrade = model.split("private func downgradeAdaptiveQuality(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("guard quality == nil, requiredQuality == nil, adaptiveBlock == nil", downgrade)
        self.assertIn("excludedURLs.insert(source.url)", downgrade)
        self.assertIn("lowerTiers(after: source.quality, available: available)", downgrade)
        self.assertIn("time - cellularObservation.first >= 5", downgrade)
        self.assertIn("automaticSources.permitsNetworkCap(from:", downgrade)
        self.assertIn("DYLiveAdaptiveQuality.networkCapTiers(", downgrade)
        self.assertIn("automaticSources.recordFailedNetworkCap(from:", model)

    def test_shared_native_reader_and_load_identity_are_in_release(self):
        model = "\n".join(release_source(swift("DouyinLiveRoom.swift")))
        stats = "\n".join(release_source(swift("DYLiveMediaStats.swift")))
        for condition in ("DYLibVLCMediaStats.matchesCLayout", "libvlc_media_get_stats",
                          "libVLCMediaDescriptor", "result != 0", "stats: nil", "qos: .utility"):
            self.assertIn(condition, stats)
        for condition in ("self.loadedRoom == room", "self.streamGeneration == generation",
                          "self.vlc.loadID == load", "ObjectIdentifier(currentMedia) == mediaID",
                          "displayedPictures: stats?.displayedPictures"):
            self.assertIn(condition, model)
        self.assertIn("DYLiveMediaStatsSampler.sample(media", model)

    def test_experiment_controls_and_decision_logging_are_debug_only(self):
        for filename, symbols in {
            "DouyinLiveRoom.swift": (
                "DOUDUO_LIVE_ADAPTIVE_DRYRUN", "DOUDUO_LIVE_ADAPTIVE_UPGRADE_SECS",
                'event("autoq"', 'event("autoq-block"', 'event("autoq-trial"'),
            "DYLiveStallProbe.swift": (
                "DOUDUO_LIVE_STALL_AUTOTEST_MODE", "DOUDUO_LIVE_STALL_AUTOTEST_OBSERVE",
                "autoDeadline", "blocksAdaptation"),
            "DYStreamCache.swift": ("DOUDUO_FORCE_CELLULAR",),
        }.items():
            source = swift(filename)
            release = "\n".join(release_source(source))
            for symbol in symbols:
                self.assertIn(symbol, source)
                self.assertNotIn(symbol, release)

    def test_debug_probe_reports_policy_reasons_verbatim(self):
        policy = swift("DYLiveAdaptiveQuality.swift")
        reason = policy.split("enum Reason: String, Equatable {", 1)[1].split("\n    }", 1)[0]
        self.assertEqual({line.split()[1] for line in reason.strip().splitlines()} | {"upgrade"}, ADAPTIVE_REASONS)
        self.assertEqual(ADAPTIVE_REASONS, {"continuous", "window", "network", "upgrade"})
        self.assertIn(r"reason=\(reason.rawValue)", swift("DouyinLiveRoom.swift"))

    def test_selection_commits_after_bridge_acceptance_and_survives_room_restore(self):
        model = swift("DouyinLiveRoom.swift")
        start = model.split("private func startCurrentSource(", 1)[1].split("\n    }", 1)[0]
        downgrade, normal = start.split("if let adaptiveReplacement {", 1)[1].split("} else {", 1)
        self.assertLess(normal.index("guard startVLCSources("), normal.index("automaticSources.accept("))
        self.assertIn("guard startVLCSources(generation: generation, source: source, requireFreshPlayer: true) else { return }", downgrade)
        self.assertLess(downgrade.index("guard startVLCSources("), downgrade.index("sources = adaptiveReplacement.candidates"))
        self.assertLess(downgrade.index("guard startVLCSources("), downgrade.index("automaticSources.recordDowngrade("))
        self.assertNotIn("recordDowngrade(", normal)
        self.assertIn("guard startVLCSources(generation: generation, source: source) else { return }", normal)
        self.assertIn("guard vlc.replace(", model)
        self.assertIn("excluding: automaticSources.excludedURLs", model)
        self.assertIn("currentID == saved.currentID ? automaticSources : saved.automaticSources", model)
        self.assertIn("automaticSources = restoredSources", model)
        self.assertIn("savedFeed?.automaticSources = DYLiveAutomaticSources()", model)
        # Three existing room controls and one landscape drawer chip share the Auto title.
        self.assertEqual(model.count("model.automaticQualityTitle"), 3)
        overlay = swift("DYLiveLandscapeOverlay.swift")
        self.assertEqual(overlay.count("model.automaticQualityTitle"), 1)

    def test_failure_history_and_restart_use_only_the_owned_room_queue(self):
        model = swift("DouyinLiveRoom.swift")
        play = model.split("func play(_ room:", 1)[1].split("func noteVisibleRoom", 1)[0]
        self.assertIn("!vlc.hasPendingStart && DYLivePlaybackGate.shouldRestartSameRoom", play)
        self.assertNotIn("!vlc.stallSwitching", play)
        self.assertIn("if quality == nil, room.id == currentID", play)
        self.assertIn("room.rememberedAutomaticStreams(from: tier, excluding: automaticSources.excludedURLs)", play)
        remembered = model.split("fileprivate func rememberedAutomaticStreams(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("DYLiveAdaptiveQuality.tiers(from: tier)", remembered)
        advance = model.split("private func tryNextSource(", 1)[1].split("func reconnect()", 1)[0]
        self.assertLess(advance.index("automaticSources.recordFailure(failed.url)"), advance.index("filterAutomaticQueue("))
        self.assertIn("if userInitiated, room.id == currentID { automaticSources.retryFailedSources() }", model)
        self.assertIn("if adaptiveReplacement == nil { filterAutomaticQueue() }", model)
        self.assertIn("room.automaticStreams(network: adaptiveNetwork", play)
        neighbors = model.split("func warmNeighbors(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("qualityPolicy(for: rooms[idx]).candidates.first", neighbors)
        ordering = model.split("fileprivate func automaticStreams(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("playableQualityKeys(excluding: excludedURLs)", ordering)
        self.assertLess(ordering.index("startOrder("), ordering.index("liveStreams(for: order, excluding: excludedURLs)"))

    def test_native_sampling_gate_and_notice_load_identity(self):
        model = swift("DouyinLiveRoom.swift")
        handler = model.split("func adaptiveQualityStatsHandler(", 1)[1].split("private func downgradeAdaptiveQuality", 1)[0]
        self.assertIn("guard quality == nil else { return nil }", handler)
        self.assertIn("guard block == nil || needsNotice", handler)
        self.assertIn("notice.generation != generation || notice.load != load", handler)
        self.assertIn("adaptivePolicy.pauseForReplacement()", handler)
        self.assertIn("adaptiveNotice = (generation, vlc.loadID, source.quality)", model)
        for marker in ("private func suspendForBackground()", "private func startVLCSources(", "func stop()"):
            self.assertIn("adaptiveNotice = nil", model.split(marker, 1)[1].split("\n    }", 1)[0])
        probe = swift("DYLiveStallProbe.swift")
        # The DEBUG probe shares its native read with playback and adaptive quality.
        self.assertTrue(probe.startswith("#if DEBUG"))
        self.assertIn("let applyAdaptiveSample = model?.adaptiveStatsHandler(at: time)", probe)
        self.assertIn("applyAdaptiveSample?(read)", probe)
        self.assertIn("applyAdaptiveSample?(nil)", probe)


    def test_trial_owns_only_model_state_and_keeps_lifecycle_recovery(self):
        model, bridge = swift("DouyinLiveRoom.swift"), swift("VLCPlayerBridge.swift")
        for removed in ("cancelAdaptiveReplacement", "recoverCancelledSwitch", "interruptionRecoveryPending",
                        "ignoresCancelledAdaptiveFailure", "cancelAdaptiveSwitch", "cancelUnownedAdaptiveSwitch",
                        "DYLiveAdaptiveTrialBudget", "freshStartAllowed", "startDenied", "readyAt",
                        "handleAdaptiveTrialOutcome", "updateAdaptiveTrialClock", "canObserveAdaptiveTrial", "continuingTrial"):
            self.assertNotIn(removed, model + bridge + swift("DYLiveAdaptiveQuality.swift"))
        self.assertIn("private var replacementToken", bridge)
        self.assertNotIn("replacementToken", model)
        owned = model.split("private var ownedAdaptiveTrial:", 1)[1].split("\n    }", 1)[0]
        for condition in ("trial.room.id == loadedRoom", "trial.room.id == currentID",
                          "trial.generation == streamGeneration", "owner.load == vlc.loadID",
                          "owner.player == ObjectIdentifier(player)", "owner.media == ObjectIdentifier(media)"):
            self.assertIn(condition, owned)
        self.assertIn("if adaptiveTrial?.mediaOwner != nil, ownedAdaptiveTrial == nil { adaptiveTrial = nil }", model)
        trial = model.split("private var ownedAdaptiveTrial:", 1)[1].split("private func recordNetworkCapFailure", 1)[0]
        for call in ("vlc.pause(", "vlc.stop(", "vlc.play(", "rebuildPlayerAfterInterruption(", "retry(", "reconnect("):
            self.assertNotIn(call, trial)
        self.assertNotIn("startCurrentSource(", trial)

    def test_initial_trial_requires_fresh_acceptance_and_only_confirmation_commits(self):
        model = swift("DouyinLiveRoom.swift")
        start = model.split("private func beginAdaptiveTrial(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("adaptiveBlock == nil", start)
        self.assertIn("requireFreshPlayer: true, trial: trial", start)
        self.assertLess(start.index("onAccepted:"), start.index("automaticSources.setRecoveryCeilingIfNeeded("))
        self.assertLess(start.index("setRecoveryCeilingIfNeeded("), start.index("sources = [candidate] + committed"))
        confirm = model.split("private func observeAdaptiveTrialPicture(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("let trial = ownedAdaptiveTrial, let source = sources.first, source.quality == trial.tier, ready", confirm)
        self.assertLess(confirm.index("canConfirm(ready: ready"), confirm.index("automaticSources.confirmUpgrade("))
        self.assertLess(confirm.index("confirmUpgrade("), confirm.index('showQualityNotice("已切到'))
        pip = model.split("private func preparePiPHandoffIfNeeded()", 1)[1].split("#if DEBUG", 1)[0]
        self.assertIn("guard ownedAdaptiveTrial == nil else { return }", pip)

    def test_single_target_failure_uses_normal_fallback(self):
        model = swift("DouyinLiveRoom.swift")
        advance = model.split("private func tryNextSource(", 1)[1].split("\n    }", 1)[0]
        self.assertLess(advance.index("liveCanProgress else { return }"), advance.index("let trial = ownedAdaptiveTrial"))
        self.assertLess(advance.index("automaticSources.recordFailure(failed.url)"), advance.index("finishFailure("))
        self.assertLess(advance.index("finishFailure("), advance.index("startCurrentSource()"))
        self.assertIn("adaptiveTrial = nil", advance)
        handler = model.split("func adaptiveQualityStatsHandler(", 1)[1].split("\n    }", 1)[0]
        self.assertIn(".first(where: { $0.quality == tier })", handler)
        self.assertIn("self.beginAdaptiveTrial(candidate: candidate", handler)
        end = model.split("c.onEnd =", 1)[1].split("\n        }", 1)[0]
        self.assertLess(end.index("self.liveCanProgress else { return }"), end.index("if self.ownedAdaptiveTrial != nil"))
        self.assertLess(end.index("self.tryNextSource(reason: .playback"), end.index("self.playbackError ="))

    def test_trial_picture_observation_only_confirms_the_upgrade(self):
        model = swift("DouyinLiveRoom.swift")
        handler = model.split("func adaptiveQualityStatsHandler(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("self.observeAdaptiveTrialPicture(displayedPictures: stats?.displayedPictures)", handler)
        observe = model.split("private func observeAdaptiveTrialPicture(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("DYLiveAdaptiveTrialOutcome.canConfirm", observe)
        self.assertNotIn("shouldFail", observe)
        self.assertNotIn("tryNextSource(", observe)

    def test_trial_feeds_the_ordinary_stall_detector_before_confirmation(self):
        model = swift("DouyinLiveRoom.swift")
        handler = model.split("func adaptiveQualityStatsHandler(", 1)[1].split("\n    }", 1)[0]
        sample = handler.index("self.adaptivePolicy.sample(")
        trial = handler.index("if trialActive {")
        observe = handler.index("self.observeAdaptiveTrialPicture(")
        self.assertLess(sample, trial)
        self.assertLess(trial, observe)
        self.assertIn("eligible: currentBlock == nil", handler[sample:trial])
        self.assertIn("if sameEpoch, block == nil {", handler[:sample])
        self.assertIn("guard self.adaptiveTrial == nil, self.streamGeneration == generation else { return }", handler[observe:])

    def test_confirmation_rebuilds_the_remembered_queue_without_restarting_the_load(self):
        model = swift("DouyinLiveRoom.swift")
        observe = model.split("private func observeAdaptiveTrialPicture(", 1)[1].split("\n    }", 1)[0]
        self.assertLess(observe.index("automaticSources.confirmUpgrade("), observe.index("sources = room.rememberedAutomaticStreams("))
        self.assertIn("room.liveStreams(for: trial.tier).map", observe)
        self.assertIn("excluding: automaticSources.excludedURLs", observe)
        self.assertIn("current: source", observe)
        self.assertNotIn("resetAdaptiveEvidence()", observe)
        self.assertNotIn("startCurrentSource(", observe)

    def test_stall_wins_the_tick_before_a_due_network_cap(self):
        model = swift("DouyinLiveRoom.swift")
        handler = model.split("func adaptiveQualityStatsHandler(", 1)[1].split("\n    }", 1)[0]
        stall = "if case .downgrade(let reason) = decision,\n               self.downgradeAdaptiveQuality(reason: reason, at: time) { return }"
        cap = "if self.downgradeAdaptiveQuality(reason: .network, at: time) { return }"
        self.assertLess(handler.index(stall), handler.index(cap))

    def test_trial_logging_and_server_tier_labels_are_debug_only(self):
        source = swift("DouyinLiveRoom.swift")
        release = "\n".join(release_source(source))
        self.assertNotIn("logAdaptiveTrial", release)
        self.assertNotIn('failure = vlc.mediaPlayer?.state == .ended', release)
        self.assertNotIn('"no-picture"', release)
        self.assertIn('if noPicture { failure = "no-picture" }', source)
        downgrade = source.split("private func downgradeAdaptiveQuality(", 1)[1].split("\n    }", 1)[0]
        self.assertIn('["FULL_HD1", "HD1", "SD2", "SD1", "ORIGION"].contains(source.quality) ? source.quality : "other"', downgrade)
        self.assertIn(r"from=\(from)", downgrade)
        self.assertNotIn(r"from=\(source.quality)", downgrade)

    def test_preview_and_trial_use_the_baseline_watchdog_and_error_gate(self):
        model = swift("DouyinLiveRoom.swift")
        baseline = baseline_source("DouyinLiveRoom.swift")
        https_first_additions = {
            "    private func armSourceTimeout(": (
                ", let eventLoad = sourceLoad",
                ",\n                  !flv || (self.sourceLoad == eventLoad && controller.loadID == eventLoad.loadID)",
                "            if self.retryHTTP(after: .timeout, from: eventLoad) { return }\n",
            ),
            "        c.onError =": (
                "            // The bridge checks the emitting player's callback epoch before invoking this closure.\n",
                "                  let load = self.sourceLoad, load.loadID == c.loadID,\n",
                "            if self.retryHTTP(after: .error, from: load) { return }\n",
            ),
            "    func leaveRoom() {": (
                "        fallbackMemo = .init()\n",
            ),
        }
        for begin, end in (
            ("    private func armSourceTimeout(", "    /// 沿用当前会话之后"),
            ("        c.onError =", "        c.onEnd ="),
            ("    private func tryNextSource(", "              liveCanProgress else { return }"),
            ("    func leaveRoom() {", "\n    }"),
        ):
            with self.subTest(section=begin):
                actual = model.split(begin, 1)[1].split(end, 1)[0]
                for addition in https_first_additions.get(begin, ()):
                    self.assertEqual(actual.count(addition), 1, addition)
                    actual = actual.replace(addition, "", 1)
                if begin == "    private func tryNextSource(":
                    actual = actual.replace(", noPicture: Bool = false", "", 1)
                self.assertEqual(actual, baseline.split(begin, 1)[1].split(end, 1)[0])
        assignment = model.split("controller.onMediaAssigned =", 1)[1].split("\n            }", 1)[0]
        assignment = assignment.split("let assignedAt = ProcessInfo.processInfo.systemUptime", 1)[1]
        self.assertIn("adaptiveTrial?.mediaOwner = (controller.loadID, ObjectIdentifier(player), ObjectIdentifier(media))", assignment)
        self.assertNotIn("return", assignment)
        self.assertIn("self.armSourceTimeout(", assignment)
        warmed = model.split("private func adoptWarm(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(warmed.count("armSourceTimeout("), 1)
        self.assertEqual(model.count("armSourceTimeout("), 3)

    def test_bridge_keeps_the_baseline_outside_acceptance_and_interruption_lifecycle(self):
        bridge = swift("VLCPlayerBridge.swift")
        baseline = baseline_source("VLCPlayerBridge.swift")
        https_first_acceptance = (
            "        // Bind the next owner before either path can assign media or begin stopping the old load.\n"
            "        onAccepted?()\n"
        )
        self.assertEqual(bridge.count(https_first_acceptance), 1)
        normalize = bridge.replace(", onAccepted: (() -> Void)? = nil", "", 1).replace(
            https_first_acceptance, "", 1)
        # The interruption lifecycle changes have their own checks in test_live_stall_followups.py.
        # The rebased baseline already counts the retired-player release.
        normalize = normalize.replace("        // 换档/换台退下来的旧播放器也算进上游 v1.7.2 的释放计数：卡住的释放要能挡住直播预热（DYFeedLiveWarm.allowed）。\n", "", 1)
        # test_audio_guard.py checks the warm-retirement token through this existing release path.
        for line in (
            "    var retiredAudioRelease: DDAudioSessionGuard.RetiredRelease?\n",
            "        let audioProtection = retiredAudioRelease\n",
            "            audioProtection?.releaseStarted()\n",
            "            defer { audioProtection?.finish() }\n",
        ):
            self.assertEqual(normalize.count(line), 1)
            normalize = normalize.replace(line, "", 1)
        normalize = normalize.replace("    var onDrawableHandoffComplete: (() -> Void)?\n", "", 1)
        normalize = normalize.replace("    private var prefersFreshPlayerAfterInterruption = false\n", "", 1)
        normalize = normalize.replace("        prefersFreshPlayerAfterInterruption = false\n", "", 2)
        normalize = normalize.replace("(mediaPlayer?.media != nil || prefersFreshPlayerAfterInterruption)\n           ",
                                      "mediaPlayer?.media != nil", 1)
        normalize = normalize.replace("        if prefersFreshPlayerAfterInterruption {\n"
                                      '            ddWrite("DDLIVE_TRACE PLAYER-REBUILD-FALLBACK")\n'
                                      "        }\n", "", 1)
        normalize = normalize.replace("                if interruptionRebuild {\n"
                                      "                    failInterruptionRebuild()\n"
                                      "                } else if stopInFlight || replacement != nil {",
                                      "                if stopInFlight || replacement != nil {", 1)
        normalize = normalize.replace("Task { @MainActor in installFreshPlayer(epoch: epoch) }",
                                      "Task { @MainActor in installFreshPlayer() }", 1)
        normalize, count = re.subn(r"(?m)^    private func failInterruptionRebuild\(\) \{\n[\s\S]*?^    \}\n\n",
                                   "", normalize)
        self.assertEqual(count, 1)
        for name in ("rebuildPlayerAfterInterruption", "installFreshPlayer", "completeHandoff", "stop"):
            pattern = rf"(?m)^    (?:private )?func {name}\([^\n]*\n[\s\S]*?^    \}}\n"
            normalize, actual_count = re.subn(pattern, "", normalize)
            baseline, baseline_count = re.subn(pattern, "", baseline)
            self.assertEqual((actual_count, baseline_count), (1, 1), name)
        self.assertEqual(normalize, baseline)
        replace = bridge.split("func replace(url:", 1)[1].split("private func replaceWithFreshPlayer", 1)[0]
        self.assertLess(replace.index("guard !requireFreshPlayer || useFreshPlayer"), replace.index("onAccepted?()"))
        self.assertLess(replace.index("onAccepted?()"), replace.index("replaceWithFreshPlayer("))

    def test_picker_availability_validates_each_tier_independently(self):
        model = swift("DouyinLiveRoom.swift")
        picker = model.split("private var availableQualities:", 1)[1].split("\n    }", 1)[0]
        self.assertIn("room.playableQualityKeys()", picker)
        playable = model.split("fileprivate func playableQualityKeys(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("liveStreams(for: [$0], excluding: excludedURLs)", playable)

    def test_cap_failure_requires_live_progress_and_trial_title_uses_committed_tier(self):
        model = swift("DouyinLiveRoom.swift")
        for marker in ("c.onEnd =", "private func tryNextSource("):
            section = model.split(marker, 1)[1].split("recordNetworkCapFailure()", 1)[0]
            self.assertIn("liveCanProgress else { return }", section)
        title = model.split("var automaticQualityTitle:", 1)[1].split("\n    }", 1)[0]
        self.assertIn("adaptiveTrial?.previous.quality ?? playingQuality", title)

    def test_dry_run_skips_the_source_change_and_history(self):
        model = swift("DouyinLiveRoom.swift")
        dry_runs = model.split("if Self.adaptiveDryRun {")[1:]
        self.assertEqual(len(dry_runs), 2)
        for section in dry_runs:
            body = section.split("#endif", 1)[0]
            self.assertIn("resetAdaptiveEvidence()", body)
            self.assertIn("return", body)
            self.assertNotIn("automaticSources", body)
            self.assertNotIn("startCurrentSource(", body)
            self.assertNotIn("startVLCSources(", body)



if __name__ == "__main__":
    unittest.main()

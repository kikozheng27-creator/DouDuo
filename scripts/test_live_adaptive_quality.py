#!/usr/bin/env python3
"""Source checks for adaptive quality ownership and DEBUG/Release boundaries."""
import unittest

from live_stall_report import ADAPTIVE_REASONS
from test_live_stall_report import ROOT, release_source


def swift(filename):
    return (ROOT / "DouDuo" / filename).read_text(encoding="utf-8")


class AdaptiveQualityIntegrationTests(unittest.TestCase):
    def test_only_automatic_foreground_vlc_can_downgrade(self):
        model = swift("DouyinLiveRoom.swift")
        gate = model.split("private var canObserveAdaptivePicture: Bool {", 1)[1].split(
            "private func startAdaptiveSampling()", 1)[0]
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
            "DouyinLiveRoom.swift": ("DOUDUO_LIVE_ADAPTIVE_DRYRUN", 'event("autoq"', 'event("autoq-block"'),
            "DYLiveStallProbe.swift": ("DOUDUO_LIVE_STALL_AUTOTEST_MODE", "autoDeadline", "blocksAdaptation"),
        }.items():
            source = swift(filename)
            release = "\n".join(release_source(source))
            for symbol in symbols:
                self.assertIn(symbol, source)
                self.assertNotIn(symbol, release)

    def test_debug_probe_reports_policy_reasons_verbatim(self):
        policy = swift("DYLiveAdaptiveQuality.swift")
        reason = policy.split("enum Reason: String, Equatable {", 1)[1].split("\n    }", 1)[0]
        self.assertEqual({line.split()[1] for line in reason.strip().splitlines()}, ADAPTIVE_REASONS)
        self.assertEqual(ADAPTIVE_REASONS, {"continuous", "window"})
        self.assertIn(r"reason=\(reason.rawValue)", swift("DouyinLiveRoom.swift"))

    def test_selection_commits_after_bridge_acceptance_and_survives_room_restore(self):
        model = swift("DouyinLiveRoom.swift")
        start = model.split("private func startCurrentSource(", 1)[1].split("\n    }", 1)[0]
        self.assertLess(start.index("guard startVLCSources("), start.index("automaticSources.accept("))
        self.assertIn("requireFreshPlayer: adaptiveReplacement != nil", start)
        self.assertIn("guard vlc.replace(", model)
        self.assertIn("excluding: automaticSources.excludedURLs", model)
        self.assertIn("currentID == saved.currentID ? automaticSources : saved.automaticSources", model)
        self.assertIn("automaticSources = restoredSources", model)
        self.assertIn("savedFeed?.automaticSources = DYLiveAutomaticSources()", model)
        self.assertEqual(model.count("model.automaticQualityTitle"), 3)

    def test_failure_history_and_restart_use_only_the_owned_room_queue(self):
        model = swift("DouyinLiveRoom.swift")
        play = model.split("func play(_ room:", 1)[1].split("func noteVisibleRoom", 1)[0]
        self.assertIn("!vlc.hasPendingStart && DYLivePlaybackGate.shouldRestartSameRoom", play)
        self.assertNotIn("!vlc.stallSwitching", play)
        self.assertIn("if quality == nil, room.id == currentID", play)
        self.assertIn("DYLiveAdaptiveQuality.tiers(from: tier)", play)
        advance = model.split("private func tryNextSource(", 1)[1].split("func reconnect()", 1)[0]
        self.assertLess(advance.index("automaticSources.recordFailure(failed.url)"), advance.index("filterAutomaticQueue()"))
        self.assertIn("if userInitiated, room.id == currentID { automaticSources.retryFailedSources() }", model)
        self.assertIn("if adaptiveReplacement == nil { filterAutomaticQueue() }", model)

    def test_native_sampling_gate_and_notice_load_identity(self):
        model = swift("DouyinLiveRoom.swift")
        self.assertIn("guard quality == nil, adaptiveSamplingTask == nil", model)
        handler = model.split("func adaptiveStatsHandler(", 1)[1].split("private func downgradeAdaptiveQuality", 1)[0]
        self.assertIn("guard quality == nil else { return nil }", handler)
        self.assertIn("guard block == nil || needsNotice", handler)
        self.assertIn("notice.generation != generation || notice.load != load", handler)
        self.assertIn("adaptivePolicy.pauseForReplacement()", handler)
        self.assertIn("adaptiveNotice = (generation, vlc.loadID, source.quality)", model)
        for marker in ("private func suspendForBackground()", "private func startVLCSources(", "func stop()"):
            self.assertIn("adaptiveNotice = nil", model.split(marker, 1)[1].split("\n    }", 1)[0])
        probe = swift("DYLiveStallProbe.swift")
        # The DEBUG probe keeps reading stats for every tier (diagnostics); it only feeds the policy when the
        # model hands out a handler, and the whole probe is compiled out of Release.
        self.assertTrue(probe.startswith("#if DEBUG"))
        self.assertIn("let applyAdaptiveSample = model?.adaptiveStatsHandler(at: time)", probe)
        self.assertIn("applyAdaptiveSample?(read)", probe)
        self.assertIn("applyAdaptiveSample?(nil)", probe)



if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Check the FLV transport policy's integration boundaries without requesting media."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1] / "DouDuo"


def source(name):
    return (ROOT / name).read_text(encoding="utf-8")


def method(code, declaration):
    return code.split(declaration, 1)[1].split("\n    }", 1)[0]


class LiveHTTPSFirstTests(unittest.TestCase):
    room = source("DouyinLiveRoom.swift")
    bridge = source("VLCPlayerBridge.swift")
    policy = source("DYLiveTransportPolicy.swift")

    def assert_order(self, code, *parts):
        offset = 0
        for part in parts:
            next_offset = code.find(part, offset)
            self.assertNotEqual(next_offset, -1, f"missing or out of order: {part}")
            offset = next_offset + len(part)

    def assert_retry_short_circuits(self, code, cause, load, terminal_reason):
        retry = re.escape(f"if self.retryHTTP(after: .{cause}, from: {load}) {{ return }}")
        terminal = re.escape(f"self.tryNextSource(reason: .{terminal_reason}, generation: ")
        self.assertRegex(code, rf"(?m)^( +){retry}\n\1{terminal}")
        self.assertEqual(code.count("tryNextSource("), 1)

    def test_vlc_load_is_the_rewrite_boundary(self):
        self.assertIn("isFLV && preferHTTPS", self.policy)
        self.assertIn('url.pathExtension.lowercased() != "m3u8"', self.policy)
        start = method(self.room, "private func startVLCSources(")
        self.assert_order(start, "retry?.transport ?? source.transportAttempt(fallbackMemo: fallbackMemo)",
                          "vlc.replace(url: transport.url")
        self.assertNotIn("transportAttempt", method(self.room, "private func startCurrentSource("))
        for entry in ("private func beginAdaptiveTrial(", "private func suspendForBackground()",
                      "private func fallbackFromHLSToVLC("):
            self.assertIn("startVLCSources(", method(self.room, entry))
        replay = method(self.bridge, "private func replayStoppedMediaIfNeeded(")
        self.assertIn("play(url: job.url", replay)
        self.assertNotIn("transportAttempt", replay)

    def test_pip_uses_original_hls_asset(self):
        handoff = method(self.room, "private func preparePiPHandoffIfNeeded(manual: Bool)")
        self.assertIn("DYMedia.liveAsset(url)", handoff)
        self.assertNotIn("transport", handoff.lower())
        asset = method(source("ShortVideoPlayer.swift"), "static func liveAsset(")
        self.assertIn("AVURLAsset(url: url", asset)
        self.assertNotIn("transport", asset.lower())

    def test_failures_try_http_before_the_existing_recovery(self):
        error = self.room.split("c.onError =", 1)[1].split("c.onEnd =", 1)[0]
        self.assert_order(error, "load.loadID == c.loadID", "retryHTTP(after: .error")
        self.assert_retry_short_circuits(error, "error", "load", "playback")
        emitted = method(self.bridge, "nonisolated func mediaPlayerStateChanged(")
        self.assert_order(emitted, "let epoch = callbackEpoch.current", "Task { @MainActor",
                          "guard epoch == callbackEpoch.current, activePlayer.accepts", "onError?()")
        timeout = method(self.room, "private func armSourceTimeout(")
        self.assert_order(timeout, "let eventLoad = sourceLoad", "let deadline = assignedAt + (flv ? 6 : 10)",
                          "self.sourceLoad == eventLoad", "retryHTTP(after: .timeout")
        self.assert_retry_short_circuits(timeout, "timeout", "eventLoad", "timeout")
        stats = method(self.room, "private func playbackStatsHandler(")
        self.assert_order(stats, "let eventLoad = sourceLoad", "self.sourceLoad == eventLoad",
                          "retryHTTP(after: .watchdog", "tryNextSource(", "applyAdaptive?(read)")
        self.assert_retry_short_circuits(stats, "watchdog", "eventLoad", "playback")

    def test_picture_ends_retry_eligibility_and_recovery_excludes_downgrade_network_and_ended(self):
        progress = self.room.split("c.onProgress =", 1)[1].split("c.onVideoSize =", 1)[0]
        self.assertNotIn("sourceAttempt", progress)
        stats = method(self.room, "private func playbackStatsHandler(")
        self.assert_order(stats, "self.sourceLoad == eventLoad", "ObjectIdentifier(currentMedia) == mediaID",
                          "self.sourceAttempt?.noteDisplayedPictures(read?.stats?.displayedPictures)",
                          "retryHTTP(after: .watchdog")
        note = method(self.policy, "mutating func noteDisplayedPictures(")
        self.assertIn("if let count, count > 0 { hasShownPicture = true }", note)
        consume = method(self.policy, "mutating func consumeFallback(")
        self.assertIn("guard id == attemptID, mayFallback, !hasShownPicture else { return nil }", consume)
        downgrade = method(self.room, "private func downgradeAdaptiveQuality(")
        self.assert_order(downgrade, "if reason == .network", "excludedURLs.insert(source.url)",
                          "startCurrentSource(adaptiveReplacement:")
        self.assertNotIn("retryHTTP", downgrade)
        ended = self.room.split("c.onEnd =", 1)[1].split("private func unbind(", 1)[0]
        self.assertIn("self.tryNextSource(reason: .playback", ended)
        self.assertNotIn("retryHTTP", ended)
        self.assertCountEqual(re.findall(r"retryHTTP\(after: \.(\w+)", self.room), ["error", "timeout", "watchdog"])

    def test_retry_commits_after_acceptance_and_rebinds_trial_and_timers(self):
        retry = method(self.room, "private func retryHTTP(")
        self.assert_order(retry, "guard sourceLoad == load", "load.loadID == vlc.loadID", "vlc.acceptsReplacement", "liveCanProgress",
                          "!audioInterrupted", "pipIdleForVLCPicture",
                          "vlc.mediaPlayer?.state != .ended", "room == currentID", "room == roomRef?.id",
                          "transport.originalURL == source.url else { return false }",
                          "transport.noteDisplayedPictures(vlc.mediaPlayer.media?.statistics.displayedPictures)",
                          "transport.consumeFallback(for: load.attemptID",
                          "let trial = ownedAdaptiveTrial",
                          "return startVLCSources(generation: streamGeneration, source: source, trial: trial, retry: (transport, load))")
        self.assertNotIn("automaticSources", retry)
        self.assertNotIn("sourceAttempt =", retry)
        self.assertNotIn("tryNextSource(", retry)
        pip_gate = method(self.room, "private var pipIdleForVLCPicture: Bool")
        for gate in ("!pipSession.hasTakenOver", "!pipSession.isAudibleOwner", "!pipSession.manualRequestInProgress",
                     "!pipSession.startupPending", "!pipSession.pipActive", "!pipSession.pictureInPictureController.starting"):
            self.assertIn(gate, pip_gate)
        replace = method(self.bridge, "func replace(url:")
        self.assert_order(replace, "guard acceptsReplacement", "guard !requireFreshPlayer || useFreshPlayer",
                          "onAccepted?()", "replaceWithFreshPlayer(", "play(url: url")
        start = method(self.room, "private func startVLCSources(")
        self.assert_order(start, "func configureSourceStart()", "if retry != nil", "fallbackMemo.record(transport)",
                          "retryTask?.cancel()", "adaptiveTrial = trial",
                          "adaptiveTrial?.mediaOwner = nil", "sourceAttempt = transport", "sourceLoad = nil",
                          "controller.onMediaAssigned =", "self.sourceAttempt?.id == transport.id",
                          "self.sourceLoad = SourceLoad(", "self.rebindAdaptiveLoad(",
                          "self.adaptiveTrial?.mediaOwner = ", "self.armSourceTimeout(")
        self.assert_order(start, "onAccepted: configureSourceStart) else {",
                          "if onAccepted == nil { adaptiveTrial = nil }", "return false")
        rebind = method(self.room, "private func rebindAdaptiveLoad(")
        self.assert_order(rebind, "notice.load == previousLoad", "adaptiveNotice = (generation, load",
                          "cap.load == previousLoad", "networkCap = (cap.room, generation, load")
        advance = method(self.room, "private func tryNextSource(")
        self.assert_order(advance, "ownedAdaptiveTrial", "automaticSources.recordFailure(failed.url)",
                          "trial.outcome.finishFailure(")

    def test_same_room_reconnects_share_the_memo_at_vlc_start(self):
        transport = method(self.room, "func transportAttempt(")
        self.assertIn("preferHTTPS: DYLiveHTTPSPreference.enabled, fallbackMemo: fallbackMemo", transport)
        start = method(self.room, "private func startVLCSources(")
        self.assertIn("source.transportAttempt(fallbackMemo: fallbackMemo)", start)
        pip_return = method(self.room, "private func restoreVLCFromPiP(")
        self.assert_order(pip_return, "if returnAction == .reconnectVLC", "startCurrentSource()")
        resume = method(self.room, "private func resumeFromBackground(")
        self.assert_order(resume, "if stoppedForBackground", "let room = roomRef",
                          "loadedRoom = nil", "play(room)", "let away")
        self.assert_order(resume, "vlc.onInterruptionPlayerReady =", "self.loadedRoom = nil",
                          "self.play(room)", "vlc.rebuildPlayerAfterInterruption()")
        self.assertIn("startCurrentSource()", method(self.room, "func play(_ room:"))
        self.assertIn("startVLCSources(", method(self.room, "private func startCurrentSource("))
        suspend = method(self.room, "private func suspendForBackground(")
        self.assert_order(suspend, "if pipSession.hasTakenOver, !pipSession.pipActive", "vlc.mediaPlayer.media == nil",
                          "startVLCSources(generation: streamGeneration, source: source)")
        self.assertIn("startVLCSources(", method(self.room, "private func fallbackFromHLSToVLC("))

        room_id = method(self.room, "@Published var currentID: String?")
        self.assert_order(room_id, "if currentID != oldValue", "fallbackMemo = .init()")
        self.assertIn("fallbackMemo = .init()", method(self.room, "func leaveRoom()"))
        for reset in ("private(set) var streamGeneration = UUID()", "func stop()", "private func beginLiveStream("):
            self.assertNotIn("fallbackMemo", method(self.room, reset))

    def test_identity_and_range_warm_use_their_respective_urls(self):
        candidates = method(self.room, "fileprivate func liveStreams(for keys:")
        self.assertIn("seen.insert(url)", candidates)
        self.assertIn("DYLiveStream(url: url", candidates)
        self.assertNotIn("transport", candidates)
        h264_filter = source("DouyinFeedView.swift").split("const compatibleLiveFLV = ", 1)[1].split("const req", 1)[0]
        self.assertIn("filter(([_, u]) => urls.has(u))", h264_filter)
        current = method(self.room, "private func startCurrentSource(")
        self.assertIn("url: previous.url", current)
        warm = method(self.room, "private func adoptWarm(")
        self.assert_order(warm, "policy.candidates.first == w.source", "sourceAttempt = w.transport",
                          "fallbackMemo.record(w.transport)",
                          "sources = [w.source] + sources.filter { $0.url != w.source.url }",
                          "sourceAttempt?.noteDisplayedPictures(vlc.mediaPlayer.media?.statistics.displayedPictures)")
        ranges = method(self.room, "func warmNeighbors()")
        self.assert_order(ranges, "let requestURL = source.transportAttempt().url",
                          "warmed.insert(requestURL)", "URLRequest(url: requestURL",
                          'setValue("bytes=0-1023", forHTTPHeaderField: "Range")')


if __name__ == "__main__":
    unittest.main()

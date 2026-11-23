#!/usr/bin/env python3
"""Check live interruption rebuilds and post-ready picture recovery."""
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BRIDGE = (ROOT / "DouDuo/VLCPlayerBridge.swift").read_text(encoding="utf-8")
MODEL = (ROOT / "DouDuo/DouyinLiveRoom.swift").read_text(encoding="utf-8")
ADAPTIVE_POLICY = ROOT / "DouDuo/DYLiveAdaptiveQuality.swift"


def method(source, signature):
    return source.split(signature, 1)[1].split("\n    }", 1)[0]


def bridge_method(signature):
    return signature + method(BRIDGE, signature) + "\n    }\n"


SWIFT_STUBS = r'''
import Foundation

@MainActor
enum VLCPlayerCensus { static var releaseBacklog = 0 }

final class VLCMediaPlayer {
    var drawable: Surface?
    var media: URL?
}
final class Surface { var window: Bool? = true }
final class Epoch { var current = 1 }
struct VLCReplacement {
    let url: URL
    let headers: [String: String]
    let cachingMs: Int32
    let token: Int
}
enum DYLivePlaybackGate {
    enum Step { case assignNow }
    static func mediaReplacement(state: Int, stopInFlight: Bool) -> Step { .assignNow }
}

@MainActor
final class Bridge {
    let callbackEpoch = Epoch()
    var mediaPlayer: VLCMediaPlayer! = VLCMediaPlayer()
    var boundSurface: Surface? = Surface()
    var stopWait: Task<Void, Never>?
    var replacementToken = 0
    var replacement: VLCReplacement?
    var pendingStartEpoch: Int?
    var pendingOwned: VLCReplacement?
    var replayIfStopped: Int?
    var interruptionRebuild = true
    var prefersFreshPlayerAfterInterruption = true
    var releasesInFlight = 0
    var forceLegacyReplacement = false
    var stopInFlight = true
    var handoffInFlight = false
    var blocksSurfaceAttachment: Bool { handoffInFlight }
    var acceptsReplacement: Bool { !handoffInFlight && !interruptionRebuild }
    var handoffID = 1
    var isPlaying = false
    var onInterruptionPlayerReady: (() -> Void)?
    var onInterruptionRebuildFailed: (() -> Void)?
    var onDrawableHandoffComplete: (() -> Void)?
    var ordinaryStops = 0
    var ordinaryFailures = 0
    var installs = 0
    var scheduledHandoff: (() -> Void)?
    var onError: (() -> Void)? { { self.ordinaryFailures += 1 } }

    func gateState() -> Int { 0 }
    func armStopDeadline(token: Int) { preconditionFailure("unexpected stop deadline") }
    func play(url: URL, headers: [String: String], cachingMs: Int32, replacementOwner: Int?) {
        mediaPlayer.media = url
    }
    func enqueueHandoff(_ action: @escaping () -> Void) { scheduledHandoff = action }
    func runScheduledHandoff() {
        let action = scheduledHandoff
        scheduledHandoff = nil
        action?()
    }
    func beginStop() { callbackEpoch.current += 1 }
    func finishStopAndReplace() { ordinaryStops += 1 }
    func replayStoppedMediaIfNeeded() { preconditionFailure("unexpected replay") }
    func simulateError() {
        switch true {
        case true:
'''

SWIFT_MODEL = r'''
struct DYLiveRoom { let id: String }
@MainActor
final class UIApplication {
    enum State { case active, inactive, background }
    static let shared = UIApplication()
    var applicationState = State.active
}
@MainActor
final class DDPlayback {
    static let shared = DDPlayback()
    var coverHold = false
    var appIsActive = true
}
@MainActor
final class DYLiveModel {
    let vlc: Bridge
    var streamGeneration = UUID()
    var visible = true
    var browsing = false
    var currentID: String? = "first"
    var roomRef: DYLiveRoom? = DYLiveRoom(id: "first")

    init(vlc: Bridge) { self.vlc = vlc }
'''

SWIFT_EVENTS = r'''
@main
struct Scenarios {
    @MainActor
    static func main() {
        let failed = Bridge()
        var failureCount = 0
        let watchdog = Task { try? await Task.sleep(for: .seconds(10)); return () }
        failed.stopWait = watchdog
        failed.onInterruptionPlayerReady = { preconditionFailure("failed player played") }
        failed.onInterruptionRebuildFailed = { failureCount += 1 }
        failed.simulateError()
        precondition(failureCount == 1 && failed.ordinaryStops == 0 && failed.ordinaryFailures == 0)
        precondition(!failed.interruptionRebuild && !failed.stopInFlight && failed.prefersFreshPlayerAfterInterruption)
        precondition(failed.stopWait == nil && watchdog.isCancelled && failed.onInterruptionPlayerReady == nil)

        let stopped = Bridge()
        let oldEpoch = stopped.callbackEpoch.current
        stopped.stop()
        precondition(!stopped.interruptionRebuild && stopped.stopInFlight && stopped.prefersFreshPlayerAfterInterruption)
        // A second rebuild must not accept the prior epoch's queued install.
        stopped.interruptionRebuild = true
        stopped.simulateInstall(epoch: oldEpoch)
        precondition(stopped.installs == 0)

        let handoff = Bridge()
        handoff.interruptionRebuild = false
        handoff.prefersFreshPlayerAfterInterruption = false
        handoff.handoffInFlight = true
        handoff.onInterruptionPlayerReady = { preconditionFailure("pre-stop playback survived") }
        handoff.stop()
        precondition(handoff.handoffInFlight)
        let model = DYLiveModel(vlc: handoff)
        var starts: [String] = []
        precondition(model.deferInterruptionStart(roomID: "first") { _, room in starts.append(room.id) })
        model.currentID = "latest"
        model.roomRef = DYLiveRoom(id: "latest")
        precondition(model.deferInterruptionStart(roomID: "latest") { _, room in starts.append(room.id) })
        handoff.completeHandoff(id: handoff.handoffID, player: handoff.mediaPlayer)
        handoff.completeHandoff(id: handoff.handoffID, player: handoff.mediaPlayer)
        precondition(starts.isEmpty)
        handoff.runScheduledHandoff()
        handoff.runScheduledHandoff()
        precondition(starts == ["latest"] && !handoff.handoffInFlight && handoff.mediaPlayer.drawable != nil)
        precondition(handoff.onDrawableHandoffComplete == nil)

        let taken = Bridge()
        taken.interruptionRebuild = false
        taken.handoffInFlight = true
        taken.onInterruptionPlayerReady = { preconditionFailure("captured callback ran after stop") }
        taken.completeHandoff(id: taken.handoffID, player: taken.mediaPlayer)
        precondition(taken.onInterruptionPlayerReady == nil && taken.scheduledHandoff != nil)
        taken.stop()
        taken.runScheduledHandoff()

        let fallback = Bridge()
        fallback.interruptionRebuild = false
        fallback.stopInFlight = false
        let reusedPlayer = fallback.mediaPlayer
        for appState in [UIApplication.State.inactive, .background, .active] {
            UIApplication.shared.applicationState = appState
            fallback.releasesInFlight = appState == .active ? 3 : 0
            let source = URL(fileURLWithPath: "/stream/\(appState)")
            precondition(fallback.replace(url: source))
            precondition(fallback.mediaPlayer === reusedPlayer && fallback.mediaPlayer.media == source)
            precondition(fallback.prefersFreshPlayerAfterInterruption)
        }
        fallback.simulateError()
        precondition(fallback.ordinaryFailures == 1)
        fallback.releasesInFlight = 2
        VLCPlayerCensus.releaseBacklog = 3
        let cappedSource = URL(fileURLWithPath: "/stream/shared-release-cap")
        precondition(fallback.replace(url: cappedSource))
        precondition(fallback.mediaPlayer === reusedPlayer && fallback.mediaPlayer.media == cappedSource)
        VLCPlayerCensus.releaseBacklog = 2
        let source = URL(fileURLWithPath: "/stream/fresh")
        precondition(fallback.replace(url: source))
        precondition(fallback.mediaPlayer !== reusedPlayer && fallback.mediaPlayer.media == source)
        precondition(!fallback.prefersFreshPlayerAfterInterruption)
    }
}
'''


class InterruptionRebuildTests(unittest.TestCase):
    def test_swift_error_stop_handoff_and_replacement_sequences(self):
        state_changed = method(BRIDGE, "func mediaPlayerStateChanged(")
        error = state_changed.split("case .error:", 1)[1].split("case .stopped:", 1)[0]
        install = method(BRIDGE, "private func installFreshPlayer(epoch: Int)")
        install_guard = next(line for line in install.splitlines() if line.strip().startswith("guard "))
        defer_signature = "    private func deferInterruptionStart("
        defer_start = "    func deferInterruptionStart(" + method(MODEL, defer_signature) + "\n    }\n"
        complete = bridge_method("    private func completeHandoff(id: Int, player: VLCMediaPlayer)").replace(
            "private func completeHandoff", "func completeHandoff").replace("Task { @MainActor in", "enqueueHandoff {")
        fresh = method(BRIDGE, "    private func replaceWithFreshPlayer(")
        fresh_install = fresh.split("        mediaPlayer = player\n", 1)[1].split("        activePlayer.adopt", 1)[0]
        source = (
            SWIFT_STUBS + error + "        case false: break\n        }\n    }\n"
            + f"    func simulateInstall(epoch: Int) {{\n{install_guard}\n        installs += 1\n    }}\n"
            + bridge_method("    func stop()")
            + bridge_method("    private func failInterruptionRebuild()")
            + complete
            + bridge_method("    var canReplaceWithFreshPlayer: Bool")
            + bridge_method("    func replace(url:")
            + "    func replaceWithFreshPlayer(url: URL, headers: [String: String], cachingMs: Int32) {\n"
            + "        mediaPlayer = VLCMediaPlayer()\n" + fresh_install
            + "        play(url: url, headers: headers, cachingMs: cachingMs, replacementOwner: nil)\n    }\n"
            + "}\n" + SWIFT_MODEL + defer_start + "}\n" + SWIFT_EVENTS
        )
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            (path / "Scenarios.swift").write_text(source, encoding="utf-8")
            subprocess.run(["swiftc", "-parse-as-library", "Scenarios.swift", "-o", "scenarios"],
                           cwd=path, check=True, timeout=60)
            subprocess.run([str(path / "scenarios")], cwd=path, check=True, timeout=5)

    def test_stop_cancels_rebuild_but_preserves_handoff_and_stop_handshake(self):
        stop = method(BRIDGE, "func stop()")
        for cleanup in (
            "replacementToken += 1",
            "replacement = nil",
            "interruptionRebuild = false",
            "onInterruptionPlayerReady = nil",
            "onInterruptionRebuildFailed = nil",
            "onDrawableHandoffComplete = nil",
            "stopWait?.cancel()",
            "stopWait = nil",
        ):
            with self.subTest(cleanup=cleanup):
                self.assertLess(stop.index(cleanup), stop.index("beginStop()"))
        for state in ("handoffInFlight", "handoffID", "stopInFlight", "cancelInterruptionRebuild"):
            self.assertNotIn(state, stop)
        begin_stop = method(BRIDGE, "private func beginStop()")
        self.assertLess(begin_stop.index("callbackEpoch.bump()"), begin_stop.index("mediaPlayer.stop()"))
        self.assertIn("finishStopAndReplace()", begin_stop)
        self.assertIn("stopInFlight = true", begin_stop)

    def test_queued_install_and_watchdog_keep_the_rebuild_epoch(self):
        rebuild = method(BRIDGE, "func rebuildPlayerAfterInterruption()")
        self.assertLess(rebuild.index("callbackEpoch.bump()"), rebuild.index("let epoch = callbackEpoch.current"))
        self.assertLess(rebuild.index("let epoch = callbackEpoch.current"), rebuild.index("Task { @MainActor"))
        self.assertIn("self.installFreshPlayer(epoch: epoch)", rebuild)
        watchdog = rebuild.split("stopWait = Task", 1)[1]
        self.assertLess(watchdog.index("guard !Task.isCancelled, interruptionRebuild, epoch == callbackEpoch.current"),
                        watchdog.index("failInterruptionRebuild()"))
        state_changed = method(BRIDGE, "func mediaPlayerStateChanged(")
        self.assertLess(state_changed.index("let epoch = callbackEpoch.current"),
                        state_changed.index("Task { @MainActor"))
        stopped = state_changed.split("case .stopped:", 1)[1]
        self.assertIn("Task { @MainActor in installFreshPlayer(epoch: epoch) }", stopped)
        self.assertIn("else if stopInFlight || replacement != nil {\n                    finishStopAndReplace()", stopped)
        install = method(BRIDGE, "private func installFreshPlayer(epoch: Int)")
        self.assertLess(install.index("guard epoch == callbackEpoch.current, interruptionRebuild, !handoffInFlight"),
                        install.index("handoffInFlight = true"))

    def test_handoff_finishes_after_stop_but_a_queued_ready_cannot_replay(self):
        handoff = method(BRIDGE, "private func completeHandoff(")
        attach = handoff.split("Task { @MainActor in", 1)[0]
        self.assertIn("guard handoffInFlight, id == handoffID, mediaPlayer === player", attach)
        self.assertNotIn("epoch ==", attach)
        self.assertLess(attach.index("player.drawable = surface"), attach.index("handoffInFlight = false"))
        self.assertIn("let epoch = callbackEpoch.current", attach)
        self.assertIn("let ready = onDrawableHandoffComplete ?? onInterruptionPlayerReady", attach)
        self.assertIn("onDrawableHandoffComplete = nil", attach)
        replay = handoff.split("Task { @MainActor in", 1)[1]
        self.assertLess(replay.index("guard epoch == self.callbackEpoch.current"), replay.index("ready?()"))
        self.assertIn("self.handoffID == id, self.mediaPlayer === player", replay)

    def test_foreground_reconnect_waits_without_consuming_its_marker(self):
        resume = method(MODEL, "private func resumeFromBackground()")
        reconnect = resume.split("if stoppedForBackground {", 1)[1]
        deferred = reconnect.split("stoppedForBackground = false", 1)[0]
        self.assertIn("if action == .reconnect, let roomID = currentID", deferred)
        self.assertIn("deferInterruptionStart(roomID: roomID", deferred)
        self.assertIn("if model.stoppedForBackground { model.resumeFromBackground() }", deferred)
        self.assertTrue(deferred.strip().endswith("}) { return }"))
        self.assertLess(reconnect.index("stoppedForBackground = false"), reconnect.index("play(room)"))
        self.assertLess(resume.index("if pipSession.hasTakenOver"), resume.index("if stoppedForBackground"))

        play = method(MODEL, "func play(_ room: DYLiveRoom?)")
        defer_page = "deferInterruptionStart(roomID: room.id, start: { model, room in model.play(room) }) { return }"
        self.assertLess(play.index(defer_page), play.index("stoppedForBackground = false"))
        self.assertLess(play.index(defer_page), play.index("startCurrentSource()"))
        retry = method(MODEL, "private func deferInterruptionStart(")
        self.assertIn("let handoffInFlight = controller.blocksSurfaceAttachment", retry)
        self.assertIn("let generation = streamGeneration", retry)
        for condition in ("self.vlc === controller", "self.streamGeneration == generation", "self.currentID == roomID", "room.id == roomID",
                          "DDPlayback.shared.appIsActive || UIApplication.shared.applicationState == .active"):
            with self.subTest(condition=condition):
                self.assertLess(retry.index(condition), retry.index("start(self, room)"))
        self.assertIn("controller.onDrawableHandoffComplete = { [weak self, weak controller] in", retry)

    def test_cancelled_or_failed_rebuild_prefers_an_eligible_fresh_player(self):
        rebuild = method(BRIDGE, "func rebuildPlayerAfterInterruption()")
        self.assertLess(rebuild.index("prefersFreshPlayerAfterInterruption = true"), rebuild.index("mediaPlayer.stop()"))
        self.assertNotIn("prefersFreshPlayerAfterInterruption = false", method(BRIDGE, "func stop()"))
        self.assertNotIn("prefersFreshPlayerAfterInterruption = false",
                         method(BRIDGE, "private func failInterruptionRebuild()"))
        for signature in ("private func installFreshPlayer(", "private func replaceWithFreshPlayer("):
            body = method(BRIDGE, signature)
            self.assertLess(body.index("mediaPlayer = player"), body.index("prefersFreshPlayerAfterInterruption = false"))
        replace = method(BRIDGE, "func replace(url:")
        self.assertLess(replace.index("guard !requireFreshPlayer || useFreshPlayer else { return false }"),
                        replace.index("let job = VLCReplacement"))
        self.assertRegex(replace, r'#if DEBUG\s+if prefersFreshPlayerAfterInterruption\s*\{\s*'
                                  r'ddWrite\("DDLIVE_TRACE PLAYER-REBUILD-FALLBACK"\)')
        can_replace = method(BRIDGE, "var canReplaceWithFreshPlayer: Bool")
        self.assertIn("releasesInFlight < 3", can_replace)


SWIFT_PICTURE_SCENARIOS = r'''
@main struct PictureScenarios {
    private static func tick(_ policy: inout DYLivePictureWatchdog, at time: Int, pictures: Int32? = 1,
                             output: Bool = true, buffering: Bool = false, eligible: Bool = true) -> Bool {
        policy.sample(at: Double(time), displayedPictures: pictures, hasVideoOut: output,
                      buffering: buffering, eligible: eligible)
    }

    static func main() {
        var steady = DYLivePictureWatchdog(assignedAt: 0)
        for time in 0...30 {
            precondition(!tick(&steady, at: time, pictures: Int32(time + 1)))
        }

        var flapping = DYLivePictureWatchdog(assignedAt: 0)
        var trial = DYLiveAdaptiveTrialOutcome(tier: "HD1")
        var history = DYLiveAutomaticSources()
        for time in 0...25 {
            let pictures: Int32? = time % 3 == 0 ? nil : 0
            let recovered = tick(&flapping, at: time, pictures: pictures, output: time % 2 == 0)
            precondition(recovered == (time == 20))
            if recovered {
                precondition(trial.finishFailure(at: Double(time), history: &history))
                precondition(!trial.finishFailure(at: Double(time), history: &history))
            }
        }
        precondition(history.isBlocked(tier: "HD1", at: 619))
        precondition(!history.isBlocked(tier: "HD1", at: 620))

        var seenAtReady = DYLivePictureWatchdog(assignedAt: 0)
        seenAtReady.noteVideoOutput()
        for time in 0...39 {
            precondition(!tick(&seenAtReady, at: time, pictures: nil, output: false))
        }
        precondition(!tick(&seenAtReady, at: 40, pictures: 0, output: false))
        for time in 41...51 {
            precondition(tick(&seenAtReady, at: time, pictures: nil, output: false) == (time == 50))
        }

        var busy = DYLivePictureWatchdog(assignedAt: 0)
        precondition(!busy.sample(at: 18.2, displayedPictures: 0, hasVideoOut: true, buffering: false, eligible: true))
        // Busy ticks at 20 and 21 deliver nothing. Apply the read that completed at 20.4 after both.
        precondition(!busy.sample(at: 20.4, displayedPictures: 0, hasVideoOut: true, buffering: false, eligible: true))
        precondition(!tick(&busy, at: 20, pictures: 1), "An older sample cannot reset progress")
        for time in 22...30 {
            precondition(tick(&busy, at: time, pictures: 0) == (time == 30), "The 2.2-second interval earns one second")
        }

        var alternating = DYLivePictureWatchdog(assignedAt: 0)
        precondition(!tick(&alternating, at: 10, pictures: 0))
        for completedAt in stride(from: 12, through: 32, by: 2) {
            // No watchdog sample is delivered for the intervening busy tick.
            precondition(tick(&alternating, at: completedAt, pictures: 0) == (completedAt == 30),
                         "Alternating busy ticks and zero reads still accrue one second per completion")
        }

        for leavePlayback in [false, true] {
            var paused = DYLivePictureWatchdog(assignedAt: 0)
            for time in 10...16 {
                precondition(!tick(&paused, at: time))
            }
            if leavePlayback {
                for time in 17...29 {
                    precondition(!tick(&paused, at: time, eligible: false))
                }
            }
            let due = leavePlayback ? 37 : 34
            for time in 30...(due + 2) {
                precondition(tick(&paused, at: time) == (time == due), "Pause time without discarding it")
            }
        }

        var buffering = DYLivePictureWatchdog(assignedAt: 1)
        var adaptive = DYLiveAdaptiveQuality()
        for time in 0...35 {
            let pictures: Int32 = time == 0 ? 0 : 1
            precondition(tick(&buffering, at: time, pictures: pictures, buffering: time == 12) == (time == 31))
            if time <= 19 {
                precondition(adaptive.sample(at: Double(time), displayedPictures: pictures, eligible: true)
                    == (time == 19 ? .downgrade(.continuous) : .none))
            }
        }

        var resetOnProgress = DYLivePictureWatchdog(assignedAt: 0)
        for time in 10...28 {
            precondition(tick(&resetOnProgress, at: time, pictures: time < 18 ? 1 : 2, buffering: time == 12)
                == (time == 28), "Real progress clears the elapsed time and buffering budget")
        }

        for (output, buffering) in [(false, false), (true, true)] {
            var advancing = DYLivePictureWatchdog(assignedAt: 0)
            advancing.noteVideoOutput()
            for time in 10...45 {
                precondition(!tick(&advancing, at: time, pictures: Int32(time), output: output, buffering: buffering))
            }
        }

        var intermittentStats = DYLivePictureWatchdog(assignedAt: 0)
        for time in 10...45 {
            let pictures: Int32? = time.isMultiple(of: 2) ? 100 + Int32((time - 10) / 2) : nil
            precondition(!tick(&intermittentStats, at: time, pictures: pictures))
        }

        var audioOnly = DYLivePictureWatchdog(assignedAt: 0)
        for time in 0...40 {
            precondition(!tick(&audioOnly, at: time, pictures: 0, output: false, buffering: time > 20))
        }

        var rearmed = DYLivePictureWatchdog(assignedAt: 0)
        for time in 10...35 {
            let recovery = tick(&rearmed, at: time)
            precondition(recovery == (time == 20 || time == 33))
            if time == 20 { rearmed.rearm(at: Double(time)) }
        }
    }
}
'''


class PictureWatchdogTests(unittest.TestCase):
    def test_swift_picture_sequences(self):
        policy = "private struct DYLivePictureWatchdog" + MODEL.split(
            "private struct DYLivePictureWatchdog", 1)[1].split("\nstruct DYLivePlaybackGate", 1)[0]
        continuity = next(line for line in MODEL.splitlines() if "static let continuityWindow:" in line)
        source = "import Foundation\nstruct DYLivePlaybackGate {\n" + continuity + "\n}\n" + policy
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            (path / "PictureScenarios.swift").write_text(source + SWIFT_PICTURE_SCENARIOS, encoding="utf-8")
            subprocess.run(["swiftc", "-parse-as-library", "PictureScenarios.swift", str(ADAPTIVE_POLICY),
                            "-o", "scenarios"], cwd=path, check=True, timeout=60)
            subprocess.run([str(path / "scenarios")], cwd=path, check=True, timeout=5)

    def test_live_watchdog_samples_manual_loads_and_owns_the_recovery_tick(self):
        start = method(MODEL, "private func startPlaybackSampling()")
        self.assertNotIn("quality", start)
        self.assertIn("DYLiveMediaStatsSampler.sample(media", start)
        self.assertIn("apply(nil)", start)
        assignment = MODEL.split("controller.onMediaAssigned =", 1)[1].split("\n            }", 1)[0]
        self.assertIn("self.pictureWatchdog = (controller.loadID, DYLivePictureWatchdog(assignedAt: assignedAt))", assignment)
        adopt = method(MODEL, "private func adoptWarm(")
        self.assertIn("pictureWatchdog = (w.controller.loadID, DYLivePictureWatchdog(assignedAt: w.assignedAt))", adopt)
        self.assertIn("pictureWatchdog?.policy.noteVideoOutput()", adopt)
        handler = method(MODEL, "private func playbackStatsHandler(")
        recovery = handler.index("self.tryNextSource(reason: .playback, generation: generation, noPicture: true)")
        gate = handler[:recovery]
        for check in ("controller === self.vlc", "self.loadedRoom == room", "self.currentID == room",
                      "self.roomRef?.id == room", "self.streamGeneration == generation", "controller.loadID == load", "ObjectIdentifier(currentPlayer) == playerID",
                      "ObjectIdentifier(currentMedia) == mediaID", "self.pictureEpoch == epoch",
                      "if let read, watchPicture", "let eligible = self.canWatchVLCPicture", "eligible: eligible",
                      "sample(at: read.completedAt"):
            self.assertIn(check, gate)
        self.assertIn("let wasBuffering = player.state == .buffering", handler)
        self.assertIn("buffering: wasBuffering || currentPlayer.state == .buffering", gate)
        after_recovery = handler[recovery:handler.index("applyAdaptive?(read)")]
        self.assertIn("if self.streamGeneration == generation, self.vlc.loadID == load", after_recovery)
        self.assertRegex(after_recovery, r"\.policy\.rearm\(.*\)\s+\}\s+return")
        self.assertLess(recovery, handler.index("applyAdaptive?(read)"))

    def test_hidden_or_paused_vlc_has_no_picture_evidence(self):
        watcher_gate = method(MODEL, "private var canWatchVLCPicture: Bool")
        for check in ("canObserveVLCPicture", "pipIdleForVLCPicture", "returnToVLCObserver == nil",
                      "closedPiPResumeObserver == nil", "vlc.isPlaying", "state != .paused"):
            self.assertIn(check, watcher_gate)
        self.assertNotIn("hasVideoOut", watcher_gate)
        self.assertRegex(watcher_gate, r"#if DEBUG\s+if stallProbe\.blocksPictureWatchdog \{ return false \}\s+#endif")
        for signature in ("private func suspendForBackground()", "private func resumeFromBackground()",
                          "private func restoreVLCFromPiP()", "private func handleAudioInterruption("):
            body = method(MODEL, signature)
            self.assertIn("suspendPictureWatchdog()", body)
            self.assertNotIn("policy.rearm(", body)


if __name__ == "__main__":
    unittest.main()

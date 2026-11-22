#!/usr/bin/env python3
"""上游 v1.3.10 的直播清晰度选择必须留在这次集成里。

私人仓库的 DYLiveSourcePlan 不进入公开贡献。本测试锁住仍在使用的
FLV 优先顺序、全局清晰度偏好和菜单绑定。不连网，也不创建播放器。

Run: python3 scripts/test_live_quality.py -v
"""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "DouDuo/DouyinLiveRoom.swift").read_text()


class UpstreamLiveQualityTests(unittest.TestCase):
    def test_upstream_quality_selection_stays(self):
        self.assertNotIn("enum DYLiveSourcePlan", SOURCE)
        self.assertNotIn("func selectQuality", SOURCE)
        # Release 初始化必须经由迁移读取偏好（DEBUG 的 stallSavedQuality 也读这个键，不能拿它充数）。
        self.assertIn("@Published var quality: String? = DYLiveModel.loadSavedQuality()", SOURCE)
        self.assertIn('UserDefaults.standard.set(q, forKey: "douyin_live_quality_v1")', SOURCE)
        self.assertIn("func setQuality(_ q: String?)", SOURCE)
        self.assertIn('["ORIGION": "原画", "FULL_HD1": "蓝光", "HD1": "超清", "SD2": "高清", "SD1": "标清"]', SOURCE)
        self.assertIn('["ORIGION", "FULL_HD1", "HD1", "SD2", "SD1"].filter(available.contains)', SOURCE)
        self.assertIn("for isFLV in [true, false]", SOURCE)
        self.assertIn('let keys = ["HD1", def ?? "", "FULL_HD1", "SD2", "SD1"]', SOURCE)
        menu = SOURCE.split('Menu("清晰度"', 1)[1].split(".accessibilityIdentifier(\"live.room.quality\")", 1)[0]
        self.assertIn("model.setQuality", menu)
        self.assertIn("model.qualityOptions", menu)
        self.assertIn("DYLiveModel.qualityName", menu)
        playback = SOURCE.split("func suspendForBackground()", 1)[1].split("func backToFeatured", 1)[0]
        self.assertNotIn("setQuality", playback)
        self.assertNotIn("qualityOptions", playback)

    def test_saved_quality_migrates_before_model_initialization(self):
        self.assertIn("@Published var quality: String? = DYLiveModel.loadSavedQuality()", SOURCE)
        loader = SOURCE.split("private static func loadSavedQuality(", 1)[1].split("\n    }", 1)[0]
        self.assertIn('let qualityKey = "douyin_live_quality_v1"', loader)
        self.assertIn('let migrationKey = "douyin_live_quality_sd_names_v2"', loader)
        steps = (
            "let saved = defaults.string(forKey: qualityKey)",
            "guard !defaults.bool(forKey: migrationKey) else { return saved }",
            "let migrated = qualityPreservingLegacyLabel(saved)",
            "if migrated != saved { defaults.set(migrated, forKey: qualityKey) }",
            "defaults.set(true, forKey: migrationKey)",
            "return migrated",
        )
        positions = [loader.index(step) for step in steps]
        self.assertEqual(positions, sorted(positions))

        mapping = SOURCE.split("private static func qualityPreservingLegacyLabel(", 1)[1].split("\n    }", 1)[0]
        self.assertIn('case "SD1": return "SD2"', mapping)
        self.assertIn('case "SD2": return "SD1"', mapping)
        self.assertIn("default: return saved", mapping)

    def test_short_video_background_setting_is_separate(self):
        # 短视频「听书模式（后台播放）」在播放页「更多」表层（设置页不重复），跟直播的后台声音是两个独立开关
        feed = (ROOT / "DouDuo/DouyinFeedView.swift").read_text()
        self.assertIn('Toggle(isOn: $bgPlay) { Label("听书模式（后台播放）"', feed)
        self.assertIn('@AppStorage("douyin_bg_play_v1") private var bgPlay', feed)
        settings = (ROOT / "DouDuo/DYSettingsScreen.swift").read_text()
        self.assertNotIn('"douyin_bg_play_v1"', settings)
        live = SOURCE.split("private struct DYLiveRoomPage", 1)[1].split("private struct DYLiveCategories", 1)[0]
        self.assertIn('Toggle("后台播放"', live)
        self.assertNotIn("听书", live)
        self.assertIn("douyin_live_background_sound_v1", SOURCE)


class LiveQualityIntegrationTests(unittest.TestCase):
    def test_room_builds_candidates_once_and_pip_reuses_them(self):
        play = SOURCE.split("func play(_ room:", 1)[1].split("func noteVisibleRoom", 1)[0]
        self.assertIn("let preferredSources = quality.map { quality in", play)
        self.assertIn("return room.liveStreams(for: quality)", play)
        self.assertIn("let remembered = room.rememberedAutomaticStreams(from: tier, excluding: automaticSources.excludedURLs)", play)
        self.assertIn("roomSources = quality == nil ? room.automaticStreams(network: adaptiveNetwork) : room.liveStreams", play)
        remembered = SOURCE.split("fileprivate func rememberedAutomaticStreams(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("guard let current else { return liveStreams(for: tiers, excluding: excludedURLs) }", remembered)
        self.assertIn("DYLiveQualityPolicy(sources: roomSources, preferredSources: preferredSources)", play)
        self.assertIn("sources = policy.candidates", play)
        returned = SOURCE.split("if returnAction == .reconnectVLC {", 1)[1].split("else if", 1)[0]
        self.assertIn("startCurrentSource()", returned)
        failed = SOURCE.split("private func fallbackFromHLSToVLC(", 1)[1].split("private func activatePlaybackSession", 1)[0]
        self.assertIn("let source = sources.first", failed)
        closed = SOURCE.split("if stoppedForBackground {", 1)[1].split("let away", 1)[0]
        self.assertLess(closed.index("stoppedForBackground = false"), closed.index("play(room)"))

    def test_hls_deadlines_use_the_first_valid_assignment_and_survive_replay(self):
        start = SOURCE.split("private func startVLCSources(", 1)[1].split("private func fallbackFromHLSToVLC(", 1)[0]
        reset, assigned = start.split("controller.onMediaAssigned =", 1)
        self.assertIn("startupAnchor = nil", reset)
        self.assertIn("let assignedAt = ProcessInfo.processInfo.systemUptime", assigned)
        self.assertIn("assignedAt: assignedAt", assigned)
        timer = SOURCE.split("private func armSourceTimeout(", 1)[1].split("private func armResumeWatch(", 1)[0]
        anchor_guard = 'guard startupAnchor == nil else { return }'
        # 入口不看 ready（旧流进度回调可能先置真）；到点时由 canHandleStartupTimeout 检查。
        self.assertNotIn("guard !ready", timer.split(anchor_guard, 1)[0])
        self.assertIn("!ready", SOURCE.split("private func canHandleStartupTimeout(", 1)[1].split("}", 1)[0])
        self.assertLess(timer.index(anchor_guard), timer.index("startupAnchor = assignedAt"))
        self.assertLess(timer.index(anchor_guard), timer.index("retryTask?.cancel()"))
        self.assertIn("let deadline = assignedAt + (flv ? 6 : 10)", timer)
        self.assertIn("let finalDeadline = assignedAt + 20", timer)
        self.assertIn("player.hasVideoOut", timer)
        self.assertIn("![.ended, .error].contains(player.state)", timer)
        self.assertEqual(timer.count("self.canHandleStartupTimeout("), 2)
        for condition in ("!Task.isCancelled", "currentID == loadedRoom", "self.startedAt == startedAt",
                          "!ready", "acceptEvent(", "liveCanProgress"):
            self.assertIn(condition, timer.split("private func canHandleStartupTimeout(", 1)[1])
        ended = SOURCE.split("c.onEnd =", 1)[1].split("func load(", 1)[0]
        self.assertNotIn("retryTask", ended)

    def test_autotest_starts_on_initial_failure_and_budgets_from_assignment(self):
        probe = (ROOT / "DouDuo/DYLiveStallProbe.swift").read_text()
        self.assertIn('private static let qualities = ["SD2", "HD1", "FULL_HD1"]', probe)
        self.assertIn('private static let knownQualities = Set(qualities + ["ORIGION", "SD1"])', probe)
        assignment = probe.split("func mediaAssigned(", 1)[1].split("func firstFrame()", 1)[0]
        self.assertIn("test.mediaDeadline == nil", assignment)
        self.assertIn("now < test.assignmentDeadline", assignment)
        self.assertIn("test.mediaDeadline = now + Self.stepTimeout", assignment)
        self.assertIn("private static let stepTimeout: TimeInterval = 40", probe)
        step = probe.split("private func nextStep()", 1)[1].split("private func clearTest()", 1)[0]
        self.assertIn("test.assignmentDeadline = DYLiveStallLog.uptime + Self.stepTimeout", step)
        self.assertIn("else if now >= test.deadline", probe)
        self.assertIn("ev=autotest-step-timeout", probe)
        self.assertIn("model.playbackError != nil", probe.split("private func advanceTest(", 1)[1])
        stopped = probe.split("func sourceStopped(", 1)[1].split("func playbackStopped()", 1)[0]
        self.assertIn("if !awaitsAutotest { stopSampling() }", stopped)
        self.assertIn("if let reason { failStep(reason: reason) }", stopped)
        self.assertNotIn("test.firstFrame != nil", stopped)


if __name__ == "__main__":
    unittest.main()

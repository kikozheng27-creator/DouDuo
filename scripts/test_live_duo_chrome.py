#!/usr/bin/env python3
"""直播间 Duo 姿态下的三处界面回归（2026-11-21 真机）。源码检查，不启动模拟器。

1. VLC 渲染层带铺满缩放时被 SwiftUI 设 frame，bounds 会缩成 1/s，回前台后画面缩在中间。
2. 清屏「返回」胶囊要上报给 READY 胶囊避让，桌面半折时两者不能重叠。
3. 分屏时「换清晰度」选项放进功能区，系统弹窗只在整屏用。

Run: python3 scripts/test_live_duo_chrome.py -v
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BRIDGE = (ROOT / "DouDuo/VLCPlayerBridge.swift").read_text()
ROOM = (ROOT / "DouDuo/DouyinLiveRoom.swift").read_text()


class VLCSurfaceFrameTests(unittest.TestCase):
    def test_fill_keeps_scale_off_the_views_frame_and_bounds(self):
        view = BRIDGE.split("final class VLCPlayerUIView", 1)[1].split("// MARK: - VLC 播放控制器", 1)[0]
        fill = view.split("func applyFill()", 1)[1]
        reset = fill.index("layer.transform = CATransform3DIdentity")
        apply = fill.index("layer.sublayerTransform = t")
        self.assertLess(reset, apply)
        # 上游把铺满缩放放到子层，UIKit 可以照常设置 frame，drawable 不换视图。
        self.assertNotIn("override var frame: CGRect", view)
        self.assertNotIn("layer.transform = t", fill)
        self.assertIn("layer.sublayerTransform = CATransform3DIdentity", fill)
        self.assertNotIn("drawable", fill)


class ReadyBadgeObstacleTests(unittest.TestCase):
    def test_restore_capsule_and_header_report_the_same_obstacle(self):
        page = ROOM.split("private struct DYLiveRoomPage", 1)[1].split("private struct DYLiveCategories", 1)[0]
        self.assertRegex(page, re.compile(r'cleanRestoreButton\s*\.background \{ pipBadgeObstacle \}'))
        self.assertRegex(page, re.compile(r'header\(showsClose: !closeOnBottom\)\s*\.background \{ pipBadgeObstacle \}'))
        self.assertEqual(page.count("DYLivePiPHeaderBoundsKey.self"), 1)


class QualityOptionsPlacementTests(unittest.TestCase):
    def test_split_layouts_use_the_interaction_pane_panel(self):
        self.assertIn("if shown.layout != .existing, let request = qualityDialog {", ROOM)
        self.assertIn("qualityPanel(request, pane: shown.interaction)", ROOM)
        self.assertIn("get: { shown.layout == .existing ? qualityDialog : nil }", ROOM)
        self.assertEqual(ROOM.count('.confirmationDialog("换清晰度"'), 1)
        panel = ROOM.split("private func qualityPanel", 1)[1].split("private func applyQuality", 1)[0]
        # 面板里的选项和系统弹窗走同一个入口，仍受房间与失败状态校验。
        self.assertEqual(panel.count("applyQuality("), 2)
        self.assertIn('accessibilityIdentifier("live.quality.cancel")', panel)
        # 面板盖住的「整屏」等控件不能再被 VoiceOver 聚焦。
        self.assertIn(".accessibilityAddTraits(.isModal)", panel)
        self.assertIn(".accessibilityAction(.escape) { qualityDialog = nil }", panel)
        # 弹窗开着时切到分屏，系统回写的 nil 不能清掉请求。
        self.assertIn("set: { if $0 != nil || shown.layout == .existing { qualityDialog = $0 } }", ROOM)

    def test_panel_closes_when_failure_clears(self):
        self.assertIn("onChange(of: model.canChangeFailedQuality)", ROOM)


if __name__ == "__main__":
    unittest.main()

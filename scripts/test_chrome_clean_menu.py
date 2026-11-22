#!/usr/bin/env python3
"""Offline source checks for the personal build's mode picker and clean screen."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
FEED = (ROOT / "DouDuo/DouyinFeedView.swift").read_text()
APP = (ROOT / "DouDuo/DouDuoApp.swift").read_text()


def section(source, start, end):
    return source.split(start, 1)[1].split(end, 1)[0]


class ChromeCleanMenuTests(unittest.TestCase):
    def test_available_modes_and_launch_migration(self):
        modes = section(FEED, "static var availableCases: [Self]", "var hidesInfo:")
        self.assertIn("[.classic, .rail, .duoClassic]", modes)
        self.assertIn("return [.classic, .rail]", modes)
        self.assertNotIn(".minimal", modes)
        self.assertNotIn("allCases", modes)
        launch = section(APP, "didFinishLaunchingWithOptions", "DDAudioSessionGuard.install()")
        for token in ("DDChromeMode.key", "DDChromeMode.minimal.rawValue", "persistentDomain(forName:",
                      "if storedMode == legacyMode {",
                      "defaults.set(DDChromeMode.rail.rawValue, forKey: chromeKey)"):
            self.assertIn(token, launch)
        # 只迁移持久化的值：不改启动参数域
        self.assertNotIn("argumentDomain", launch)
        self.assertNotIn("#if DEBUG", launch)
        self.assertIn("mode == legacyMode ? DDChromeMode.rail.rawValue : mode", APP)

    def test_clean_button_is_after_fit_in_capsule(self):
        page = section(FEED, "struct DYUpstreamVideoPage:", "struct DYClassicVideoPage:")
        actions = section(page, "private func actions(", "private func railSlots(")
        self.assertIn("DYRailCapsule(slots: railSlots(fg)", actions)
        self.assertIn("blocksTap: { boost.blocksTap }", actions)
        self.assertIn("DYImmersiveExitButton", actions)
        slots = section(page, "private func railSlots(", "private func cleanExitButton(")
        self.assertLess(slots.index("DYRailSlot.fit"), slots.index('"douyin.cleanScreen"'))
        self.assertIn("setCleanScreen(true, fromCapsule: true)", slots)
        exit_button = section(page, "private func cleanExitButton(", "private func setCleanScreen(")
        self.assertIn('systemName: "eye"', exit_button)
        self.assertIn("if !boost.blocksTap { setCleanScreen(false, fromCapsule: true) }", exit_button)

    def test_work_players_share_feed_immersion_and_scope_standalone_state(self):
        feed = section(FEED, "struct DYUpstreamFeedScreen:", "struct DYWebTarget:")
        self.assertEqual(feed.count(r".environment(\.dyPersonalCleanExit, $showsPersonalCleanExit)"), 2)
        self.assertIn("DYImmersiveState.shared.on && tab != .live", feed)
        live = section(feed, "if tab == .live {\n                DYLiveFeed(", "} else if tab == .follow")
        self.assertNotIn("dyPersonalCleanExit", live)
        page = section(FEED, "struct DYUpstreamVideoPage:", "struct DYClassicVideoPage:")
        self.assertIn("immersive.on && onBack == nil", page)
        self.assertIn(r".environment(\.duoCleanScreen, cleanScreen)", page)
        self.assertIn("cleanScreenSelection.wrappedValue = enabled", page)
        self.assertIn("immersive.on = enabled", page)
        self.assertIn("setCleanScreen(true, fromCapsule: false)", page)

    def test_mode_submenu_precedes_speed_and_saves_handoff(self):
        page = section(FEED, "struct DYUpstreamVideoPage:", "struct DYClassicVideoPage:")
        menu = page.split("private func moreMenu(", 1)[1]
        self.assertLess(menu.index('"douyin.quick.chromeMode"'), menu.index('"douyin.quick.speed"'))
        switch = section(FEED, "private func switchChromeMode(", "private func rateTitle(")
        self.assertLess(switch.index("saveSession()"), switch.index("chromeModeRaw = mode.rawValue"))
        self.assertIn("DYMainTab.home.rawValue", switch)
        self.assertNotIn("pauseAll", switch)


if __name__ == "__main__":
    unittest.main(verbosity=2)

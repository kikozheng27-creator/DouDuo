#!/usr/bin/env python3
"""Static regression coverage for the personal v2.0.4 UI reverts."""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "DouDuo"


def source(name):
    return (APP / name).read_text(encoding="utf-8")


def section(text, start, end):
    return text.split(start, 1)[1].split(end, 1)[0]


class UIRevertTests(unittest.TestCase):
    def test_upstream_immersive_mode_and_text_bar_are_gone(self):
        removed = re.compile(
            r"DYImmersiveState|DYImmersiveExitButton|dyPersonalCleanExit|"
            r"\b(?:immersed|immersiveOn)\b|DYPlaybackVisibility|DYHiddenWhilePlaying|"
            r"DYClassicBottomBar|DYClassicBarState|dyClassicBottomBar|"
            r"douyin\.(?:immersive|bottomBar|tab\.)|沉浸"
        )
        for path in APP.rglob("*.swift"):
            with self.subTest(path=path.name):
                match = removed.search(path.read_text(encoding="utf-8"))
                self.assertIsNone(match, f"Removed UI marker: {match}")
        self.assertIn('"分屏" : "整屏"', source("DouyinLiveRoom.swift"))

    def test_classic_uses_native_navigation(self):
        classic = section(source("DouyinFeedView.swift"), "struct DYClassicFeedScreen:", "struct DYUpstreamVideoPage:")
        tabs = section(classic, "private var classicTabs:", "private var layoutRoot:")
        self.assertIn("TabView(selection:", tabs)
        self.assertEqual(re.findall(r'Tab\("([^"]+)", systemImage:', tabs), ["我的", "消息", "首页"])
        self.assertIn("DYHomeReselectionGuard(onDoubleTap: { tapChannel(.recommend) }", tabs)
        self.assertIn("DYNativeVideoActions(actions: hidesVideoChrome ? nil : actions", tabs)
        self.assertIn("DYSystemTabBar(hidden: hidesVideoChrome || cleanScreen)", tabs)
        self.assertIn("DYVideoMoreMenu(extras: AnyView(moreExtrasMenu))", classic)
        dock = source("DYNavigationDock.swift")
        self.assertIn(".toolbarVisibility(hidden ? .hidden : .visible, for: .tabBar)", dock)
        messages = source("DouyinMessages.swift")
        self.assertIn("DYSystemTabBar(hidden: !sidebarVisible && navigation.hasDetail && !keepsSharedChatDock)", messages)
        self.assertIn("edges: keepsSharedChatDock ? [.top] : [.top, .bottom]", messages)
        self.assertIn("ToolbarItem(placement: .bottomBar) { classicCategoryCapsule }", messages)

    def test_personal_clean_screen_reaches_player_and_pip(self):
        feed = source("DouyinFeedView.swift")
        upstream = section(feed, "struct DYUpstreamFeedScreen:", "struct DYWebTarget:")
        self.assertEqual(upstream.count(".modifier(workCleanScreen)"), 2)
        self.assertIn("DYUpstreamWorkCleanScreen(selection: $cleanScreen)", upstream)
        self.assertIn(r".environment(\.duoCleanScreen, selection.wrappedValue)", upstream)
        self.assertIn(r".environment(\.dyUpstreamCleanScreen, selection)", upstream)
        page = section(feed, "struct DYUpstreamVideoPage:", "struct DYClassicVideoPage:")
        self.assertIn("cleanScreenSelection?.wrappedValue = enabled", page)
        self.assertIn(r".environment(\.duoCleanScreen, cleanScreen)", page)
        self.assertIn('DYRailSlot(id: "douyin.cleanScreen"', page)
        self.assertIn('accessibilityLabel("退出清屏")', page)
        classic = section(feed, "struct DYClassicFeedScreen:", "struct DYUpstreamVideoPage:")
        self.assertIn("@State private var cleanScreen = false", classic)
        self.assertIn(r".environment(\.duoCleanScreen, cleanScreen)", classic)
        player = source("ShortVideoPlayer.swift")
        self.assertIn(r"@Environment(\.duoCleanScreen) private var cleanScreen", player)
        self.assertRegex(player, r"pictureInPictureEnabled: DYAutoPiP.shortVideoWantsAutomaticPiP\(\s*"
                                 r"preference: autoPiP, cleanScreen: cleanScreen, isActive: isActive\)")
        policy = source("DYAutoPiP.swift")
        self.assertRegex(policy, r"func shortVideoWantsAutomaticPiP\([^\n]+\{\s*isActive && preference\s*\}")
        self.assertIn("DYAutoPiP.bindsNativeAudio(preference: autoPiP, cleanScreen: cleanScreen)", player)

    def test_feedback_sources_are_compiled_and_unreachable(self):
        feedback_files = {"FCFeedback.swift", "FCFeedbackApp.swift", "FCVideoCompressor.swift"}
        project = (ROOT / "DouDuo.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
        app_target = section(project, "/* Begin PBXNativeTarget section */", "/* End PBXNativeTarget section */")
        app_target = section(app_target, "/* DouDuo */ = {", "name = DouDuo;")
        sources_id = re.search(r"(\w+) /\* Sources \*/,", app_target).group(1)
        sources = section(project, f"{sources_id} /* Sources */ = {{", "runOnlyForDeploymentPostprocessing")
        for name in feedback_files:
            self.assertTrue((APP / name).is_file())
            self.assertIn(f"/* {name} in Sources */,", sources)
        references = re.compile(
            r"\bFC(?:MyFeedback\w*|Feedback\w*|VideoCompressor)\b|"
            r'settings\.(?:myFeedback|feedback)|fc\.feedback\.|"[^"\n]*(?:问题反馈|我的反馈)[^"\n]*"'
        )
        for path in APP.rglob("*.swift"):
            if path.name not in feedback_files:
                with self.subTest(path=path.name):
                    match = references.search(path.read_text(encoding="utf-8"))
                    self.assertIsNone(match, f"External feedback reference: {match}")
        store = section(source("FCFeedback.swift"), "final class FCFeedbackStore", "func refresh() async")
        self.assertIn('static let key = "fc.feedback.mine.v1"', store)
        self.assertIn("JSONDecoder().decode([FCFeedbackRecord].self", store)
        self.assertIn("UserDefaults.standard.set(d, forKey: Self.key)", store)
        self.assertNotIn("FCFeedbackAPI", store)


if __name__ == "__main__":
    unittest.main()

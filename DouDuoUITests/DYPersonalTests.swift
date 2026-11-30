import XCTest

enum DYPersonalLaunch {
    static func apply(to app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) throws {
        let key = "CFBundleShortVersionString"
        let version = Bundle(for: DYPersonalTests.self).object(forInfoDictionaryKey: key) as? String
        let testVersion = try XCTUnwrap(
            version?.isEmpty == false ? version : nil,
            "DouDuoUITests.xctest has a missing or empty \(key)", file: file, line: line
        )
        app.launchArguments += ["-douyin_muted_v1", "YES", "-douyin_autoplay_v1", "NO",
                                "-douduo_dismissed_update_v1", "9.9.9", "-douduo_whatsnew_seen_v1", testVersion,
                                "-duoduomain_tab_v1", "首页", "-douyin_blocked_hashtags_v1", "[]"]
        app.launchEnvironment["DOUDUO_FAKEUPDATE"] = "1"
    }
}

final class DYPersonalTests: XCTestCase {
    func testManualLivePiPMenuIsScopedToTheCurrentRoom() throws {
        let app = try launch(mode: "duoClassic", extraEnvironment: [
            "DOUDUO_STARTLIVE": "1",
            "DOUDUO_LIVEMOCK": "1"
        ], extraArguments: ["-douyin_danmaku_v1", "NO"])
        let enterRoom = app.buttons["live.room.enter"].firstMatch
        let pip = app.buttons["live.room.pip"]
        let badge = app.descendants(matching: .any).matching(identifier: "live.room.pipStatus").firstMatch
        XCTAssertTrue(enterRoom.waitForExistence(timeout: 15))
        XCTAssertFalse(pip.exists)
        XCTAssertFalse(badge.exists)

        tap(enterRoom, in: app)
        tap(app.buttons["live.room.more"], in: app)
        tapMenuItem(pip, in: app)
        // The fixture has no media, so PiP reports that playback is unavailable.
        let alert = app.alerts["画中画"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        tap(alert.buttons["好"], in: app)
        tap(app.buttons["live.room.close"], in: app)
        XCTAssertTrue(enterRoom.waitForExistence(timeout: 5))
        XCTAssertFalse(pip.exists)
        XCTAssertFalse(badge.exists)
    }

    func testChromeModeSwitchFromMoreMenuKeepsCurrentItem() throws {
        let app = try launch(mode: "classic")
        let current = app.staticTexts["douyin.currentID"].firstMatch
        assertFixtureItem(current)
        let window = app.windows.firstMatch
        let swipeStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: 0.76))
        let swipeEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: 0.18))
        // This fixture skips preloading. The pager permits advancing after three readiness bounces.
        let initialID = current.label
        for _ in 0..<4 where current.label == initialID {
            swipeStart.press(forDuration: 0.05, thenDragTo: swipeEnd, withVelocity: .fast, thenHoldForDuration: 0)
            let advanced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                current.exists && current.label != initialID
            }, object: nil)
            if XCTWaiter.wait(for: [advanced], timeout: 2) == .completed { break }
        }
        assertLabel("hashtag-travel", on: current)
        let selectedID = current.label

        let moduleMenu = app.buttons["douyin.module.menu"].firstMatch
        XCTAssertFalse(moduleMenu.exists, "默认模式不显示简洁模式的模块入口")
        tapMenuItem(app.buttons["douyin.more"].firstMatch, in: app)
        let picker = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ OR label BEGINSWITH %@", "douyin.quick.chromeMode", "界面模式 ·"
        )).firstMatch
        tapMenuItem(picker, in: app)
        let rail = app.buttons["简洁"]
        XCTAssertTrue(rail.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["默认"].exists)
        XCTAssertTrue(app.buttons["经典"].exists)
        XCTAssertFalse(app.buttons["极简"].exists)
        tapMenuItem(rail, in: app)

        XCTAssertTrue(moduleMenu.waitForExistence(timeout: 8), "切到简洁后应出现模块入口")
        XCTAssertTrue(moduleMenu.isHittable)
        assertLabel(selectedID, on: current)
    }

    func testDefaultRailCleanScreenBelowAIKeepsCurrentItem() throws {
        try verifyRailCleanScreen(mode: "classic")
    }

    func testCompactRailCleanScreenBelowAIKeepsCurrentItem() throws {
        try verifyRailCleanScreen(mode: "rail")
    }

    func testShortVideoAutoPiPSettingPersistsAcrossRelaunch() throws {
        let app = try launch(mode: "duoClassic")

        func openToggle() -> XCUIElement {
            assertFixtureItem(app.staticTexts["douyin.currentID"].firstMatch)
            // The classic top menu fits the Settings row on the outer display.
            tapMenuItem(app.buttons["douyin.more"].firstMatch, in: app)
            let settings = app.buttons.matching(NSPredicate(
                format: "identifier == %@ OR label == %@", "douyin.settings", "设置"
            )).firstMatch
            tapMenuItem(settings, in: app)
            return app.switches["settings.autoPip"].firstMatch
        }

        func assertValue(_ value: String, on toggle: XCUIElement) {
            let updated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                toggle.exists && toggle.value as? String == value
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 5), .completed)
        }

        func toggleSetting(_ toggle: XCUIElement) {
            assertTappable(toggle, in: app)
            let control = toggle.switches.firstMatch
            tap(control.exists ? control : toggle, in: app)
        }

        let toggle = openToggle()
        assertTappable(toggle, in: app)
        let original = try XCTUnwrap(toggle.value as? String)
        XCTAssertTrue(["0", "1"].contains(original))
        let changed = original == "0" ? "1" : "0"
        toggleSetting(toggle)
        assertValue(changed, on: toggle)

        app.terminate()
        app.launch()
        let persisted = openToggle()
        assertValue(changed, on: persisted)
        toggleSetting(persisted)
        assertValue(original, on: persisted)
    }

    private func verifyRailCleanScreen(mode: String) throws {
        let app = try launch(mode: mode)
        let current = app.staticTexts["douyin.currentID"].firstMatch
        assertFixtureItem(current)

        let ai = app.buttons["douyin.rail.ai"].firstMatch
        let more = app.buttons["douyin.more"].firstMatch
        let clean = app.buttons["douyin.cleanScreen"].firstMatch
        let module = app.buttons["douyin.module.menu"].firstMatch
        let compact = mode == "rail"
        assertTappable(ai, in: app)
        assertTappable(more, in: app)
        if compact { assertTappable(module, in: app) }
        assertTappable(clean, in: app)
        XCTAssertEqual(clean.label, "清屏")
        XCTAssertEqual(clean.frame.midX, ai.frame.midX, accuracy: 1)
        XCTAssertGreaterThanOrEqual(clean.frame.minY, ai.frame.maxY, "清屏键应在同一侧栏的 AI 下方")

        let window = app.windows.firstMatch
        let windowFrame = window.frame
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let aiPosition = origin.withOffset(CGVector(dx: ai.frame.midX - windowFrame.minX,
                                                    dy: ai.frame.midY - windowFrame.minY))
        let morePosition = origin.withOffset(CGVector(dx: more.frame.midX - windowFrame.minX,
                                                      dy: more.frame.midY - windowFrame.minY))
        tap(clean, in: app)
        assertLabel("退出清屏", on: clean)
        let railHidden = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            if compact { return !module.exists || !module.isHittable }
            return (!ai.exists || !ai.isHittable) && (!more.exists || !more.isHittable)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [railHidden], timeout: 5), .completed,
                       "清屏时侧栏的其他控件应不可点")
        if compact {
            // XCUITest reports stale hit targets for the compact rail. Probe the original touch positions.
            aiPosition.tap()
            XCTAssertFalse(app.descendants(matching: .any)["douyin.ai.panel"].firstMatch.waitForExistence(timeout: 1),
                           "清屏时点击原 AI 位置不应打开 AI 面板")
            morePosition.tap()
            let modePicker = app.buttons.matching(NSPredicate(
                format: "identifier == %@ OR label BEGINSWITH %@", "douyin.quick.chromeMode", "界面模式 ·"
            )).firstMatch
            XCTAssertFalse(modePicker.waitForExistence(timeout: 1), "清屏时点击原更多位置不应打开菜单")
        }
        assertFixtureItem(current)

        tap(clean, in: app)
        assertLabel("清屏", on: clean)
        assertTappable(ai, in: app)
        assertTappable(more, in: app)
        if compact { assertTappable(module, in: app) }
        assertFixtureItem(current)
    }

    private func launch(mode: String, extraEnvironment: [String: String] = [:],
                        extraArguments: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = extraEnvironment
        app.launchEnvironment["DOUDUO_CHROME_MODE"] = mode
        app.launchEnvironment["DOUDUO_HASHTAG_FIXTURE"] = "1"
        app.launchArguments += extraArguments
        try DYPersonalLaunch.apply(to: app)
        addTeardownBlock { app.terminate() }
        app.launch()
        return app
    }

    private func assertFixtureItem(_ current: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        assertLabel("hashtag-cat", on: current, file: file, line: line)
    }

    private func assertLabel(_ label: String, on element: XCUIElement,
                             file: StaticString = #filePath, line: UInt = #line) {
        let matches = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            element.exists && element.label == label
        }, object: nil)
        let result = XCTWaiter.wait(for: [matches], timeout: 10)
        if result != .completed {
            let actual = element.exists ? element.label : "<missing>"
            XCTFail("Expected \(element) to have label '\(label)', got '\(actual)'", file: file, line: line)
        }
    }

    private func assertTappable(_ element: XCUIElement, in app: XCUIApplication,
                                file: StaticString = #filePath, line: UInt = #line) {
        let window = app.windows.firstMatch
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard element.exists, element.isHittable else { return false }
            let frame = element.frame
            return !frame.isEmpty && window.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 10), .completed,
                       "Control is not tappable inside the window: \(element)", file: file, line: line)
    }

    private func tap(_ element: XCUIElement, in app: XCUIApplication,
                     file: StaticString = #filePath, line: UInt = #line) {
        assertTappable(element, in: app, file: file, line: line)
        element.tap()
    }

    private func tapMenuItem(_ element: XCUIElement, in app: XCUIApplication,
                             file: StaticString = #filePath, line: UInt = #line) {
        let window = app.windows.firstMatch
        // System menus expose rows before the presentation finishes and XCUI hit testing catches up.
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard element.exists else { return false }
            let frame = element.frame
            return !frame.isEmpty && window.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
        }, object: nil)
        let result = XCTWaiter.wait(for: [visible], timeout: 10)
        if result != .completed {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "menu-item-unavailable"
            add(screenshot)
        }
        XCTAssertEqual(result, .completed,
                       "Menu control did not appear inside the window: \(element)", file: file, line: line)
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }
}

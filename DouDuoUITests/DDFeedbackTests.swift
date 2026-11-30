import XCTest

final class DDFeedbackTests: XCTestCase {
    func testFeedbackEntriesAreUnreachableFromSettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = ["DOUDUO_CHROME_MODE": "duoClassic", "DOUDUO_HASHTAG_FIXTURE": "1"]
        app.launchArguments = ["-douyin_muted_v1", "YES", "-douyin_autoplay_v1", "NO",
                               "-douduo_dismissed_update_v1", "9.9.9", "-duoduomain_tab_v1", "首页"]
        addTeardownBlock { app.terminate() }
        app.launch()

        let more = app.buttons["douyin.more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 30))
        XCTAssertTrue(more.isHittable)
        more.tap()
        let settings = app.buttons["设置"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))

        let elements = app.descendants(matching: .any)
        let about = elements["douyin.about.entry"].firstMatch
        func assertFeedbackAbsent() {
            for id in ["settings.feedback", "settings.myFeedback", "fc.feedback.submit"] {
                XCTAssertFalse(elements[id].firstMatch.exists)
            }
            for title in ["问题反馈", "我的反馈"] {
                XCTAssertFalse(app.staticTexts[title].exists)
                XCTAssertFalse(app.navigationBars[title].exists)
            }
        }

        assertFeedbackAbsent()
        for _ in 0..<8 where !about.isHittable {
            app.swipeUp()
            assertFeedbackAbsent()
        }
        XCTAssertTrue(about.isHittable, "应滚到设置列表底部的「关于 DouDuo」")
    }
}

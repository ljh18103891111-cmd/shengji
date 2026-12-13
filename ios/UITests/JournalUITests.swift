import XCTest

final class JournalUITests: XCTestCase {
    func testNativeTabNavigationAppearanceAndDeviceIndicators() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()

        let device = app.buttons["设备"]
        XCTAssertTrue(device.waitForExistence(timeout: 10))
        XCTAssertEqual(device.value as? String, "未连接")
        device.tap()
        XCTAssertTrue(app.staticTexts["未连接"].waitForExistence(timeout: 5))
        app.buttons["返回"].tap()

        XCTAssertTrue(app.buttons["对话"].waitForExistence(timeout: 5))
        app.buttons["对话"].tap()
        XCTAssertTrue(app.buttons["新建聊天"].waitForExistence(timeout: 5))
        app.buttons["搜索"].tap()
        XCTAssertTrue(app.textFields["搜索原话…"].waitForExistence(timeout: 5))
        app.buttons["时光"].tap()

        app.buttons["设置"].tap()
        let light = app.buttons["白天模式"]
        let dark = app.buttons["黑夜模式"]
        let system = app.buttons["跟随系统"]
        XCTAssertTrue(light.waitForExistence(timeout: 5))
        light.tap()
        XCTAssertTrue(light.isSelected)
        capture("appearance", in: app)
        app.buttons["返回"].tap()
        capture("timeline-light", in: app)

        app.buttons["设置"].tap()
        dark.tap()
        XCTAssertTrue(dark.isSelected)
        app.buttons["返回"].tap()
        capture("timeline-dark", in: app)

        app.terminate()
        app.launchEnvironment["PASSPORT_UI_TEST_DEVICE_STATUS"] = "connected"
        app.launch()
        XCTAssertTrue(device.waitForExistence(timeout: 10))
        XCTAssertEqual(device.value as? String, "已连接")
        capture("device-connected", in: app)

        app.buttons["设置"].tap()
        XCTAssertTrue(dark.waitForExistence(timeout: 5))
        XCTAssertTrue(dark.isSelected)
        system.tap()
        XCTAssertTrue(system.isSelected)
        app.buttons["返回"].tap()

        app.terminate()
        app.launchEnvironment["PASSPORT_UI_TEST_DEVICE_STATUS"] = "recording"
        app.launch()
        XCTAssertTrue(device.waitForExistence(timeout: 10))
        XCTAssertEqual(device.value as? String, "录音中")
        capture("device-recording", in: app)
    }

    func testAutomaticTranscriptSummaryAndPlaybackNavigation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-PassportUITestAI"]
        app.launchEnvironment["PASSPORT_UI_TEST_SILENT_PLAYBACK"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["设置"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "设备").count, 1)
        XCTAssertFalse(app.staticTexts["AI Passport"].exists)
        XCTAssertFalse(app.buttons["配对设备"].exists)
        app.buttons["设备"].tap()
        XCTAssertTrue(app.staticTexts["AI Passport"].waitForExistence(timeout: 5))
        app.buttons["返回"].tap()
        XCTAssertTrue(app.buttons["今天"].exists)
        XCTAssertTrue(app.buttons["昨天"].exists)
        XCTAssertTrue(app.buttons["前天"].exists)
        XCTAssertTrue(app.buttons["打开日历"].exists)
        capture("声记-首页日期", in: app)

        app.buttons["设置"].tap()
        XCTAssertTrue(app.buttons["跟随系统"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["白天模式"].exists)
        XCTAssertTrue(app.buttons["黑夜模式"].exists)
        app.buttons["黑夜模式"].tap()
        let importButton = app.buttons["导入模拟样例"]
        for _ in 0..<7 where !importButton.isHittable { app.swipeUp() }
        XCTAssertTrue(importButton.isHittable)
        importButton.tap()
        XCTAssertTrue(app.alerts.buttons["开始模拟"].waitForExistence(timeout: 5))
        app.alerts.buttons["开始模拟"].tap()
        XCTAssertTrue(app.staticTexts["模拟样例已导入。"].waitForExistence(timeout: 15))
        app.buttons["返回"].tap()
        app.buttons["打开日历"].tap()
        let recent = app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", "最近有录音")).firstMatch
        for _ in 0..<3 where !recent.isHittable { app.swipeUp() }
        XCTAssertTrue(recent.isHittable)
        recent.tap()

        let hour = app.buttons.matching(identifier: "hour-card").firstMatch
        for _ in 0..<6 where !hour.isHittable { app.swipeUp() }
        XCTAssertTrue(hour.isHittable)
        let generated = app.staticTexts.matching(identifier: "模拟重点").firstMatch
        XCTAssertTrue(generated.waitForExistence(timeout: 75))
        capture("声记-自动总结", in: app)
        hour.tap()
        XCTAssertTrue(app.staticTexts["这一小时"].waitForExistence(timeout: 8))

        let playButton = app.buttons["hour-audio-play"]
        XCTAssertTrue(playButton.waitForExistence(timeout: 8))
        playButton.tap()
        let started = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "正在播放"),
                                                object: playButton)
        XCTAssertEqual(XCTWaiter.wait(for: [started], timeout: 8), .completed)
        capture("声记-小时回听", in: app)
        app.buttons["hour-audio-expand"].tap()
        let sheetPlay = app.buttons["player-play"]
        XCTAssertTrue(sheetPlay.waitForExistence(timeout: 8))
        capture("声记-播放器", in: app)
        // Pause while open so playback remains active (paused) when verifying mini-player on Home
        sheetPlay.tap()
        app.buttons["player-close"].tap()
        app.buttons["返回"].tap()
        XCTAssertTrue(app.buttons["mini-player-play"].waitForExistence(timeout: 8))

        for _ in 0..<7 { app.swipeDown() }
        let daily = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "每日回顾")).firstMatch
        XCTAssertTrue(daily.waitForExistence(timeout: 5))
        XCTAssertTrue(daily.isHittable)
        daily.tap()
        XCTAssertTrue(app.staticTexts["按时间整理了录音。"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["当天重点"].exists)
        capture("daily-review", in: app)
        let done = app.buttons["完成"]
        for _ in 0..<3 where !done.isHittable { app.swipeUp() }
        XCTAssertTrue(done.isHittable)
        done.tap()
        XCTAssertTrue(app.buttons["时光"].waitForExistence(timeout: 5))
    }

    func testChatHistorySurvivesRestart() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                                "-PassportUITestAI", "-PassportUITestResetChat"]
        app.launch()
        app.buttons["对话"].tap()
        let startNewChat = app.buttons["新建聊天"]
        for _ in 0..<6 where !startNewChat.exists { app.swipeDown() }
        XCTAssertTrue(startNewChat.exists)
        startNewChat.tap()
        send("First context entry", in: app)
        XCTAssertTrue(app.staticTexts["模拟回复，当前对话第 1 问"].waitForExistence(timeout: 12))
        send("Follow-up context", in: app)
        XCTAssertTrue(app.staticTexts["模拟回复，当前对话第 2 问"].waitForExistence(timeout: 12))
        let newChat = app.buttons["新建聊天"]
        for _ in 0..<5 where !newChat.exists { app.swipeDown() }
        XCTAssertTrue(newChat.exists)
        newChat.tap()
        send("Second thread", in: app)
        XCTAssertTrue(app.staticTexts["模拟回复，当前对话第 1 问"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts["First context entry"].exists)

        app.launchArguments.removeAll { $0 == "-PassportUITestResetChat" }
        app.terminate()
        app.launch()
        app.buttons["对话"].tap()
        let history = app.buttons["聊天历史"]
        for _ in 0..<5 where !history.exists { app.swipeDown() }
        XCTAssertTrue(history.exists)
        history.tap()
        XCTAssertTrue(app.staticTexts["First context entry"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Second thread"].exists)
        capture("声记-聊天历史", in: app)
        app.staticTexts["First context entry"].tap()
        XCTAssertTrue(app.staticTexts["模拟回复，当前对话第 2 问"].waitForExistence(timeout: 8))
        send("Continue after restart", in: app)
        XCTAssertTrue(app.staticTexts["模拟回复，当前对话第 3 问"].waitForExistence(timeout: 12))
    }

    private func send(_ text: String, in app: XCUIApplication) {
        let field = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText(text)
        app.buttons["发送"].tap()
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

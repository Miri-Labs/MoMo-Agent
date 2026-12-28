import XCTest

@MainActor
final class PhoneLocalizationTests: XCTestCase {
    func testFourLanguagesAcrossTabsAndSettings() {
        continueAfterFailure = false
        for (language, region, chat, today, transcripts, memory, settings, general, speech) in [
            ("zh-Hans", "zh_CN", "聊天", "今日", "转录", "记忆", "设置", "通用", "转录设置"),
            ("en", "en_US", "Chat", "Today", "Transcripts", "Memories", "Settings", "General", "Transcription"),
            ("ja", "ja_JP", "チャット", "今日", "文字起こし", "記憶", "設定", "一般", "文字起こし設定"),
            ("ko", "ko_KR", "채팅", "오늘", "음성 기록", "기억", "설정", "일반", "전사 설정")
        ] {
            let app = XCUIApplication()
            app.launchEnvironment["MOMO_UI_TEST_RUN_ID"] = UUID().uuidString
            app.launchArguments = ["-AppleLanguages", "(\(language))", "-AppleLocale", region,
                                   "-iphone.firstUse.completed", "YES"]
            app.launch()
            XCTAssertTrue(app.tabBars.buttons[chat].waitForExistence(timeout: 20), language)
            XCTAssertTrue(app.tabBars.buttons[today].exists, language)
            XCTAssertTrue(app.tabBars.buttons[transcripts].exists, language)
            XCTAssertTrue(app.tabBars.buttons[memory].exists, language)
            attach(app, name: "phone-\(language)-chat")
            let settingsButton = app.buttons["remote.settings"]
            XCTAssertTrue(settingsButton.waitForExistence(timeout: 10), language)
            settingsButton.tap()
            XCTAssertTrue(app.navigationBars[settings].waitForExistence(timeout: 10)
                          || app.staticTexts[settings].waitForExistence(timeout: 2), language)
            XCTAssertTrue(app.buttons["settings.general"].label.contains(general)
                          || app.staticTexts[general].exists, language)
            let speechRow = app.buttons["settings.speech.mac"]
            for _ in 0..<4 where !speechRow.isHittable { app.swipeUp() }
            XCTAssertTrue(speechRow.exists, language)
            XCTAssertTrue(speechRow.label.contains(speech) || app.staticTexts[speech].exists, language)
            attach(app, name: "phone-\(language)-settings")
            speechRow.tap()
            XCTAssertTrue(app.navigationBars[speech].waitForExistence(timeout: 5)
                          || app.staticTexts[speech].waitForExistence(timeout: 2), language)
            attach(app, name: "phone-\(language)-speech-settings")
            app.terminate()
        }
    }

    private func attach(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

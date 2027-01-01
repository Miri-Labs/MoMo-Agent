import XCTest

@MainActor
final class OnboardingTests: XCTestCase {
    func testFirstUseRequiresMacConnectionAndResumesWithoutReplayingWelcome() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MOMO_UI_TEST_RUN_ID"] = UUID().uuidString
        app.launch()

        // Act 1: Minimalist Welcome with single CTA and terms link (no skip)
        let start = app.buttons["welcome.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertFalse(app.buttons["welcome.skip"].exists)
        XCTAssertTrue(app.buttons["welcome.terms"].exists)
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        capture(app, "Onboarding — minimalist welcome")
        start.tap()

        // Act 2: Connect Mac is mandatory (no "稍后配对" skip button)
        XCTAssertTrue(app.buttons["onboarding.loginTailscale"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.buttons["remote.scanMac"].exists, "Join the network before scanning")
        XCTAssertFalse(app.buttons["稍后配对"].exists, "Mac connection is mandatory in onboarding")
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        capture(app, "Onboarding — connect Mac Tailscale login")

        // Switch to another network mode via the whisper overflow sheet
        app.buttons["onboarding.more"].tap()
        XCTAssertTrue(app.buttons["onboarding.otherNetwork"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["onboarding.otherNetwork"].tap()
        XCTAssertTrue(app.buttons["remote.scanMac"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.tabBars.firstMatch.exists, "First connection belongs before the main workspace")
        XCTAssertFalse(app.textViews["remote.connectionJSON"].exists, "No technical JSON in onboarding")
        XCTAssertFalse(app.buttons["稍后配对"].exists)
        capture(app, "Onboarding — scan Mac QR before tabs")

        // Relaunch resumes at Connect Mac without replaying Welcome
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["onboarding.loginTailscale"].waitForExistence(timeout: 20), "Resume connection, do not replay welcome")
        XCTAssertFalse(app.buttons["welcome.start"].exists)
        capture(app, "Onboarding — resume at connect Mac")
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

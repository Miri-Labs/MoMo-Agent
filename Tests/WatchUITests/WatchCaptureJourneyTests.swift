import XCTest
import CoreGraphics
import ImageIO

@MainActor
final class WatchCaptureJourneyTests: XCTestCase {
    func testPeekingMoMoReachesBothScreenEdgesWithoutStartingMicrophone() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MOMO_WATCH_TEST_RUN_ID"] = UUID().uuidString
        app.launch()
        defer { app.terminate() }
        let start = app.buttons["capture.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        wait(start, matches: "enabled == true AND hittable == true")
        XCTAssertEqual(start.label, "轻触以开始")
        let screenshot = app.screenshot()
        let source = try XCTUnwrap(CGImageSourceCreateWithData(screenshot.pngRepresentation as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let scale = Double(image.width) / app.frame.width
        var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        // Sample the lower-middle band where the full-bleed peeking MoMo fills edge-to-edge.
        let columns = (0..<image.width).filter { x in
            (image.height * 55 / 100..<image.height * 75 / 100).contains { y in
                let offset = (y * image.width + x) * 4
                return rgba[offset] > 180 && rgba[offset + 1] > 180 && rgba[offset + 2] > 170
            }
        }
        XCTAssertLessThan(Double(try XCTUnwrap(columns.first)) / scale, 4,
                          "The full-bleed peeking MoMo must reach the left edge.")
        XCTAssertLessThan(Double(image.width - 1 - (try XCTUnwrap(columns.last))) / scale, 4,
                          "The full-bleed peeking MoMo must reach the right edge too.")
        attach(app, name: "watch-full-width-native-screen")
    }

    func testEmptyRecordingQueueExplainsAutomaticSyncWithoutShowingRetry() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MOMO_WATCH_TEST_RUN_ID"] = UUID().uuidString
        app.launch()
        defer { app.terminate() }
        let start = app.buttons["capture.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        _ = openDetails(in: app)
        XCTAssertTrue(app.staticTexts["capture.syncState"].exists)
        attach(app,name:"watch-sync-queue-summary")
        let explanation = app.staticTexts["capture.automaticSync"]
        for _ in 0..<6 {
            if explanation.isHittable { break }
            app.swipeUp()
        }
        wait(explanation, matches: "hittable == true")
        XCTAssertFalse(app.buttons["capture.retrySync"].exists)
        XCTAssertFalse(app.buttons["重新同步"].exists)
        attach(app, name: "watch-automatic-sync-info")
        closeDetails(in: app)
        wait(start, matches: "hittable == true AND enabled == true")
        XCTAssertFalse(app.buttons["capture.primary"].exists)
    }

    func testRecordStopRelaunchStartsFreshAndKeepsPendingAudio() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MOMO_WATCH_TEST_RUN_ID"] = UUID().uuidString
        app.launch()
        defer { app.terminate() }
        let primary = app.buttons["capture.primary"]
        let start = app.buttons["capture.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        wait(start, matches: "enabled == true AND hittable == true")
        XCTAssertFalse(primary.exists)
        XCTAssertFalse(app.buttons["capture.mark"].exists)
        XCTAssertFalse(app.buttons["capture.transfer"].exists)
        toolbarButton("capture.more", in: app).tap()
        XCTAssertTrue(app.buttons["capture.info"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["capture.more.stop"].exists)
        XCTAssertFalse(app.buttons["结束录音"].exists)
        let continuityToggle = app.switches["capture.continuityToggle"]
        for _ in 0..<4 {
            if continuityToggle.exists { break }
            app.swipeUp()
        }
        XCTAssertTrue(continuityToggle.exists)
        let initialBuild = app.staticTexts["capture.build"]
        for _ in 0..<6 {
            if initialBuild.exists { break }
            app.swipeUp()
        }
        XCTAssertTrue(initialBuild.exists)
        toolbarButton("capture.more.close", in: app).tap()
        let emptyDuration = try XCTUnwrap(openDetails(in: app).value as? String)
        closeDetails(in: app)
        attach(app, name: "watch-tap-to-start")
        start.tap()
        wait(start, matches: "exists == false")
        waitListeningStatus(in: app)
        // Scheme S active listening shows cheek buttons (Watch Face toggle + Mute) instead of recovery pill.
        XCTAssertFalse(primary.exists)
        XCTAssertFalse(app.buttons["capture.mark"].exists)
        XCTAssertTrue(app.buttons["capture.watchFaceToggle"].waitForExistence(timeout: 5))
        let muteButton = app.buttons["capture.mute"]
        XCTAssertTrue(muteButton.waitForExistence(timeout: 5))
        attach(app, name: "watch-scheme-s-listening")

        // Tap right cheek button to pause/mute and verify napping state (Watch Face toggle disabled, center tap does not unmute), then resume.
        muteButton.tap()
        wait(app.staticTexts["capture.status"], matches: "label CONTAINS %@", "已静音暂歇", timeout: 10)
        XCTAssertFalse(app.buttons["capture.watchFaceToggle"].isEnabled)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
        wait(app.staticTexts["capture.status"], matches: "label CONTAINS %@", "已静音暂歇", timeout: 5)
        toolbarButton("capture.more", in: app).tap()
        let moreToggleFace = app.buttons["capture.more.toggleFaceMode"]
        XCTAssertTrue(moreToggleFace.waitForExistence(timeout: 5))
        XCTAssertFalse(moreToggleFace.isEnabled)
        toolbarButton("capture.more.close", in: app).tap()
        attach(app, name: "watch-scheme-s-muted")
        muteButton.tap()
        waitListeningStatus(in: app)
        XCTAssertTrue(app.buttons["capture.watchFaceToggle"].isEnabled)

        // Switch right cheek button role to Recording Details via More menu, verify shortcut opens details,
        // and verify pausing via More menu temporarily surfaces coral Resume on bottom-right before restoring Details.
        toolbarButton("capture.more", in: app).tap()
        let roleRow = app.buttons["capture.more.rightButtonRole"]
        for _ in 0..<8 {
            if roleRow.exists && roleRow.isHittable { break }
            app.swipeUp()
        }
        wait(roleRow, matches: "hittable == true")
        roleRow.tap()
        toolbarButton("capture.more.close", in: app).tap()
        let detailsShortcut = app.buttons["capture.detailsShortcut"]
        XCTAssertTrue(detailsShortcut.waitForExistence(timeout: 5))
        detailsShortcut.tap()
        XCTAssertTrue(app.staticTexts["capture.elapsed"].waitForExistence(timeout: 5))
        closeDetails(in: app)
        toolbarButton("capture.more", in: app).tap()
        let moreToggleMute = app.buttons["capture.more.toggleMute"]
        for _ in 0..<6 {
            if moreToggleMute.exists && moreToggleMute.isHittable { break }
            app.swipeUp()
        }
        wait(moreToggleMute, matches: "hittable == true")
        moreToggleMute.tap()
        wait(app.staticTexts["capture.status"], matches: "label CONTAINS %@", "已静音暂歇", timeout: 10)
        XCTAssertTrue(muteButton.waitForExistence(timeout: 5), "Paused state must always surface 1-tap Resume button.")
        muteButton.tap()
        waitListeningStatus(in: app)
        XCTAssertTrue(detailsShortcut.waitForExistence(timeout: 5))
        toolbarButton("capture.more", in: app).tap()
        for _ in 0..<8 {
            if roleRow.exists && roleRow.isHittable { break }
            app.swipeUp()
        }
        wait(roleRow, matches: "hittable == true")
        roleRow.tap()
        toolbarButton("capture.more.close", in: app).tap()
        XCTAssertTrue(muteButton.waitForExistence(timeout: 5))

        let elapsed = openDetails(in: app)
        let initial = try XCTUnwrap(elapsed.value as? String)
        wait(elapsed, matches: "value != %@", initial, timeout: 10)
        let recordedDuration = try XCTUnwrap(elapsed.value as? String)
        XCTAssertTrue(app.buttons["capture.stop"].exists)
        app.buttons["capture.stop"].tap()
        wait(start, matches: "hittable == true AND enabled == true")
        XCTAssertFalse(primary.exists)
        XCTAssertFalse(app.buttons["capture.mark"].exists)
        attach(app, name: "watch-stopped-after-native-capture")

        app.terminate()
        app.launch()
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        wait(start, matches: "label == %@ AND enabled == true", "轻触以开始")
        XCTAssertFalse(primary.exists)
        XCTAssertNotEqual(recordedDuration, emptyDuration)
        XCTAssertEqual(openDetails(in: app).value as? String, emptyDuration)
        closeDetails(in: app)
        start.tap()
        waitListeningStatus(in: app)
        XCTAssertFalse(primary.exists)
        XCTAssertFalse(app.buttons["capture.mark"].exists)
        wait(openDetails(in: app), matches: "value != %@", emptyDuration, timeout: 10)
        closeDetails(in: app)
        toolbarButton("capture.more", in: app).tap()
        XCTAssertTrue(app.buttons["capture.info"].waitForExistence(timeout: 5))
        let moreStop = app.buttons["capture.more.stop"]
        XCTAssertTrue(moreStop.waitForExistence(timeout: 5))
        XCTAssertEqual(moreStop.label, "结束录音")
        wait(moreStop, matches: "enabled == true AND hittable == true")
        attach(app, name: "watch-more-native-capture")
        let build = app.staticTexts["capture.build"]
        let stopWasVisibleAtTop = moreStop.isHittable
        for _ in 0..<8 {
            if build.exists { break }
            app.swipeUp()
        }
        XCTAssertTrue(build.exists)
        if moreStop.exists {
            XCTAssertGreaterThan(build.frame.minY, moreStop.frame.minY)
        } else {
            XCTAssertTrue(stopWasVisibleAtTop, "capture.build must appear below capture.more.stop")
        }
        for _ in 0..<8 {
            if moreStop.isHittable { break }
            app.swipeDown()
        }
        wait(moreStop, matches: "enabled == true AND hittable == true")
        moreStop.tap()
        wait(start, matches: "hittable == true AND enabled == true")
        toolbarButton("capture.more", in: app).tap()
        XCTAssertTrue(app.buttons["capture.info"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["capture.more.stop"].exists)
        XCTAssertFalse(app.buttons["结束录音"].exists)
        toolbarButton("capture.more.close", in: app).tap()
        _ = openDetails(in: app)
        let pending = app.staticTexts["capture.pendingChunks"]
        wait(pending, matches: "label CONTAINS %@", "个片段等待接收确认")
        XCTAssertNotEqual(pending.label, "0 个片段等待接收确认")
        wait(pending, matches: "hittable == true")
        attach(app, name: "watch-pending-originals-before-restart")
        closeDetails(in: app)

        app.terminate()
        app.launch()
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        wait(start, matches: "hittable == true AND enabled == true")
        XCTAssertFalse(primary.exists)
        XCTAssertFalse(app.buttons["capture.mark"].exists)
        XCTAssertEqual(openDetails(in: app).value as? String, emptyDuration)
        wait(pending, matches: "label CONTAINS %@", "个片段等待接收确认")
        XCTAssertNotEqual(pending.label, "0 个片段等待接收确认")
        wait(pending, matches: "hittable == true")
        attach(app, name: "watch-pending-originals-after-restart")
        closeDetails(in: app)
    }

    func testRelaunchAfterRecordingOffersTapInsteadOfHistoricalInterruption() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MOMO_WATCH_TEST_RUN_ID"] = UUID().uuidString
        app.launch()
        defer { app.terminate() }
        let start = app.buttons["capture.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        wait(start, matches: "enabled == true AND hittable == true")
        start.tap()
        acceptWatchPermissionAlertIfPresent()
        waitListeningStatus(in: app)
        app.terminate()
        app.launch()
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        wait(start, matches: "label == %@ AND enabled == true", "轻触以开始")
        XCTAssertFalse(app.buttons["capture.primary"].exists)
        attach(app, name: "watch-relaunch-awaiting-start-tap")
        start.tap()
        waitListeningStatus(in: app)
    }

    func testWatchFaceModeStylesTapToRevealAndReturnToClockCopy() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MOMO_WATCH_TEST_RUN_ID"] = UUID().uuidString
        app.launch()
        defer { app.terminate() }

        let start = app.buttons["capture.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        wait(start, matches: "enabled == true AND hittable == true")
        start.tap()
        acceptWatchPermissionAlertIfPresent()
        waitListeningStatus(in: app)

        // 1. Tap the bottom-left frosted cheek button to enter Watch Face mode in 1 tap.
        let cheekFaceToggle = app.buttons["capture.watchFaceToggle"]
        XCTAssertTrue(cheekFaceToggle.waitForExistence(timeout: 5))
        wait(cheekFaceToggle, matches: "hittable == true")
        cheekFaceToggle.tap()

        // 2. Entering Watch Face mode briefly reveals top-right ••• pill, then auto-fades to 100% pure face
        let faceMore = toolbarButton("capture.more", in: app)
        XCTAssertTrue(faceMore.waitForExistence(timeout: 5))
        attach(app, name: "watch-02-companion-revealed")
        wait(faceMore, matches: "exists == false", timeout: 8)
        Thread.sleep(forTimeInterval: 0.5)
        attach(app, name: "watch-03-companion-pure")

        // 3. Tap screen to reveal ••• pill, open menu, switch style 静伴 -> 浮印 (row 2, zero scroll!)
        let screenCenter = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        screenCenter.tap()
        XCTAssertTrue(faceMore.waitForExistence(timeout: 5))
        wait(faceMore, matches: "hittable == true")
        faceMore.tap()

        let styleButton = app.buttons["capture.more.faceStyle"]
        XCTAssertTrue(styleButton.waitForExistence(timeout: 5))
        wait(styleButton, matches: "hittable == true")
        attach(app, name: "watch-04-more-menu-in-face")
        styleButton.tap()
        toolbarButton("capture.more.close", in: app).tap()
        wait(faceMore, matches: "exists == false", timeout: 8)
        attach(app, name: "watch-05-atelier-pure")

        // 4. Tap screen -> open menu -> switch style 浮印 -> 星轨
        screenCenter.tap()
        XCTAssertTrue(faceMore.waitForExistence(timeout: 5))
        wait(faceMore, matches: "hittable == true")
        faceMore.tap()
        XCTAssertTrue(styleButton.waitForExistence(timeout: 5))
        wait(styleButton, matches: "hittable == true")
        styleButton.tap()
        toolbarButton("capture.more.close", in: app).tap()
        wait(faceMore, matches: "exists == false", timeout: 8)
        attach(app, name: "watch-06-horizon-pure")

        // 5. Tap screen -> open menu -> verify continuity toggle & guidance directly in top-level More menu
        screenCenter.tap()
        XCTAssertTrue(faceMore.waitForExistence(timeout: 5))
        wait(faceMore, matches: "hittable == true")
        faceMore.tap()
        XCTAssertTrue(styleButton.waitForExistence(timeout: 5))
        let win = app.windows.firstMatch
        let dragUpFrom = win.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let dragUpTo = win.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.34))
        let continuityToggle = app.switches["capture.continuityToggle"]
        for _ in 0..<8 {
            if continuityToggle.exists && continuityToggle.isHittable { break }
            dragUpFrom.press(forDuration: 0.02, thenDragTo: dragUpTo)
        }
        XCTAssertTrue(continuityToggle.exists, "Continuity toggle must appear in the top-level More menu")
        attach(app, name: "watch-07-continuity-toggle-in-more-menu")
        let guidance = app.staticTexts["capture.returnToClockGuidance"]
        for _ in 0..<8 {
            if guidance.exists && guidance.isHittable && guidance.frame.midY > 64 { break }
            dragUpFrom.press(forDuration: 0.02, thenDragTo: dragUpTo)
        }
        XCTAssertTrue(guidance.exists, "Return-to-Clock guidance copy must exist in the top-level More menu")
        XCTAssertTrue(guidance.label.contains("开启「返回 App」"), "Expected Return-to-Clock guidance copy, got: \(guidance.label)")
        attach(app, name: "watch-08-return-to-clock-copy-in-more")

        // 6. Scroll back to top of More menu, switch back to standard mode, and stop recording to leave clean defaults
        let toggleFace = app.buttons["capture.more.toggleFaceMode"]
        for _ in 0..<10 {
            if toggleFace.exists && toggleFace.isHittable { break }
            app.swipeDown()
        }
        wait(toggleFace, matches: "hittable == true")
        toggleFace.tap()
        waitListeningStatus(in: app, timeout: 10)
        toolbarButton("capture.more", in: app).tap()
        let stop = app.buttons["capture.more.stop"]
        wait(stop, matches: "hittable == true")
        stop.tap()
        wait(start, matches: "hittable == true AND enabled == true")
    }

    private func scrollIntoWatchSafeBand(_ element: XCUIElement, in app: XCUIApplication) {
        let win = app.windows.firstMatch
        let dragUpFrom = win.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.68))
        let dragUpTo = win.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.44))
        let dragDownFrom = win.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.44))
        let dragDownTo = win.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.68))
        for _ in 0..<8 {
            if element.exists && element.isHittable && element.frame.midY > 74 && element.frame.midY < (win.frame.height - 20) {
                return
            }
            if element.exists && element.frame.midY <= 74 {
                dragDownFrom.press(forDuration: 0.05, thenDragTo: dragDownTo, withVelocity: .slow, thenHoldForDuration: 0.1)
            } else {
                dragUpFrom.press(forDuration: 0.05, thenDragTo: dragUpTo, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
        }
        wait(element, matches: "hittable == true")
    }

    private func acceptWatchPermissionAlertIfPresent() {
        let carousel = XCUIApplication(bundleIdentifier: "com.apple.Carousel")
        for title in ["允许", "Allow", "使用 App 期间允许", "Allow While Using App"] {
            let button = carousel.buttons[title]
            if button.waitForExistence(timeout: 1.5) {
                button.tap()
                return
            }
        }
    }

    private func openDetails(in app: XCUIApplication) -> XCUIElement {
        toolbarButton("capture.more", in: app).tap()
        let info = app.buttons["capture.info"]
        wait(info, matches: "hittable == true AND enabled == true")
        info.tap()
        let elapsed = app.staticTexts["capture.elapsed"]
        XCTAssertTrue(elapsed.waitForExistence(timeout: 5))
        wait(elapsed, matches: "hittable == true")
        return elapsed
    }

    private func closeDetails(in app: XCUIApplication) {
        let close = toolbarButton("capture.details.close", in: app)
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        wait(close, matches: "hittable == true AND enabled == true")
        close.tap()
        wait(app.staticTexts["capture.elapsed"], matches: "exists == false")
        wait(toolbarButton("capture.more", in: app), matches: "hittable == true")
    }

    private func toolbarButton(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        // watchOS wraps a toolbar control in a second Button with the same identifier.
        app.navigationBars.children(matching: .button).matching(identifier: identifier).element
    }

    private func waitListeningStatus(in app: XCUIApplication, timeout: TimeInterval = 20,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let status = app.staticTexts["capture.status"]
        let predicate = NSPredicate(format: "exists == true AND (label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@)",
                                    "一直在听", "听见你在说", "↑ 同步")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed,
                       "Watch UI did not reach active listening state (got: \(status.exists ? status.label : "<missing>"))",
                       file: file, line: line)
    }

    private func wait(_ element: XCUIElement, matches format: String, _ value: String? = nil,
                      timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = value.map { NSPredicate(format: format, $0) } ?? NSPredicate(format: format)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed,
                       "Watch UI did not reach the expected state: \(format)", file: file, line: line)
    }

    private func attach(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

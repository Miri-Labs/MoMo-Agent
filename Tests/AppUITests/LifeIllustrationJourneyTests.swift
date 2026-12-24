import XCTest
import UIKit

@MainActor
final class LifeIllustrationJourneyTests: XCTestCase {
    func testMapRepeatedZoomPinchPanAndReset() throws {
        continueAfterFailure = false
        let app = launch(appearance: .light)
        defer { app.terminate() }
        app.buttons["lifeIllustration.stamp.sample-morning"].tap()
        XCTAssertTrue(app.buttons["lifeIllustration.mode.map"].waitForExistence(timeout: 5))
        app.buttons["lifeIllustration.mode.map"].tap()
        assertMap(app)
        let surface = app.descendants(matching: .any)["lifeIllustration.map.surface"].firstMatch
        XCTAssertTrue(surface.exists)
        let first = app.buttons["lifeIllustration.map.card.sample-morning"]
        let initialFrame = first.frame
        let reset = app.buttons["lifeIllustration.map.fitAll"]
        let mapRight = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.44))
        let mapLeft = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.28, dy: 0.44))
        for _ in 0..<3 {
            app.buttons["lifeIllustration.map.zoomIn"].tap()
            app.buttons["lifeIllustration.map.zoomOut"].tap()
            surface.pinch(withScale: 1.3, velocity: 1)
            mapRight.press(forDuration: 0.05, thenDragTo: mapLeft)
            XCTAssertTrue(reset.isEnabled)
            XCTAssertEqual(first.frame.origin.y, initialFrame.origin.y, accuracy: 2)
            XCTAssertEqual(first.frame.width, initialFrame.width, accuracy: 2)
            reset.tap()
            let resetDone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false"), object: reset)
            XCTAssertEqual(XCTWaiter.wait(for: [resetDone], timeout: 5), .completed)
            XCTAssertEqual(first.frame.origin.y, initialFrame.origin.y, accuracy: 2)
        }
        // Swipe floating stop card left to step to next stop
        first.swipeLeft()
        let second = app.buttons["lifeIllustration.map.card.sample-code"]
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        mapLeft.press(forDuration: 0.05, thenDragTo: mapRight)
        XCTAssertTrue(second.isHittable)
        second.tap()
        XCTAssertTrue(app.buttons["lifeIllustration.viewer.close"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["lifeIllustration.viewer.page"].label, "02 / 04")
        app.buttons["lifeIllustration.mode.map"].tap()
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        app.buttons["lifeIllustration.map.previous"].tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        attach(app, name: "map_repeated_zoom_pinch_reset")
        app.buttons["lifeIllustration.map.close"].tap()
        XCTAssertTrue(app.buttons["lifeIllustration.stamp.sample-morning"].waitForExistence(timeout: 5))
    }

    func testDarkMapOpensAtExactRecordAndSelectsAnotherStop() {
        continueAfterFailure = false
        let app = launch(appearance: .dark)
        defer { app.terminate() }
        app.buttons["lifeIllustration.stamp.sample-code"].tap()
        XCTAssertTrue(app.staticTexts["lifeIllustration.viewer.page"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["lifeIllustration.viewer.page"].label, "02 / 04")
        app.buttons["lifeIllustration.mode.map"].tap()
        XCTAssertTrue(app.buttons["lifeIllustration.map.card.sample-code"].waitForExistence(timeout: 5))
        let pin = app.descendants(matching: .any)["lifeIllustration.map.pin.sample-night"].firstMatch
        let firstPin = app.descendants(matching: .any)["lifeIllustration.map.pin.sample-morning"].firstMatch
        assertStickerVisible(pin)
        assertStickerVisible(firstPin)
        pin.tap()
        XCTAssertTrue(app.buttons["lifeIllustration.map.card.sample-night"].waitForExistence(timeout: 5))
        assertStickerVisible(firstPin)
        assertStickerVisible(pin)
        pin.tap()
        XCTAssertTrue(app.buttons["lifeIllustration.viewer.close"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["lifeIllustration.viewer.page"].label, "04 / 04")
        app.buttons["lifeIllustration.mode.map"].tap()
        XCTAssertTrue(app.buttons["lifeIllustration.map.card.sample-night"].waitForExistence(timeout: 5))
        attach(app, name: "dark_map_selected_record")
    }

    func testSingleLocatedStickerStaysOnMapWhileReadingUnlocatedRecord() {
        continueAfterFailure = false
        let app = launch(appearance: .dark, timelineFixture: "life-illustrations-single-stop")
        defer { app.terminate() }
        app.buttons["lifeIllustration.stamp.sample-outdoor"].tap()
        XCTAssertTrue(app.buttons["lifeIllustration.mode.map"].waitForExistence(timeout: 5))
        app.buttons["lifeIllustration.mode.map"].tap()
        let pin = app.descendants(matching: .any)["lifeIllustration.map.pin.sample-outdoor"].firstMatch
        assertStickerVisible(pin)
        app.buttons["lifeIllustration.map.next"].tap()
        let card = app.buttons["lifeIllustration.map.card.sample-night"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["未记录位置"].exists)
        XCTAssertFalse(card.label.contains("先前途经的地点"))
        XCTAssertFalse(app.descendants(matching: .any)["lifeIllustration.map.pin.sample-night"].firstMatch.exists)
        assertStickerVisible(pin)
        attach(app, name: "single-sticker-with-unlocated-record")
        pin.tap()
        XCTAssertTrue(app.buttons["lifeIllustration.map.card.sample-outdoor"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["未记录位置"].exists)
        assertStickerVisible(pin)
    }

    private func assertStickerVisible(_ pin: XCUIElement) {
        // The artwork extends above its anchor. Check both selected and unselected pins
        // after asynchronous decoding, so a number badge or a photo placeholder cannot pass.
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            pin.exists && pin.frame.height > 50
        }, object: pin)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 8), .completed)
    }

    func testRealGeneratedImagesInTimelineViewerAndSettings() throws {
        continueAfterFailure = false
        let app = launch(appearance: .light)
        defer { app.terminate() }
        let firstStamp = app.buttons["lifeIllustration.stamp.sample-morning"]
        try assertJournalStrip(app)
        attach(app, name: "01_iphone_timeline_inline")
        assertJournalMastheadScrollsWithPage(app)
        firstStamp.tap()
        XCTAssertTrue(app.buttons["lifeIllustration.viewer.close"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["lifeIllustration.mode.map"].exists)
        XCTAssertEqual(app.staticTexts["lifeIllustration.viewer.page"].label, "01 / 04")
        attach(app, name: "02_iphone_sticker_stack")

        app.buttons["lifeIllustration.mode.map"].tap()
        assertMap(app)
        attach(app, name: "02_iphone_journey_map")
        assertMapZoomAndReset(app)
        openNightRecord(app)
        let caption = app.staticTexts["lifeIllustration.viewer.caption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["lifeIllustration.viewer.share"].exists)
        XCTAssertTrue(caption.label.contains("20:15–20:50"))
        XCTAssertEqual(app.staticTexts["lifeIllustration.viewer.page"].label, "04 / 04")
        XCTAssertFalse(app.staticTexts["lifeIllustration.viewer.summary"].label.isEmpty)
        XCTAssertTrue(app.buttons["lifeIllustration.viewer.thumb.sample-morning"].exists)
        attach(app, name: "03_iphone_detail_zoom")
        attach(app, name: "02_iphone_fullscreen_viewer")
        assertViewerInteractions(app, picture: firstStamp)
        let chatTab = app.tabBars.buttons["聊天"]
        XCTAssertTrue(chatTab.waitForExistence(timeout: 5))
        chatTab.tap()
        let settings = app.buttons["remote.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let generalRow = app.buttons["settings.general"]
        if generalRow.waitForExistence(timeout: 3) {
            generalRow.tap()
        }
        let row = app.buttons["settings.lifeIllustrations"]
        for _ in 0..<5 {
            if row.exists && row.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(row.isHittable)
        row.tap()
        XCTAssertTrue(app.switches["lifeIllustration.settings.enabled"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["lifeIllustration.settings.subscription"].label, "Codex 订阅可用")
        attach(app, name: "03_iphone_settings_row")
    }

    private func assertViewerInteractions(_ app: XCUIApplication, picture: XCUIElement) {
        XCTAssertEqual(app.staticTexts["lifeIllustration.viewer.page"].label, "04 / 04")
        let caption = app.staticTexts["lifeIllustration.viewer.caption"]
        let sticker = app.descendants(matching: .any)["lifeIllustration.viewer.image"].firstMatch
        XCTAssertTrue(sticker.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(sticker.frame.width, 160)

        // Double-tap zooms smoothly and reveals zoom reset pill
        sticker.doubleTap()
        let resetZoom = app.buttons["lifeIllustration.viewer.resetZoom"]
        XCTAssertTrue(resetZoom.waitForExistence(timeout: 5))
        resetZoom.tap()
        let zoomClosed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: resetZoom)
        XCTAssertEqual(XCTWaiter.wait(for: [zoomClosed], timeout: 5), .completed)

        // Rightward flick steps to previous sticker (04 -> 03)
        let lastCaption = caption.label
        sticker.swipeRight()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", lastCaption), object: caption)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)

        // Fan spread lets user pick any sticker directly
        let fanButton = app.buttons["lifeIllustration.stack.fan"]
        XCTAssertTrue(fanButton.waitForExistence(timeout: 5))
        fanButton.tap()
        let secondFanCard = app.descendants(matching: .any)["lifeIllustration.stack.card.sample-code"].firstMatch
        XCTAssertTrue(secondFanCard.waitForExistence(timeout: 5))
        attach(app, name: "02c_iphone_sticker_fan")
        secondFanCard.tap()
        let jumpedSecond = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "02 / 04"),
            object: app.staticTexts["lifeIllustration.viewer.page"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [jumpedSecond], timeout: 5), .completed)

        // Verify direct pagination dot jump to first sticker
        app.buttons["lifeIllustration.viewer.thumb.sample-morning"].tap()
        let jumpedFirst = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "01 / 04"),
            object: app.staticTexts["lifeIllustration.viewer.page"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [jumpedFirst], timeout: 5), .completed)

        // Single close dismisses straight back to Timeline (no nested map modal)
        app.buttons["lifeIllustration.viewer.close"].tap()
        XCTAssertTrue(picture.waitForExistence(timeout: 5))
        XCTAssertTrue(picture.isHittable)

        // Open again -> jump to Map -> select second stop -> switch to Sticker peer view
        picture.tap()
        XCTAssertTrue(app.buttons["lifeIllustration.mode.map"].waitForExistence(timeout: 5))
        app.buttons["lifeIllustration.mode.map"].tap()
        app.buttons["lifeIllustration.map.next"].tap()
        app.buttons["lifeIllustration.map.card.sample-code"].tap()
        XCTAssertTrue(app.buttons["lifeIllustration.viewer.close"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["lifeIllustration.viewer.page"].label, "02 / 04")
        app.buttons["lifeIllustration.viewer.close"].tap()
        XCTAssertTrue(picture.waitForExistence(timeout: 5))
        XCTAssertTrue(picture.isHittable)

        // Open night record and trigger source transcript lookup from the sticker stack
        picture.tap()
        app.buttons["lifeIllustration.mode.map"].tap()
        openNightRecord(app)
        app.buttons["lifeIllustration.viewer.source"].tap()
        let viewerDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: app.buttons["lifeIllustration.viewer.close"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [viewerDismissed], timeout: 5), .completed)
        if app.navigationBars["转录详情"].waitForExistence(timeout: 2) {
            app.navigationBars["转录详情"].buttons.element(boundBy: 0).tap()
        } else if app.alerts["资料暂不可用"].waitForExistence(timeout: 3) {
            app.alerts["资料暂不可用"].buttons["好"].tap()
        }
        XCTAssertTrue(picture.waitForExistence(timeout: 5))
        app.buttons["timeline.search.toggle"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["lifeIllustration.strip"].firstMatch.exists)
        app.buttons["timeline.search.toggle"].tap()
        XCTAssertTrue(picture.waitForExistence(timeout: 5))
    }

    func testDarkTimelineAndViewer() throws {
        continueAfterFailure = false
        let app = launch(appearance: .dark)
        defer { app.terminate() }
        let firstStamp = app.buttons["lifeIllustration.stamp.sample-morning"]
        try assertJournalStrip(app)
        try assertDarkCanvas(app)
        attach(app, name: "01b_iphone_timeline_inline_dark")
        assertJournalMastheadScrollsWithPage(app)
        firstStamp.tap()
        XCTAssertTrue(app.staticTexts["lifeIllustration.viewer.caption"].waitForExistence(timeout: 5))
        try assertDarkCanvas(app)
        attach(app, name: "02b_iphone_sticker_stack_dark")
        app.buttons["lifeIllustration.mode.map"].tap()
        assertMap(app)
        attach(app, name: "02b_iphone_journey_map_dark")
        openNightRecord(app)
        XCTAssertTrue(app.staticTexts["lifeIllustration.viewer.caption"].waitForExistence(timeout: 5))
        try assertDarkCanvas(app)
        attach(app, name: "02b_iphone_fullscreen_viewer_dark")
        attach(app, name: "03b_iphone_detail_zoom_dark")
        assertViewerInteractions(app, picture: firstStamp)
    }

    private func assertMap(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["lifeIllustration.map.close"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1.5)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
            object: app.descendants(matching: .any)["lifeIllustration.map.loading"].firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 30), .completed)
        XCTAssertFalse(app.staticTexts["地图暂不可用 · 已保留定位连线"].exists)
        XCTAssertFalse(app.staticTexts["低功耗定位 · 道路连线为估算"].exists)
        XCTAssertFalse(app.staticTexts["今日行程手帐"].exists)
        XCTAssertTrue(app.buttons["lifeIllustration.map.zoomIn"].isHittable)
        XCTAssertTrue(app.buttons["lifeIllustration.map.zoomOut"].isHittable)
        let first = app.buttons["lifeIllustration.map.card.sample-morning"]
        XCTAssertTrue(first.isHittable)
        XCTAssertTrue(app.frame.contains(first.frame))
        XCTAssertFalse(app.buttons["lifeIllustration.map.previous"].isEnabled)
        XCTAssertTrue(app.buttons["lifeIllustration.map.next"].isEnabled)
        XCTAssertFalse(app.buttons["lifeIllustration.map.card.sample-night"].exists)
    }

    private func openNightRecord(_ app: XCUIApplication) {
        let next = app.buttons["lifeIllustration.map.next"]
        for id in ["sample-code", "sample-outdoor", "sample-night"] {
            next.tap()
            XCTAssertTrue(app.buttons["lifeIllustration.map.card." + id].waitForExistence(timeout: 5))
        }
        XCTAssertFalse(next.isEnabled)
        app.buttons["lifeIllustration.map.card.sample-night"].tap()
    }

    private func assertMapZoomAndReset(_ app: XCUIApplication) {
        let zoomIn = app.buttons["lifeIllustration.map.zoomIn"]
        XCTAssertTrue(zoomIn.isHittable)
        zoomIn.tap()
        let fitAll = app.buttons["lifeIllustration.map.fitAll"]
        XCTAssertTrue(fitAll.waitForExistence(timeout: 5))
        fitAll.tap()
        let resetDone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false"), object: fitAll)
        XCTAssertEqual(XCTWaiter.wait(for: [resetDone], timeout: 5), .completed)
        XCTAssertTrue(app.buttons["lifeIllustration.map.card.sample-morning"].waitForExistence(timeout: 5))
    }

    private func launch(appearance: XCUIDevice.Appearance, timelineFixture: String = "life-illustrations") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["MOMO_UI_TEST_RUN_ID"] = UUID().uuidString
        app.launchEnvironment["MOMO_UI_TEST_TIMELINE_FIXTURE"] = timelineFixture
        app.launchEnvironment["MOMO_UI_TEST_WATCH_STATUS"] = "paused"
        app.launchEnvironment["MOMO_UI_TEST_APPEARANCE"] = appearance == .dark ? "dark" : "light"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        if app.buttons["welcome.skip"].waitForExistence(timeout: 5) {
            app.buttons["welcome.skip"].tap()
            app.buttons["welcome.start"].tap()
            XCTAssertTrue(app.buttons["稍后配对"].waitForExistence(timeout: 5))
            app.buttons["稍后配对"].tap()
        }
        XCTAssertTrue(app.tabBars.buttons["转录"].waitForExistence(timeout: 20))
        app.tabBars.buttons["转录"].tap()
        return app
    }

    private func assertDarkCanvas(_ app: XCUIApplication) throws {
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        let rgba = try pixel(image, x: image.width - 12, y: image.height / 2)
        XCTAssertLessThan(rgba[0], 64, "The exported dark screenshot must actually have a dark canvas.")
        XCTAssertLessThan(rgba[1], 64)
        XCTAssertLessThan(rgba[2], 64)
    }

    private func assertJournalStrip(_ app: XCUIApplication) throws {
        XCTAssertFalse(app.buttons["library.watchStatus"].exists)
        XCTAssertFalse(app.buttons["library.earphoneStatus"].exists)
        XCTAssertFalse(app.buttons["library.more"].exists)
        let datePicker = app.buttons["timeline.datePicker"]
        XCTAssertTrue(datePicker.waitForExistence(timeout: 10))
        let strip = app.descendants(matching: .any)["lifeIllustration.strip"].firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "Journal stamp strip must be immediately visible on entry without upward scrolling.")
        XCTAssertEqual(strip.frame.minX, 24, accuracy: 1.5)
        XCTAssertEqual(strip.frame.width, app.frame.width - 48, accuracy: 2)
        XCTAssertGreaterThanOrEqual(strip.frame.height, 74)
        XCTAssertLessThanOrEqual(strip.frame.height, 108)
        XCTAssertGreaterThanOrEqual(strip.frame.minY, datePicker.frame.maxY - 2)
        let mapButton = app.buttons["lifeIllustration.strip.map"]
        XCTAssertTrue(mapButton.exists && mapButton.isHittable)
        let cards = ["sample-morning", "sample-code", "sample-outdoor", "sample-night"].map {
            app.buttons["lifeIllustration.stamp.\($0)"]
        }
        for (index, card) in cards.enumerated() {
            XCTAssertTrue(card.isHittable, "Sticker \(index) must be immediately hittable on initial open without scrolling.")
            XCTAssertGreaterThanOrEqual(card.frame.width, 52)
            XCTAssertLessThanOrEqual(card.frame.width, 72)
            XCTAssertGreaterThanOrEqual(card.frame.height, 68)
            XCTAssertLessThanOrEqual(card.frame.height, 88)
            XCTAssertEqual(card.frame.minY, cards[0].frame.minY, accuracy: 1.5)
            if index > 0 {
                XCTAssertGreaterThanOrEqual(card.frame.minX, cards[index - 1].frame.maxX - 1)
            }
            XCTAssertGreaterThanOrEqual(card.frame.minY, strip.frame.minY - 1)
            XCTAssertLessThanOrEqual(card.frame.maxY, strip.frame.maxY + 1)
            XCTAssertFalse(card.label.contains("№"))
        }
        XCTAssertTrue(cards[0].label.contains("草图纸"))
        XCTAssertTrue(cards[1].label.contains("积木"))
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "timeline.window."))
        let firstVisibleRow = rows.element(boundBy: 0)
        let secondVisibleRow = rows.element(boundBy: 1)
        XCTAssertTrue(firstVisibleRow.waitForExistence(timeout: 10))
        XCTAssertTrue(firstVisibleRow.isHittable)
        XCTAssertTrue(secondVisibleRow.isHittable)
        XCTAssertLessThanOrEqual(strip.frame.maxY, firstVisibleRow.frame.minY + 18)
        XCTAssertEqual(firstVisibleRow.frame.maxY, secondVisibleRow.frame.minY, accuracy: 1)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "lifeIllustration.inline.")).firstMatch.exists)
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        let scale = CGFloat(image.width) / app.frame.width
        let x = Int((firstVisibleRow.frame.minX + 22) * scale)
        var detectedSpine = false
        for y in stride(from: firstVisibleRow.frame.maxY - 12, through: secondVisibleRow.frame.minY - 2, by: 3) {
            let line = try pixel(image, x: x, y: Int(y * scale))
            let canvas = try pixel(image, x: x + Int(6 * scale), y: Int(y * scale))
            if abs(Int(line[0]) - Int(canvas[0])) > 6 {
                detectedSpine = true
                break
            }
        }
        XCTAssertTrue(detectedSpine, "Vertical timeline spine must connect consecutive timeline rows.")
        // Verify no dangling vertical spine stub pokes above the very first spine item's timestamp.
        let earlyRow = app.buttons["timeline.early.toggle"]
        let topSpineRow = earlyRow.exists ? earlyRow : firstVisibleRow
        let aboveY = Int((topSpineRow.frame.minY - 2) * scale)
        let aboveLine = try pixel(image, x: x, y: aboveY)
        let aboveCanvas = try pixel(image, x: x + Int(6 * scale), y: aboveY)
        XCTAssertLessThanOrEqual(abs(Int(aboveLine[0]) - Int(aboveCanvas[0])), 4,
            "No dangling spine line may protrude above the first timestamp.")
    }

    private func assertJournalMastheadScrollsWithPage(_ app: XCUIApplication) {
        let strip = app.descendants(matching: .any)["lifeIllustration.strip"].firstMatch
        let pager = app.scrollViews["timeline.dayPager"]
        let topY = strip.frame.minY
        pager.swipeUp()
        let scrolledAway = !strip.exists || !app.buttons["lifeIllustration.stamp.sample-morning"].isHittable || strip.frame.minY < topY - 40
        XCTAssertTrue(scrolledAway, "Journal stamp masthead must scroll away naturally with page content rather than sticking to the top.")
        for _ in 0..<5 {
            if app.buttons["lifeIllustration.stamp.sample-morning"].isHittable { break }
            pager.swipeDown()
        }
        XCTAssertTrue(app.buttons["lifeIllustration.stamp.sample-morning"].isHittable)
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return rgba
    }

    private func attach(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

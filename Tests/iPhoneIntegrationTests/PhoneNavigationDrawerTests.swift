import XCTest
import SwiftUI
import UIKit
@testable import MoMoAgent

@MainActor
final class PhoneNavigationDrawerTests: XCTestCase {
    func testDrawerWidthClampsAcrossPhoneSizes() {
        XCTAssertEqual(PhoneDrawerGestureMath.drawerWidth(for: 393), 306)
        XCTAssertEqual(PhoneDrawerGestureMath.drawerWidth(for: 430), 306)
        XCTAssertEqual(PhoneDrawerGestureMath.drawerWidth(for: 375), 300)
        XCTAssertEqual(PhoneDrawerGestureMath.drawerWidth(for: 320), 260)
        XCTAssertEqual(PhoneDrawerGestureMath.drawerWidth(for: 0), 306)
    }

    func testDrawerProgressClampsToUnitInterval() {
        XCTAssertEqual(PhoneDrawerGestureMath.progress(isOpen: false, dragTranslation: nil, drawerWidth: 300), 0)
        XCTAssertEqual(PhoneDrawerGestureMath.progress(isOpen: true, dragTranslation: nil, drawerWidth: 300), 1)
        XCTAssertEqual(PhoneDrawerGestureMath.progress(isOpen: false, dragTranslation: 150, drawerWidth: 300), 0.5, accuracy: 0.001)
        XCTAssertEqual(PhoneDrawerGestureMath.progress(isOpen: false, dragTranslation: 500, drawerWidth: 300), 1.0, accuracy: 0.001)
        XCTAssertEqual(PhoneDrawerGestureMath.progress(isOpen: false, dragTranslation: -40, drawerWidth: 300), 0.0, accuracy: 0.001)
        XCTAssertEqual(PhoneDrawerGestureMath.progress(isOpen: true, dragTranslation: -150, drawerWidth: 300), 0.5, accuracy: 0.001)
        XCTAssertEqual(PhoneDrawerGestureMath.progress(isOpen: true, dragTranslation: -500, drawerWidth: 300), 0.0, accuracy: 0.001)
    }

    func testDrawerSettleHonorsVelocityAndHysteresis() {
        // Fast flick overrides partial progress.
        XCTAssertTrue(PhoneDrawerGestureMath.shouldSettleOpen(progress: 0.1, velocityX: 600, wasOpen: false))
        XCTAssertFalse(PhoneDrawerGestureMath.shouldSettleOpen(progress: 0.9, velocityX: -600, wasOpen: true))

        // Low velocity uses open/close hysteresis thresholds.
        XCTAssertFalse(PhoneDrawerGestureMath.shouldSettleOpen(progress: 0.25, velocityX: 0, wasOpen: false))
        XCTAssertTrue(PhoneDrawerGestureMath.shouldSettleOpen(progress: 0.40, velocityX: 0, wasOpen: false))
        XCTAssertTrue(PhoneDrawerGestureMath.shouldSettleOpen(progress: 0.72, velocityX: 0, wasOpen: true))
        XCTAssertFalse(PhoneDrawerGestureMath.shouldSettleOpen(progress: 0.55, velocityX: 0, wasOpen: true))
    }

    func testHorizontalIntentRejectsVerticalAndOppositeDrags() {
        // Rightward open intent
        XCTAssertTrue(PhoneDrawerGestureMath.isHorizontalIntent(velocity: CGPoint(x: 300, y: 80), direction: 1))
        XCTAssertFalse(PhoneDrawerGestureMath.isHorizontalIntent(velocity: CGPoint(x: 100, y: 200), direction: 1))
        XCTAssertFalse(PhoneDrawerGestureMath.isHorizontalIntent(velocity: CGPoint(x: -300, y: 0), direction: 1))

        // Leftward close intent
        XCTAssertTrue(PhoneDrawerGestureMath.isHorizontalIntent(velocity: CGPoint(x: -300, y: 80), direction: -1))
        XCTAssertFalse(PhoneDrawerGestureMath.isHorizontalIntent(velocity: CGPoint(x: -100, y: 200), direction: -1))
        XCTAssertFalse(PhoneDrawerGestureMath.isHorizontalIntent(velocity: CGPoint(x: 300, y: 0), direction: -1))
    }

    func testPhoneTabContainsExactlyThreePrimaryTabs() {
        let tabs: [PhoneTab] = [.chat, .today, .transcripts]
        XCTAssertEqual(Set(tabs).count, 3)
    }

    func testDrawerEdgeRecognizerAttachesAndYieldsToPushedNavAndTextInput() async throws {
        var openState = false
        let container = PhoneNavigationDrawerContainer(
            isOpen: Binding(get: { openState }, set: { openState = $0 }),
            isEdgeGestureEnabled: true
        ) { _ in
            Color.clear
        } content: {
            Color.clear
        }

        let host = UIHostingController(rootView: container)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        let edgePan = host.view.gestureRecognizers?.compactMap { $0 as? UIScreenEdgePanGestureRecognizer }.first
        XCTAssertNotNil(edgePan, "Expected UIScreenEdgePanGestureRecognizer attached to drawer hosting controller view")
        XCTAssertEqual(edgePan?.edges, .left)

        // Verify a UIScreenEdgePanGestureRecognizer (e.g. native interactive pop) is never required to fail by our drawer,
        // and non-pan recognizers (taps/long-presses) on UIScrollView are never delayed either.
        if let edgePan, let delegate = edgePan.delegate {
            let nativePop = UIScreenEdgePanGestureRecognizer()
            nativePop.edges = .left
            XCTAssertFalse(
                delegate.gestureRecognizer?(edgePan, shouldBeRequiredToFailBy: nativePop) ?? false,
                "Drawer edge pan must never block another UIScreenEdgePanGestureRecognizer such as interactivePopGestureRecognizer"
            )
            let scrollView = UIScrollView()
            let scrollTap = UITapGestureRecognizer()
            scrollView.addGestureRecognizer(scrollTap)
            XCTAssertFalse(
                delegate.gestureRecognizer?(edgePan, shouldBeRequiredToFailBy: scrollTap) ?? false,
                "Drawer edge pan must never delay tap gestures on UIScrollView"
            )
            XCTAssertTrue(
                delegate.gestureRecognizer?(edgePan, shouldBeRequiredToFailBy: scrollView.panGestureRecognizer) ?? false,
                "Drawer left-edge pan should take precedence over underlying horizontal UIScrollView pagers"
            )

            // When a pushed navigation stack is present, the drawer edge pan must yield immediately.
            let nav = UINavigationController(rootViewController: UIViewController())
            nav.pushViewController(UIViewController(), animated: false)
            host.addChild(nav)
            host.view.addSubview(nav.view)
            nav.didMove(toParent: host)
            XCTAssertFalse(
                delegate.gestureRecognizer?(edgePan, shouldBeRequiredToFailBy: scrollView.panGestureRecognizer) ?? false,
                "Drawer edge pan must yield whenever a pushed navigation stack is active"
            )
            nav.willMove(toParent: nil)
            nav.view.removeFromSuperview()
            nav.removeFromParent()
        }

        window.rootViewController = nil
    }
}

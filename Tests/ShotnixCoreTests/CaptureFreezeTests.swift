import AppKit
import XCTest
@testable import ShotnixCore

/// One selection on the main screen. Real stills are checked in ScreenshotFreezeIntegrationTests.
@MainActor
final class CaptureFreezeTests: XCTestCase {

    private var suiteName: String!
    private var selection: AreaSelectionWindow?
    private var engine: CaptureEngine!
    private var completions: [CGRect?] = []
    private var deadline: TimeInterval = 0

    override func setUp() async throws {
        _ = NSApplication.shared
        suiteName = "ShotnixCoreTests.CaptureFreeze.\(UUID().uuidString)"
        Settings.defaults = UserDefaults(suiteName: suiteName)!
        deadline = AreaSelectionWindow.freezeDeadline
        engine = CaptureEngine()
        completions = []
    }

    override func tearDown() async throws {
        if selection?.isShowingOverlays == true { selection?.cancel() }
        selection = nil
        engine = nil
        AreaSelectionWindow.freezeDeadline = deadline
        Settings.defaults.removePersistentDomain(forName: suiteName)
        Settings.defaults = .standard
    }

    // MARK: Support

    private func picture(_ color: NSColor) -> CGImage {
        let context = CGContext(data: nil, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(color.usingColorSpace(.sRGB)!.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
        return context.makeImage()!
    }

    private func makeSelection(mode: SelectionMode = .area, freezes: Bool, delay: TimeInterval, image: CGImage? = nil, onStill: (() -> Void)? = nil) -> AreaSelectionWindow {
        let selection = AreaSelectionWindow(mode: mode, freezesScreen: freezes) { [weak self] rect, _ in
            self?.completions.append(rect)
        }
        selection.stillProvider = { screen in
            onStill?()
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let image else { return nil }
            return FrozenScreen(image: image, screenFrame: screen.frame)
        }
        self.selection = selection
        return selection
    }

    private func sleep(_ seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func waitForStill(_ selection: AreaSelectionWindow) async throws {
        for _ in 0..<100 {
            if selection.showsFrozenScreen { return }
            try await sleep(0.02)
        }
        XCTFail("the still never arrived")
    }

    /// The selection views now on screen, by display.
    private func overlayViews() -> [(view: SelectionOverlayView, screen: NSScreen)] {
        NSApp.windows.filter(\.isVisible).compactMap { window in
            guard let view = window.contentView?.subviews.compactMap({ $0 as? SelectionOverlayView }).first,
                  let screen = NSScreen.screens.first(where: { $0.frame == window.frame }) else { return nil }
            return (view, screen)
        }
    }

    /// Drags out a selection on `screen`'s overlay, as the mouse would.
    private func select(on screen: NSScreen) async throws {
        let view = try XCTUnwrap(overlayViews().first { $0.screen == screen }?.view)
        view.captureImmediately = true
        let number = try XCTUnwrap(view.window).windowNumber
        func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        view.mouseDown(with: event(.leftMouseDown, CGPoint(x: 100, y: 100)))
        view.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: 200, y: 180)))
        view.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: 300, y: 250)))
        view.mouseUp(with: event(.leftMouseUp, CGPoint(x: 300, y: 250)))
        // The completion fires on the next turn of the run loop.
        try await sleep(0.2)
    }

    // MARK: Live, as before

    func testWithoutFreezingTheOverlayShowsImmediatelyAndTheShotIsTakenLive() async throws {
        var asked = 0
        let selection = makeSelection(freezes: false, delay: 0.15, onStill: { asked += 1 })
        let started = Date()
        await selection.prepareAndShow(engine: engine)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.1, "the overlays don't wait for the stills")
        XCTAssertTrue(selection.isShowingOverlays)
        XCTAssertEqual(selection.showsFrozenScreen, false)

        try await select(on: try XCTUnwrap(NSScreen.main))
        XCTAssertEqual(completions.count, 1)
        XCTAssertEqual(completions.first??.size, CGSize(width: 200, height: 150))
        XCTAssertNil(selection.selectedFrozenScreen, "captured live")
        XCTAssertEqual(asked, 0, "live selection does not request display stills")
    }

    func testWindowModeNeverFreezes() async throws {
        var asked = 0
        let selection = makeSelection(mode: .window, freezes: true, delay: 0, onStill: { asked += 1 })
        await selection.prepareAndShow(engine: engine)
        XCTAssertTrue(selection.isShowingOverlays)
        try await sleep(0.1)
        XCTAssertEqual(asked, 0, "a window is picked on the live screen: no stills at all")
        XCTAssertEqual(selection.showsFrozenScreen, false)
    }

    // MARK: Frozen

    func testOnlyMainScreenIsRequestedOnceTheOverlayIsReady() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let green = picture(.systemGreen)
        var requests = 0
        let selection = makeSelection(freezes: true, delay: 0, image: green) { [weak self] in
            requests += 1
            XCTAssertTrue(self?.selection?.isShowingOverlays == true)
        }
        await selection.prepareAndShow(engine: engine)
        try await waitForStill(selection)
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(selection.showsFrozenScreen)
        XCTAssertEqual(overlayViews().count, 1)
        try await select(on: screen)
        XCTAssertEqual(completions.count, 1)
        let frozen = try XCTUnwrap(selection.selectedFrozenScreen)
        XCTAssertTrue(frozen.image === green)
        XCTAssertEqual(frozen.screenFrame, screen.frame)
        XCTAssertFalse(selection.isShowingOverlays)
    }

    func testMissingScreenCompletesOnceWithoutStartingCapture() async {
        let selection = makeSelection(freezes: true, delay: 0) { XCTFail("No screen") }
        await selection.prepareAndShow(engine: engine, screen: nil)
        selection.cancel()
        XCTAssertFalse(selection.isShowingOverlays)
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(completions.first ?? nil)
    }

    func testSlowStillDoesNotBlockFirstDrawAndSleepCancels() async throws {
        let selection = makeSelection(freezes: true, delay: 1, image: picture(.systemGreen))
        let start = Date()
        await selection.prepareAndShow(engine: engine)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.35)
        let view = try XCTUnwrap(overlayViews().first?.view)
        XCTAssertNil(view.firstDrawStart)
        XCTAssertFalse(selection.showsFrozenScreen)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertFalse(selection.isShowingOverlays)
        XCTAssertEqual(completions.count, 1)
    }

    func testEscCancelsAFrozenSelection() async throws {
        let selection = makeSelection(freezes: true, delay: 0)
        await selection.prepareAndShow(engine: engine)
        let view = try XCTUnwrap(overlayViews().first?.view)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: try XCTUnwrap(view.window).windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        view.keyDown(with: escape)
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(completions.first ?? nil)
        XCTAssertFalse(selection.isShowingOverlays)
        XCTAssertNil(selection.selectedFrozenScreen)
    }

    func testAStillThatTakesTooLongDoesNotHoldTheOverlay() async throws {
        AreaSelectionWindow.freezeDeadline = 0.5
        let selection = makeSelection(freezes: true, delay: 1.2)
        let started = Date()
        await selection.prepareAndShow(engine: engine)
        let waited = Date().timeIntervalSince(started)
        XCTAssertLessThan(waited, 0.35, "the first drag must not wait for the focus deadline")
        XCTAssertTrue(selection.isShowingOverlays)
        XCTAssertEqual(selection.showsFrozenScreen, false, "live until its still is there")

        try await select(on: try XCTUnwrap(NSScreen.main))
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(selection.selectedFrozenScreen, "selected on the live screen, so captured live")
        // The still arriving after the selection is over changes nothing.
        try await sleep(1.3)
        XCTAssertFalse(selection.isShowingOverlays)
        XCTAssertNil(selection.selectedFrozenScreen)
    }

    func testALateStillFreezesItsDisplayWhenItArrives() async throws {
        AreaSelectionWindow.freezeDeadline = 0.1
        let green = picture(.systemGreen)
        let selection = makeSelection(freezes: true, delay: 0.45, image: green)
        await selection.prepareAndShow(engine: engine)
        XCTAssertEqual(selection.showsFrozenScreen, false)
        try await waitForStill(selection)
        XCTAssertEqual(selection.showsFrozenScreen, true)
        try await select(on: try XCTUnwrap(NSScreen.main))
        XCTAssertTrue(try XCTUnwrap(selection.selectedFrozenScreen).image === green, "selected on the still, so cut from it")
    }

    func testAStillThatFailsLeavesItsDisplayLive() async throws {
        let selection = makeSelection(freezes: true, delay: 0.05)
        await selection.prepareAndShow(engine: engine)
        XCTAssertTrue(selection.isShowingOverlays)
        XCTAssertEqual(selection.showsFrozenScreen, false)
        try await select(on: try XCTUnwrap(NSScreen.main))
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(selection.selectedFrozenScreen)
    }

    func testCancellingWhileTheStillIsTakenDoesNotRestoreTheOverlay() async throws {
        AreaSelectionWindow.freezeDeadline = 0.25
        let selection = makeSelection(freezes: true, delay: 0.2, image: picture(.systemGreen))
        await selection.prepareAndShow(engine: engine)
        try await sleep(0.05)
        XCTAssertTrue(selection.isShowingOverlays)
        selection.cancel()
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(completions.first ?? nil)
        try await sleep(0.3)
        XCTAssertFalse(selection.isShowingOverlays)
        XCTAssertTrue(overlayViews().isEmpty)
        XCTAssertEqual(completions.count, 1, "told once")
    }

    func testLiveBackdropIsHitTestableWithoutPaintingTheWholeSelectionView() async throws {
        let selection = makeSelection(freezes: false, delay: 0)
        await selection.prepareAndShow(engine: engine)
        let view = try XCTUnwrap(overlayViews().first?.view)
        let backdrop = try XCTUnwrap(view.superview?.subviews.first)
        XCTAssertFalse(backdrop.isHidden)
        let alpha = try XCTUnwrap(backdrop.layer?.backgroundColor?.alpha)
        XCTAssertGreaterThanOrEqual(alpha, 1.0 / 255.0)
        XCTAssertLessThan(alpha, 0.01)
        let patch = CGRect(x: 4, y: 4, width: 10, height: 10)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: patch))
        view.cacheDisplay(in: patch, to: bitmap)
        XCTAssertEqual(bitmap.colorAt(x: 5, y: 5)?.alphaComponent, 0)
    }

    // MARK: The setting

    func testFreezingIsOffUnlessTurnedOn() {
        XCTAssertFalse(Settings.freezeScreenWhileSelecting)
        Settings.freezeScreenWhileSelecting = true
        XCTAssertTrue(Settings.freezeScreenWhileSelecting)
        XCTAssertTrue(Settings.defaults.bool(forKey: "freezeScreenWhileSelecting"), "the key the Settings window binds to")
    }
}

import AppKit

enum SelectionMode { case area, window }

/// Full-screen translucent overlay that lets the user drag-select a region.
/// In `.window` mode it highlights the window under the cursor instead.
/// With `freezesScreen`, an area is selected on a still of the screen taken
/// the moment the selection begins (FrozenScreen).
@MainActor
final class AreaSelectionWindow: NSObject {

    // Completion: selected rect in screen coordinates (AppKit, bottom-left), or nil if cancelled
    typealias Completion = (CGRect?, NSScreen?) -> Void

    private let mode: SelectionMode
    private let freezesScreen: Bool
    private let completion: Completion
    private var overlay: SelectionOverlayWindow?
    private var still: FrozenScreen?
    private var stillTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var screenChanged: NSObjectProtocol?
    private var isOver = false

    /// In `.window` mode: the CGWindowID of the clicked window, set just
    /// before the completion fires. Enables isolated single-window capture.
    private(set) var selectedWindowID: CGWindowID?

    /// With the screen frozen: the still of the display the selection was
    /// made on, set just before the completion fires. The shot is cut from it.
    private(set) var selectedFrozenScreen: FrozenScreen?

    /// Pointer position in global AppKit coordinates at the moment of capture.
    private(set) var selectionEndPoint: CGPoint?

    /// Delay only keyboard focus so activation need not dismiss an open menu before the still.
    static var freezeDeadline: TimeInterval = 0.05

    /// Takes a display's still. Tests put their own pictures here.
    var stillProvider: ((NSScreen) async -> FrozenScreen?)?

    /// Whether a window of Shotnix's follows a finished selection and
    /// needs the keyboard (a countdown, the recording controls, a result).
    /// Otherwise the app the user was in gets it back as the overlay closes.
    private let leadsToAnotherWindow: Bool

    init(mode: SelectionMode, freezesScreen: Bool = false, leadsToAnotherWindow: Bool = false, completion: @escaping Completion) {
        self.mode = mode
        self.freezesScreen = freezesScreen && mode == .area
        self.leadsToAnotherWindow = leadsToAnotherWindow
        self.completion = completion
    }

    private var keyMonitor: Any?

    var showsFrozenScreen: Bool { overlay?.showsFrozenScreen == true }
    var isShowingOverlays: Bool { overlay != nil }

    func prepareAndShow(engine: CaptureEngine, screen: NSScreen? = NSScreen.main,
                        started: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) async {
        guard !isOver else { return }
        guard let screen else {
            isOver = true
            completion(nil, nil)
            return
        }
        CaptureFocus.begin()
        let id = screen.displayID
        let frame = screen.frame
        let scale = screen.backingScaleFactor
        screenChanged = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let current = NSScreen.main, current.displayID == id,
                      current.frame == frame, current.backingScaleFactor == scale else {
                    self?.cancel()
                    return
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenSleeping),
            name: NSWorkspace.screensDidSleepNotification, object: nil)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53 else { return event }
            self.cancel()
            return nil
        }

        // A live overlay can take the first drag while ScreenCaptureKit wakes up.
        // Check for a menu in parallel with window creation. Activation closes it.
        let menu = freezesScreen && !NSApp.isActive
            ? Task.detached(priority: .userInitiated) { Self.hasOpenMenu() }
            : nil
        showOverlay(on: screen, started: started)
        guard freezesScreen else {
            activateOverlay()
            return
        }

        let provider = stillProvider ?? { screen in await Self.still(of: screen, engine: engine) }
        if let menu {
            deadlineTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.freezeDeadline * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.activateOverlay()
            }
            Task { @MainActor [weak self] in
                guard !(await menu.value), self?.deadlineTask != nil else { return }
                self?.activateOverlay()
            }
        } else {
            activateOverlay()
        }
        stillTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let result = await provider(screen)
            guard let self, !self.isOver else { return }
            self.still = result
            self.overlay?.showBackdrop(result?.image)
            if self.deadlineTask != nil { self.activateOverlay() }
            self.refreshIdleCursor()
        }
    }

    nonisolated private static func hasOpenMenu() -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]] else { return true }
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return windows.contains { ($0[kCGWindowLayer as String] as? Int) == menuLevel }
    }

    @objc private func screenSleeping() { cancel() }

    /// A display's still, at its pixel size.
    private static func still(of screen: NSScreen, engine: CaptureEngine) async -> FrozenScreen? {
        let frame = screen.frame
        guard let image = await engine.captureRectToImage(frame, on: screen, purpose: "selection still") else { return nil }
        var rect = NSRect(origin: .zero, size: frame.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        return FrozenScreen(image: cgImage, screenFrame: frame)
    }

    private func showOverlay(on screen: NSScreen, started: CFAbsoluteTime) {
        NSApp.ensureForegroundCapable()
        let window = SelectionOverlayWindow(screen: screen, mode: mode)
        window.selectionHandler = { [weak self] rect, windowID, endPoint in
            self?.selectedWindowID = windowID
            self?.selectionEndPoint = endPoint
            self?.finish(rect: rect, screen: screen)
        }
        window.cancelHandler = { [weak self] in self?.cancel() }
        window.clickHandler = window.cancelHandler
        overlay = window
        NSCursor.crosshair.push()
        window.show(started: started)
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshIdleCursor),
            name: NSApplication.didBecomeActiveNotification, object: NSApp
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshIdleCursor),
            name: NSWindow.didBecomeKeyNotification, object: window
        )
    }

    private func activateOverlay() {
        deadlineTask?.cancel()
        deadlineTask = nil
        focusOverlay()
        // The previous app may restore its cursor as it resigns, even AFTER
        // didBecomeActive. Cover the short handoff, never the whole selection.
        Task { @MainActor [weak self] in
            for tick in 1...15 {
                try? await Task.sleep(nanoseconds: 10_000_000)
                guard let self, self.overlay?.isIdle == true else { return }
                if tick == 5 || tick == 15 {
                    self.focusOverlay()
                } else {
                    self.refreshIdleCursor()
                }
            }
        }
    }

    private func focusOverlay() {
        guard let first = overlay, first.isVisible else { return }
        defer { refreshIdleCursor() }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        if !first.isKeyWindow {
            first.makeKeyAndOrderFront(nil)
            first.makeMain()
        }
        if first.firstResponder !== first.selectionView { first.makeFirstResponder(first.selectionView) }
    }

    @objc private func refreshIdleCursor() {
        guard NSApp.isActive else { return }
        let pointer = NSEvent.mouseLocation
        // Activation can restore the previous app's cursor after the initial
        // push. Reapply it without waiting for the pointer to move.
        guard let overlay, overlay.isVisible, overlay.isIdle, overlay.frame.contains(pointer) else { return }
        NSCursor.crosshair.set()
    }

    private func finish(rect: CGRect, screen: NSScreen) {
        guard !isOver else { return }
        if showsFrozenScreen { selectedFrozenScreen = still }
        tearDown(more: leadsToAnotherWindow)
        if #available(macOS 14.0, *) {
            // SCK captures exclude Shotnix's own windows, so there's no need
            // to wait for the dimming overlay to leave the compositor —
            // fire on the next runloop tick and shave ~80ms off the shutter.
            // Local copy: the completion releases self (engine drops its ref).
            let completion = completion
            DispatchQueue.main.async { completion(rect, screen) }
        } else {
            // The CGWindowList fallback would catch the overlay — give the
            // orderOut a beat to land before capturing.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                self?.completion(rect, screen)
            }
        }
    }

    func cancel() {
        guard !isOver else { return }
        tearDown(more: false)
        completion(nil, nil)
    }

    private func tearDown(more: Bool) {
        isOver = true
        stillTask?.cancel()
        deadlineTask?.cancel()
        deadlineTask = nil
        if let screenChanged { NotificationCenter.default.removeObserver(screenChanged) }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        NotificationCenter.default.removeObserver(self)
        if overlay != nil { NSCursor.pop() }
        // Before the overlays go: with them gone and Shotnix still the
        // active app, macOS would bring an editor left open in the
        // background in front of what's being captured.
        CaptureFocus.windowWillClose(more: more)
        overlay?.orderOut(nil)
        overlay = nil
        still = nil
        // Restore background-only policy
        NSApp.restoreBackgroundOnlyActivationPolicyIfNeeded()
    }
}

// MARK: – Overlay NSWindow

@MainActor
private final class SelectionOverlayWindow: NSWindow {

    var selectionHandler: ((CGRect, CGWindowID?, CGPoint?) -> Void)?
    var cancelHandler: (() -> Void)?
    var clickHandler: (() -> Void)?

    var isIdle: Bool { overlayView.stage == .idle }

    /// Draws the selection and takes its keys.
    var selectionView: NSView { overlayView }
    /// Whether this display is showing its still instead of the live screen.
    var showsFrozenScreen: Bool { backdrop.layer?.contents != nil }

    private let overlayView: SelectionOverlayView
    /// The display's still, under the selection, when the screen is frozen.
    private let backdrop = NSView()
    private let targetScreen: NSScreen
    private let mode: SelectionMode

    init(screen: NSScreen, mode: SelectionMode) {
        self.targetScreen = screen
        self.mode = mode
        self.overlayView = SelectionOverlayView(mode: mode)
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        staysDark()
        isOpaque = false
        backgroundColor = .clear
        level = .screenSaver
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let container = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        container.wantsLayer = true
        backdrop.frame = container.bounds
        backdrop.autoresizingMask = [.width, .height]
        backdrop.wantsLayer = true
        // The still is the display's own pixels: it fills the display one for one.
        // Keep the live window hit-testable with one alpha step. A full-screen
        // translucent fill in draw(_:) can stall the first Core Graphics commit.
        if mode == .area {
            backdrop.layer?.backgroundColor = CGColor(gray: 0, alpha: 1.0 / 255.0)
        }
        backdrop.layer?.contentsGravity = .resize
        container.addSubview(backdrop)
        overlayView.frame = container.bounds
        overlayView.autoresizingMask = [.width, .height]
        container.addSubview(overlayView)
        contentView = container
        overlayView.selectionHandler = { [weak self] rect, windowID, endPoint in
            self?.selectionHandler?(rect, windowID, endPoint)
        }
        overlayView.cancelHandler   = { [weak self] in self?.cancelHandler?() }
        overlayView.clickHandler    = { [weak self] in self?.clickHandler?() }
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    func show(started: CFAbsoluteTime) {
        overlayView.firstDrawStart = started
        // Show feedback and register the cursor even before the mouse moves.
        overlayView.primeInitialMouseState()
        orderFrontRegardless()
        // NSWindow.displayIfNeeded alone can leave a layer-backed view
        // undrawn until a later transaction, even though the window is visible.
        if overlayView.firstDrawStart != nil {
            overlayView.needsDisplay = true
            overlayView.displayIfNeeded()
            overlayView.layer?.displayIfNeeded()
        }
        invalidateCursorRects(for: overlayView)
    }

    func showBackdrop(_ image: CGImage?) {
        guard let image else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Toggling a view's visibility also rebuilds AppKit's cursor tracking.
        // Change just the layer contents under the stationary pointer.
        backdrop.layer?.contents = image
        CATransaction.commit()
    }

}

// MARK: – Overlay NSView

/// Drag to select. By default the capture happens on release; with
/// "Capture immediately after selecting" off — or ⇧ held as the mouse is
/// released, which flips the setting for one capture — the selection stays
/// on screen to adjust: drag edges and corners, drag inside to move, arrow
/// keys nudge (⇧ ×10), Return or the Capture button captures, Esc cancels.
@MainActor
final class SelectionOverlayView: NSView {

    enum Handle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    enum Stage: Equatable {
        case idle
        case drawing
        case adjusting
        case resizing(Handle)
        case moving
    }

    var selectionHandler: ((CGRect, CGWindowID?, CGPoint?) -> Void)?
    var cancelHandler:    (() -> Void)?
    /// A plain click (no drag) with no selection here to keep.
    var clickHandler:     (() -> Void)?
    /// A new selection is being drawn — once it's more than a click.
    var selectionBeganHandler: (() -> Void)?
    private var announcedSelection = false

    /// Capture on release, or keep the selection adjustable (see type docs).
    var captureImmediately = Settings.captureImmediatelyAfterSelecting

    private let mode: SelectionMode
    private(set) var stage: Stage = .idle {
        didSet {
            if (oldValue == .idle) != (stage == .idle) { updateTrackingArea() }
        }
    }
    private var startPoint: NSPoint?
    private(set) var currentRect: NSRect = .zero

    // For area mode: position of the coordinate label before dragging.
    private var mousePosition: NSPoint?

    // For window mode
    private var highlightedWindowRect: NSRect?
    private var highlightedWindowID: CGWindowID?
    private var trackingArea: NSTrackingArea?
    private var cachedWindows: [(rect: NSRect, windowID: CGWindowID)] = []
    private var lastWindowListRefresh: TimeInterval = 0

    // Space-drag: holding space while dragging moves the selection instead of
    // resizing it (matches the native macOS screenshot behavior).
    private var isSpaceDown = false
    private var lastDragPoint: NSPoint?

    // Adjusting: the rect when a handle/move drag began, and where the
    // pointer grabbed it.
    private var dragStartRect: NSRect = .zero
    private var dragStartPoint: NSPoint = .zero
    /// The selection a click outside it was about to replace — restored when
    /// that click turns out to be a plain click, not a new drag.
    private var replacedSelection: NSRect?

    /// ⇧ still held from the capture shortcut (⌘⇧4…) doesn't count as the
    /// adjust modifier until it has been released once.
    var shiftHeldSinceStart = false

    /// Only the display with the pointer shows the hint line.
    private var showsHint = false

    static let minimumSize: CGFloat = 5
    private static let handleSize: CGFloat = 9
    private static let handleHitRadius: CGFloat = 10

    init(mode: SelectionMode) {
        self.mode = mode
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        updateTrackingArea()
        setAccessibilityElement(true)
        setAccessibilityRole(.layoutArea)
        setAccessibilityLabel(mode == .window ? L("Window capture") : L("Screenshot selection"))
        setAccessibilityHelp(hintText)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateTrackingArea()
    }

    /// Drops any selection on this display (another display started one).
    func resetSelection() {
        guard stage != .idle || !currentRect.isEmpty else { return }
        stage = .idle
        currentRect = .zero
        startPoint = nil
        replacedSelection = nil
        window?.invalidateCursorRects(for: self)
        setNeedsDisplay(bounds)
    }

    /// During selection, the most specific cursor rect wins over the crosshair.
    override func resetCursorRects() {
        super.resetCursorRects()
        guard stage != .idle else { return }
        addCursorRect(bounds, cursor: .crosshair)
        guard stage == .adjusting else { return }
        addCursorRect(currentRect, cursor: .openHand)
        for handle in Handle.allCases {
            addCursorRect(handleHitRect(handle, in: currentRect), cursor: Self.cursor(for: handle))
        }
        addCursorRect(confirmButtonRect(for: currentRect), cursor: .pointingHand)
    }

    /// Shows the hint and cursor feedback at the initial pointer position.
    func primeInitialMouseState() {
        shiftHeldSinceStart = NSEvent.modifierFlags.contains(.shift)
        guard let window else { return }
        let screenPoint = NSEvent.mouseLocation
        // Overlays exist per display; only the one under the mouse paints.
        guard window.frame.contains(screenPoint) else { return }
        let viewPoint = window.convertPoint(fromScreen: screenPoint)
        showsHint = true

        if mode == .area {
            mousePosition = viewPoint
            invalidateCoordinateLabel(at: viewPoint)
        } else {
            let hit = windowUnder(viewPoint)
            highlightedWindowRect = hit?.rect
            highlightedWindowID = hit?.windowID
            invalidateWindowHighlight(from: nil, to: highlightedWindowRect)
        }
        setNeedsDisplay(hintRect())
    }

    private func updateTrackingArea() {
        if let old = trackingArea { removeTrackingArea(old) }
        // AppKit can reset a stationary pointer when the window becomes key.
        // Own cursor updates until the drag starts, then let the handle rects take over.
        var options: NSTrackingArea.Options = [.activeAlways, .mouseMoved, .mouseEnteredAndExited]
        if stage == .idle { options.insert(.cursorUpdate) }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: – Drawing

    var firstDrawStart: CFAbsoluteTime?
    override func draw(_ dirtyRect: NSRect) {
        defer {
            if let firstDrawStart {
                CapturePerformance.firstDraw("selection", since: firstDrawStart)
                self.firstDrawStart = nil
            }
        }
        if mode == .window {
            // Window mode: dimmed background with cut-out for highlighted window
            NSColor.black.withAlphaComponent(0.4).setFill()
            NSBezierPath.fill(bounds)
            if let winRect = highlightedWindowRect {
                NSColor.clear.setFill()
                let path = NSBezierPath(rect: winRect)
                path.fill()
                NSColor.systemBlue.setStroke()
                path.lineWidth = 2
                path.stroke()
            }
        } else if stage != .idle && !currentRect.isEmpty {
            // Area mode, selecting: dim outside selection, clear inside
            let outer = NSBezierPath(rect: bounds)
            let inner = NSBezierPath(rect: currentRect)
            outer.append(inner)
            outer.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(0.3).setFill()
            outer.fill()

            // Blue selection border
            NSColor.systemBlue.setStroke()
            let border = NSBezierPath(rect: currentRect)
            border.lineWidth = 1.5
            border.stroke()

            if stage == .drawing {
                drawCornerHandles(for: currentRect)
            } else {
                drawResizeHandles(for: currentRect)
                drawConfirmButton(for: currentRect)
            }
            drawDimensionLabel(near: currentRect)
        } else if mode == .area {
            if let pos = mousePosition {
                drawCoordinateLabel(at: pos)
            }
        }
        if showsHint {
            drawHint()
        }
    }

    // MARK: – Hint line

    /// Says what a release will do — and how to get the other behavior.
    var hintText: String {
        if mode == .window {
            return L("Click a window to capture it  ·  Esc cancels")
        }
        switch stage {
        case .adjusting, .resizing, .moving:
            return L("Drag edges or corners to resize  ·  Arrow keys nudge (⇧ ×10)  ·  Return captures  ·  Esc cancels")
        case .idle, .drawing:
            return captureImmediately
                ? L("Drag to capture  ·  Hold ⇧ as you let go to adjust first  ·  Space moves  ·  Esc cancels")
                : L("Drag to select, then adjust  ·  Hold ⇧ as you let go to capture right away  ·  Esc cancels")
        }
    }

    private static let hintAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        .foregroundColor: NSColor.white.withAlphaComponent(0.92),
    ]

    /// Bottom center, or top center when the pointer or selection is near it.
    private func hintRect() -> NSRect {
        let size = (hintText as NSString).size(withAttributes: Self.hintAttributes)
        let width = ceil(size.width) + 28
        let height = ceil(size.height) + 14
        let bottom = NSRect(x: (bounds.midX - width / 2).rounded(), y: bounds.minY + 36, width: width, height: height)
        let avoid = bottom.insetBy(dx: -24, dy: -60)
        let crowded = (mousePosition.map { avoid.contains($0) } ?? false)
            || (stage != .idle && currentRect.intersects(avoid))
        guard crowded else { return bottom }
        return NSRect(x: bottom.minX, y: bounds.maxY - 64 - height, width: width, height: height)
    }

    private func drawHint() {
        let rect = hintRect()
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        let size = (hintText as NSString).size(withAttributes: Self.hintAttributes)
        (hintText as NSString).draw(
            at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
            withAttributes: Self.hintAttributes
        )
    }

    // MARK: – Corner Handles

    private func drawCornerHandles(for rect: NSRect) {
        let handleLen: CGFloat = 8
        let handleWidth: CGFloat = 2.5
        NSColor.white.setStroke()

        let corners: [(NSPoint, [(CGFloat, CGFloat)])] = [
            (NSPoint(x: rect.minX, y: rect.minY), [(0, handleLen), (handleLen, 0)]),
            (NSPoint(x: rect.maxX, y: rect.minY), [(0, handleLen), (-handleLen, 0)]),
            (NSPoint(x: rect.minX, y: rect.maxY), [(0, -handleLen), (handleLen, 0)]),
            (NSPoint(x: rect.maxX, y: rect.maxY), [(0, -handleLen), (-handleLen, 0)]),
        ]

        for (origin, offsets) in corners {
            let path = NSBezierPath()
            path.lineWidth = handleWidth
            path.lineCapStyle = .round
            for (dx, dy) in offsets {
                path.move(to: origin)
                path.line(to: NSPoint(x: origin.x + dx, y: origin.y + dy))
            }
            path.stroke()
        }
    }

    /// Adjust stage: eight grabbable square handles.
    private func drawResizeHandles(for rect: NSRect) {
        for handle in Handle.allCases {
            let center = handleCenter(handle, in: rect)
            let size = Self.handleSize
            let square = NSRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)
            NSColor.black.withAlphaComponent(0.35).setFill()
            NSBezierPath(roundedRect: square.insetBy(dx: -1, dy: -1), xRadius: 2.5, yRadius: 2.5).fill()
            NSColor.white.setFill()
            NSBezierPath(roundedRect: square, xRadius: 2, yRadius: 2).fill()
            NSColor.systemBlue.setStroke()
            let outline = NSBezierPath(roundedRect: square, xRadius: 2, yRadius: 2)
            outline.lineWidth = 1
            outline.stroke()
        }
    }

    private static let confirmAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
        .foregroundColor: NSColor.white,
    ]
    /// Read each time: the language can change between selections (tests).
    private static var confirmTitle: String { L("Capture  ⏎") }

    /// Under the selection, or inside its bottom edge when there's no room.
    func confirmButtonRect(for rect: NSRect) -> NSRect {
        let size = (Self.confirmTitle as NSString).size(withAttributes: Self.confirmAttributes)
        let width = ceil(size.width) + 26
        let height: CGFloat = 28
        let x = min(max(rect.midX - width / 2, bounds.minX + 8), bounds.maxX - width - 8)
        var y = rect.minY - height - 10
        if y < bounds.minY + 8 {
            y = rect.minY + 10
        }
        return NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }

    private func drawConfirmButton(for rect: NSRect) {
        let button = confirmButtonRect(for: rect)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: button, xRadius: button.height / 2, yRadius: button.height / 2).fill()
        let size = (Self.confirmTitle as NSString).size(withAttributes: Self.confirmAttributes)
        (Self.confirmTitle as NSString).draw(
            at: NSPoint(x: button.midX - size.width / 2, y: button.midY - size.height / 2),
            withAttributes: Self.confirmAttributes
        )
    }

    // MARK: – Dimension Label

    private func drawDimensionLabel(near rect: NSRect) {
        let label = String(format: "%.0f \u{00D7} %.0f", rect.width, rect.height)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let str = NSAttributedString(string: label, attributes: attrs)
        let size = str.size()
        var origin = NSPoint(x: rect.midX - size.width / 2, y: rect.maxY + 6)
        // At the top of the screen the label moves inside the selection.
        if origin.y + size.height + 3 > bounds.maxY {
            origin.y = rect.maxY - size.height - 9
        }
        let bg = NSRect(x: origin.x - 6, y: origin.y - 3, width: size.width + 12, height: size.height + 6)
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 4, yRadius: 4).fill()
        str.draw(at: origin)
    }

    private func drawCoordinateLabel(at point: NSPoint) {
        guard let win = window else { return }
        // Convert view coordinates to screen coordinates for display
        let screenPoint = win.convertToScreen(NSRect(origin: point, size: .zero)).origin
        // Convert to top-left origin (Core Graphics) for user-facing display.
        // CG global coords are anchored to the primary display — use screens[0].
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        let displayX = Int(screenPoint.x)
        let displayY = Int(screenHeight - screenPoint.y)

        let label = "\(displayX)\n\(displayY)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let str = NSAttributedString(string: label, attributes: attrs)
        let size = str.size()
        let padding: CGFloat = 6
        let offset: CGFloat = 15

        // Position label to bottom-right of cursor, clamped to view bounds
        var labelX = point.x + offset
        var labelY = point.y - offset - size.height - padding
        if labelX + size.width + padding * 2 > bounds.maxX {
            labelX = point.x - offset - size.width - padding * 2
        }
        if labelY < bounds.minY {
            labelY = point.y + offset
        }

        let bgRect = NSRect(x: labelX, y: labelY, width: size.width + padding * 2, height: size.height + padding)
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: bgRect, xRadius: 4, yRadius: 4).fill()
        str.draw(at: NSPoint(x: labelX + padding, y: labelY + padding * 0.5))
    }

    // MARK: – Mouse Events

    override func mouseDown(with event: NSEvent) {
        // Only the key overlay hears ⇧ come up; on another display the first
        // click is where we learn the shortcut's ⇧ was let go.
        if !event.modifierFlags.contains(.shift) {
            shiftHeldSinceStart = false
        }
        // Safety net: if window isn't key (activation race on first capture),
        // force it now so the subsequent drag events are delivered here.
        if let win = window, !win.isKeyWindow {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            win.makeFirstResponder(self)
        }

        if mode == .window {
            if let r = highlightedWindowRect {
                // Convert to global AppKit coordinates — view-local rects are
                // only correct on the primary display (screen origin 0,0).
                selectionHandler?(convertToScreen(r), highlightedWindowID, screenPoint(for: event))
            }
            return
        }

        let point = clamped(event.locationInWindow)
        showsHint = true
        if stage == .adjusting {
            if confirmButtonRect(for: currentRect).contains(point)
                || (event.clickCount == 2 && currentRect.contains(point)) {
                commitSelection(at: screenPoint(for: event))
                return
            }
            if let handle = handle(at: point) {
                beginAdjustDrag(.resizing(handle), at: point)
                return
            }
            if currentRect.contains(point) {
                beginAdjustDrag(.moving, at: point)
                return
            }
            // Outside: start over — unless this turns out to be a plain click.
            replacedSelection = currentRect
        } else {
            replacedSelection = nil
        }

        startPoint = point
        lastDragPoint = point
        stage = .drawing
        currentRect = .zero
        announcedSelection = false
        mousePosition = nil  // Hide coordinates once dragging starts
        window?.invalidateCursorRects(for: self)
        setNeedsDisplay(bounds)
    }

    private func beginAdjustDrag(_ newStage: Stage, at point: NSPoint) {
        stage = newStage
        dragStartRect = currentRect
        dragStartPoint = point
        if newStage == .moving { NSCursor.closedHand.set() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard mode == .area else { return }
        // A drag never leaves this display: the other screen's pixels aren't
        // in this capture, and would come back black.
        let current = clamped(event.locationInWindow)
        let previousRect = currentRect
        switch stage {
        case .drawing:
            guard let start = startPoint else { return }
            if isSpaceDown, !currentRect.isEmpty, let last = lastDragPoint {
                // Space held: translate the whole selection by the cursor delta,
                // and shift the anchor with it so releasing space resumes resizing
                // from the moved rect.
                let moved = keptInBounds(currentRect.offsetBy(dx: current.x - last.x, dy: current.y - last.y))
                startPoint = NSPoint(x: start.x + moved.minX - currentRect.minX, y: start.y + moved.minY - currentRect.minY)
                currentRect = moved
            } else {
                currentRect = NSRect(
                    x: min(start.x, current.x),
                    y: min(start.y, current.y),
                    width: abs(current.x - start.x),
                    height: abs(current.y - start.y)
                )
            }
            lastDragPoint = current
            // Other displays drop their selections only for a real drag, not a click.
            if !announcedSelection, currentRect.width > 4, currentRect.height > 4 {
                announcedSelection = true
                selectionBeganHandler?()
            }
        case .resizing(let handle):
            // The edge moves with the pointer from where it was grabbed, so
            // grabbing a handle off-center doesn't make the edge jump.
            let grabbed = handleCenter(handle, in: dragStartRect)
            let target = NSPoint(x: grabbed.x + current.x - dragStartPoint.x, y: grabbed.y + current.y - dragStartPoint.y)
            currentRect = resized(dragStartRect, handle: handle, to: target)
        case .moving:
            currentRect = keptInBounds(dragStartRect.offsetBy(dx: current.x - dragStartPoint.x, dy: current.y - dragStartPoint.y))
        case .idle, .adjusting:
            return
        }
        invalidateSelectionChange(from: previousRect, to: currentRect)
    }

    override func mouseUp(with event: NSEvent) {
        guard mode == .area else { return }
        switch stage {
        case .drawing:
            if currentRect.width > 4 && currentRect.height > 4 {
                if wantsAdjustStage(releasedWith: event.modifierFlags) {
                    enterAdjustStage()
                } else {
                    NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                    selectionHandler?(convertToScreen(currentRect), nil, screenPoint(for: event))
                }
            } else if let previous = replacedSelection {
                // A plain click beside an adjustable selection keeps it.
                currentRect = previous
                enterAdjustStage()
            } else {
                // Tiny click / accidental tap — cancel cleanly; never leave overlay stuck
                clickHandler?()
            }
            replacedSelection = nil
        case .resizing, .moving:
            stage = .adjusting
            window?.invalidateCursorRects(for: self)
            updateAccessibilityValue(announce: false)
        case .idle, .adjusting:
            return
        }
        setNeedsDisplay(bounds)
    }

    /// Release with ⇧ flips "Capture immediately after selecting" for this one
    /// capture. ⇧ still held from the shortcut doesn't count.
    func wantsAdjustStage(releasedWith flags: NSEvent.ModifierFlags) -> Bool {
        let shiftFlip = flags.contains(.shift) && !shiftHeldSinceStart
        return captureImmediately == shiftFlip
    }

    private func enterAdjustStage() {
        stage = .adjusting
        currentRect = currentRect.integral.intersection(bounds)
        window?.invalidateCursorRects(for: self)
        setAccessibilityHelp(hintText)
        updateAccessibilityValue(announce: true)
        setNeedsDisplay(bounds)
    }

    /// Captures the adjusted selection (Return, the Capture button, or a
    /// double-click inside it).
    func commitSelection(at endPoint: CGPoint = NSEvent.mouseLocation) {
        guard stage == .adjusting, currentRect.width >= Self.minimumSize, currentRect.height >= Self.minimumSize else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        selectionHandler?(convertToScreen(currentRect), nil, endPoint)
    }

    override func cursorUpdate(with event: NSEvent) {
        guard stage == .idle else { return super.cursorUpdate(with: event) }
        NSCursor.crosshair.set()
    }

    override func mouseMoved(with event: NSEvent) {
        if !showsHint {
            showsHint = true
            setNeedsDisplay(hintRect())
        }
        if mode == .window {
            let previous = highlightedWindowRect
            let hit = windowUnder(event.locationInWindow)
            highlightedWindowRect = hit?.rect
            highlightedWindowID = hit?.windowID
            if previous != highlightedWindowRect {
                invalidateWindowHighlight(from: previous, to: highlightedWindowRect)
            }
        } else if mode == .area && stage == .idle {
            let hintBefore = hintRect()
            if let old = mousePosition {
                invalidateCoordinateLabel(at: old)
            }
            mousePosition = event.locationInWindow
            invalidateCoordinateLabel(at: event.locationInWindow)
            let hintAfter = hintRect()
            if hintAfter != hintBefore {
                setNeedsDisplay(hintBefore.insetBy(dx: -2, dy: -2))
                setNeedsDisplay(hintAfter.insetBy(dx: -2, dy: -2))
            }
        } else if stage != .adjusting {
            setNeedsDisplay(bounds)
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard showsHint || mousePosition != nil else { return }
        showsHint = false
        if stage == .idle, let old = mousePosition {
            mousePosition = nil
            invalidateCoordinateLabel(at: old)
        }
        setNeedsDisplay(bounds)
    }

    private func invalidateWindowHighlight(from oldRect: NSRect?, to newRect: NSRect?) {
        let padding: CGFloat = 8
        if let oldRect {
            setNeedsDisplay(oldRect.insetBy(dx: -padding, dy: -padding).intersection(bounds))
        }
        if let newRect {
            setNeedsDisplay(newRect.insetBy(dx: -padding, dy: -padding).intersection(bounds))
        }
    }

    /// The first drawing frame repaints everything (the pre-drag tint is
    /// near-clear, so the 0.3 dim must be established once); after that only
    /// the old and new rects — plus room for the border, handles, labels, the
    /// Capture button — changed.
    private func invalidateSelectionChange(from previousRect: NSRect, to newRect: NSRect) {
        guard !previousRect.isEmpty else {
            setNeedsDisplay(bounds)
            return
        }
        let margin: CGFloat = stage == .drawing ? 32 : 200
        setNeedsDisplay(previousRect.insetBy(dx: -margin, dy: -margin).intersection(bounds))
        setNeedsDisplay(newRect.insetBy(dx: -margin, dy: -margin).intersection(bounds))
        setNeedsDisplay(hintRect().insetBy(dx: -2, dy: -2))
    }

    /// The label can flip to either side of the pointer near screen edges.
    private func invalidateCoordinateLabel(at point: NSPoint) {
        let margin: CGFloat = 80
        let rect = NSRect(x: point.x, y: point.y, width: 0, height: 0)
            .insetBy(dx: -margin, dy: -margin)
        setNeedsDisplay(rect.intersection(bounds))
    }

    // MARK: – Keyboard

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            cancelHandler?()
            return
        }
        if event.keyCode == 49, !event.isARepeat { // Space — move selection while dragging
            isSpaceDown = true
            return
        }
        guard stage == .adjusting else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let step: CGFloat = flags.contains(.shift) ? 10 : 1
        let resize = flags.contains(.option)
        let previousRect = currentRect
        switch event.keyCode {
        case 36, 76: // Return, Enter
            commitSelection()
            return
        case 123: nudge(dx: -step, dy: 0, resize: resize)
        case 124: nudge(dx: step, dy: 0, resize: resize)
        case 125: nudge(dx: 0, dy: -step, resize: resize)
        case 126: nudge(dx: 0, dy: step, resize: resize)
        default: return
        }
        invalidateSelectionChange(from: previousRect, to: currentRect)
        window?.invalidateCursorRects(for: self)
        updateAccessibilityValue(announce: false)
    }

    /// Arrows move the selection; with ⌥ they grow or shrink it from its
    /// right and top edges.
    private func nudge(dx: CGFloat, dy: CGFloat, resize: Bool) {
        if resize {
            let width = min(max(currentRect.width + dx, Self.minimumSize), bounds.maxX - currentRect.minX)
            let height = min(max(currentRect.height + dy, Self.minimumSize), bounds.maxY - currentRect.minY)
            currentRect.size = NSSize(width: width, height: height)
        } else {
            currentRect = keptInBounds(currentRect.offsetBy(dx: dx, dy: dy))
        }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            isSpaceDown = false
        }
    }

    override func flagsChanged(with event: NSEvent) {
        if !event.modifierFlags.contains(.shift) {
            shiftHeldSinceStart = false
        }
        super.flagsChanged(with: event)
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: – Geometry

    private func clamped(_ point: NSPoint) -> NSPoint {
        NSPoint(x: min(max(point.x, bounds.minX), bounds.maxX), y: min(max(point.y, bounds.minY), bounds.maxY))
    }

    /// The rect moved back inside this display, size unchanged.
    private func keptInBounds(_ rect: NSRect) -> NSRect {
        var moved = rect
        moved.origin.x = min(max(rect.minX, bounds.minX), bounds.maxX - rect.width)
        moved.origin.y = min(max(rect.minY, bounds.minY), bounds.maxY - rect.height)
        return moved
    }

    /// `rect` with the grabbed edge(s) following `point`; the opposite edges
    /// stay put and the selection never collapses below the minimum size.
    private func resized(_ rect: NSRect, handle: Handle, to point: NSPoint) -> NSRect {
        var minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
        let minimum = Self.minimumSize
        switch handle {
        case .left, .topLeft, .bottomLeft: minX = min(point.x, maxX - minimum)
        case .right, .topRight, .bottomRight: maxX = max(point.x, minX + minimum)
        default: break
        }
        switch handle {
        case .bottom, .bottomLeft, .bottomRight: minY = min(point.y, maxY - minimum)
        case .top, .topLeft, .topRight: maxY = max(point.y, minY + minimum)
        default: break
        }
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).intersection(bounds)
    }

    func handleCenter(_ handle: Handle, in rect: NSRect) -> NSPoint {
        switch handle {
        case .topLeft: return NSPoint(x: rect.minX, y: rect.maxY)
        case .top: return NSPoint(x: rect.midX, y: rect.maxY)
        case .topRight: return NSPoint(x: rect.maxX, y: rect.maxY)
        case .right: return NSPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return NSPoint(x: rect.maxX, y: rect.minY)
        case .bottom: return NSPoint(x: rect.midX, y: rect.minY)
        case .bottomLeft: return NSPoint(x: rect.minX, y: rect.minY)
        case .left: return NSPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func handleHitRect(_ handle: Handle, in rect: NSRect) -> NSRect {
        let center = handleCenter(handle, in: rect)
        let radius = Self.handleHitRadius
        return NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }

    /// Corners win over edges where they overlap on small selections.
    private func handle(at point: NSPoint) -> Handle? {
        let order: [Handle] = [.topLeft, .topRight, .bottomRight, .bottomLeft, .top, .right, .bottom, .left]
        if let corner = order.first(where: { handleHitRect($0, in: currentRect).contains(point) }) {
            return corner
        }
        // Anywhere along an edge grabs it, not only the midpoint square.
        let tolerance: CGFloat = 5
        let inX = point.x > currentRect.minX && point.x < currentRect.maxX
        let inY = point.y > currentRect.minY && point.y < currentRect.maxY
        if inX, abs(point.y - currentRect.maxY) <= tolerance { return .top }
        if inX, abs(point.y - currentRect.minY) <= tolerance { return .bottom }
        if inY, abs(point.x - currentRect.minX) <= tolerance { return .left }
        if inY, abs(point.x - currentRect.maxX) <= tolerance { return .right }
        return nil
    }

    private static func cursor(for handle: Handle) -> NSCursor {
        switch handle {
        case .left, .right: return .resizeLeftRight
        case .top, .bottom: return .resizeUpDown
        case .topLeft, .bottomRight, .topRight, .bottomLeft:
            if #available(macOS 15.0, *) {
                let position: NSCursor.FrameResizePosition
                switch handle {
                case .topLeft: position = .topLeft
                case .topRight: position = .topRight
                case .bottomLeft: position = .bottomLeft
                default: position = .bottomRight
                }
                return .frameResize(position: position, directions: .all)
            }
            return .crosshair
        }
    }

    // MARK: – Accessibility

    private func updateAccessibilityValue(announce: Bool) {
        // Sizes as plain digits, like the dimension label.
        let width = String(format: "%.0f", currentRect.width)
        let height = String(format: "%.0f", currentRect.height)
        setAccessibilityValue(L("Selection \(width) by \(height) points"))
        NSAccessibility.post(element: self, notification: .valueChanged)
        guard announce else { return }
        NSAccessibility.post(
            element: self,
            notification: .announcementRequested,
            userInfo: [
                .announcement: L("Selection \(width) by \(height) points. Arrow keys move it, Return captures, Escape cancels."),
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    // MARK: – Helpers

    private func screenPoint(for event: NSEvent) -> CGPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
    }

    private func convertToScreen(_ rect: NSRect) -> CGRect {
        guard let win = window else { return rect }
        // Convert from view to window to screen
        let winRect = convert(rect, to: nil)
        let screenRect = win.convertToScreen(winRect)
        return screenRect
    }

    private func windowUnder(_ point: NSPoint) -> (rect: NSRect, windowID: CGWindowID)? {
        guard let win = window else { return nil }
        let screenPoint = win.convertToScreen(NSRect(origin: point, size: .zero)).origin
        refreshWindowRectsIfNeeded()
        for cached in cachedWindows where cached.rect.contains(screenPoint) {
            let viewOrigin = win.convertFromScreen(NSRect(origin: cached.rect.origin, size: .zero)).origin
            return (NSRect(origin: viewOrigin, size: cached.rect.size), cached.windowID)
        }
        return nil
    }

    private func refreshWindowRectsIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastWindowListRefresh > 0.15 else { return }
        lastWindowListRefresh = now
        let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        cachedWindows = windowList.compactMap { info in
            guard
                let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                let windowNumber = info[kCGWindowNumber as String] as? Int,
                let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat]
            else { return nil }
            let bounds = CGRect(
                x: boundsDict["X"] ?? 0,
                y: boundsDict["Y"] ?? 0,
                width: boundsDict["Width"] ?? 0,
                height: boundsDict["Height"] ?? 0
            )
            let appKitRect = CGRect(
                x: bounds.origin.x,
                y: screenHeight - bounds.origin.y - bounds.height,
                width: bounds.width,
                height: bounds.height
            )
            return (rect: appKitRect, windowID: CGWindowID(windowNumber))
        }
    }

}

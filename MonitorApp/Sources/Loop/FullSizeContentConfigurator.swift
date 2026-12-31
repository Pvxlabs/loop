import AppKit
import SwiftUI

/// Configures a native full-size transparent titlebar window on macOS 26/27:
/// - Does NOT attach an empty `NSToolbar` (an empty `NSToolbar` overlays an AppKit
///   toolbar view across the top of the window and swallows/covers custom SwiftUI
///   header buttons on the left side!).
/// - Vertically centers the native traffic-light buttons cleanly inside our 44pt
///   header height while preserving macOS 27's modern Liquid Glass button styling
///   (enabled by linking against SDK 26.5 + `minos 26.0`).
struct FullSizeContentConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowBackingView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? WindowBackingView)?.configure()
    }

    static func configure(_ window: NSWindow) {
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
        if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
        if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
        // Ensure no empty NSToolbar intercepts hit-testing or hides our left header buttons.
        if window.toolbar != nil { window.toolbar = nil }
        // Disable both background dragging and automatic WindowServer titlebar CGSDragRegions
        // (`isMovable = false` at rest). Otherwise macOS WindowServer intercepts drags across the
        // entire top 32-44pt titlebar band in the OS compositor before `StripTabDragNSView` inside
        // `NSHostingView` ever receives `mouseDragged`. Blank header areas explicitly opt into
        // native WindowServer dragging on demand via `WindowDragGate.beginExplicitDrag`.
        if window.isMovableByWindowBackground { window.isMovableByWindowBackground = false }
        if !WindowDragGate.isDragging(window), window.isMovable { window.isMovable = false }

        // macOS owns fullscreen chrome (and its reveal animation). Restore our header
        // geometry once the window returns to its regular content surface.
        guard !window.styleMask.contains(.fullScreen) else { return }
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
        guard let container = buttons.first?.superview, let parent = container.superview,
              buttons.allSatisfy({ $0.superview === container }) else { return }

        let height = DS.Metric.contentHeaderHeight
        for view in [parent, container] {
            guard let superview = view.superview else { continue }
            if abs(view.frame.height - height) > 0.01 {
                var frame = view.frame
                if !superview.isFlipped { frame.origin.y += frame.height - height }
                frame.size.height = height
                view.frame = frame
            }
        }
        let windowCenter = NSPoint(x: 0, y: window.frame.height - height / 2)
        let center = container.convert(windowCenter, from: nil).y
        for button in buttons where abs(button.frame.midY - center) > 0.01 {
            var frame = button.frame
            frame.origin.y = center - frame.height / 2
            button.frame = frame
        }
    }
}

/// Coordinates on-demand native WindowServer dragging strictly for blank header regions
/// while keeping `window.isMovable == false` at rest so tabs and header controls never
/// trigger server-side titlebar window movement.
@MainActor
enum WindowDragGate {
    private static var activeWindows: Set<ObjectIdentifier> = []
    private static var releaseTimer: DispatchSourceTimer?
    private static var mouseUpMonitor: Any?

    static func isDragging(_ window: NSWindow) -> Bool {
        activeWindows.contains(ObjectIdentifier(window))
    }

    static func beginExplicitDrag(on window: NSWindow, with event: NSEvent) {
        activeWindows.insert(ObjectIdentifier(window))
        if !window.isMovable {
            window.isMovable = true
        }
        installReleaseWatchersIfNeeded()
        window.performDrag(with: event)
    }

    static func cancelExplicitDrag(on window: NSWindow) {
        activeWindows.remove(ObjectIdentifier(window))
        if activeWindows.isEmpty {
            teardownWatchersAndLockWindows()
        } else if !window.styleMask.contains(.fullScreen), window.isMovable {
            window.isMovable = false
        }
    }

    private static func installReleaseWatchersIfNeeded() {
        if mouseUpMonitor == nil {
            mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp]) { event in
                Task { @MainActor in
                    if (NSEvent.pressedMouseButtons & 1) == 0 {
                        teardownWatchersAndLockWindows()
                    }
                }
                return event
            }
        }
        if releaseTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
            timer.setEventHandler {
                MainActor.assumeIsolated {
                    if (NSEvent.pressedMouseButtons & 1) == 0 {
                        teardownWatchersAndLockWindows()
                    }
                }
            }
            releaseTimer = timer
            timer.resume()
        }
    }

    private static func teardownWatchersAndLockWindows() {
        activeWindows.removeAll()
        if let monitor = mouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            mouseUpMonitor = nil
        }
        releaseTimer?.cancel()
        releaseTimer = nil
        for window in NSApp.windows where !window.styleMask.contains(.fullScreen) {
            if window.styleMask.contains(.fullSizeContentView),
               window.titleVisibility == .hidden,
               window.isMovable {
                window.isMovable = false
            }
        }
    }
}

/// Only the empty header starts a drag, without making animated content or tabs draggable.
struct WindowDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize {
        CGSize(width: max(0, proposal.width ?? 0), height: max(0, proposal.height ?? 0))
    }

    private final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount >= 2 {
                WindowDragGate.cancelExplicitDrag(on: window)
                window.performZoom(nil)
            } else {
                WindowDragGate.beginExplicitDrag(on: window, with: event)
            }
        }
    }
}

private final class WindowBackingView: NSView {
    private var observers: [NSObjectProtocol] = []
    private var configuring = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeObservers()
        if let window {
            for name in [NSWindow.didUpdateNotification, NSWindow.didResizeNotification,
                         NSWindow.didEndLiveResizeNotification, NSWindow.didBecomeKeyNotification,
                         NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                         NSWindow.didChangeBackingPropertiesNotification] {
                observers.append(NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] _ in self?.configure() })
            }
        }
        configure()
    }

    override func layout() {
        super.layout()
        configure()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        configure()
    }

    func configure() {
        guard !configuring, let window else { return }
        configuring = true
        defer { configuring = false }
        FullSizeContentConfigurator.configure(window)
    }

    private func removeObservers() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    deinit { removeObservers() }
}

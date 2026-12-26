import AppKit
import SwiftUI

/// What the user can still do while an agent works: a cover over the main window with its Stop button, and a filter for keys and
/// for the mouse in every other window.
@MainActor
enum AgentLock {
    /// Everything the filter has to see.
    static let events: NSEvent.EventTypeMask = [
        .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .magnify, .rotate, .swipe,
        .smartMagnify, .gesture, .beginGesture, .endGesture, .pressure,
    ]

    /// The main window has the cover; in full screen the toolbar is in a window of its own.
    enum Window { case main, fullScreenToolbar, other, none }
    enum Place { case windowButton, titleBar, content }

    /// Quitting, hiding (also the others), minimising, full screen and going through the windows.
    private static let allowedKeys: [(key: String, modifiers: NSEvent.ModifierFlags)] = [
        ("q", .command), ("h", .command), ("h", [.command, .option]), ("m", .command), ("f", [.command, .control]), ("`", .command),
    ]

    /// Whether nothing may see this event during a session.
    static func swallows(_ type: NSEvent.EventType, key: String?, modifiers: NSEvent.ModifierFlags, in window: Window, at place: Place) -> Bool {
        switch type {
        case .keyDown, .keyUp:
            let held = modifiers.intersection([.command, .control, .option, .shift])
            return !allowedKeys.contains { $0.key == key?.lowercased() && $0.modifiers == held }
        case .flagsChanged: return true
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            switch window {
            // The cover takes them.
            case .main, .none: return false
            case .fullScreenToolbar: return place != .windowButton
            case .other: return place == .content
            }
        // Scrolling and gestures.
        default: return true
        }
    }

    static func swallows(_ event: NSEvent) -> Bool {
        // Other events have no characters, and asking for them raises.
        let key = event.type == .keyDown || event.type == .keyUp ? event.charactersIgnoringModifiers : nil
        let isClick = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
        return swallows(
            event.type, key: key, modifiers: event.modifierFlags, in: kind(of: event.window),
            at: isClick ? event.window.map { place(event.locationInWindow, in: $0) } ?? .content : .content
        )
    }

    static func kind(of window: NSWindow?) -> Window {
        guard let window else { return .none }
        if window.identifier?.rawValue.hasPrefix("main") == true { return .main }
        return window.className.contains("ToolbarFullScreen") ? .fullScreenToolbar : .other
    }

    static func place(_ location: NSPoint, in window: NSWindow) -> Place {
        let hit = window.contentView?.superview?.hitTest(location)
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        if let hit, NSApplication.shared.windows.contains(where: { w in buttons.contains { w.standardWindowButton($0) === hit } }) {
            return .windowButton
        }
        return window.styleMask.contains(.titled) && location.y >= window.contentLayoutRect.maxY ? .titleBar : .content
    }
}

/// In the main window's background: puts the cover over the window while there is a session, also when the window is opened again.
struct AgentLockSpot: NSViewRepresentable {
    let model: DarkroomViewModel

    func makeNSView(context: Context) -> Spot { Spot(model: model) }
    func updateNSView(_ view: Spot, context: Context) {}

    final class Spot: NSView {
        private let model: DarkroomViewModel
        private(set) var cover: AgentCover?

        init(model: DarkroomViewModel) {
            self.model = model
            super.init(frame: .zero)
            watch()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            update()
        }

        private func watch() {
            withObservationTracking {
                _ = model.isAgentLocked
            } onChange: { [weak self] in
                // Called before the change, so look again afterwards.
                Task { @MainActor in
                    self?.watch()
                    self?.update()
                }
            }
        }

        private func update() {
            guard model.isAgentLocked, let window, let frameView = window.contentView?.superview else {
                cover?.remove()
                cover = nil
                return
            }
            if cover?.superview === frameView { return }
            cover?.remove()
            // Whatever was open or being typed in.
            model.showHistoryPopover = false
            model.isDropTargeted = false
            if model.is3DMicroscopeOpen { model.close3DMicroscope() }
            NSApplication.shared.mainMenu?.cancelTracking()
            for open in NSApplication.shared.windows { open.makeFirstResponder(nil) }
            window.makeFirstResponder(nil)
            let new = AgentCover(model: model)
            new.cover(window, frameView)
            cover = new
            NSAccessibility.post(
                element: NSApplication.shared, notification: .announcementRequested,
                userInfo: [.announcement: "In use by agent", .priority: NSAccessibilityPriorityLevel.high.rawValue]
            )
        }
    }
}

/// Dims the window and takes every click in it, except for Stop, the minimise and zoom buttons and resizing at the edges.
final class AgentCover: NSView {
    /// How far into the window its edges still resize it.
    static let edge: CGFloat = 4
    private let card: NSHostingView<AgentLockView>
    private var closeWasEnabled = true

    init(model: DarkroomViewModel) {
        card = CardHost(rootView: AgentLockView(model: model))
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        autoresizingMask = [.width, .height]
        layerContentsRedrawPolicy = .duringViewResize
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        NSLayoutConstraint.activate([card.centerXAnchor.constraint(equalTo: centerXAnchor), card.centerYAnchor.constraint(equalTo: centerYAnchor)])
        // Above everything that takes drops, and itself refusing them.
        registerForDraggedTypes([.fileURL, .URL, .string])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private final class CardHost: NSHostingView<AgentLockView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    func cover(_ window: NSWindow, _ frameView: NSView) {
        closeWasEnabled = window.standardWindowButton(.closeButton)?.isEnabled ?? true
        frame = frameView.bounds
        frameView.addSubview(self, positioned: .above, relativeTo: nil)
        // SwiftUI rebuilds the toolbar and title bar, and the tab control puts itself on top.
        NotificationCenter.default.addObserver(self, selector: #selector(hold), name: NSWindow.didUpdateNotification, object: window)
        hold()
    }

    func remove() {
        NotificationCenter.default.removeObserver(self)
        window?.standardWindowButton(.closeButton)?.isEnabled = closeWasEnabled
        setHidden(fromAccessibility: false)
        removeFromSuperview()
    }

    /// Stays on top, with the close button off and the toolbar out of reach of accessibility tools, which press without a mouse.
    @objc func hold() {
        guard let superview, let window else { return }
        if superview.subviews.last !== self { superview.addSubview(self, positioned: .above, relativeTo: nil) }
        if window.standardWindowButton(.closeButton)?.isEnabled == true { window.standardWindowButton(.closeButton)?.isEnabled = false }
        setHidden(fromAccessibility: true)
    }

    private func setHidden(fromAccessibility hidden: Bool) {
        let items = window?.toolbar?.items.compactMap(\.view) ?? []
        // Their glass is drawn above the cover.
        for view in items { view.alphaValue = hidden ? 0.45 : 1 }
        let views = items + [FloatingTabs.shared.control]
        for view in views where view.window === window && view.isAccessibilityHidden() != hidden { view.setAccessibilityHidden(hidden) }
    }

    /// The buttons that stay, in this view's coordinates.
    private var openButtons: [NSRect] {
        [NSWindow.ButtonType.miniaturizeButton, .zoomButton].compactMap { type in
            window?.standardWindowButton(type).flatMap { $0.window === window ? $0.convert($0.bounds, to: self) : nil }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let here = convert(point, from: superview)
        guard bounds.contains(here) else { return nil }
        // The window's frame resizes it.
        if !bounds.insetBy(dx: Self.edge, dy: Self.edge).contains(here) { return superview }
        // Through to the button below.
        if openButtons.contains(where: { $0.contains(here) }) { return nil }
        return super.hitTest(point)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0, alpha: 0.55).setFill()
        bounds.fill()
        NSGraphicsContext.current?.compositingOperation = .clear
        for button in openButtons { NSBezierPath(ovalIn: button).fill() }
        NSGraphicsContext.current?.compositingOperation = .sourceOver
    }

    override func layout() {
        super.layout()
        needsDisplay = true
    }

    // Nothing gets through to the views underneath.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override func menu(for event: NSEvent) -> NSMenu? { nil }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
}

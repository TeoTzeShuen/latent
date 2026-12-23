import AppKit
import SwiftUI

/// The tab control. SwiftUI rebuilds every toolbar item when the pane changes, and the main thread is busy for a few tenths of a second
/// while it does. So this isn't an item: it lies over an empty one (`TabItem`), which gives it its place and its glass, and is never
/// rebuilt. The bubble is moved by Core Animation, outside this process, so it slides while the pane is being made.
final class FloatingTabs: NSView {
    static let shared = FloatingTabs()
    private static let tabs: [(LatentTab, String)] = [(.lightTable, "Light Table"), (.darkroom, "Darkroom"), (.export, "Export")]
    // Measured on the segmented control that macOS 27 shows in a toolbar.
    private static let pitch: CGFloat = 88, bubbleSize = CGSize(width: 83, height: 28)
    static let size = CGSize(width: 266, height: 36)

    weak var library: LibraryModel?
    private weak var item: NSView?
    private let bubble = CALayer()
    private let labels = tabs.map { NSTextField(labelWithString: $0.1) }
    /// Takes the clicks and keys and speaks to VoiceOver, but draws nothing.
    let control = NSSegmentedControl()

    private final class ClearCell: NSSegmentedCell {
        override func draw(withFrame frame: NSRect, in view: NSView) {}
    }

    private init() {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        wantsLayer = true
        bubble.bounds.size = Self.bubbleSize
        bubble.cornerRadius = Self.bubbleSize.height / 2
        bubble.position = Self.center(0)
        bubble.backgroundColor = NSColor(white: 1, alpha: 0.1).cgColor
        layer?.addSublayer(bubble)
        for (i, label) in labels.enumerated() {
            label.font = .systemFont(ofSize: 13, weight: .regular)
            label.sizeToFit()
            label.setFrameOrigin(NSPoint(x: Self.center(i).x - label.frame.width / 2, y: (Self.size.height - label.frame.height) / 2))
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        control.cell = ClearCell()
        control.segmentCount = Self.tabs.count
        control.trackingMode = .selectOne
        for (i, tab) in Self.tabs.enumerated() {
            control.setLabel(tab.1, forSegment: i)
            control.setWidth(Self.pitch, forSegment: i)
        }
        control.frame = bounds
        control.target = self
        control.action = #selector(clicked)
        control.toolTip = "Light Table (G) · Darkroom (D) · Export (⇧⌘E on the Light Table)"
        control.setAccessibilityLabel("View")
        addSubview(control)
        // For any window: in full screen the toolbar is in a window of its own.
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(color), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private static func center(_ i: Int) -> CGPoint { CGPoint(x: size.width / 2 + 0.5 + CGFloat(i - 1) * pitch, y: size.height / 2) }

    // MARK: Place

    func attach(_ view: NSView) {
        guard let frameView = view.window?.contentView?.superview else { return }
        item = view
        let center = NotificationCenter.default
        if superview !== frameView {
            frameView.addSubview(self, positioned: .above, relativeTo: nil)
            color()
        }
        if let library { show(library.tab, animated: false) }
        center.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
        var next: NSView? = view
        while let v = next, v !== frameView {
            v.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(place), name: NSView.frameDidChangeNotification, object: v)
            next = v.superview
        }
        place()
    }

    @objc func place() {
        guard let item, let superview, item.window === window, item.bounds.width > 0 else { return }
        let r = item.convert(item.bounds, to: superview)
        let origin = NSPoint(x: r.midX - Self.size.width / 2, y: r.midY - Self.size.height / 2)
        if origin != frame.origin { setFrameOrigin(origin) }
    }

    // MARK: Look

    @objc private func color() {
        let active = window?.isMainWindow == true
        for label in labels { label.textColor = active ? .white : NSColor(white: 1, alpha: 0.3) }
    }

    // MARK: Switching

    /// Called before SwiftUI starts on the pane. Committed at once, so the slide is running when the main thread gets busy.
    func show(_ tab: LatentTab, animated: Bool = true) {
        guard let i = Self.tabs.firstIndex(where: { $0.0 == tab }) else { return }
        control.selectedSegment = i
        let to = Self.center(i)
        guard bubble.position != to else { return }
        let from = (bubble.presentation() ?? bubble).position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bubble.position = to
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let slide = CASpringAnimation(perceptualDuration: 0.3, bounce: 0.12)
            slide.keyPath = "position"
            slide.fromValue = NSValue(point: from)
            slide.toValue = NSValue(point: to)
            slide.duration = slide.settlingDuration
            bubble.add(slide, forKey: "slide")
        } else {
            bubble.removeAnimation(forKey: "slide")
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    @objc private func clicked() { library?.switchTab(to: Self.tabs[control.selectedSegment].0) }

    private var pending: (() -> Void)?

    /// Starts the slide, then runs `change` in a later pass of the run loop: what is committed while a click or key is being handled is
    /// held back until its end. Without a window (tests) it runs right away.
    func slide(to tab: LatentTab, then change: @escaping () -> Void) {
        guard window != nil else { return change() }
        finish()
        show(tab)
        pending = change
        DispatchQueue.main.async { [self] in
            CATransaction.flush()
            finish()
        }
    }

    /// Runs a change that is still waiting. Called before the next key or click is handled, which may already be in the queue: `D`, `P`
    /// typed quickly must flag the photo in the Darkroom, not the ones selected on the Light Table.
    func finish() {
        let change = pending
        pending = nil
        change?()
    }
}

/// The empty toolbar item under `FloatingTabs`.
struct TabItem: NSViewRepresentable {
    final class Spot: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { FloatingTabs.shared.attach(self) }
        }
        override func layout() { super.layout(); FloatingTabs.shared.place() }
    }

    let library: LibraryModel

    func makeNSView(context: Context) -> Spot { FloatingTabs.shared.library = library; return Spot() }
    func updateNSView(_ view: Spot, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Spot, context: Context) -> CGSize? { FloatingTabs.size }
}

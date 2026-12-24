import AppKit
import SwiftUI

/// The tab control. SwiftUI rebuilds every toolbar item when the pane changes, and the main thread is busy for a few tenths of a second
/// while it does. So this isn't an item: it lies over an empty one (`TabItem`), which gives it its place and its glass, and is never
/// rebuilt. The bubble is moved by Core Animation, outside this process, so it slides while the pane is being made.
final class FloatingTabs: NSView {
    static let shared = FloatingTabs()
    private static let tabs: [(tab: LatentTab, name: String, symbol: String, help: String)] = [
        (.lightTable, "Light Table", "light.panel", "Light Table (G)"),
        (.darkroom, "Darkroom", "flask", "Darkroom (D)"),
        (.export, "Export", "tray.and.arrow.up", "Export (⇧⌘E on the Light Table)"),
    ]
    // Measured on the segmented control that macOS 27 shows in a toolbar. Narrow windows show icons, which need half the width.
    private static func pitch(narrow: Bool) -> CGFloat { narrow ? 44 : 88 }
    static func size(narrow: Bool) -> CGSize { CGSize(width: 3 * pitch(narrow: narrow) + 2, height: 36) }

    /// Icons instead of words.
    var isNarrow = false { didSet { if isNarrow != oldValue { arrange() } } }

    weak var library: LibraryModel?
    private weak var item: NSView?
    private let bubble = CALayer()
    private let labels = tabs.map { NSTextField(labelWithString: $0.name) }
    private let icons = tabs.map {
        NSImageView(image: NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))!)
    }
    /// Takes the clicks and keys and speaks to VoiceOver, but draws nothing.
    let control = NSSegmentedControl()

    private final class ClearCell: NSSegmentedCell {
        override func draw(withFrame frame: NSRect, in view: NSView) {}
    }

    private init() {
        super.init(frame: CGRect(origin: .zero, size: Self.size(narrow: false)))
        wantsLayer = true
        bubble.backgroundColor = NSColor(white: 1, alpha: 0.1).cgColor
        layer?.addSublayer(bubble)
        for label in labels { label.font = .systemFont(ofSize: 13, weight: .regular) }
        for view in labels + icons as [NSControl] {
            view.sizeToFit()
            view.setAccessibilityElement(false)
            addSubview(view)
        }
        control.cell = ClearCell()
        control.segmentCount = Self.tabs.count
        control.trackingMode = .selectOne
        for (i, tab) in Self.tabs.enumerated() {
            control.setLabel(tab.name, forSegment: i) // for VoiceOver, also when icons are shown
            control.setToolTip(tab.help, forSegment: i)
        }
        control.selectedSegment = 0
        control.target = self
        control.action = #selector(clicked)
        control.setAccessibilityLabel("View")
        addSubview(control)
        arrange()
        // For any window: in full screen the toolbar is in a window of its own.
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(color), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private func center(_ i: Int) -> CGPoint {
        let size = Self.size(narrow: isNarrow)
        return CGPoint(x: size.width / 2 + 0.5 + CGFloat(i - 1) * Self.pitch(narrow: isNarrow), y: size.height / 2)
    }

    // MARK: Place

    /// Lays out the words or the icons.
    private func arrange() {
        setFrameSize(Self.size(narrow: isNarrow))
        control.frame = bounds
        for i in Self.tabs.indices {
            control.setWidth(Self.pitch(narrow: isNarrow), forSegment: i)
            labels[i].isHidden = isNarrow
            icons[i].isHidden = !isNarrow
            for view in [labels[i], icons[i]] as [NSView] {
                view.setFrameOrigin(NSPoint(x: center(i).x - view.frame.width / 2, y: (bounds.height - view.frame.height) / 2))
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bubble.removeAnimation(forKey: "slide")
        bubble.bounds.size = CGSize(width: Self.pitch(narrow: isNarrow) - 5, height: 28)
        bubble.cornerRadius = 14
        bubble.position = center(control.selectedSegment)
        CATransaction.commit()
        place()
    }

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
        let origin = NSPoint(x: r.midX - frame.width / 2, y: r.midY - frame.height / 2)
        if origin != frame.origin { setFrameOrigin(origin) }
    }

    // MARK: Look

    @objc private func color() {
        let active = window?.isMainWindow == true
        let color = active ? .white : NSColor(white: 1, alpha: 0.3)
        for label in labels { label.textColor = color }
        for icon in icons { icon.contentTintColor = color }
    }

    // MARK: Switching

    /// Called before SwiftUI starts on the pane. Committed at once, so the slide is running when the main thread gets busy.
    func show(_ tab: LatentTab, animated: Bool = true) {
        guard let i = Self.tabs.firstIndex(where: { $0.tab == tab }) else { return }
        control.selectedSegment = i
        let to = center(i)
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

    @objc private func clicked() { library?.switchTab(to: Self.tabs[control.selectedSegment].tab) }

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
    let isNarrow: Bool

    func makeNSView(context: Context) -> Spot { FloatingTabs.shared.library = library; return Spot() }
    func updateNSView(_ view: Spot, context: Context) { FloatingTabs.shared.isNarrow = isNarrow }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Spot, context: Context) -> CGSize? { FloatingTabs.size(narrow: isNarrow) }
}

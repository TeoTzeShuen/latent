import AppKit
import SwiftUI

/// How the track of a `LatentSlider` is drawn.
enum LatentSliderTrack: Equatable {
    /// Neutral track with an accent fill from the fill origin to the knob.
    case fill
    /// The whole track is a left-to-right gradient, no fill.
    case gradient([NSColor])
}

/// Photomator-style slider: thin rounded track, small pill knob that turns to glass while dragged, no tick marks.
/// Wraps `NSSlider` so keyboard and VoiceOver behaviour stay native.
struct LatentSlider: NSViewRepresentable {
    @Binding var value: Float
    let range: ClosedRange<Float>
    /// Values written to the binding are snapped to multiples of `step` from `range.lowerBound`.
    let step: Float
    var track: LatentSliderTrack = .fill
    /// `.fill` only: where the fill starts (nil = `range.lowerBound`).
    var fillOrigin: Float? = nil
    var accessibilityLabel: String = ""
    /// e.g. "+0.30 EV"; if nil VoiceOver reads the number.
    var accessibilityValueText: String? = nil
    /// Called with true when a mouse drag on the slider starts and false when it ends or the slider goes away (not for key presses).
    var onDragChange: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(value: $value, range: range, step: step)
    }

    func makeNSView(context: Context) -> LatentNSSlider {
        let slider = LatentNSSlider()
        slider.isContinuous = true
        slider.numberOfTickMarks = 0
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.changed(_:))
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        slider.minValue = Double(range.lowerBound)
        slider.maxValue = Double(range.upperBound)
        slider.floatValue = value
        configure(slider, context: context)
        return slider
    }

    func updateNSView(_ slider: LatentNSSlider, context: Context) {
        context.coordinator.value = $value
        context.coordinator.range = range
        context.coordinator.step = step

        slider.minValue = Double(range.lowerBound)
        slider.maxValue = Double(range.upperBound)
        configure(slider, context: context)

        // Don't fight the user's drag; ignore differences smaller than half a step.
        if !slider.isDragging, abs(slider.floatValue - value) > step / 2 {
            slider.floatValue = value
        }
    }

    private func configure(_ slider: LatentNSSlider, context: Context) {
        slider.step = Double(step)
        slider.onDragChange = onDragChange
        slider.snapRange = range
        slider.altIncrementValue = Double(step)
        slider.isEnabled = context.environment.isEnabled
        slider.latentCell.track = track
        slider.latentCell.fillOrigin = fillOrigin ?? range.lowerBound
        slider.setAccessibilityLabel(accessibilityLabel)
        slider.setAccessibilityValueDescription(accessibilityValueText)
    }

    /// Snap to multiples of `step` from `range.lowerBound`, then clamp to `range`.
    static func snap(_ v: Float, range: ClosedRange<Float>, step: Float) -> Float {
        guard step > 0 else { return min(max(v, range.lowerBound), range.upperBound) }
        let snapped = range.lowerBound + ((v - range.lowerBound) / step).rounded() * step
        return min(max(snapped, range.lowerBound), range.upperBound)
    }

    @MainActor
    final class Coordinator: NSObject {
        var value: Binding<Float>
        var range: ClosedRange<Float>
        var step: Float

        init(value: Binding<Float>, range: ClosedRange<Float>, step: Float) {
            self.value = value
            self.range = range
            self.step = step
        }

        @objc func changed(_ sender: NSSlider) {
            let snapped = LatentSlider.snap(sender.floatValue, range: range, step: step)
            if sender.floatValue != snapped { sender.floatValue = snapped }
            // Each write triggers a GPU render, so skip redundant ones.
            if snapped != value.wrappedValue { value.wrappedValue = snapped }
        }
    }
}

// MARK: - AppKit

final class LatentNSSlider: NSSlider {
    /// True while the user holds the mouse down on the slider.
    private(set) var isDragging = false
    var onDragChange: ((Bool) -> Void)?
    var step: Double = 0.01
    var snapRange: ClosedRange<Float> = 0...1

    override class var cellClass: AnyClass? {
        get { LatentSliderCell.self }
        set {}
    }

    var latentCell: LatentSliderCell {
        // cellClass guarantees the type; fall back to a fresh cell if a nib/coder replaced it.
        if let cell = cell as? LatentSliderCell { return cell }
        let replacement = LatentSliderCell()
        cell = replacement
        return replacement
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 18)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isDragging = true
        onDragChange?(true)
        showGlassKnob()
        defer {
            endDrag()
            glassKnob?.removeFromSuperview()
            glassKnob = nil
            needsDisplay = true
        }
        super.mouseDown(with: event) // blocks in the tracking loop until mouse up
    }

    /// The slider went away during its drag.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { endDrag() }
    }

    private func endDrag() {
        guard isDragging else { return }
        isDragging = false
        onDragChange?(false)
    }

    // MARK: Glass knob

    /// Replaces the drawn knob during a drag, like the system sliders. The cell keeps it on the value.
    private var glassKnob: NSGlassEffectView?
    private static let glassKnobSize = NSSize(width: 24, height: 16)

    private func showGlassKnob() {
        let glass = NSGlassEffectView()
        glass.style = .clear
        glass.cornerRadius = Self.glassKnobSize.height / 2
        addSubview(glass)
        glassKnob = glass
        placeGlassKnob(on: latentCell.knobRect(flipped: isFlipped))
        needsDisplay = true
    }

    /// Returns false when there is no glass knob, so the cell draws its own.
    @discardableResult
    func placeGlassKnob(on knob: NSRect) -> Bool {
        guard let glassKnob else { return false }
        let size = Self.glassKnobSize
        let x = min(max(knob.midX - size.width / 2, 0), bounds.width - size.width)
        glassKnob.frame = NSRect(x: x, y: knob.midY - size.height / 2, width: size.width, height: size.height)
        return true
    }

    /// Arrow keys move by exactly one step (NSSlider's default is a fraction of the range).
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 125: nudge(-1) // left, down
        case 124, 126: nudge(1)  // right, up
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityPerformIncrement() -> Bool {
        nudge(1)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        nudge(-1)
        return true
    }

    private func nudge(_ direction: Double) {
        guard isEnabled else { return }
        let next = LatentSlider.snap(Float(doubleValue + direction * step), range: snapRange, step: Float(step))
        guard Double(next) != doubleValue else { return }
        floatValue = next
        sendAction(action, to: target)
    }
}

final class LatentSliderCell: NSSliderCell {
    var track: LatentSliderTrack = .fill {
        didSet { if track != oldValue { controlView?.needsDisplay = true } }
    }
    var fillOrigin: Float = 0 {
        didSet { if fillOrigin != oldValue { controlView?.needsDisplay = true } }
    }

    private static let trackHeight: CGFloat = 4
    private static let knobSize = NSSize(width: 8, height: 14)
    private static let amber = NSColor(red: 0.95, green: 0.67, blue: 0.25, alpha: 1)

    private var alpha: CGFloat { isEnabled ? 1 : 0.4 }

    override var knobThickness: CGFloat { Self.knobSize.width }

    override func knobRect(flipped: Bool) -> NSRect {
        // Keep AppKit's horizontal geometry (so hit-testing and dragging stay exact),
        // but centre our smaller pill on AppKit's knob.
        let base = super.knobRect(flipped: flipped)
        return NSRect(
            x: base.midX - Self.knobSize.width / 2,
            y: base.midY - Self.knobSize.height / 2,
            width: Self.knobSize.width,
            height: Self.knobSize.height
        )
    }

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        // AppKit keeps the knob centre within half of its own (wider) knob width of each edge;
        // inset the track by the difference so the pill's edges meet the track ends at the extremes.
        let appKitKnobWidth = super.knobRect(flipped: flipped).width
        let inset = max((appKitKnobWidth - Self.knobSize.width) / 2, 0)
        let barRect = rect.insetBy(dx: inset, dy: 0)
        let trackRect = NSRect(
            x: barRect.minX,
            y: barRect.midY - Self.trackHeight / 2,
            width: barRect.width,
            height: Self.trackHeight
        )
        let radius = Self.trackHeight / 2
        let path = NSBezierPath(roundedRect: trackRect, xRadius: radius, yRadius: radius)

        switch track {
        case .gradient(let colors):
            let faded = colors.map { $0.withAlphaComponent($0.alphaComponent * alpha) }
            if let gradient = NSGradient(colors: faded) {
                gradient.draw(in: path, angle: 0)
            }
        case .fill:
            NSColor.white.withAlphaComponent(0.14 * alpha).setFill()
            path.fill()

            let knobCenter = knobRect(flipped: flipped).midX
            let span = maxValue - minValue
            let fraction = span > 0 ? min(max((Double(fillOrigin) - minValue) / span, 0), 1) : 0
            let originX: CGFloat
            switch fraction {
            case 0: originX = trackRect.minX
            case 1: originX = trackRect.maxX
            default: originX = trackRect.minX + Self.knobSize.width / 2
                + CGFloat(fraction) * (trackRect.width - Self.knobSize.width)
            }
            let fillRect = NSRect(
                x: min(originX, knobCenter),
                y: trackRect.minY,
                width: abs(knobCenter - originX),
                height: Self.trackHeight
            )
            if fillRect.width > 0 {
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                Self.amber.withAlphaComponent(alpha).setFill()
                fillRect.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }

    override func drawKnob(_ knobRect: NSRect) {
        if (controlView as? LatentNSSlider)?.placeGlassKnob(on: knobRect) == true { return }
        let flipped = controlView?.isFlipped ?? false
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.5 * alpha)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: flipped ? 1 : -1)
        shadow.set()
        NSColor(white: 0.93, alpha: alpha).setFill()
        NSBezierPath(roundedRect: knobRect, xRadius: 4, yRadius: 4).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func drawKnob() {
        drawKnob(knobRect(flipped: controlView?.isFlipped ?? false))
    }
}

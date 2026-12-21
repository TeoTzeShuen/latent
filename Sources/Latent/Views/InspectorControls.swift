import SwiftUI

/// Label and value on one line, a `LatentSlider` below. Double-click the label to reset to `defaultValue`.
struct SliderRow: View {
    let label: String
    let valueText: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let step: Float
    let defaultValue: Float
    var track: LatentSliderTrack = .fill
    var fillOrigin: Float? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(InspectorStyle.labelFont)
                    .onTapGesture(count: 2) {
                        value = defaultValue
                    }
                    .help("Double-click to reset")
                Spacer()
                Text(valueText)
                    .font(InspectorStyle.valueFont)
                    .foregroundStyle(DarkroomTheme.secondaryText)
            }
            LatentSlider(
                value: $value,
                range: range,
                step: step,
                track: track,
                fillOrigin: fillOrigin,
                accessibilityLabel: label,
                accessibilityValueText: valueText
            )
            .frame(height: 18)
        }
    }
}

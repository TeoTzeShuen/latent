import SwiftUI

struct InspectorGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content()
        }
        .padding(10)
        .background(DarkroomTheme.cardBg.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(DarkroomTheme.subtleBorder, lineWidth: 1)
        )
    }
}

struct SliderRow: View {
    let label: String
    let valueText: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let step: Float
    let defaultValue: Float

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .onTapGesture(count: 2) {
                        value = defaultValue
                    }
                    .help("Double-click to reset")
                Spacer()
                Text(valueText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary)
            }
            Slider(value: $value, in: range, step: step)
                .tint(DarkroomTheme.amber)
                .controlSize(.small)
        }
    }
}

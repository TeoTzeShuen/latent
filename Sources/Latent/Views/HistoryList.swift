import SwiftUI

/// The active frame's edit history, newest first; click a step to jump to it. Shown in the toolbar's History popover.
struct HistoryList: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("History")
                .font(.headline)

            let steps = model.activeHistorySteps
            if steps.count <= 1 {
                Text("No edits yet")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                let cursor = model.activeHistoryCursor
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(steps.enumerated().reversed()), id: \.offset) { index, step in
                            let isCurrent = index == cursor
                            Button {
                                model.jumpToHistoryStep(index)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(step.label)
                                        .lineLimit(1)
                                        .foregroundStyle(isCurrent ? DarkroomTheme.amber : Color.primary)
                                    Spacer(minLength: 4)
                                    Text(step.date, style: .relative)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(
                                    isCurrent ? DarkroomTheme.amber.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                                .contentShape(Rectangle())
                                .opacity(index > cursor ? 0.45 : 1)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
        .padding(12)
        .frame(width: 280)
    }
}

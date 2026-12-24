import SwiftUI

/// The card on the cover: that an agent works, what it is doing, and Stop.
struct AgentLockView: View {
    let model: DarkroomViewModel

    /// nil while nothing is marked.
    static func countText(_ count: Int) -> String? {
        count == 0 ? nil : "\(count) photo\(count == 1 ? "" : "s") marked so far"
    }

    var body: some View {
        VStack(spacing: 10) {
            Text("In use by agent")
                .font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.agent.activity)
            }
            if let count = Self.countText(model.agent.changedCount) {
                Text(count).foregroundStyle(DarkroomTheme.secondaryText)
            }
            if let notice = model.agent.notice {
                Text(notice)
                    .foregroundStyle(DarkroomTheme.amber)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Stop") { model.agent.stop() }
                .buttonStyle(.borderedProminent)
                .tint(DarkroomTheme.amberFill)
                .controlSize(.large)
                .padding(.top, 4)
        }
        .font(.system(size: 12.5))
        .frame(width: 280)
        .padding(22)
        .floatingBackground(RoundedRectangle(cornerRadius: 20))
    }
}

import SwiftUI

enum DarkroomTheme {
    static let amber = Color(red: 0.95, green: 0.67, blue: 0.25)
    /// Darker amber for fills that carry the system's white text or symbols (selected segments, toolbar toggles).
    static let amberFill = Color(red: 0.68, green: 0.45, blue: 0.08)
    static let panelBg = Color(red: 0.10, green: 0.10, blue: 0.115)
    static let cardBg = Color(red: 0.145, green: 0.145, blue: 0.165)
    static let subtleBorder = Color.white.opacity(0.08)
}

import SwiftUI

enum DarkroomTheme {
    static let amber = Color(red: 0.95, green: 0.67, blue: 0.25)
    /// Darker amber for fills that carry the system's white text or symbols (selected segments, toolbar toggles).
    static let amberFill = Color(red: 0.68, green: 0.45, blue: 0.08)
    /// Values and notes on glass. The system's `.secondary` drops to about 3:1 there, too dim for numbers you edit by.
    static let secondaryText = Color.white.opacity(0.75)
}

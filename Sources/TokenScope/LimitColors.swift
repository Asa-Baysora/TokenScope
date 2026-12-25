import SwiftUI

/// Limit-severity colors. Bars/dials use the bright FILL colors; percentage TEXT
/// uses darker variants in light mode, where the bright green/amber measure
/// ~2.4:1 / ~2.2:1 against white. Dark mode keeps the bright colors for both.
enum LimitColors {
    private static func rgb(_ r: Double, _ g: Double, _ b: Double) -> Color {
        Color(red: r / 255, green: g / 255, blue: b / 255)
    }

    static func fill(_ severity: LimitSeverity) -> Color {
        switch severity {
        case .healthy: return rgb(48, 184, 92)
        case .warning: return rgb(232, 152, 27)
        case .danger: return rgb(229, 72, 77)
        }
    }

    static func text(_ severity: LimitSeverity, dark: Bool) -> Color {
        if dark { return fill(severity) }
        switch severity {
        case .healthy: return rgb(0x1E, 0x7B, 0x3C)
        case .warning: return rgb(0x9A, 0x5A, 0x00)
        case .danger: return rgb(0xC4, 0x2B, 0x30)
        }
    }
}

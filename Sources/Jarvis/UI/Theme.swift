import SwiftUI

/// The whole look in one place: change these to restyle the app.
enum Theme {
    static let background = Color(hex: 0x05080C)
    static let panel = Color(hex: 0x0B1219)
    static let accent = Color(hex: 0x29D3FF)
    static let accentDim = Color(hex: 0x1A6E85)
    static let text = Color(hex: 0xD8F3FF)
    static let danger = Color(hex: 0xFF5A5A)

    static let cornerRadius: CGFloat = 10
    static let headerFont = Font.system(.caption, design: .monospaced)
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}

extension View {
    /// Monospaced, uppercase, tracked-out label used for headers.
    func themeHeader(_ color: Color = Theme.accent) -> some View {
        font(Theme.headerFont)
            .textCase(.uppercase)
            .tracking(2)
            .foregroundStyle(color)
    }

    /// Dark panel with a thin dim-cyan outline.
    func themePanel(border: Color = Theme.accentDim) -> some View {
        background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius).strokeBorder(border.opacity(0.6), lineWidth: 1))
    }
}

/// Bordered button in the theme's colors.
struct ThemeButtonStyle: ButtonStyle {
    var color: Color = Theme.accent

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.headerFont)
            .textCase(.uppercase)
            .tracking(1)
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(color.opacity(configuration.isPressed ? 0.25 : 0.1), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(color.opacity(0.7), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 6))
    }
}

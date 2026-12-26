import SwiftUI

// MARK: - Kenopsia design tokens
extension Color {
    /// Near-black primary background — adapts to light/dark mode
    static let kBackground = Color(UIColor { tc in
        tc.userInterfaceStyle == .dark
            ? UIColor(red: 0.04, green: 0.04, blue: 0.04, alpha: 1)
            : UIColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1)
    })
    /// Elevated surface — adapts to light/dark mode
    static let kSurface = Color(UIColor { tc in
        tc.userInterfaceStyle == .dark
            ? UIColor(white: 0.10, alpha: 1)
            : UIColor(white: 0.90, alpha: 1)
    })
    /// Cyan accent: #00D9E6 (default — overridden by user preference via kAccent env)
    static let kCyan = Color(red: 0.0, green: 0.85, blue: 0.90)
    /// Subtle border / separator — adapts to light/dark mode
    static let kBorder = Color.primary.opacity(0.10)
}

// MARK: - Readable accent
extension Color {
    /// The same colour in dark mode; in light mode, darkened just enough to read as text on
    /// a white background (3:1, the usual minimum for bold labels and icons).
    var readableAccent: Color {
        let base = UIColor(self)
        return Color(UIColor { tc in
            guard tc.userInterfaceStyle != .dark else { return base }
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            guard base.getRed(&r, green: &g, blue: &b, alpha: &a) else { return base }
            func luminance(_ f: CGFloat) -> CGFloat {
                func linear(_ c: CGFloat) -> CGFloat {
                    let c = min(max(c * f, 0), 1)
                    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
                }
                return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
            }
            var factor: CGFloat = 1
            // 3.3:1 against white keeps it above 3:1 on the slightly grey app background.
            while factor > 0.2, 1.05 / (luminance(factor) + 0.05) < 3.3 { factor -= 0.02 }
            return UIColor(red: r * factor, green: g * factor, blue: b * factor, alpha: a)
        })
    }
}

// MARK: - Accent color environment key
private struct AccentColorKey: EnvironmentKey {
    static let defaultValue: Color = .kCyan
}

extension EnvironmentValues {
    var kAccent: Color {
        get { self[AccentColorKey.self] }
        set { self[AccentColorKey.self] = newValue }
    }
}

private struct AccentFillKey: EnvironmentKey {
    static let defaultValue: Color = .kCyan
}

extension EnvironmentValues {
    /// The accent exactly as chosen, for filled buttons with black text on them.
    /// `kAccent` is the shade for text and icons.
    var kAccentFill: Color {
        get { self[AccentFillKey.self] }
        set { self[AccentFillKey.self] = newValue }
    }
}

// MARK: - Sidebar toggle environment key
private struct SidebarToggleKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var sidebarToggle: (() -> Void)? {
        get { self[SidebarToggleKey.self] }
        set { self[SidebarToggleKey.self] = newValue }
    }
}

// MARK: - Color hex utilities
extension Color {
    init?(hex: String) {
        var h = hex.trimmingCharacters(in: .alphanumerics.inverted)
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6 else { return nil }
        var int: UInt64 = 0
        Scanner(string: h).scanHexInt64(&int)
        self.init(.sRGB,
                  red:   Double((int >> 16) & 0xFF) / 255,
                  green: Double((int >>  8) & 0xFF) / 255,
                  blue:  Double( int        & 0xFF) / 255)
    }

    var hexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "%02X%02X%02X",
                      Int((r * 255).rounded()),
                      Int((g * 255).rounded()),
                      Int((b * 255).rounded()))
    }
}

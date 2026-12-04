import SwiftUI

enum Theme {
    static let night = Color(red: 0.11, green: 0.10, blue: 0.24)
    static let dusk = Color(red: 0.27, green: 0.21, blue: 0.47)
    static let rose = Color(red: 0.80, green: 0.47, blue: 0.58)
    static let ember = Color(red: 0.98, green: 0.66, blue: 0.45)
    static let teal = Color(red: 0.36, green: 0.84, blue: 0.78)
    static let good = Color(red: 0.36, green: 0.84, blue: 0.56)
    static let warn = Color(red: 1.0, green: 0.74, blue: 0.30)
    static let bad = Color(red: 1.0, green: 0.42, blue: 0.42)

    static let sky = LinearGradient(colors: [night, dusk, rose.opacity(0.9)], startPoint: .top, endPoint: .bottom)
    static let accent = LinearGradient(colors: [Color(red: 0.62, green: 0.48, blue: 1.0), Color(red: 0.98, green: 0.55, blue: 0.62)],
                                       startPoint: .leading, endPoint: .trailing)
}

/// A rounded translucent card.
struct Card<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(padding)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.08)))
    }
}

/// A small capsule label.
struct Pill: View {
    var text: String
    var systemImage: String
    var tint: Color
    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.callout.weight(.medium))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
    }
}

/// The big gradient call-to-action button style.
struct GlowButtonStyle: ButtonStyle {
    var enabled: Bool = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.title3.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 26).padding(.vertical, 12)
            .background(
                Capsule().fill(Theme.accent).opacity(enabled ? 1 : 0.35)
                    .shadow(color: Color(red: 0.7, green: 0.45, blue: 1).opacity(enabled ? 0.55 : 0), radius: configuration.isPressed ? 4 : 14, y: 4)
            )
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

extension TimeInterval {
    var clock: String {
        let s = Int(self.rounded())
        return s >= 60 ? String(format: "%d:%02d", s / 60, s % 60) : "\(s) s"
    }
}

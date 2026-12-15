import SwiftUI

/// Small tinted button, mostly for the capsule. The capsule rarely has the keyboard, and macOS draws its own prominent
/// buttons gray in such a window, so the one that matters now would not stand out.
struct CapsuleButtonStyle: ButtonStyle {
    /// Nil for a button that is there but not the next thing to do.
    var tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, tint: tint)
    }

    private struct Face: View {
        let configuration: Configuration
        let tint: Color?
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            configuration.label
                .font(.subheadline.weight(tint == nil || !isEnabled ? .regular : .semibold))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .frame(minHeight: 20)
                // Text keeps the label color, which stays readable whatever accent color the user chose.
                .foregroundStyle(isEnabled ? Color.primary : Color(nsColor: .tertiaryLabelColor))
                .background(fill, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.6 : 0.08)))
                .contentShape(shape)
                .contentShape(.focusEffect, shape)
        }

        private var fill: Color {
            let pressed = configuration.isPressed
            guard isEnabled, let tint else { return Color.primary.opacity(!isEnabled ? 0.03 : pressed ? 0.18 : 0.07) }
            return tint.opacity(pressed ? 0.45 : 0.26)
        }
    }
}

/// The menu bar symbol on a tile, so setup is recognizably the same app.
struct BrandMark: View {
    var body: some View {
        Image(systemName: "cursorarrow.rays")
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .frame(width: 40, height: 40)
            .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityHidden(true)
    }
}

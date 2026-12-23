import AppKit
import CueCore
import os
import SwiftUI

/// The colors, type, spaces and corners every Cue view shares, each color with its light and dark value.
/// Ink on cool gray, one blue for what is active, and orange only for what moves.
enum Theme {
    static let background = color(0xEEF0F3, 0x0B0C0E)
    static let surface = color(0xFFFFFF, 0x15171A)
    static let border = color(0xD3D5D8, 0x2A2D33)
    static let fill = color(0xE2E5EA, 0x23262C)
    static let text = color(0x0B0C0E, 0xFFFFFF)
    static let textSecondary = color(0x555B66, 0xA3A8B2)
    static let textMuted = color(0x737985, 0x8A909B)
    static let accent = color(0x1F2DE6, 0x7F9CFF)
    static let success = accent
    static let idle = color(0xB8BDC6, 0x4A505A)
    static let signal = color(0xFF4B13, 0xFF4B13)
    static let warning = color(0xC93A0A, 0xFF7A4D)
    static let error = color(0xC23B2C, 0xFF8A7D)
    static let errorSurface = color(0xFBE7E4, 0x2E1714)
    static let errorHover = color(0xF7D3CE, 0x46231F)

    static let primary = color(0x0B0C0E, 0xFFFFFF)
    static let primaryHover = color(0x23262C, 0xE2E5EA)
    static let onPrimary = color(0xFFFFFF, 0x0B0C0E)
    static let secondary = color(0xE2E5EA, 0x23262C)
    static let secondaryHover = color(0xD6DAE1, 0x33373F)

    static let small: CGFloat = 4, medium: CGFloat = 8, large: CGFloat = 12, wide: CGFloat = 16, edge: CGFloat = 20, page: CGFloat = 28
    static let keyRadius: CGFloat = 5, buttonRadius: CGFloat = 7, cardRadius: CGFloat = 10, panelRadius: CGFloat = 12

    static let headline = font(30, .medium, .display)
    static let title = font(17, .medium, .display)
    static let heading = font(13, .semibold)
    static let body = font(12)
    static let label = font(12, .medium)
    static let caption = font(11)

    // MARK: - Type

    enum Family: String { case display = "Funnel Display", text = "Funnel Sans", mono = "DM Mono" }

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular, _ family: Family = .text) -> Font {
        Font(nsFont(size, weight, family) as CTFont)
    }

    /// The same font for measuring. Without the bundled files it is the font of the system.
    static func nsFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular, _ family: Family = .text) -> NSFont {
        let key = FontKey(size: size, weight: weight.rawValue, family: family)
        if let font = fonts.withLockUnchecked({ $0[key] }) { return font }
        let font = makeFont(size, weight, family)
        fonts.withLockUnchecked { $0[key] = font }
        return font
    }

    private struct FontKey: Hashable { let size: CGFloat, weight: CGFloat, family: Family }
    private static let fonts = OSAllocatedUnfairLock<[FontKey: NSFont]>(uncheckedState: [:])

    private static func makeFont(_ size: CGFloat, _ weight: NSFont.Weight, _ family: Family) -> NSFont {
        guard hasFonts else {
            return family == .mono ? .monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        }
        let descriptor = NSFontDescriptor(fontAttributes: [
            .family: family.rawValue, .traits: [NSFontDescriptor.TraitKey.weight: weight.rawValue],
        ])
        return NSFont(descriptor: descriptor, size: size) ?? .systemFont(ofSize: size, weight: weight)
    }

    /// Makes the bundled fonts known to this process only.
    private static let hasFonts: Bool = {
        var folders = [Bundle.main.resourceURL?.appendingPathComponent("Fonts")]
        #if DEBUG
        folders.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Support/Assets/Fonts").standardized)
        #endif
        for case let folder? in folders {
            let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "ttf" }
            guard !files.isEmpty else { continue }
            return files.map { CTFontManagerRegisterFontsForURL($0 as CFURL, .process, nil) }.allSatisfy { $0 }
        }
        return false
    }()

    private static func color(_ light: UInt32, _ dark: UInt32) -> Color {
        func solid(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        let (light, dark) = (solid(light), solid(dark))
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }
}

/// The one button shape. It is drawn here because the capsule rarely has the keyboard, and macOS grays its own
/// prominent buttons in such a window.
struct CueButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive }

    var kind = Kind.secondary
    /// For the one button that fills its card.
    var wide = false

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, kind: kind, wide: wide) }

    private struct Face: View {
        let configuration: Configuration
        let kind: Kind
        let wide: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Theme.buttonRadius)
            let lit = isEnabled && (hovering || configuration.isPressed)
            configuration.label
                .font(wide ? Theme.heading : Theme.label)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, Theme.large)
                .frame(minWidth: 28, maxWidth: wide ? .infinity : nil, minHeight: wide ? 36 : 24)
                .foregroundStyle(foreground)
                .background(lit ? hover : rest, in: shape)
                .overlay(shape.strokeBorder(Theme.text.opacity(contrast == .increased ? 0.6 : 0)))
                .contentShape(shape)
                .contentShape(.focusEffect, shape)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }

        private var foreground: Color {
            switch kind {
            case .primary: return Theme.onPrimary
            case .secondary: return Theme.text
            case .destructive: return Theme.error
            }
        }

        private var rest: Color {
            switch kind {
            case .primary: return Theme.primary
            case .secondary: return Theme.secondary
            case .destructive: return Theme.errorSurface
            }
        }

        private var hover: Color {
            switch kind {
            case .primary: return Theme.primaryHover
            case .secondary: return Theme.secondaryHover
            case .destructive: return Theme.errorHover
            }
        }
    }
}

/// One entry of a page: a ruled line, a small label on the left, what belongs to it on the right.
struct LedgerRow<Content: View>: View {
    static var labelWidth: CGFloat { 92 }

    let label: String
    var mark: LedgerMark.State = .none
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.border).frame(height: 1).accessibilityHidden(true)
            HStack(alignment: .top, spacing: Theme.large) {
                HStack(spacing: Theme.medium) {
                    LedgerMark(state: mark)
                    Text(label).tagStyle()
                }
                .frame(width: Self.labelWidth, height: 20, alignment: .leading)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.large) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 14)
        }
    }
}

/// A square that says how far an entry is.
struct LedgerMark: View {
    enum State: Equatable {
        case none, done, next, later

        var spoken: String {
            switch self {
            case .none: return ""
            case .done: return "Done"
            case .next: return "Next step"
            case .later: return "Not done yet"
            }
        }
    }

    let state: State

    var body: some View {
        Rectangle()
            .fill(state == .done ? Theme.accent : state == .next ? Theme.signal : Theme.idle)
            .frame(width: 7, height: 7)
            .accessibilityHidden(true)
    }
}

/// The head of an entry that opens and folds.
struct FoldButton: View {
    let title: String
    var detail: String?
    var summary: String?
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .top, spacing: Theme.medium) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(Theme.heading).frame(minHeight: 20)
                    if let detail { Text(detail).font(Theme.caption).foregroundStyle(Theme.textSecondary) }
                }
                Spacer(minLength: Theme.medium)
                Group {
                    if let summary { Text(summary).font(Theme.body).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    Image(systemName: isOpen ? "minus" : "plus").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textMuted)
                        .frame(width: 12)
                }
                .frame(height: 20)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

/// A setting inside an entry: its name, then the control, all in one line with the ones above and below.
struct FieldRow<Control: View>: View {
    let title: String
    var help = ""
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: Theme.medium) {
            Text(title).font(Theme.body).foregroundStyle(Theme.textSecondary).frame(width: 76, alignment: .leading)
            control.labelsHidden()
            Spacer(minLength: 0)
        }
        .frame(minHeight: 24)
        .help(help)
    }
}

/// What went wrong, in the place where it can be put right.
struct ProblemText: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.medium) {
            Rectangle().fill(Theme.error).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(text).font(Theme.body).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension Text {
    /// Small capitals of the typewriter face, for labels.
    func tagStyle() -> some View {
        font(Theme.font(10, .medium, .mono)).tracking(0.9).textCase(.uppercase).foregroundStyle(Theme.textSecondary)
    }
}

/// A round button with only a symbol. Its label and help say what it does.
struct IconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovering ? Theme.text : Theme.textSecondary)
                .frame(width: 28, height: 28)
                .background(hovering ? Theme.secondaryHover : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// A key as it looks on the keyboard.
struct Keycap: View {
    let key: TalkKey
    /// Held right now.
    var isDown = false

    var body: some View {
        Text(key.keycap)
            .font(Theme.font(10.5, .medium, .mono))
            .fixedSize()
            .foregroundStyle(isDown ? Theme.background : Theme.text)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(isDown ? Theme.accent : Theme.fill, in: RoundedRectangle(cornerRadius: Theme.keyRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.keyRadius).strokeBorder(isDown ? .clear : Theme.border))
            .accessibilityLabel(key.name)
    }
}

extension TalkKey {
    var keycap: String {
        switch self {
        case .rightCommand: return "right ⌘"
        case .rightOption: return "right ⌥"
        case .rightControl: return "right ⌃"
        case .rightShift: return "right ⇧"
        case .leftOption: return "left ⌥"
        case .leftControl: return "left ⌃"
        }
    }
}

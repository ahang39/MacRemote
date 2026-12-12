import AppKit
import SwiftUI

/// MacRemote design tokens and shared controls. Inset-grouped, iOS-style surfaces
/// on top of the native popover material; Primary 500 is the single brand accent.
enum MR {
    static let p50 = Color(hex: 0xFFF4EA)
    static let p100 = Color(hex: 0xFEE7D1)
    static let p200 = Color(hex: 0xFCD2AB)
    static let p300 = Color(hex: 0xF7BC86)
    static let p400 = Color(hex: 0xF2A661)
    static let p500 = Color(hex: 0xEF9849)
    static let p600 = Color(hex: 0xD98535)
    static let p700 = Color(hex: 0xB96D28)
    static let p800 = Color(hex: 0x8E541F)
    static let p900 = Color(hex: 0x673B15)

    /// Accent used for text and small glyphs (meets contrast on both appearances).
    static let accentText = dynamic(light: 0xB96D28, dark: 0xF2A661)
    static let groupFill = dynamic(light: 0x000000, lightAlpha: 0.045, dark: 0xFFFFFF, darkAlpha: 0.07)
    static let fieldFill = dynamic(light: 0xFFFFFF, lightAlpha: 0.9, dark: 0xFFFFFF, darkAlpha: 0.08)
    static let hairline = dynamic(light: 0x000000, lightAlpha: 0.09, dark: 0xFFFFFF, darkAlpha: 0.1)
    static let tileFill = dynamic(light: 0xFFF4EA, dark: 0xEF9849, darkAlpha: 0.16)
    static let tileGlyph = dynamic(light: 0xD98535, dark: 0xF2A661)
    static let tagFill = dynamic(light: 0xFEE7D1, dark: 0xEF9849, darkAlpha: 0.18)
    static let tagText = dynamic(light: 0x8E541F, dark: 0xF7BC86)
    static let bannerFill = dynamic(light: 0xFFF4EA, dark: 0xEF9849, darkAlpha: 0.14)
    static let bannerText = dynamic(light: 0x8E541F, dark: 0xF7BC86)

    static func dynamic(light: UInt32, lightAlpha: Double = 1, dark: UInt32, darkAlpha: Double = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: Double = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: alpha)
    }
}

extension Color {
    init(hex: UInt32) { self.init(nsColor: NSColor(hex: hex)) }
}

// MARK: - Surfaces

/// Inset-grouped container. Rows are separated with `MRDivider()`.
struct MRGroup<Content: View>: View {
    var highlight: Color? = nil
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 0) { content }
            .background(MR.groupFill, in: shape)
            .overlay {
                if let highlight { shape.strokeBorder(highlight, lineWidth: 1.5) }
            }
    }
}

/// Section with an outside title (and optional trailing detail) above an `MRGroup`.
struct MRSection<Content: View, Trailing: View>: View {
    let title: String
    var highlight: Color? = nil
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                trailing
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 4)
            MRGroup(highlight: highlight) { content }
        }
    }
}

extension MRSection where Trailing == EmptyView {
    init(title: String, highlight: Color? = nil, @ViewBuilder content: () -> Content) {
        self.init(title: title, highlight: highlight, trailing: { EmptyView() }, content: content)
    }
}

struct MRDivider: View {
    var body: some View {
        Rectangle().fill(MR.hairline).frame(height: 1).padding(.leading, 12)
    }
}

extension View {
    /// Standard group row metrics.
    func mrRow(vertical: CGFloat = 8) -> some View {
        frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, vertical)
    }
}

/// Tappable row that expands inline content, iOS-style chevron.
struct MRDisclosureRow<Label: View>: View {
    @Binding var isExpanded: Bool
    @ViewBuilder var label: Label

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.22)) { isExpanded.toggle() }
        } label: {
            HStack(spacing: 8) {
                label
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .contentShape(Rectangle())
            .mrRow()
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isExpanded ? .isSelected : [])
    }
}

struct MRAppTile: View {
    var size: CGFloat = 32
    var body: some View {
        Image(systemName: "desktopcomputer")
            .font(.system(size: size * 0.47, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(MR.p500, in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct MRStatusDot: View {
    let color: Color
    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
    }
}

struct MRBanner: View {
    enum Tone { case accent, error, info }
    let text: String
    var tone: Tone = .info
    var icon: String? = nil

    private var foreground: Color {
        switch tone {
        case .accent: MR.bannerText
        case .error: Color(nsColor: .systemRed)
        case .info: .secondary
        }
    }
    private var fill: Color {
        switch tone {
        case .accent: MR.bannerFill
        case .error: Color(nsColor: .systemRed).opacity(0.1)
        case .info: MR.groupFill
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon ?? (tone == .error ? "exclamationmark.circle.fill" : "info.circle"))
                .accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
        .foregroundStyle(foreground)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Controls

struct MRPrimaryButtonStyle: ButtonStyle {
    var compact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .semibold))
            .foregroundStyle(MR.p900)
            .frame(maxWidth: compact ? nil : .infinity)
            .frame(height: compact ? 24 : 32)
            .padding(.horizontal, compact ? 10 : 14)
            .background(configuration.isPressed ? MR.p600 : MR.p500,
                        in: RoundedRectangle(cornerRadius: compact ? 7 : 9, style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }
}

struct MRSecondaryButtonStyle: ButtonStyle {
    var destructive = false
    var compact = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .medium))
            .foregroundStyle(destructive ? Color.white : Color.primary)
            .frame(height: compact ? 24 : 32)
            .padding(.horizontal, compact ? 10 : 14)
            .background(destructive ? Color(nsColor: .systemRed) : MR.hairline,
                        in: RoundedRectangle(cornerRadius: compact ? 7 : 9, style: .continuous))
            .opacity(configuration.isPressed ? 0.75 : (isEnabled ? 1 : 0.4))
            .contentShape(Rectangle())
    }
}

/// Square icon button for in-row secondary actions.
struct MRIconButtonStyle: ButtonStyle {
    var size: CGFloat = 30
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .background(MR.hairline.opacity(configuration.isPressed ? 1.6 : 1),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// Small tinted tag that can also act as a button.
struct MRTagButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(MR.tagText)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(MR.tagFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Text field with a filled surface and an accent focus ring.
struct MRTextField: View {
    let placeholder: String
    @Binding var text: String
    var secure = false
    var monospacedDigits = false
    var alignment: TextAlignment = .leading
    var onSubmit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if secure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
            }
        }
        .textFieldStyle(.plain)
        .font(monospacedDigits ? .system(size: 13).monospacedDigit() : .system(size: 13))
        .multilineTextAlignment(alignment)
        .focused($focused)
        .onSubmit(onSubmit)
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(MR.fieldFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(focused ? MR.p500 : MR.hairline, lineWidth: focused ? 1.5 : 1)
        )
        .animation(.easeOut(duration: 0.12), value: focused)
    }
}

import AppKit
import SwiftUI

/// MacRemote design tokens and shared controls. Inset-grouped, macOS Control Center
/// style surfaces on top of native popover material; Primary 500 is the single brand accent.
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
    static let groupFill = dynamic(light: 0x000000, lightAlpha: 0.04, dark: 0xFFFFFF, darkAlpha: 0.065)
    static let cardBorder = dynamic(light: 0x000000, lightAlpha: 0.065, dark: 0xFFFFFF, darkAlpha: 0.085)
    static let rowHover = dynamic(light: 0x000000, lightAlpha: 0.035, dark: 0xFFFFFF, darkAlpha: 0.05)
    static let fieldFill = dynamic(light: 0xFFFFFF, lightAlpha: 0.92, dark: 0xFFFFFF, darkAlpha: 0.075)
    static let hairline = dynamic(light: 0x000000, lightAlpha: 0.08, dark: 0xFFFFFF, darkAlpha: 0.095)
    static let segmentTrack = dynamic(light: 0x000000, lightAlpha: 0.055, dark: 0xFFFFFF, darkAlpha: 0.075)
    static let segmentThumb = dynamic(light: 0xFFFFFF, lightAlpha: 0.98, dark: 0xFFFFFF, darkAlpha: 0.16)
    static let segmentThumbBorder = dynamic(light: 0x000000, lightAlpha: 0.055, dark: 0xFFFFFF, darkAlpha: 0.11)
    static let chipFill = dynamic(light: 0x000000, lightAlpha: 0.045, dark: 0xFFFFFF, darkAlpha: 0.075)
    static let tileFill = dynamic(light: 0xFFF4EA, dark: 0xEF9849, darkAlpha: 0.16)
    static let tileGlyph = dynamic(light: 0xD98535, dark: 0xF2A661)
    static let tagFill = dynamic(light: 0xFEE7D1, dark: 0xEF9849, darkAlpha: 0.18)
    static let tagText = dynamic(light: 0x8E541F, dark: 0xF7BC86)
    static let bannerFill = dynamic(light: 0xFFF4EA, dark: 0xEF9849, darkAlpha: 0.14)
    static let bannerText = dynamic(light: 0x8E541F, dark: 0xF7BC86)
    static let successFill = dynamic(light: 0x22C55E, lightAlpha: 0.13, dark: 0x4ADE80, darkAlpha: 0.16)
    static let successText = dynamic(light: 0x15803D, dark: 0x4ADE80)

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

/// Inset-grouped container with crisp edge definition. Rows are separated with `MRDivider()`.
struct MRGroup<Content: View>: View {
    var highlight: Color? = nil
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 0) { content }
            .background(MR.groupFill, in: shape)
            .clipShape(shape)
            .overlay {
                if let highlight {
                    shape.strokeBorder(highlight, lineWidth: 1.5)
                } else {
                    shape.strokeBorder(MR.cardBorder, lineWidth: 0.5)
                }
            }
    }
}

/// Section with a clean outside title (and optional trailing metadata) above an `MRGroup`.
struct MRSection<Content: View, Trailing: View>: View {
    let title: String
    var highlight: Color? = nil
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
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
    var inset: CGFloat = 12
    var body: some View {
        Rectangle().fill(MR.hairline).frame(height: 0.5).padding(.leading, inset)
    }
}

extension View {
    /// Standard group row metrics.
    func mrRow(vertical: CGFloat = 8) -> some View {
        frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, vertical)
    }
}

private struct MRRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? MR.rowHover : Color.clear)
            .contentShape(Rectangle())
    }
}

/// Tactile navigation row that pushes into a dedicated sub-page (Control Center style).
struct MRNavigationRow<Label: View>: View {
    let action: () -> Void
    @ViewBuilder var label: Label

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                label
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .mrRow()
        }
        .buttonStyle(MRRowButtonStyle())
    }
}

/// Top navigation bar for pushed sub-pages inside the popover.
struct MRSubpageHeader: View {
    let backTitle: String
    let title: String
    let onBack: () -> Void

    var body: some View {
        ZStack {
            HStack {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text(backTitle)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(MR.accentText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                Spacer()
            }

            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .allowsHitTesting(false)
        }
        .frame(height: 26)
    }
}

/// Bespoke pill-track segmented control with smooth sliding thumb.
struct MRSegmentedControl<Option: Identifiable & Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    var height: CGFloat = 28
    @Namespace private var thumbNamespace
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let trackShape = RoundedRectangle(cornerRadius: height * 0.3, style: .continuous)
        let thumbShape = RoundedRectangle(cornerRadius: max(6, height * 0.3 - 2), style: .continuous)

        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = (selection == option)
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        selection = option
                    }
                } label: {
                    Text(title(option))
                        .font(.system(size: height >= 30 ? 12.5 : 12,
                                      weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            if isSelected {
                                thumbShape
                                    .fill(MR.segmentThumb)
                                    .overlay(thumbShape.strokeBorder(MR.segmentThumbBorder, lineWidth: 0.5))
                                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.08),
                                            radius: 2, y: 1)
                                    .matchedGeometryEffect(id: "mr-segment-thumb", in: thumbNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .frame(height: height)
        .background(MR.segmentTrack, in: trackShape)
    }
}

/// Compact wrapping pill badges for technical specs (replaces plain small-text descriptions).
struct MRSpecChipRow: View {
    let items: [String]

    var body: some View {
        MRFlowLayout(horizontalSpacing: 5, verticalSpacing: 5) {
            ForEach(items, id: \.self) { item in
                Text(item)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(MR.chipFill, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MRFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 5
    var verticalSpacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += lineHeight + verticalSpacing
                lineHeight = 0
            }
            lineHeight = max(lineHeight, size.height)
            x += size.width + horizontalSpacing
            totalWidth = max(totalWidth, min(x - horizontalSpacing, maxWidth))
        }
        return CGSize(width: proposal.width ?? totalWidth, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + verticalSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            lineHeight = max(lineHeight, size.height)
            x += size.width + horizontalSpacing
        }
    }
}

/// Compact status pill badge.
struct MRStatusPill: View {
    enum Tone { case neutral, accent, success }
    let text: String
    var tone: Tone = .neutral

    private var foreground: Color {
        switch tone {
        case .neutral: .secondary
        case .accent: MR.tagText
        case .success: MR.successText
        }
    }

    private var fill: Color {
        switch tone {
        case .neutral: MR.chipFill
        case .accent: MR.tagFill
        case .success: MR.successFill
        }
    }

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(fill, in: Capsule())
    }
}

/// Subtle hover tooltip trigger for secondary technical explanations.
struct MRHelpTip: View {
    let text: String
    var body: some View {
        Image(systemName: "info.circle")
            .font(.system(size: 11.5))
            .foregroundStyle(.tertiary)
            .help(text)
            .accessibilityLabel(text)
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

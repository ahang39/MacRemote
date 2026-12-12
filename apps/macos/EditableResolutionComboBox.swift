import SwiftUI

struct ResolutionInputRow: View {
    @Binding var widthText: String
    @Binding var heightText: String
    let presets: [DisplaySize]
    let onSelectPreset: (DisplaySize) -> Void
    let onSubmit: () -> Void

    private enum Field { case width, height }
    @FocusState private var focus: Field?

    private var currentSize: DisplaySize? {
        DisplaySize(widthText: widthText, heightText: heightText)
    }

    private func field(_ placeholder: String, _ text: Binding<String>, _ which: Field) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 13).monospacedDigit())
            .multilineTextAlignment(.center)
            .frame(width: 42)
            .focused($focus, equals: which)
            .onSubmit(onSubmit)
    }

    var body: some View {
        HStack(spacing: 2) {
            field(L10n.tr("resolution.width.placeholder", default: "Width"), $widthText, .width)
                .accessibilityLabel(L10n.tr("resolution.width.a11y", default: "RDP output width"))

            Text("×")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            field(L10n.tr("resolution.height.placeholder", default: "Height"), $heightText, .height)
                .accessibilityLabel(L10n.tr("resolution.height.a11y", default: "RDP output height"))

            Menu {
                ForEach(presets, id: \.self) { size in
                    Button {
                        onSelectPreset(size)
                    } label: {
                        if currentSize == size {
                            Label(size.label, systemImage: "checkmark")
                        } else {
                            Text(size.label)
                        }
                    }
                }
            } label: {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L10n.tr("resolution.presets.help", default: "Choose a preset resolution"))
            .accessibilityLabel(L10n.tr("resolution.presets.a11y", default: "Resolution presets"))
        }
        .padding(.leading, 6)
        .padding(.trailing, 2)
        .frame(height: 28)
        .background(MR.fieldFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(focus != nil ? MR.p500 : MR.hairline, lineWidth: focus != nil ? 1.5 : 1)
        )
        .animation(.easeOut(duration: 0.12), value: focus)
    }
}

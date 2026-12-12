import SwiftUI

struct ResolutionInputRow: View {
    @Binding var widthText: String
    @Binding var heightText: String
    let presets: [DisplaySize]
    let onSelectPreset: (DisplaySize) -> Void
    let onSubmit: () -> Void

    private var currentSize: DisplaySize? {
        DisplaySize(widthText: widthText, heightText: heightText)
    }

    var body: some View {
        HStack(spacing: 4) {
            TextField(L10n.tr("resolution.width.placeholder", default: "Width"), text: $widthText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13).monospacedDigit())
                .multilineTextAlignment(.trailing)
                .frame(width: 56)
                .onSubmit(onSubmit)
                .accessibilityLabel(L10n.tr("resolution.width.a11y", default: "RDP output width"))

            Text("×")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize()
                .accessibilityHidden(true)

            TextField(L10n.tr("resolution.height.placeholder", default: "Height"), text: $heightText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13).monospacedDigit())
                .multilineTextAlignment(.trailing)
                .frame(width: 56)
                .onSubmit(onSubmit)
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
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 20, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L10n.tr("resolution.presets.help", default: "Choose a preset resolution"))
            .accessibilityLabel(L10n.tr("resolution.presets.a11y", default: "Resolution presets"))
        }
    }
}

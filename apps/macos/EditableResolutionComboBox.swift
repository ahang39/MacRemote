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
            TextField("Width", text: $widthText)
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospacedDigit())
                .multilineTextAlignment(.trailing)
                .frame(width: 56)
                .onSubmit(onSubmit)
                .accessibilityLabel("RDP output width")

            Text("×")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize()
                .accessibilityHidden(true)

            TextField("Height", text: $heightText)
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospacedDigit())
                .multilineTextAlignment(.trailing)
                .frame(width: 56)
                .onSubmit(onSubmit)
                .accessibilityLabel("RDP output height")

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
                    .font(.caption.weight(.semibold))
                    .frame(width: 20, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Choose a preset resolution")
            .accessibilityLabel("Resolution presets")
        }
    }
}

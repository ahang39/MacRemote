import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

enum PopoverTab: String, CaseIterable, Identifiable {
    case share
    case connect

    var id: Self { self }

    var title: String {
        switch self {
        case .share: "Share this Mac"
        case .connect: "Connect"
        }
    }
}

struct MacRemoteMenu: View {
    @ObservedObject private var controller = MacRemoteController.shared
    @ObservedObject private var display = DisplayOutputSettings.shared
    @ObservedObject private var remote = RemoteClientSettings.shared
    @ObservedObject private var clientUI = ClientConnectViewModel.shared

    private let accent = Color(red: 0.831, green: 0.529, blue: 0.322)

    private var draftOutput: String { display.draftOutputText }
    private var draftScaleStep: Int { display.draftScaleStep }
    private var draftBase: DisplaySize? { display.draftOutputSize }
    private var previewScaleOutput: String {
        draftBase?.label ?? display.chosenOutput?.label ?? display.outputText
    }
    private var draftMatch: DisplayScaleResolution? {
        display.resolvedScale(output: previewScaleOutput, step: draftScaleStep)
    }
    private var draftMode: DisplaySize? { draftMatch?.selected }
    private var displayAction: DisplayChoiceAction {
        guard let base = draftBase else { return .invalid }
        return display.action(for: base.label, step: draftScaleStep)
    }

    private var activeBandwidthMode: BandwidthMode {
        remote.selection?.bandwidthMode ?? controller.defaultBandwidthMode
    }

    private var displayActionLabel: String {
        if display.isActivating { return "Creating HiDPI mode…" }
        switch displayAction {
        case .install: return "Create \(draftMode?.label ?? "selected") HiDPI…"
        case .restartRequired: return "Restart Mac to load HiDPI"
        case .unsupported: return "HiDPI unavailable"
        case .protectedDisplay: return "Use an existing display mode"
        case .applied: return "Applied"
        case .apply, .invalid: return "Apply"
        }
    }

    private var canConfirmDisplayAction: Bool {
        guard !display.isActivating else { return false }
        switch displayAction {
        case .apply, .install, .invalid:
            return display.hasPendingDraft
        case .applied, .restartRequired, .unsupported, .protectedDisplay:
            return false
        }
    }

    private func performDisplayAction() {
        switch displayAction {
        case .install:
            display.requestMissingModeInstallation(output: draftOutput, step: draftScaleStep)
        case .apply, .invalid:
            _ = display.commit(widthText: display.draftWidthText,
                               heightText: display.draftHeightText,
                               step: draftScaleStep,
                               serverRunning: controller.isRunning)
        case .applied, .restartRequired, .unsupported, .protectedDisplay:
            break
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accent.opacity(0.16))
                    .frame(width: 32, height: 32)
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accent)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("MacRemote")
                    .font(.system(.headline, design: .rounded))
                Text("\(controller.statusText) · \(controller.account)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Toggle("RDP server", isOn: Binding(
                get: { controller.wantsServer },
                set: { enabled in
                    if enabled { controller.start() } else { controller.stop() }
                }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .tint(accent)
            .accessibilityLabel("RDP server")
            .accessibilityValue(controller.isRunning ? "Running" : "Stopped")
        }
    }

    @ViewBuilder private var permissionBanner: some View {
        if controller.screenCaptureGranted == false {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
                Text("Screen Recording permission required")
                    .font(.caption)
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                Button("Enable") { controller.requestScreenCapturePermission() }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private var telemetrySummary: String? {
        guard remote.selection != nil else { return nil }
        guard let session = remote.session else { return "Connecting…" }
        if session.codec == nil {
            return "Waiting for frame…"
        }
        if session.totalBytesPerSec == 0 && session.fps == 0 {
            return "Idle · 0 KB/s"
        }
        var parts = [session.formattedRate, "\(session.fps) fps"]
        if let rtt = session.ackRttMs {
            parts.append("\(rtt) ms")
        }
        return parts.joined(separator: " · ")
    }

    private var sessionCard: some View {
        let selection = remote.selection
        let session = remote.session
        let connected = selection != nil
        let volume = selection?.audio.volume ?? 100
        let muted = selection?.audio.muted ?? false
        let mode = activeBandwidthMode

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(connected ? Color.green :
                          (controller.isRunning ? accent.opacity(0.7) : Color.secondary.opacity(0.4)))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(connected ? "Connected" :
                     (controller.isRunning ? "Waiting for client" : "Server stopped"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(connected ? .primary : .secondary)
                Spacer(minLength: 6)
                if let telemetry = telemetrySummary {
                    Text(telemetry)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("Server outbound payload (video + audio), sent FPS, and RDPGFX frame-ACK RTT.")
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Picker("Bandwidth mode", selection: Binding(
                    get: { mode },
                    set: { next in
                        if let selection {
                            remote.update(.bandwidth(next), for: selection.key,
                                          serverPID: controller.servingProcessID,
                                          defaultMode: controller.defaultBandwidthMode)
                        } else {
                            controller.defaultBandwidthMode = next
                        }
                    }
                )) {
                    ForEach(BandwidthMode.allCases) { option in
                        Text(option.shortLabel).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Bandwidth mode")

                if let session, session.isLegacyColorDepth {
                    Text("16-bit client · Reconnect with 32-bit color for H.264.")
                        .font(.caption2)
                        .foregroundStyle(accent)
                } else {
                    Text("\(mode.summary) · \(connected ? "This device" : "Default for new devices")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Divider()

            HStack(spacing: 8) {
                Button {
                    remote.update(.toggleMute, for: selection?.key,
                                  serverPID: controller.servingProcessID,
                                  defaultMode: controller.defaultBandwidthMode)
                } label: {
                    Image(systemName: muted ? "speaker.slash.fill" :
                            volume == 0 ? "speaker.fill" : "speaker.wave.2.fill")
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(connected ? accent : .secondary)
                .accessibilityLabel(muted ? "Unmute remote audio" : "Mute remote audio")

                Slider(
                    value: Binding(
                        get: { Double(volume) },
                        set: {
                            let percent = Int($0.rounded())
                            guard percent != volume else { return }
                            remote.update(.volume(percent), for: selection?.key,
                                          serverPID: controller.servingProcessID,
                                          defaultMode: controller.defaultBandwidthMode)
                        }
                    ),
                    in: 0...100
                )
                .tint(accent)
                .accessibilityLabel("Remote volume")
                .accessibilityValue(muted ? "\(volume) percent, muted" : "\(volume) percent")

                Text("\(volume)%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 32, alignment: .trailing)
            }
            .disabled(!connected)
            .opacity(connected ? 1 : 0.55)
            .id(selection?.key)
        }
        .padding(11)
        .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private var displayCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Display")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if let actual = display.actualMode {
                    Text("Mac \(actual.label)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(spacing: 8) {
                Label("Output", systemImage: "display")
                Spacer(minLength: 4)
                ResolutionInputRow(
                    widthText: $display.draftWidthText,
                    heightText: $display.draftHeightText,
                    presets: display.offeredResolutions,
                    onSelectPreset: { display.setDraftOutput($0) },
                    onSubmit: {
                        if canConfirmDisplayAction { performDisplayAction() }
                    }
                )
            }
            .font(.callout)

            HStack(spacing: 8) {
                Label("UI scale", systemImage: "textformat.size")
                Spacer(minLength: 4)
                Picker("Mac UI scale", selection: $display.draftScaleStep) {
                    ForEach(DisplayScalePlan.percentages.indices, id: \.self) { step in
                        let choice = display.resolvedScale(output: previewScaleOutput, step: step)
                        Text("\(DisplayScalePlan.percentages[step])% · \(choice?.selected.label ?? "—")")
                            .tag(step)
                            .disabled(choice == nil)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 164)
                .accessibilityLabel("Mac interface scale")
                .help("Non-linear scale levels. Existing close-enough HiDPI modes are preferred.")
            }
            .font(.callout)

            if let matched = draftMatch, matched.isReused {
                Text("Reusing \(matched.selected.label) HiDPI (\(String(format: "%.1f", matched.actualPercent))%)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            displayActionView
        }
        .padding(11)
        .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private var displayActionIcon: String {
        switch displayAction {
        case .install: return "plus.circle"
        case .restartRequired: return "arrow.clockwise.circle"
        case .unsupported: return "exclamationmark.triangle"
        case .protectedDisplay: return "lock.shield"
        case .apply, .applied, .invalid: return "checkmark.circle"
        }
    }

    @ViewBuilder private var displayActionView: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: performDisplayAction) {
                Label(displayActionLabel, systemImage: displayActionIcon)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(accent)
            .controlSize(.regular)
            .disabled(!canConfirmDisplayAction)

            switch displayAction {
            case .restartRequired:
                Text("HiDPI \(draftMode?.label ?? "mode") created · restart Mac to load, then apply.")
                    .font(.caption2)
                    .foregroundStyle(accent)
            case .unsupported:
                Text("macOS did not load \(draftMode?.label ?? "this") HiDPI mode. Choose another scale.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .protectedDisplay:
                Text("Custom HiDPI modes are disabled on built-in and virtual displays to protect native display settings. Choose an available scale.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .install:
                Text("Requires one-time administrator authorization.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .apply, .applied, .invalid:
                EmptyView()
            }
        }
    }

    private var serverDisclosure: some View {
        DisclosureGroup(isExpanded: $remote.serverDetailsExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Listen port", systemImage: "network")
                    Spacer()
                    TextField("Port", text: $controller.port)
                        .frame(width: 70)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("RDP listen port")
                        .accessibilityHint("Stop the server before changing the TCP port")
                        .disabled(controller.wantsServer)
                }
                HStack {
                    Label("Authentication", systemImage: "lock")
                    Spacer()
                    Text("TLS + Mac password")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Label("Screen recording", systemImage: "record.circle")
                    Spacer()
                    Text(controller.screenCaptureGranted.map { $0 ? "Granted" : "Needed" }
                         ?? "Unavailable")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .padding(.top, 6)
        } label: {
            HStack {
                Text("Server settings")
                    .font(.caption.weight(.medium))
                Spacer()
                Text("TCP \(controller.port) · TLS + PAM")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var tabPicker: some View {
        Picker("Mode", selection: $clientUI.selectedTab) {
            ForEach(PopoverTab.allCases) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("MacRemote section")
    }

    private var quickConnectCard: some View {
        DisclosureGroup(isExpanded: $clientUI.quickConnectExpanded) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    TextField("Host or IP[:port]", text: $clientUI.address)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout)
                        .onSubmit { clientUI.connectQuick() }

                    Button {
                        clientUI.pickRDPFile()
                    } label: {
                        Image(systemName: "doc.badge.plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .help("Import host and username from a .rdp file")

                    Button("Connect") {
                        clientUI.connectQuick()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .controlSize(.regular)
                    .disabled(clientUI.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || clientUI.isLaunching)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Picker("Client bandwidth mode", selection: $clientUI.bandwidthMode) {
                        ForEach(BandwidthMode.allCases) { option in
                            Text(option.shortLabel).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel("Client bandwidth mode")

                    Text(clientUI.bandwidthMode.clientSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                DisclosureGroup(isExpanded: $clientUI.credentialsExpanded) {
                    VStack(alignment: .leading, spacing: 7) {
                        Picker("Account type", selection: $clientUI.accountType) {
                            ForEach(ClientAccountType.allCases) { type in
                                Text(type.shortLabel).tag(type)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityLabel("Account type")

                        if clientUI.accountType == .domain {
                            HStack(spacing: 6) {
                                TextField("Domain (e.g. CORP)", text: $clientUI.domain)
                                    .textFieldStyle(.roundedBorder)
                                TextField(clientUI.accountType.usernamePlaceholder, text: $clientUI.username)
                                    .textFieldStyle(.roundedBorder)
                            }
                        } else {
                            TextField(clientUI.accountType.usernamePlaceholder, text: $clientUI.username)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: clientUI.username) { _, value in
                                    if clientUI.accountType == .local && value.contains("@") {
                                        clientUI.accountType = .microsoft
                                    }
                                }
                        }

                        SecureField(clientUI.accountType.passwordPlaceholder, text: $clientUI.password)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { clientUI.connectQuick() }

                        Text(clientUI.accountType.helperHint)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 6) {
                            TextField("Nickname (optional)", text: $clientUI.profileName)
                                .textFieldStyle(.roundedBorder)
                            Toggle("Save", isOn: $clientUI.saveProfile)
                                .toggleStyle(.checkbox)
                                .controlSize(.small)
                        }
                    }
                    .font(.callout)
                    .padding(.top, 4)
                } label: {
                    HStack {
                        Text("Credentials")
                            .font(.caption.weight(.medium))
                        Spacer()
                        if let rdpPath = clientUI.rdpFilePath {
                            Text(URL(fileURLWithPath: rdpPath).lastPathComponent)
                                .font(.caption2)
                                .foregroundStyle(accent)
                                .lineLimit(1)
                        } else if !clientUI.username.isEmpty {
                            Text(clientUI.username)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus.circle.fill")
                    .font(.caption)
                    .foregroundStyle(accent)
                Text("New connection")
                    .font(.caption.weight(.medium))
                Spacer()
                if !clientUI.quickConnectExpanded {
                    Text("Host or drop .rdp")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(11)
        .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(clientUI.isDropTargeted ? accent : .primary.opacity(0.06),
                              lineWidth: clientUI.isDropTargeted ? 1.5 : 0.5)
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $clientUI.isDropTargeted) { providers in
            clientUI.handleDrop(providers: providers)
        }
    }

    @ViewBuilder private var savedDevicesCard: some View {
        if !clientUI.profiles.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Text("Saved computers")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                ForEach(clientUI.profiles) { profile in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(profile.displayTitle)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            Text(profile.username.isEmpty
                                 ? profile.endpointLabel
                                 : "\(profile.endpointLabel) · \(profile.username)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        Button {
                            clientUI.toggleProfileMode(profile)
                        } label: {
                            Text(profile.bandwidthMode.compactLabel)
                                .font(.caption2.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("Toggle between High Bandwidth and Low Bandwidth for this computer")

                        Button {
                            clientUI.connectSaved(profile)
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.caption)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(accent)
                        .controlSize(.small)
                        .accessibilityLabel("Connect to \(profile.displayTitle)")
                    }
                    .contextMenu {
                        Button("Connect") { clientUI.connectSaved(profile) }
                        Button("Edit in Quick Connect") { clientUI.loadIntoQuickConnect(profile) }
                        Divider()
                        Button(profile.bandwidthMode == .high ? "Switch to Low Bandwidth" : "Switch to High Bandwidth") {
                            clientUI.toggleProfileMode(profile)
                        }
                        Divider()
                        Button("Delete", role: .destructive) { clientUI.deleteProfile(profile) }
                    }
                }
            }
            .padding(11)
            .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
            )
        }
    }

    private var webHandlerRow: some View {
        let takenOver = clientUI.handlerSnapshot.isFullyTakenOver
        let canRestore = clientUI.handlerSnapshot.windowsAppURL != nil

        return HStack(spacing: 8) {
            Image(systemName: "link.circle.fill")
                .font(.callout)
                .foregroundStyle(takenOver ? accent : .secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text("Default RDP app")
                    .font(.caption.weight(.medium))
                Text(clientUI.handlerSnapshot.summaryLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Toggle("Default RDP app", isOn: Binding(
                get: { takenOver },
                set: { enabled in
                    if enabled {
                        clientUI.takeOverDefaultHandlers()
                    } else if canRestore {
                        clientUI.restoreWindowsAppHandler()
                    }
                }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(.small)
            .tint(accent)
            .disabled(clientUI.isUpdatingHandler || (takenOver && !canRestore))
            .help(takenOver
                  ? (canRestore
                     ? "Turn off to restore Windows App for .rdp files and rdp:// links."
                     : "MacRemote is the default app for .rdp files and rdp:// links.")
                  : "Turn on to open .rdp files and rdp:// links with MacRemote.")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerBar
            tabPicker

            if clientUI.selectedTab == .connect {
                savedDevicesCard
                quickConnectCard
                webHandlerRow
                if let error = clientUI.errorText {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                permissionBanner
                sessionCard
                displayCard
                serverDisclosure

                if let error = remote.errorText {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if let detail = display.message {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = controller.errorText {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }

            Divider()

            HStack {
                Button("Refresh") {
                    controller.refresh()
                    display.refreshDisplayState()
                    clientUI.reloadProfiles()
                }
                Spacer()
                Button("Quit") {
                    controller.stop()
                    NSApplication.shared.terminate(nil)
                }
            }
            .font(.caption)
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .frame(width: 332)
        .padding(14)
        .onAppear {
            display.reloadSelection()
            clientUI.reloadProfiles()
        }
        .onChange(of: display.draftWidthText) { _, _ in display.message = nil }
        .onChange(of: display.draftHeightText) { _, _ in display.message = nil }
        .onChange(of: display.draftScaleStep) { _, _ in display.message = nil }
        .task {
            while !Task.isCancelled {
                remote.refresh(serverPID: controller.servingProcessID,
                               defaultMode: controller.defaultBandwidthMode)
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
        .onChange(of: controller.servingProcessID) { _, pid in
            remote.refresh(serverPID: pid, defaultMode: controller.defaultBandwidthMode)
        }
    }
}

@MainActor
private final class ClientConnectViewModel: ObservableObject {
    static let shared = ClientConnectViewModel()

    @Published var selectedTab: PopoverTab = .share
    @Published var address = ""
    @Published var accountType: ClientAccountType = .microsoft
    @Published var domain = ""
    @Published var username = ""
    @Published var password = ""
    @Published var profileName = ""
    @Published var bandwidthMode: BandwidthMode = .high
    @Published var saveProfile = true
    @Published var quickConnectExpanded = false
    @Published var credentialsExpanded = true
    @Published var rdpFilePath: String?
    @Published var isDropTargeted = false
    @Published var isLaunching = false
    @Published var isUpdatingHandler = false
    @Published var errorText: String?
    @Published private(set) var profiles: [ClientConnectionProfile] = []
    @Published private(set) var handlerSnapshot: DefaultHandlerSnapshot = DefaultHandlerService.inspect()

    private let store = ClientProfileStore()

    private init() {
        let loaded = store.loadProfiles()
        profiles = loaded
        quickConnectExpanded = loaded.isEmpty
    }

    func reloadProfiles() {
        let loaded = store.loadProfiles()
        profiles = loaded
        if loaded.isEmpty {
            quickConnectExpanded = true
        }
        handlerSnapshot = DefaultHandlerService.inspect()
    }

    func takeOverDefaultHandlers() {
        isUpdatingHandler = true
        errorText = nil
        DefaultHandlerService.takeOverDefaults { [weak self] error in
            Task { @MainActor in
                self?.isUpdatingHandler = false
                if let error {
                    self?.errorText = "Could not set default handler: \(error.localizedDescription)"
                }
                self?.handlerSnapshot = DefaultHandlerService.inspect()
            }
        }
    }

    func restoreWindowsAppHandler() {
        isUpdatingHandler = true
        errorText = nil
        DefaultHandlerService.restoreWindowsApp { [weak self] error in
            Task { @MainActor in
                self?.isUpdatingHandler = false
                if let error {
                    self?.errorText = "Could not restore Windows App: \(error.localizedDescription)"
                }
                self?.handlerSnapshot = DefaultHandlerService.inspect()
            }
        }
    }

    func pickRDPFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "rdp") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            importRDPFile(at: url)
        }
    }

    func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { [weak self] item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else {
                url = item as? URL
            }
            guard let url, url.pathExtension.lowercased() == "rdp" else { return }
            Task { @MainActor in
                self?.importRDPFile(at: url)
            }
        }
        return true
    }

    func importRDPFile(at url: URL) {
        guard let preview = ClientEndpointParser.previewRDPFile(at: url) else {
            errorText = "Could not read a valid host address from \(url.lastPathComponent)."
            return
        }
        address = preview.port == 3389 ? preview.host : "\(preview.host):\(preview.port)"
        domain = preview.domain
        username = preview.username
        accountType = ClientAccountType.infer(domain: preview.domain, username: preview.username)
        rdpFilePath = url.path
        quickConnectExpanded = true
        credentialsExpanded = true
        errorText = nil
    }

    func connectQuick() {
        errorText = nil
        guard let parsed = ClientEndpointParser.parseAddress(address) else {
            errorText = "Enter a valid host or IP[:port]."
            return
        }
        let identity = accountType.resolve(domain: domain, username: username)
        let existing = profiles.first(where: {
            $0.host.caseInsensitiveCompare(parsed.host) == .orderedSame &&
            $0.port == parsed.port &&
            $0.username.caseInsensitiveCompare(identity.user) == .orderedSame
        })
        let profile = ClientConnectionProfile(
            id: existing?.id ?? UUID(),
            name: profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (existing?.name ?? "")
                : profileName.trimmingCharacters(in: .whitespacesAndNewlines),
            host: parsed.host,
            port: parsed.port,
            domain: identity.domain,
            username: identity.user,
            bandwidthMode: bandwidthMode,
            trustedCertFingerprint: existing?.trustedCertFingerprint,
            rdpFilePath: rdpFilePath,
            lastUsedAt: Date()
        )
        if saveProfile {
            do {
                profiles = try store.upsert(profile)
                if !password.isEmpty {
                    store.savePassword(password, for: profile.id)
                }
                quickConnectExpanded = false
            } catch {
                errorText = "Could not save computer: \(error.localizedDescription)"
            }
        }
        let effectivePassword = password.isEmpty
            ? (store.loadPassword(for: profile.id) ?? "")
            : password
        launch(ClientLaunchPayload(profile: profile, password: effectivePassword))
    }

    func connectSaved(_ profile: ClientConnectionProfile) {
        errorText = nil
        var updated = profile
        updated.lastUsedAt = Date()
        if let refreshed = try? store.upsert(updated) {
            profiles = refreshed
        }
        let storedPassword = store.loadPassword(for: profile.id) ?? ""
        launch(ClientLaunchPayload(profile: updated, password: storedPassword))
    }

    func loadIntoQuickConnect(_ profile: ClientConnectionProfile) {
        address = profile.endpointLabel
        domain = profile.domain
        username = profile.username
        accountType = ClientAccountType.infer(domain: profile.domain, username: profile.username)
        profileName = profile.name
        bandwidthMode = profile.bandwidthMode
        rdpFilePath = profile.rdpFilePath
        password = store.loadPassword(for: profile.id) ?? ""
        quickConnectExpanded = true
        credentialsExpanded = true
        errorText = nil
    }

    func toggleProfileMode(_ profile: ClientConnectionProfile) {
        let next: BandwidthMode = profile.bandwidthMode == .high ? .low : .high
        do {
            try store.updateBandwidthMode(next, for: profile.id)
            profiles = store.loadProfiles()
        } catch {
            errorText = "Could not update mode: \(error.localizedDescription)"
        }
    }

    func deleteProfile(_ profile: ClientConnectionProfile) {
        do {
            profiles = try store.delete(id: profile.id)
        } catch {
            errorText = "Could not delete computer: \(error.localizedDescription)"
        }
    }

    private func launch(_ payload: ClientLaunchPayload) {
        isLaunching = true
        ClientAppLauncher.launch(payload: payload, store: store) { [weak self] error in
            Task { @MainActor in
                self?.isLaunching = false
                if let error {
                    self?.errorText = error.localizedDescription
                }
            }
        }
    }
}

@MainActor
private final class RemoteClientSettings: ObservableObject {
    static let shared = RemoteClientSettings()
    @Published var serverDetailsExpanded = false
    @Published private(set) var selection: ClientDevicePreferences.ActiveClient?
    @Published private(set) var session: ClientDevicePreferences.SessionStatus?
    @Published private(set) var errorText: String?
    private let preferences = ClientDevicePreferences(directory: DisplayConfigurationStore().directory)

    func refresh(serverPID: Int32?, defaultMode: BandwidthMode) {
        let current = preferences.activeClient(serverPID: serverPID, defaultMode: defaultMode)
        if current?.key != selection?.key { errorText = nil }
        if current != selection { selection = current }
        let next = preferences.sessionStatus(serverPID: serverPID)
        if session != next { session = next }
    }

    @discardableResult
    func update(_ change: ClientDevicePreferences.Change, for key: String?,
                serverPID: Int32?, defaultMode: BandwidthMode) -> Bool {
        guard let key, let pid = serverPID else {
            refresh(serverPID: serverPID, defaultMode: defaultMode)
            return false
        }
        do {
            if let updated = try preferences.update(change, for: key, serverPID: pid,
                                                    defaultMode: defaultMode) {
                selection = updated
                errorText = nil
                return true
            } else {
                refresh(serverPID: serverPID, defaultMode: defaultMode)
                return false
            }
        } catch {
            errorText = "Could not save remote setting: \(error.localizedDescription)"
            refresh(serverPID: serverPID, defaultMode: defaultMode)
            return false
        }
    }
}

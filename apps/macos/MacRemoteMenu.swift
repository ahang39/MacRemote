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
        case .share: L10n.tr("tab.share", default: "Share this Mac")
        case .connect: L10n.tr("tab.connect", default: "Connect")
        }
    }
}

struct MacRemoteMenu: View {
    @ObservedObject private var controller = MacRemoteController.shared
    @ObservedObject private var display = DisplayOutputSettings.shared
    @ObservedObject private var remote = RemoteClientSettings.shared
    @ObservedObject private var clientUI = ClientConnectViewModel.shared

    private let accent = Color(red: 0.98, green: 0.50, blue: 0.20)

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
        if display.isActivating { return L10n.tr("display.action.creating", default: "Creating HiDPI mode…") }
        switch displayAction {
        case .install:
            let modeLabel = draftMode?.label ?? L10n.tr("display.action.selectedFallback", default: "selected")
            return L10n.tr("display.action.create", default: "Create %@ HiDPI…", modeLabel)
        case .restartRequired: return L10n.tr("display.action.restartRequired", default: "Restart Mac to load HiDPI")
        case .unsupported: return L10n.tr("display.action.unavailable", default: "HiDPI unavailable")
        case .protectedDisplay: return L10n.tr("display.action.protected", default: "Use an existing display mode")
        case .applied: return L10n.tr("display.action.applied", default: "Applied")
        case .apply, .invalid: return L10n.tr("display.action.apply", default: "Apply")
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
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(LinearGradient(colors: [accent, accent.opacity(0.72)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 36, height: 36)
                    .shadow(color: accent.opacity(0.35), radius: 6, y: 2)
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text("MacRemote")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                HStack(spacing: 5) {
                    Circle()
                        .fill(controller.isRunning ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6, height: 6)
                        .shadow(color: controller.isRunning ? .green.opacity(0.6) : .clear, radius: 3)
                        .accessibilityHidden(true)
                    Text("\(controller.statusText) · \(controller.account)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Toggle(L10n.tr("header.rdpServer", default: "RDP server"), isOn: Binding(
                get: { controller.wantsServer },
                set: { enabled in
                    if enabled { controller.start() } else { controller.stop() }
                }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .tint(accent)
            .accessibilityLabel(L10n.tr("header.rdpServer", default: "RDP server"))
            .accessibilityValue(controller.isRunning
                                ? L10n.tr("header.running", default: "Running")
                                : L10n.tr("header.stopped", default: "Stopped"))
        }
    }

    @ViewBuilder private var permissionBanner: some View {
        if controller.screenCaptureGranted == false {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
                Text(L10n.tr("permission.banner.title", default: "Screen Recording permission required"))
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                Button(L10n.tr("permission.banner.enable", default: "Enable")) { controller.requestScreenCapturePermission() }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .controlSize(.small)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(accent.opacity(0.3), lineWidth: 0.5))
        }
    }

    private var telemetrySummary: String? {
        guard remote.selection != nil else { return nil }
        guard let session = remote.session else { return L10n.tr("telemetry.connecting", default: "Connecting…") }
        if session.codec == nil {
            return L10n.tr("telemetry.waitingFrame", default: "Waiting for frame…")
        }
        if session.totalBytesPerSec == 0 && session.fps == 0 {
            return L10n.tr("telemetry.idle", default: "Idle · 0 KB/s")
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
                    .shadow(color: connected ? .green.opacity(0.6) : .clear, radius: 3)
                    .accessibilityHidden(true)
                Text(connected
                     ? L10n.tr("session.connected", default: "Connected")
                     : (controller.isRunning
                        ? L10n.tr("session.waitingClient", default: "Waiting for client")
                        : L10n.tr("session.serverStopped", default: "Server stopped")))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(connected ? .primary : .secondary)
                Spacer(minLength: 6)
                if let telemetry = telemetrySummary {
                    Text(telemetry)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(L10n.tr("telemetry.help", default: "Server outbound payload (video + audio), sent FPS, and RDPGFX frame-ACK RTT."))
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Picker(L10n.tr("session.bandwidthMode", default: "Bandwidth mode"), selection: Binding(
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
                .accessibilityLabel(L10n.tr("session.bandwidthMode", default: "Bandwidth mode"))

                if let session, session.isLegacyColorDepth {
                    Text(L10n.tr("session.legacyColorDepth", default: "16-bit client · Reconnect with 32-bit color for H.264."))
                        .font(.system(size: 11))
                        .foregroundStyle(accent)
                } else {
                    let scope = connected
                        ? L10n.tr("session.scope.thisDevice", default: "This device")
                        : L10n.tr("session.scope.defaultNew", default: "Default for new devices")
                    Text("\(mode.summary) · \(scope)")
                        .font(.system(size: 11))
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
                .accessibilityLabel(muted
                                    ? L10n.tr("session.audio.unmute", default: "Unmute remote audio")
                                    : L10n.tr("session.audio.mute", default: "Mute remote audio"))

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
                .accessibilityLabel(L10n.tr("session.audio.volume", default: "Remote volume"))
                .accessibilityValue(muted
                                    ? L10n.tr("session.audio.volumeMuted", default: "%d percent, muted", volume)
                                    : L10n.tr("session.audio.volumePercent", default: "%d percent", volume))

                Text("\(volume)%")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 32, alignment: .trailing)
            }
            .disabled(!connected)
            .opacity(connected ? 1 : 0.55)
            .id(selection?.key)
        }
        .modernCard()
    }

    private var displayCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                SectionTitle(L10n.tr("display.sectionTitle", default: "Display"), systemImage: "display.2")
                Spacer()
                if let actual = display.actualMode {
                    Text(L10n.tr("display.macCurrent", default: "Mac %@", actual.label))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(spacing: 8) {
                Label(L10n.tr("display.output", default: "Output"), systemImage: "display")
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
            .font(.system(size: 13))

            HStack(spacing: 8) {
                Label(L10n.tr("display.uiScale", default: "UI scale"), systemImage: "textformat.size")
                Spacer(minLength: 4)
                Picker(L10n.tr("display.macUIScale", default: "Mac UI scale"), selection: $display.draftScaleStep) {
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
                .accessibilityLabel(L10n.tr("display.macInterfaceScale", default: "Mac interface scale"))
                .help(L10n.tr("display.scaleHelp", default: "Non-linear scale levels. Existing close-enough HiDPI modes are preferred."))
            }
            .font(.system(size: 13))

            if let matched = draftMatch, matched.isReused {
                Text(L10n.tr("display.reusingHiDPI", default: "Reusing %@ HiDPI (%.1f%%)", matched.selected.label, matched.actualPercent))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            displayActionView
        }
        .modernCard()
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
            .controlSize(.large)
            .disabled(!canConfirmDisplayAction)

            switch displayAction {
            case .restartRequired:
                let modeLabel = draftMode?.label ?? L10n.tr("display.hint.modeFallback", default: "mode")
                Text(L10n.tr("display.hint.restartRequired", default: "HiDPI %@ created · restart Mac to load, then apply.", modeLabel))
                    .font(.system(size: 11))
                    .foregroundStyle(accent)
            case .unsupported:
                let modeLabel = draftMode?.label ?? L10n.tr("display.hint.thisFallback", default: "this")
                Text(L10n.tr("display.hint.unsupported", default: "macOS did not load %@ HiDPI mode. Choose another scale.", modeLabel))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            case .protectedDisplay:
                Text(L10n.tr("display.hint.protected", default: "Custom HiDPI modes are disabled on built-in and virtual displays to protect native display settings. Choose an available scale."))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            case .install:
                Text(L10n.tr("display.hint.installAdmin", default: "Requires one-time administrator authorization."))
                    .font(.system(size: 11))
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
                    Label(L10n.tr("server.listenPort", default: "Listen port"), systemImage: "network")
                    Spacer()
                    TextField(L10n.tr("server.portPlaceholder", default: "Port"), text: $controller.port)
                        .frame(width: 70)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(L10n.tr("server.portA11y", default: "RDP listen port"))
                        .accessibilityHint(L10n.tr("server.portHint", default: "Stop the server before changing the TCP port"))
                        .disabled(controller.wantsServer)
                }
                HStack {
                    Label(L10n.tr("server.authentication", default: "Authentication"), systemImage: "lock")
                    Spacer()
                    Text(L10n.tr("server.authValue", default: "TLS + Mac password"))
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Label(L10n.tr("server.screenRecording", default: "Screen recording"), systemImage: "record.circle")
                    Spacer()
                    Text(controller.screenCaptureGranted.map {
                        $0 ? L10n.tr("server.permission.granted", default: "Granted")
                           : L10n.tr("server.permission.needed", default: "Needed")
                    } ?? L10n.tr("server.permission.unavailable", default: "Unavailable"))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 13))
            .padding(.top, 6)
        } label: {
            HStack {
                Text(L10n.tr("server.settingsTitle", default: "Server settings"))
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text("TCP \(controller.port) · TLS + PAM")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var tabPicker: some View {
        Picker(L10n.tr("tab.mode", default: "Mode"), selection: $clientUI.selectedTab) {
            ForEach(PopoverTab.allCases) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.large)
        .accessibilityLabel(L10n.tr("tab.sectionA11y", default: "MacRemote section"))
    }

    private var quickConnectCard: some View {
        DisclosureGroup(isExpanded: $clientUI.quickConnectExpanded) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    TextField(L10n.tr("connect.hostPlaceholder", default: "Host or IP[:port]"), text: $clientUI.address)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13))
                        .onSubmit { clientUI.connectQuick() }

                    if clientUI.editingProfileID == nil {
                        Button {
                            clientUI.pickRDPFile()
                        } label: {
                            Image(systemName: "doc.badge.plus")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .help(L10n.tr("connect.importRDPHelp", default: "Import host and username from a .rdp file"))
                    } else {
                        Button(L10n.tr("common.cancel", default: "Cancel")) {
                            clientUI.cancelEditing()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }

                    Button(clientUI.editingProfileID == nil
                           ? L10n.tr("connect.button", default: "Connect")
                           : L10n.tr("connect.save", default: "Save")) {
                        clientUI.connectQuick()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .controlSize(.regular)
                    .disabled(clientUI.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || clientUI.isLaunching)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Picker(L10n.tr("connect.clientBandwidthMode", default: "Client bandwidth mode"), selection: $clientUI.bandwidthMode) {
                        ForEach(BandwidthMode.allCases) { option in
                            Text(option.shortLabel).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel(L10n.tr("connect.clientBandwidthMode", default: "Client bandwidth mode"))

                    Text(clientUI.bandwidthMode.clientSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                DisclosureGroup(isExpanded: $clientUI.credentialsExpanded) {
                    VStack(alignment: .leading, spacing: 7) {
                        Picker(L10n.tr("connect.accountType", default: "Account type"), selection: $clientUI.accountType) {
                            ForEach(ClientAccountType.allCases) { type in
                                Text(type.shortLabel).tag(type)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityLabel(L10n.tr("connect.accountType", default: "Account type"))

                        if clientUI.accountType == .domain {
                            HStack(spacing: 6) {
                                TextField(L10n.tr("connect.domainPlaceholder", default: "Domain (e.g. CORP)"), text: $clientUI.domain)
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

                        Text(clientUI.editingProfileID == nil
                             ? clientUI.accountType.helperHint
                             : L10n.tr("connect.editPasswordHint", default: "Leave password empty to keep it for the same host and account. Changing either clears the saved password."))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 6) {
                            TextField(L10n.tr("connect.nicknamePlaceholder", default: "Nickname (optional)"), text: $clientUI.profileName)
                                .textFieldStyle(.roundedBorder)
                            if clientUI.editingProfileID == nil && clientUI.rdpFilePath == nil {
                                Toggle(L10n.tr("connect.save", default: "Save"), isOn: $clientUI.saveProfile)
                                    .toggleStyle(.checkbox)
                                    .controlSize(.small)
                            }
                        }
                    }
                    .font(.system(size: 13))
                    .padding(.top, 4)
                } label: {
                    HStack {
                        Text(L10n.tr("connect.credentials", default: "Credentials"))
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        if let rdpPath = clientUI.rdpFilePath {
                            Text(URL(fileURLWithPath: rdpPath).lastPathComponent)
                                .font(.system(size: 11))
                                .foregroundStyle(accent)
                                .lineLimit(1)
                        } else if !clientUI.username.isEmpty {
                            Text(clientUI.username)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: clientUI.editingProfileID == nil ? "plus.circle.fill" : "pencil.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(accent)
                Text(clientUI.editingProfile.map {
                    L10n.tr("connect.editingComputer", default: "Editing %@", $0.displayTitle)
                } ?? L10n.tr("connect.newConnection", default: "New connection"))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Spacer()
                if !clientUI.quickConnectExpanded {
                    Text(clientUI.editingProfileID == nil
                         ? L10n.tr("connect.hostOrDropRDP", default: "Host or drop .rdp")
                         : L10n.tr("connect.unsavedEdit", default: "Unsaved edit"))
                        .font(.system(size: 11))
                        .foregroundStyle(clientUI.editingProfileID == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(accent))
                }
            }
        }
        .modernCard(highlight: clientUI.isDropTargeted ? accent
                        : (clientUI.editingProfileID != nil ? accent.opacity(0.6) : nil),
                    highlightWidth: clientUI.isDropTargeted ? 1.5 : 1.2)
        .animation(.easeOut(duration: 0.15), value: clientUI.isDropTargeted)
        .onDrop(of: [UTType.fileURL], isTargeted: $clientUI.isDropTargeted) { providers in
            clientUI.handleDrop(providers: providers)
        }
    }

    @ViewBuilder private var savedDevicesCard: some View {
        savedProfilesCard(title: L10n.tr("connect.savedComputers", default: "Saved computers"), profiles: clientUI.savedComputers)
        savedProfilesCard(title: L10n.tr("connect.portalCredentials", default: "Portal credentials"), profiles: clientUI.portalCredentials)
    }

    @ViewBuilder private func savedProfilesCard(title: String, profiles: [ClientConnectionProfile]) -> some View {
        if !profiles.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                SectionTitle(title, systemImage: "rectangle.stack.person.crop")

                ForEach(profiles) { profile in
                    let account = profile.requiresPortal && !profile.domain.isEmpty
                        ? "\(profile.domain)\\\(profile.username)" : profile.username
                    let isEditingThis = clientUI.editingProfileID == profile.id
                    let isPendingDelete = clientUI.pendingDeleteProfileID == profile.id
                    HStack(spacing: 9) {
                        ZStack {
                            Circle()
                                .fill(accent.opacity(isEditingThis ? 0.28 : 0.14))
                                .frame(width: 28, height: 28)
                            Image(systemName: profile.requiresPortal ? "key.fill" : "display")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(accent)
                        }
                        .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                if isEditingThis {
                                    Circle()
                                        .fill(accent)
                                        .frame(width: 6, height: 6)
                                }
                                Text(profile.displayTitle)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                            }
                            Text(account.isEmpty ? profile.endpointLabel : "\(profile.endpointLabel) · \(account)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let gateway = profile.gateway, profile.requiresPortal {
                                Text(gateway.endpointLabel)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)

                        if isPendingDelete {
                            Button(L10n.tr("common.cancel", default: "Cancel")) {
                                clientUI.clearPendingDelete()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)

                            Button(L10n.tr("common.delete", default: "Delete"), role: .destructive) {
                                clientUI.deleteProfile(profile)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .controlSize(.mini)
                        } else if profile.requiresPortal {
                            Button {
                                clientUI.requestDelete(profile)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help(L10n.tr("connect.forgetCredentials", default: "Forget login credentials"))
                            .accessibilityLabel(L10n.tr("connect.forgetCredentials", default: "Forget login credentials"))
                        } else {
                            Button {
                                clientUI.toggleProfileMode(profile)
                            } label: {
                                Text(profile.bandwidthMode.compactLabel)
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help(L10n.tr("connect.toggleBandwidthHelp", default: "Toggle between High Bandwidth and Low Bandwidth for this computer"))

                            Button {
                                clientUI.connectSaved(profile)
                            } label: {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 12))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(accent)
                            .controlSize(.small)
                            .accessibilityLabel(L10n.tr("connect.connectTo", default: "Connect to %@", profile.displayTitle))

                            Menu {
                                Button(L10n.tr("connect.editQuickConnect", default: "Edit in Quick Connect")) {
                                    clientUI.loadIntoQuickConnect(profile)
                                }
                                Divider()
                                Button(L10n.tr("common.delete", default: "Delete"), role: .destructive) {
                                    clientUI.requestDelete(profile)
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .font(.system(size: 13))
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help(L10n.tr("connect.manage", default: "Manage computer"))
                            .accessibilityLabel(L10n.tr("connect.manage", default: "Manage computer"))
                        }
                    }
                    .contextMenu {
                        if !profile.requiresPortal {
                            Button(L10n.tr("connect.button", default: "Connect")) { clientUI.connectSaved(profile) }
                            Button(L10n.tr("connect.editQuickConnect", default: "Edit in Quick Connect")) { clientUI.loadIntoQuickConnect(profile) }
                            Divider()
                            Button(profile.bandwidthMode == .high
                                   ? L10n.tr("connect.switchToLow", default: "Switch to Low Bandwidth")
                                   : L10n.tr("connect.switchToHigh", default: "Switch to High Bandwidth")) {
                                clientUI.toggleProfileMode(profile)
                            }
                            Divider()
                        }
                        Button(profile.requiresPortal
                               ? L10n.tr("connect.forgetCredentials", default: "Forget login credentials")
                               : L10n.tr("common.delete", default: "Delete"), role: .destructive) { clientUI.requestDelete(profile) }
                    }
                }
            }
            .modernCard()
        }
    }

    private var webHandlerRow: some View {
        let takenOver = clientUI.handlerSnapshot.isFullyTakenOver
        let canRestore = clientUI.handlerSnapshot.windowsAppURL != nil

        return HStack(spacing: 8) {
            Image(systemName: "link.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(takenOver ? accent : .secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.tr("handler.title", default: "Default RDP app"))
                    .font(.system(size: 12, weight: .medium))
                Text(clientUI.handlerSnapshot.summaryLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Toggle(L10n.tr("handler.title", default: "Default RDP app"), isOn: Binding(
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
                     ? L10n.tr("handler.help.restoreWindows", default: "Turn off to restore Windows App for .rdp files and rdp:// links.")
                     : L10n.tr("handler.help.isDefault", default: "MacRemote is the default app for .rdp files and rdp:// links."))
                  : L10n.tr("handler.help.takeOver", default: "Turn on to open .rdp files and rdp:// links with MacRemote."))
        }
        .modernCard(vertical: 9)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            tabPicker

            if clientUI.selectedTab == .connect {
                savedDevicesCard
                quickConnectCard
                webHandlerRow
                if let error = clientUI.errorText {
                    StatusBanner(text: error, isError: true)
                }
            } else {
                permissionBanner
                sessionCard
                displayCard
                serverDisclosure

                if let error = remote.errorText {
                    StatusBanner(text: error, isError: true)
                }
                if let detail = display.message {
                    StatusBanner(text: detail, isError: false)
                }
                if let error = controller.errorText {
                    StatusBanner(text: error, isError: true)
                        .textSelection(.enabled)
                }
            }

            Divider().opacity(0.6)

            HStack {
                Button {
                    controller.refresh()
                    display.refreshDisplayState()
                    clientUI.reloadProfiles()
                } label: {
                    Label(L10n.tr("common.refresh", default: "Refresh"), systemImage: "arrow.clockwise")
                }
                Spacer()
                Button {
                    UpdateController.shared.checkForUpdates()
                } label: {
                    Label(L10n.tr("update.check", default: "Check for Updates…"), systemImage: "arrow.down.circle")
                }
                Spacer()
                Button {
                    controller.stop()
                    NSApplication.shared.terminate(nil)
                } label: {
                    Label(L10n.tr("common.quit", default: "Quit"), systemImage: "power")
                }
            }
            .font(.system(size: 12, weight: .medium))
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .frame(width: 360)
        .padding(18)
        .background(LinearGradient(colors: [accent.opacity(0.10), .clear], startPoint: .top, endPoint: .center))
        .animation(.snappy(duration: 0.22), value: clientUI.selectedTab)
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

private struct ModernCard: ViewModifier {
    var vertical: CGFloat
    var highlight: Color?
    var highlightWidth: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .padding(.horizontal, 13)
            .padding(.vertical, vertical)
            .background(shape.fill(Color.primary.opacity(0.045)))
            .background(shape.fill(.background.opacity(0.35)).shadow(color: .black.opacity(0.08), radius: 4, y: 1))
            .overlay(
                shape.strokeBorder(
                    highlight.map { AnyShapeStyle($0) }
                        ?? AnyShapeStyle(LinearGradient(colors: [.primary.opacity(0.12), .primary.opacity(0.04)],
                                                        startPoint: .top, endPoint: .bottom)),
                    lineWidth: highlight == nil ? 0.5 : highlightWidth)
            )
    }
}

extension View {
    func modernCard(vertical: CGFloat = 13, highlight: Color? = nil, highlightWidth: CGFloat = 1.2) -> some View {
        modifier(ModernCard(vertical: vertical, highlight: highlight, highlightWidth: highlightWidth))
    }
}

private struct SectionTitle: View {
    let title: String
    let systemImage: String
    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }
    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)
    }
}

private struct StatusBanner: View {
    let text: String
    let isError: Bool
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(isError ? Color.red : Color.secondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(isError ? Color.red : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background((isError ? Color.red : Color.secondary).opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

@MainActor
final class ClientConnectViewModel: ObservableObject {
    static let shared = ClientConnectViewModel()

    @Published var selectedTab: PopoverTab = .share
    @Published var address = ""
    @Published var accountType: ClientAccountType = .microsoft
    @Published var domain = ""
    @Published var username = ""
    @Published var password = ""
    @Published var profileName = ""
    @Published var bandwidthMode: BandwidthMode = .high
    @Published var saveProfile = false
    @Published private(set) var editingProfileID: UUID?
    @Published private(set) var pendingDeleteProfileID: UUID?
    @Published var quickConnectExpanded = false
    @Published var credentialsExpanded = true
    @Published var rdpFilePath: String?
    @Published var isDropTargeted = false
    @Published var isLaunching = false
    @Published var isUpdatingHandler = false
    @Published var errorText: String?
    @Published private(set) var profiles: [ClientConnectionProfile] = []
    @Published private(set) var handlerSnapshot: DefaultHandlerSnapshot = DefaultHandlerService.inspect()

    var savedComputers: [ClientConnectionProfile] { profiles.filter { !$0.requiresPortal } }
    var portalCredentials: [ClientConnectionProfile] { profiles.filter { $0.requiresPortal } }

    var editingProfile: ClientConnectionProfile? {
        guard let editingProfileID else { return nil }
        return profiles.first { $0.id == editingProfileID }
    }

    private let store: ClientProfileStore

    init(store: ClientProfileStore = ClientProfileStore()) {
        self.store = store
        let loaded = store.loadProfiles()
        profiles = loaded
        quickConnectExpanded = savedComputers.isEmpty
    }

    func reloadProfiles() {
        let loaded = store.loadProfiles()
        profiles = loaded
        if savedComputers.isEmpty {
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
                    self?.errorText = L10n.tr("handler.error.setFailed", default: "Could not set default handler: %@", error.localizedDescription)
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
                    self?.errorText = L10n.tr("handler.error.restoreFailed", default: "Could not restore Windows App: %@", error.localizedDescription)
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
            errorText = L10n.tr("connect.error.invalidRDPFile", default: "Could not read a valid host address from %@.", url.lastPathComponent)
            return
        }
        // A valid import starts a new connection; never carry credentials or save intent across hosts.
        cancelEditing()
        address = ClientConnectionProfile.formatEndpoint(host: preview.host, port: preview.port)
        domain = preview.domain
        username = preview.username
        accountType = ClientAccountType.infer(domain: preview.domain, username: preview.username)
        rdpFilePath = url.path
        quickConnectExpanded = true
        credentialsExpanded = true
        errorText = nil
    }

    func connectQuick() {
        if editingProfileID != nil {
            saveEditedProfile()
            return
        }
        errorText = nil
        guard let parsed = ClientEndpointParser.parseAddress(address) else {
            errorText = L10n.tr("connect.error.invalidAddress", default: "Enter a valid host or IP[:port].")
            return
        }
        let identity = accountType.resolve(domain: domain, username: username)
        let existing = profiles.first {
            // A manually entered direct route must not silently borrow a
            // saved gateway profile's credentials or overwrite its routing.
            $0.gateway == nil && $0.rdpFilePath == rdpFilePath &&
            $0.matchesIdentity(host: parsed.host, port: parsed.port,
                               domain: identity.domain, username: identity.user)
        }
        let name = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = ClientConnectionProfile(
            id: existing?.id ?? UUID(),
            name: name.isEmpty ? (existing?.name ?? "") : name,
            host: parsed.host,
            port: parsed.port,
            domain: identity.domain,
            username: identity.user,
            bandwidthMode: bandwidthMode,
            trustedCertFingerprint: existing?.trustedCertFingerprint,
            rdpFilePath: rdpFilePath,
            lastUsedAt: Date()
        )
        // External file saves are decided only after the client confirms the parsed route.
        if saveProfile && rdpFilePath == nil {
            do {
                profiles = try store.upsert(profile)
                if !password.isEmpty {
                    store.savePassword(password, for: profile.id)
                }
                saveProfile = false
                quickConnectExpanded = false
            } catch {
                errorText = L10n.tr("connect.error.saveFailed", default: "Could not save computer: %@", error.localizedDescription)
                return
            }
        }
        let effectivePassword = password.isEmpty
            ? (store.loadPassword(for: profile.id) ?? "")
            : password
        // The handoff owns the password now; don't leave it in the next quick connection.
        password = ""
        launch(ClientLaunchPayload(profile: profile, password: effectivePassword))
    }

    private func saveEditedProfile() {
        errorText = nil
        let existingProfiles = store.loadProfiles()
        guard let id = editingProfileID,
              let original = existingProfiles.first(where: { $0.id == id }) else {
            cancelEditing()
            reloadProfiles()
            return
        }
        guard let parsed = ClientEndpointParser.parseAddress(address) else {
            errorText = L10n.tr("connect.error.invalidAddress", default: "Enter a valid host or IP[:port].")
            return
        }
        let identity = accountType.resolve(domain: domain, username: username)
        if existingProfiles.contains(where: {
            !$0.requiresPortal && $0.id != id && $0.matchesIdentity(host: parsed.host, port: parsed.port,
                                              domain: identity.domain, username: identity.user)
        }) {
            errorText = L10n.tr("connect.error.duplicateProfile",
                                default: "Another saved computer already uses this host and account.")
            return
        }
        let updated = original.revised(
            name: profileName.trimmingCharacters(in: .whitespacesAndNewlines),
            host: parsed.host, port: parsed.port, domain: identity.domain,
            username: identity.user, bandwidthMode: bandwidthMode, rdpFilePath: rdpFilePath
        )
        do {
            profiles = try store.upsert(updated)
            if !password.isEmpty {
                store.savePassword(password, for: id)
            } else if !original.matchesIdentity(host: updated.host, port: updated.port,
                                                domain: updated.domain, username: updated.username) {
                store.deletePassword(for: id)
            }
            cancelEditing()
        } catch {
            errorText = L10n.tr("connect.error.saveFailed", default: "Could not save computer: %@", error.localizedDescription)
        }
    }

    func cancelEditing() {
        editingProfileID = nil
        pendingDeleteProfileID = nil
        address = ""
        domain = ""
        username = ""
        password = ""
        profileName = ""
        accountType = .microsoft
        bandwidthMode = .high
        rdpFilePath = nil
        saveProfile = false
        quickConnectExpanded = savedComputers.isEmpty
        credentialsExpanded = true
        errorText = nil
    }

    func connectSaved(_ profile: ClientConnectionProfile) {
        guard !profile.requiresPortal else { return }
        errorText = nil
        pendingDeleteProfileID = nil
        var updated = profile
        updated.lastUsedAt = Date()
        if let refreshed = try? store.upsert(updated) {
            profiles = refreshed
        }
        let storedPassword = store.loadPassword(for: profile.id) ?? ""
        launch(ClientLaunchPayload(profile: updated, password: storedPassword))
    }

    func loadIntoQuickConnect(_ profile: ClientConnectionProfile) {
        guard !profile.requiresPortal else { return }
        editingProfileID = profile.id
        pendingDeleteProfileID = nil
        saveProfile = false
        address = profile.endpointLabel
        domain = profile.domain
        username = profile.username
        accountType = ClientAccountType.infer(domain: profile.domain, username: profile.username)
        profileName = profile.name
        bandwidthMode = profile.bandwidthMode
        rdpFilePath = profile.rdpFilePath
        password = ""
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
            errorText = L10n.tr("connect.error.updateModeFailed", default: "Could not update mode: %@", error.localizedDescription)
        }
    }

    func requestDelete(_ profile: ClientConnectionProfile) {
        pendingDeleteProfileID = profile.id
    }

    func clearPendingDelete() {
        pendingDeleteProfileID = nil
    }

    func deleteProfile(_ profile: ClientConnectionProfile) {
        pendingDeleteProfileID = nil
        do {
            profiles = try store.delete(id: profile.id)
            if editingProfileID == profile.id { cancelEditing() }
        } catch {
            errorText = L10n.tr("connect.error.deleteFailed", default: "Could not delete computer: %@", error.localizedDescription)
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
            errorText = L10n.tr("remote.error.saveSettingFailed", default: "Could not save remote setting: %@", error.localizedDescription)
            refresh(serverPID: serverPID, defaultMode: defaultMode)
            return false
        }
    }
}

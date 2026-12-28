import AppKit
import Combine
import ServiceManagement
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

enum PopoverRoute: Equatable {
    case main
    case serverSettings
    case credentials
}

struct MacRemoteMenu: View {
    @ObservedObject private var controller = MacRemoteController.shared
    @ObservedObject private var display = DisplayOutputSettings.shared
    @ObservedObject private var remote = RemoteClientSettings.shared
    @ObservedObject private var clientUI = ClientConnectViewModel.shared
    @ObservedObject private var loginItem = LoginItemSettings.shared

    private func navigate(to next: PopoverRoute) {
        withAnimation(.snappy(duration: 0.22)) {
            clientUI.route = next
        }
    }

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

    // MARK: Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            MRAppTile()

            VStack(alignment: .leading, spacing: 1) {
                Text("MacRemote")
                    .font(.system(size: 15, weight: .semibold))
                HStack(spacing: 5) {
                    MRStatusDot(color: controller.isRunning ? Color(nsColor: .systemGreen) : Color.secondary.opacity(0.5))
                    Text("\(controller.statusText) · \(controller.account)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Toggle(L10n.tr("header.rdpServer", default: "RDP server"), isOn: Binding(
                get: { controller.serverEnabled },
                set: { enabled in
                    if enabled { controller.start() } else { controller.stop() }
                }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .tint(MR.p500)
            .accessibilityLabel(L10n.tr("header.rdpServer", default: "RDP server"))
            .accessibilityValue(controller.isRunning
                                ? L10n.tr("header.running", default: "Running")
                                : L10n.tr("header.stopped", default: "Stopped"))
        }
    }

    private var tabPicker: some View {
        MRSegmentedControl(
            options: PopoverTab.allCases,
            selection: $clientUI.selectedTab,
            title: \.title,
            height: 32
        )
        .accessibilityLabel(L10n.tr("tab.sectionA11y", default: "MacRemote section"))
    }

    // MARK: Share tab

    @ViewBuilder private var permissionBanner: some View {
        if controller.screenCaptureGranted == false {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 14, weight: .medium))
                    .accessibilityHidden(true)
                Text(L10n.tr("permission.banner.title", default: "Screen Recording permission required"))
                    .font(.system(size: 12, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(L10n.tr("permission.banner.enable", default: "Enable")) { controller.requestScreenCapturePermission() }
                    .buttonStyle(MRPrimaryButtonStyle(compact: true))
            }
            .foregroundStyle(MR.bannerText)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(MR.bannerFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        if controller.fileAccessNeeded {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.questionmark")
                    .font(.system(size: 14, weight: .medium))
                    .accessibilityHidden(true)
                Text(L10n.tr("permission.files.banner.title", default: "Allow folder access in Settings and retry"))
                    .font(.system(size: 12, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(L10n.tr("permission.files.banner.openSettings", default: "Settings")) {
                    controller.openFileAccessSettings()
                }
                .buttonStyle(MRPrimaryButtonStyle(compact: true))
                Button {
                    controller.dismissFileAccessNotice()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("permission.files.banner.dismiss", default: "Dismiss"))
            }
            .foregroundStyle(MR.bannerText)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(MR.bannerFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private var sessionSection: some View {
        let selection = remote.selection
        let session = remote.session
        let connected = selection != nil
        let volume = selection?.audio.volume ?? 100
        let muted = selection?.audio.muted ?? false
        let mode = activeBandwidthMode
        let specChips = mode.summary
            .components(separatedBy: " · ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        return MRSection(title: L10n.tr("session.sectionTitle", default: "Session")) {
            if let telemetry = telemetrySummary {
                Text(telemetry)
                    .help(L10n.tr("telemetry.help", default: "Server outbound payload (video + audio), sent FPS, and RDPGFX frame-ACK RTT."))
            }
        } content: {
            HStack(spacing: 8) {
                MRStatusDot(color: connected ? Color(nsColor: .systemGreen)
                            : (controller.isRunning ? MR.p500 : Color.secondary.opacity(0.4)))
                Text(connected
                     ? L10n.tr("session.connected", default: "Connected")
                     : (controller.isRunning
                        ? L10n.tr("session.waitingClient", default: "Waiting for client")
                        : L10n.tr("session.serverStopped", default: "Server stopped")))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(connected ? .primary : .secondary)
                Spacer(minLength: 6)
                MRStatusPill(
                    text: connected
                        ? L10n.tr("session.scope.thisDevice", default: "This device")
                        : L10n.tr("session.scope.defaultNew", default: "Default for new devices"),
                    tone: connected ? .success : .neutral
                )
            }
            .mrRow()

            MRDivider()

            VStack(alignment: .leading, spacing: 8) {
                MRSegmentedControl(
                    options: BandwidthMode.allCases,
                    selection: Binding(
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
                    ),
                    title: \.shortLabel
                )
                .accessibilityLabel(L10n.tr("session.bandwidthMode", default: "Bandwidth mode"))

                if let session, session.isLegacyColorDepth {
                    MRBanner(
                        text: L10n.tr("session.legacyColorDepth", default: "16-bit client · Reconnect with 32-bit color for H.264."),
                        tone: .accent,
                        icon: "exclamationmark.triangle.fill"
                    )
                } else {
                    MRSpecChipRow(items: specChips)
                }
            }
            .mrRow(vertical: 10)

            MRDivider()

            HStack(spacing: 10) {
                Button {
                    remote.update(.toggleMute, for: selection?.key,
                                  serverPID: controller.servingProcessID,
                                  defaultMode: controller.defaultBandwidthMode)
                } label: {
                    Image(systemName: muted ? "speaker.slash.fill" :
                            volume == 0 ? "speaker.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 13))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(connected ? MR.accentText : Color.secondary)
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
                .tint(MR.p500)
                .controlSize(.small)
                .accessibilityLabel(L10n.tr("session.audio.volume", default: "Remote volume"))
                .accessibilityValue(muted
                                    ? L10n.tr("session.audio.volumeMuted", default: "%d percent, muted", volume)
                                    : L10n.tr("session.audio.volumePercent", default: "%d percent", volume))

                Text("\(volume)%")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 34, alignment: .trailing)
            }
            .mrRow()
            .disabled(!connected)
            .opacity(connected ? 1 : 0.5)
            .id(selection?.key)
        }
    }

    private var displaySection: some View {
        let scaleHelp: String = {
            if let matched = draftMatch, matched.isReused {
                return L10n.tr("display.reusingHiDPI", default: "Reusing %@ HiDPI (%.1f%%)", matched.selected.label, matched.actualPercent)
            }
            return L10n.tr("display.scaleHelp", default: "Non-linear scale levels. Existing close-enough HiDPI modes are preferred.")
        }()

        return MRSection(title: L10n.tr("display.sectionTitle", default: "Display")) {
            if let actual = display.actualMode {
                Text(L10n.tr("display.macCurrent", default: "Mac %@", actual.label))
            }
        } content: {
            HStack(spacing: 8) {
                Text(L10n.tr("display.output", default: "Output"))
                    .font(.system(size: 13))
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
            .mrRow()

            MRDivider()

            HStack(spacing: 8) {
                Text(L10n.tr("display.uiScale", default: "UI scale"))
                    .font(.system(size: 13))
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
                .fixedSize()
                .accessibilityLabel(L10n.tr("display.macInterfaceScale", default: "Mac interface scale"))
                .help(scaleHelp)
            }
            .mrRow()

            MRDivider()

            Button(action: performDisplayAction) {
                HStack(spacing: 6) {
                    if display.isActivating {
                        ProgressView().controlSize(.small)
                    }
                    Text(displayActionLabel)
                }
            }
            .buttonStyle(MRPrimaryButtonStyle())
            .disabled(!canConfirmDisplayAction)
            .mrRow(vertical: 10)
        }
    }

    private var displayHint: (text: String, accent: Bool)? {
        switch displayAction {
        case .restartRequired:
            let modeLabel = draftMode?.label ?? L10n.tr("display.hint.modeFallback", default: "mode")
            return (L10n.tr("display.hint.restartRequired", default: "HiDPI %@ created · restart Mac to load, then apply.", modeLabel), true)
        case .unsupported:
            let modeLabel = draftMode?.label ?? L10n.tr("display.hint.thisFallback", default: "this")
            return (L10n.tr("display.hint.unsupported", default: "macOS did not load %@ HiDPI mode. Choose another scale.", modeLabel), false)
        case .protectedDisplay:
            return (L10n.tr("display.hint.protected", default: "Custom HiDPI modes are disabled on built-in and virtual displays to protect native display settings. Choose an available scale."), false)
        case .install:
            return (L10n.tr("display.hint.installAdmin", default: "Requires one-time administrator authorization."), false)
        case .apply, .applied, .invalid:
            return nil
        }
    }

    private var serverSection: some View {
        MRGroup {
            MRNavigationRow {
                navigate(to: .serverSettings)
            } label: {
                Text(L10n.tr("server.settingsTitle", default: "Server settings"))
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text("TCP \(controller.port) · TLS + PAM")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var serverSettingsSubpage: some View {
        VStack(alignment: .leading, spacing: 14) {
            MRSubpageHeader(
                backTitle: PopoverTab.share.title,
                title: L10n.tr("server.settingsTitle", default: "Server settings")
            ) {
                navigate(to: .main)
            }

            MRGroup {
                HStack {
                    Text(L10n.tr("server.listenPort", default: "Listen port"))
                    Spacer()
                    MRTextField(placeholder: L10n.tr("server.portPlaceholder", default: "Port"),
                                text: $controller.port, monospacedDigits: true, alignment: .trailing)
                        .frame(width: 76)
                        .accessibilityLabel(L10n.tr("server.portA11y", default: "RDP listen port"))
                        .accessibilityHint(L10n.tr("server.portHint", default: "Stop the server before changing the TCP port"))
                        .disabled(controller.wantsServer)
                        .opacity(controller.wantsServer ? 0.55 : 1)
                }
                .font(.system(size: 13))
                .mrRow()

                MRDivider()

                VStack(alignment: .leading, spacing: 8) {
                    Toggle(L10n.tr("server.launchAtLogin", default: "Open at login"), isOn: Binding(
                        get: { loginItem.status == .enabled || loginItem.status == .requiresApproval },
                        set: { loginItem.setEnabled($0) }
                    ))
                    .toggleStyle(.switch)
                    .tint(MR.p500)

                    if loginItem.status == .requiresApproval {
                        Button(L10n.tr("server.loginItemApproval", default: "Allow in System Settings…")) {
                            loginItem.openSettings()
                        }
                        .buttonStyle(.link)
                    }
                    if let error = loginItem.errorText {
                        Text(error)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }
                }
                .font(.system(size: 13))
                .mrRow()
                .onAppear { loginItem.refresh() }

                MRDivider()

                valueRow(L10n.tr("server.authentication", default: "Authentication"),
                         L10n.tr("server.authValue", default: "TLS + Mac password"))

                MRDivider()

                HStack {
                    Text(L10n.tr("server.screenRecording", default: "Screen recording"))
                        .font(.system(size: 13))
                    Spacer(minLength: 8)
                    let granted = controller.screenCaptureGranted
                    MRStatusPill(
                        text: granted.map {
                            $0 ? L10n.tr("server.permission.granted", default: "Granted")
                               : L10n.tr("server.permission.needed", default: "Needed")
                        } ?? L10n.tr("server.permission.unavailable", default: "Unavailable"),
                        tone: granted == true ? .success : (granted == false ? .accent : .neutral)
                    )
                }
                .mrRow()
            }
        }
    }

    private func valueRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer(minLength: 8)
            Text(value).foregroundStyle(.secondary).lineLimit(1)
        }
        .font(.system(size: 13))
        .mrRow()
    }

    // MARK: Connect tab

    @ViewBuilder private var savedDevicesSections: some View {
        savedProfilesSection(title: L10n.tr("connect.savedComputers", default: "Saved computers"), profiles: clientUI.savedComputers)
        savedProfilesSection(title: L10n.tr("connect.portalCredentials", default: "Portal credentials"), profiles: clientUI.portalCredentials)
    }

    @ViewBuilder private func savedProfilesSection(title: String, profiles: [ClientConnectionProfile]) -> some View {
        if !profiles.isEmpty {
            MRSection(title: title) {
                ForEach(Array(profiles.enumerated()), id: \.element.id) { index, profile in
                    if index > 0 { MRDivider(inset: 52) }
                    profileRow(profile)
                }
            }
        }
    }

    private func profileRow(_ profile: ClientConnectionProfile) -> some View {
        let account = profile.requiresPortal && !profile.domain.isEmpty
            ? "\(profile.domain)\\\(profile.username)" : profile.username
        let isEditingThis = clientUI.editingProfileID == profile.id
        let isPendingDelete = clientUI.pendingDeleteProfileID == profile.id

        return HStack(spacing: 10) {
            Image(systemName: profile.requiresPortal ? "key.fill" : "display")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isEditingThis ? MR.p900 : MR.tileGlyph)
                .frame(width: 30, height: 30)
                .background(isEditingThis ? MR.p500 : MR.tileFill,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(profile.displayTitle)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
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
                .buttonStyle(MRSecondaryButtonStyle())

                Button(L10n.tr("common.delete", default: "Delete"), role: .destructive) {
                    clientUI.deleteProfile(profile)
                }
                .buttonStyle(MRSecondaryButtonStyle(destructive: true))
            } else if profile.requiresPortal {
                Button {
                    clientUI.requestDelete(profile)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(MRIconButtonStyle(size: 26))
                .help(L10n.tr("connect.forgetCredentials", default: "Forget login credentials"))
                .accessibilityLabel(L10n.tr("connect.forgetCredentials", default: "Forget login credentials"))
            } else {
                Button(profile.bandwidthMode.compactLabel) {
                    clientUI.toggleProfileMode(profile)
                }
                .buttonStyle(MRTagButtonStyle())
                .help(L10n.tr("connect.toggleBandwidthHelp", default: "Toggle between High Bandwidth and Low Bandwidth for this computer"))

                Button {
                    clientUI.connectSaved(profile)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(MR.p900)
                        .frame(width: 26, height: 26)
                        .background(MR.p500, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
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
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 26)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n.tr("connect.manage", default: "Manage computer"))
                .accessibilityLabel(L10n.tr("connect.manage", default: "Manage computer"))
            }
        }
        .mrRow()
        .contentShape(Rectangle())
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

    private var quickConnectSection: some View {
        let editing = clientUI.editingProfileID != nil
        let sectionTitle = clientUI.editingProfile.map {
            L10n.tr("connect.editingComputer", default: "Editing %@", $0.displayTitle)
        } ?? L10n.tr("connect.newConnection", default: "New connection")

        return MRSection(
            title: sectionTitle,
            highlight: clientUI.isDropTargeted ? MR.p500 : (editing ? MR.p400 : nil)
        ) {
            if editing {
                MRStatusPill(text: L10n.tr("connect.unsavedEdit", default: "Unsaved edit"), tone: .accent)
            }
        } content: {
            HStack(spacing: 8) {
                MRTextField(placeholder: L10n.tr("connect.hostPlaceholder", default: "Host or IP[:port]"),
                            text: $clientUI.address, onSubmit: { clientUI.connectQuick() })
                    .help(L10n.tr("connect.hostOrDropRDP", default: "Host or drop .rdp"))

                if clientUI.editingProfileID == nil {
                    Button {
                        clientUI.pickRDPFile()
                    } label: {
                        Image(systemName: "doc.badge.plus")
                    }
                    .buttonStyle(MRIconButtonStyle(size: 28))
                    .help(L10n.tr("connect.importRDPHelp", default: "Import host and username from a .rdp file"))
                    .accessibilityLabel(L10n.tr("connect.importRDPHelp", default: "Import host and username from a .rdp file"))
                }
            }
            .mrRow()

            MRDivider()

            MRSegmentedControl(
                options: BandwidthMode.allCases,
                selection: $clientUI.bandwidthMode,
                title: \.shortLabel
            )
            .accessibilityLabel(L10n.tr("connect.clientBandwidthMode", default: "Client bandwidth mode"))
            .help(clientUI.bandwidthMode.clientSummary)
            .mrRow(vertical: 10)

            MRDivider()

            MRNavigationRow {
                navigate(to: .credentials)
            } label: {
                Text(L10n.tr("connect.credentials", default: "Credentials"))
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                Spacer(minLength: 6)
                if let rdpPath = clientUI.rdpFilePath {
                    MRStatusPill(text: URL(fileURLWithPath: rdpPath).lastPathComponent, tone: .accent)
                } else if !clientUI.username.isEmpty {
                    Text(clientUI.username)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            MRDivider()

            HStack(spacing: 8) {
                if clientUI.editingProfileID != nil {
                    Button(L10n.tr("common.cancel", default: "Cancel")) {
                        clientUI.cancelEditing()
                    }
                    .buttonStyle(MRSecondaryButtonStyle(compact: false))
                }
                Button {
                    clientUI.connectQuick()
                } label: {
                    HStack(spacing: 6) {
                        if clientUI.isLaunching { ProgressView().controlSize(.small) }
                        Text(clientUI.editingProfileID == nil
                             ? L10n.tr("connect.button", default: "Connect")
                             : L10n.tr("connect.save", default: "Save"))
                    }
                }
                .buttonStyle(MRPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(clientUI.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || clientUI.isLaunching)
            }
            .mrRow(vertical: 10)
        }
        .animation(.easeOut(duration: 0.15), value: clientUI.isDropTargeted)
        .onDrop(of: [UTType.fileURL], isTargeted: $clientUI.isDropTargeted) { providers in
            clientUI.handleDrop(providers: providers)
        }
    }

    private var credentialsSubpage: some View {
        let hintText = clientUI.editingProfileID == nil
            ? clientUI.accountType.helperHint
            : L10n.tr("connect.editPasswordHint", default: "Leave password empty to keep it for the same host and account. Changing either clears the saved password.")

        return VStack(alignment: .leading, spacing: 14) {
            MRSubpageHeader(
                backTitle: PopoverTab.connect.title,
                title: L10n.tr("connect.credentials", default: "Credentials")
            ) {
                navigate(to: .main)
            }

            MRGroup {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        MRSegmentedControl(
                            options: ClientAccountType.allCases,
                            selection: $clientUI.accountType,
                            title: \.shortLabel
                        )
                        .accessibilityLabel(L10n.tr("connect.accountType", default: "Account type"))
                        MRHelpTip(text: hintText)
                    }

                    if clientUI.accountType == .domain {
                        HStack(spacing: 8) {
                            MRTextField(placeholder: L10n.tr("connect.domainPlaceholder", default: "Domain (e.g. CORP)"),
                                        text: $clientUI.domain)
                            MRTextField(placeholder: clientUI.accountType.usernamePlaceholder,
                                        text: $clientUI.username)
                        }
                    } else {
                        MRTextField(placeholder: clientUI.accountType.usernamePlaceholder,
                                    text: $clientUI.username)
                            .onChange(of: clientUI.username) { _, value in
                                if clientUI.accountType == .local && value.contains("@") {
                                    clientUI.accountType = .microsoft
                                }
                            }
                    }

                    MRTextField(placeholder: clientUI.accountType.passwordPlaceholder,
                                text: $clientUI.password,
                                secure: true,
                                onSubmit: {
                                    navigate(to: .main)
                                    clientUI.connectQuick()
                                })
                }
                .mrRow(vertical: 12)

                MRDivider()

                HStack(spacing: 10) {
                    MRTextField(placeholder: L10n.tr("connect.nicknamePlaceholder", default: "Nickname (optional)"),
                                text: $clientUI.profileName)
                    if clientUI.editingProfileID == nil && clientUI.rdpFilePath == nil {
                        Toggle(L10n.tr("connect.save", default: "Save"), isOn: $clientUI.saveProfile)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12))
                            .tint(MR.p500)
                    }
                }
                .mrRow(vertical: 10)
            }

            if !clientUI.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    navigate(to: .main)
                    clientUI.connectQuick()
                } label: {
                    HStack(spacing: 6) {
                        if clientUI.isLaunching { ProgressView().controlSize(.small) }
                        Text(clientUI.editingProfileID == nil
                             ? L10n.tr("connect.button", default: "Connect")
                             : L10n.tr("connect.save", default: "Save"))
                    }
                }
                .buttonStyle(MRPrimaryButtonStyle())
                .disabled(clientUI.isLaunching)
            }
        }
    }

    private var webHandlerSection: some View {
        let takenOver = clientUI.handlerSnapshot.isFullyTakenOver
        let canRestore = clientUI.handlerSnapshot.windowsAppURL != nil

        return MRGroup {
            HStack(spacing: 10) {
                Image(systemName: "link")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(takenOver ? MR.tileGlyph : Color.secondary)
                    .frame(width: 30, height: 30)
                    .background(takenOver ? MR.tileFill : MR.hairline,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("handler.title", default: "Default RDP app"))
                        .font(.system(size: 13))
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
                .tint(MR.p500)
                .disabled(clientUI.isUpdatingHandler || (takenOver && !canRestore))
                .help(takenOver
                      ? (canRestore
                         ? L10n.tr("handler.help.restoreWindows", default: "Turn off to restore Windows App for .rdp files and rdp:// links.")
                         : L10n.tr("handler.help.isDefault", default: "MacRemote is the default app for .rdp files and rdp:// links."))
                      : L10n.tr("handler.help.takeOver", default: "Turn on to open .rdp files and rdp:// links with MacRemote."))
            }
            .mrRow()
        }
    }

    // MARK: Body

    private var footer: some View {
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
                NSApplication.shared.terminate(nil)
            } label: {
                Label(L10n.tr("common.quit", default: "Quit"), systemImage: "power")
            }
            .keyboardShortcut("q")
        }
        .font(.system(size: 12))
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if clientUI.route == .serverSettings {
                serverSettingsSubpage
                    .transition(.asymmetric(
                        insertion: .move(edge: .trailing).combined(with: .opacity),
                        removal: .move(edge: .trailing).combined(with: .opacity)
                    ))
            } else if clientUI.route == .credentials {
                credentialsSubpage
                    .transition(.asymmetric(
                        insertion: .move(edge: .trailing).combined(with: .opacity),
                        removal: .move(edge: .trailing).combined(with: .opacity)
                    ))
            } else {
                VStack(spacing: 12) {
                    headerBar
                    tabPicker
                }

                if clientUI.selectedTab == .connect {
                    savedDevicesSections
                    quickConnectSection
                    webHandlerSection
                    if let error = clientUI.errorText {
                        MRBanner(text: error, tone: .error)
                    }
                } else {
                    permissionBanner
                    sessionSection
                    displaySection
                    if let hint = displayHint {
                        MRBanner(text: hint.text, tone: hint.accent ? .accent : .info)
                    }
                    serverSection

                    if let error = remote.errorText {
                        MRBanner(text: error, tone: .error)
                    }
                    if let detail = display.message {
                        MRBanner(text: detail, tone: .info)
                    }
                    if let error = controller.errorText {
                        MRBanner(text: error, tone: .error)
                            .textSelection(.enabled)
                    }
                }

                Rectangle().fill(MR.hairline).frame(height: 0.5)
                footer
            }
        }
        .frame(width: 328)
        .padding(16)
        .onAppear {
            clientUI.route = .main
            loginItem.refresh()
            display.reloadSelection()
            clientUI.reloadProfiles()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem.refresh()
        }
        .onChange(of: clientUI.selectedTab) { _, _ in
            if clientUI.route != .main { navigate(to: .main) }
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
final class ClientConnectViewModel: ObservableObject {
    static let shared = ClientConnectViewModel()

    @Published var selectedTab: PopoverTab = .share
    @Published var route: PopoverRoute = .main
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

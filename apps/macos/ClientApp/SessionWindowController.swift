import AppKit
import QuartzCore
import SwiftUI

enum ClientSessionPhase: Equatable {
    case idle
    case connecting
    case connected
    case reconnecting
    case disconnected
    case failed(String)
}

// Dispatch merges worker notifications while the main queue is busy. The
// framebuffer, not the event count, holds all changes since the last draw.
private final class FrameSignal: @unchecked Sendable {
    private let source = DispatchSource.makeUserDataAddSource(queue: .main)
    private var suspended = false

    func start(_ handler: @escaping @MainActor () -> Void) {
        source.setEventHandler {
            MainActor.assumeIsolated { handler() }
        }
        source.activate()
    }

    func notify() { source.add(data: 1) }

    @MainActor func setVisible(_ visible: Bool) {
        let shouldSuspend = !visible
        guard suspended != shouldSuspend else { return }
        suspended = shouldSuspend
        if visible { source.resume() } else { source.suspend() }
    }

    deinit {
        source.cancel()
        if suspended { source.resume() }
    }
}

// The main actor relinquishes the native handle before scheduling cleanup.
// No UI code may use this handle while the worker drains its callbacks.
private struct ClosingSession: @unchecked Sendable {
    let handle: OpaquePointer

    func finish() {
        mr_client_session_release_input(handle)
        mr_client_session_destroy(handle)
    }
}

@MainActor
final class ClientSessionBridge: ObservableObject {
    static let pendingShutdowns = DispatchGroup()
    private var closed = false
    private weak var certificateWindow: NSWindow?
    @Published private(set) var phase: ClientSessionPhase = .idle
    @Published private(set) var statusMessage: String = L10n.tr("session.status.preparing", default: "Preparing…")
    @Published var bandwidthMode: BandwidthMode
    @Published var useHiDPI: Bool = true
    private struct Telemetry: Equatable {
        var fps: UInt32?
        var bytesPerSec: Int64 = -1
        var displayed = FramePresentationStats.Snapshot.unavailable
        var transportUDP = false
        var codecLabel = ""
    }

    @Published private var telemetry = Telemetry()
    var transportUDP: Bool { telemetry.transportUDP }
    var codecLabel: String { telemetry.codecLabel }
    @Published private(set) var remoteSize: CGSize = .zero
    @Published private(set) var hasCurrentFrame: Bool = false

    let payload: ClientLaunchPayload
    private var credentials: SessionCredentials
    private let profileStore = ClientProfileStore()
    private var session: OpaquePointer?
    var canReconnect: Bool { session != nil && !closed }
    private var telemetryTimer: Timer?
    private nonisolated let frameSignal = FrameSignal()
    private var windowVisible = true
    private var stagingRetry: DispatchWorkItem?
    private var stagingDelayMs = 1
    private var selfRetained: Unmanaged<ClientSessionBridge>?
    weak var metalView: MetalSessionView?
    var onPhaseChanged: ((ClientSessionPhase) -> Void)?

    init(payload: ClientLaunchPayload, credentials: SessionCredentials = .empty) {
        self.payload = payload
        self.credentials = credentials
        self.bandwidthMode = payload.bandwidthMode
        frameSignal.start { [weak self] in
            guard let self, self.session != nil, self.phase == .connected else { return }
            self.metalView?.requestRedraw()
        }
    }

    func start(initialWidth: UInt32, initialHeight: UInt32, scalePercent: UInt32) {
        guard !closed, session == nil else { return }

        var callbacks = MRClientCallbacks()
        callbacks.onStateChanged = { state, msgPtr, userData in
            guard let userData else { return }
            let bridge = Unmanaged<ClientSessionBridge>.fromOpaque(userData).takeUnretainedValue()
            let message = msgPtr.map { String(cString: $0) } ?? ""
            DispatchQueue.main.async {
                guard bridge.session != nil else { return }
                bridge.handleStateChange(state: state, message: message)
            }
        }
        callbacks.onFrameReady = { userData in
            guard let userData else { return }
            let bridge = Unmanaged<ClientSessionBridge>.fromOpaque(userData).takeUnretainedValue()
            bridge.frameSignal.notify()
        }
        callbacks.onDesktopResized = { width, height, userData in
            guard let userData else { return }
            let bridge = Unmanaged<ClientSessionBridge>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                guard bridge.session != nil else { return }
                bridge.remoteSize = CGSize(width: Int(width), height: Int(height))
                bridge.metalView?.updateRemoteDimensions(width: width, height: height)
            }
        }
        callbacks.onVerifyCertificate = { hostPtr, port, cnPtr, fpPtr, isChanged, userData in
            guard let userData else { return MR_CERT_REJECT }
            let bridge = Unmanaged<ClientSessionBridge>.fromOpaque(userData).takeUnretainedValue()
            let host = hostPtr.map { String(cString: $0) } ?? ""
            let cn = cnPtr.map { String(cString: $0) } ?? ""
            let fp = fpPtr.map { String(cString: $0) } ?? ""
            return bridge.promptCertificateTrustSync(
                host: host,
                port: port,
                commonName: cn,
                fingerprint: fp,
                isChanged: isChanged
            )
        }

        let retained = Unmanaged.passRetained(self)
        selfRetained = retained
        let rawSelf = retained.toOpaque()

        let created: OpaquePointer? = payload.host.withCString { hostC in
            payload.username.withCString { userC in
                payload.domain.withCString { domainC in
                    payload.password.withCString { passC in
                        withOptionalCString(payload.gateway?.hostname) { gatewayHostC in
                            withOptionalCString(payload.trustedCertFingerprint) { fpC in
                                withOptionalCString(credentials.gatewayAccessToken) { gatewayTokenC in
                                    var cfg = MRClientConfig()
                                    cfg.host = hostC
                                    cfg.port = payload.port
                                    cfg.username = userC
                                    cfg.domain = domainC
                                    cfg.password = passC
                                    cfg.gatewayHostname = gatewayHostC
                                    cfg.gatewayPort = payload.gateway?.port ?? 0
                                    cfg.gatewayUsageMethod = payload.gateway?.usageMethod ?? 0
                                    cfg.gatewayCredentialsSource = payload.gateway?.credentialsSource.map { Int32($0) } ?? -1
                                    cfg.gatewayUseSameCredentials = payload.gateway?.useSameCredentials ?? false
                                    cfg.gatewayAccessToken = gatewayTokenC
                                    cfg.disableClipboard = payload.redirectClipboard == false
                                    cfg.disableAudioPlayback = payload.audioLocalPlayback == false
                                    cfg.trustedCertFingerprint = fpC
                                    cfg.initialWidth = initialWidth
                                    cfg.initialHeight = initialHeight
                                    cfg.scalePercent = scalePercent
                                    cfg.bandwidthMode = payload.bandwidthMode == .low
                                        ? MR_CLIENT_BANDWIDTH_LOW : MR_CLIENT_BANDWIDTH_HIGH
                                    return mr_client_session_create(&cfg, &callbacks, rawSelf)
                                }
                            }
                        }
                    }
                }
            }
        }

        // Native session owns its runtime copy; the Swift bridge no longer needs it.
        credentials = .empty
        guard let created else {
            retained.release()
            selfRetained = nil
            phase = .failed(L10n.tr("session.error.initFailed", default: "Failed to initialize RDP client session"))
            statusMessage = L10n.tr("session.status.initFailed", default: "Initialization failed")
            onPhaseChanged?(phase)
            return
        }

        session = created
        mr_client_session_set_visible(created, windowVisible)
        if !mr_client_session_start(created) {
            mr_client_session_destroy(created)
            session = nil
            retained.release()
            selfRetained = nil
            phase = .failed(L10n.tr("session.error.startThreadFailed", default: "Failed to start RDP worker thread"))
            statusMessage = L10n.tr("session.status.startFailed", default: "Start failed")
            onPhaseChanged?(phase)
            return
        }

        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshTelemetryAndClipboard()
            }
        }
    }

    func reconnect() {
        guard let session else { return }
        releaseInput()
        metalView?.resetPresentation()
        hasCurrentFrame = false
        statusMessage = L10n.tr("session.status.reconnecting", default: "Reconnecting…")
        phase = .reconnecting
        onPhaseChanged?(phase)
        if !mr_client_session_reconnect(session) {
            phase = .failed(L10n.tr("session.error.reconnectFailed", default: "Failed to restart RDP connection"))
            statusMessage = L10n.tr("session.status.reconnectFailed", default: "Reconnect failed")
            onPhaseChanged?(phase)
        }
    }

    func switchBandwidthMode(_ next: BandwidthMode) {
        guard next != bandwidthMode else { return }
        bandwidthMode = next
        if let id = payload.profileID {
            try? profileStore.updateBandwidthMode(next, for: id)
        }
        guard let session else { return }
        releaseInput()
        let mode = next == .low ? MR_CLIENT_BANDWIDTH_LOW : MR_CLIENT_BANDWIDTH_HIGH
        _ = mr_client_session_switch_mode(session, mode)
    }

    func requestResize(width: UInt32, height: UInt32, scalePercent: UInt32) {
        guard let session else { return }
        _ = mr_client_session_request_resize(session, width, height, scalePercent)
    }

    func disconnect() {
        closed = true
        resetStagingRetry()
        telemetryTimer?.invalidate()
        telemetryTimer = nil
        guard let handle = session else { return }
        session = nil
        if let certificateWindow, NSApp.modalWindow === certificateWindow {
            NSApp.abortModal()
        }
        metalView?.resetInputState()
        let closing = ClosingSession(handle: handle)
        // The worker may be waiting for a main-thread certificate decision.
        // Keep the callback target alive until destroy has joined the worker.
        Self.pendingShutdowns.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            closing.finish()
            DispatchQueue.main.async {
                self.selfRetained?.release()
                self.selfRetained = nil
                Self.pendingShutdowns.leave()
            }
        }
    }

    func didPresentFrame() {
        guard session != nil, phase == .connected, !hasCurrentFrame else { return }
        hasCurrentFrame = true
    }

    func setVisible(_ visible: Bool) {
        guard visible != windowVisible else { return }
        windowVisible = visible
        if let session { mr_client_session_set_visible(session, visible) }
        if visible { metalView?.resumePresentation() }
        frameSignal.setVisible(visible)
        if visible { frameSignal.notify() }
    }

    private func resetStagingRetry() {
        stagingRetry?.cancel()
        stagingRetry = nil
        stagingDelayMs = 1
    }

    func consumeFrame(
        lastRenderedGeneration: UInt64,
        consumer: FrameConsumer
    ) -> MRClientGfxResult {
        guard let session, phase == .connected else { return MR_GFX_IDLE }
        let result = withoutActuallyEscaping(consumer) { escapingConsumer in
            var box = FrameConsumerBox(closure: escapingConsumer)
            return withUnsafeMutablePointer(to: &box) { ptr in
                mr_client_session_try_consume_frame(session, lastRenderedGeneration, {
                    pixels, width, height, stride, gen, commitNs, fullRedraw, rects, count, ud in
                    guard let pixels, let rects, let ud else { return }
                    let boxPtr = ud.assumingMemoryBound(to: FrameConsumerBox.self)
                    boxPtr.pointee.closure(pixels, width, height, stride, gen, commitNs, fullRedraw, rects, count)
                }, ptr)
            }
        }
        if result == MR_GFX_BUSY {
            // A static desktop may never signal again. Keep just one fallback
            // and allow the next real paint to beat it to the main queue.
            guard stagingRetry == nil else { return result }
            let work = DispatchWorkItem { [weak self] in
                self?.stagingRetry = nil
                self?.frameSignal.notify()
            }
            stagingRetry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(stagingDelayMs), execute: work)
            stagingDelayMs = min(8, stagingDelayMs * 2)
        } else {
            resetStagingRetry()
        }
        return result
    }

    func sendKey(macKeyCode: UInt16, isDown: Bool) {
        guard let session, phase == .connected else { return }
        _ = mr_client_session_send_key(session, macKeyCode, isDown)
    }

    func releaseInput() {
        metalView?.resetInputState()
        guard let session else { return }
        mr_client_session_release_input(session)
    }

    @discardableResult
    func sendMouseMove(x: UInt16, y: UInt16, hover: Bool = false) -> Bool {
        guard let session, phase == .connected else { return false }
        if hover { return mr_client_session_send_hover(session, x, y) }
        return mr_client_session_send_mouse_move(session, x, y)
    }

    func sendGameMotion(_ motion: GamePointerAnchorEngine.Motion) -> Bool {
        let (x, y) = motion.target
        guard let (cx, cy) = motion.center else { return sendMouseMove(x: x, y: y) }
        guard let session, phase == .connected else { return false }
        return mr_client_session_send_recentered_move(session, cx, cy, x, y)
    }

    func sendMouseButton(button: UInt8, isDown: Bool, x: UInt16, y: UInt16) {
        guard let session, phase == .connected else { return }
        _ = mr_client_session_send_mouse_button(session, button, isDown, x, y)
    }

    func sendWheel(deltaY: Int32, deltaX: Int32, x: UInt16, y: UInt16) {
        guard let session, phase == .connected else { return }
        _ = mr_client_session_send_wheel(session, deltaY, deltaX, x, y)
    }

    func pollClipboard() {
        guard let session, phase == .connected else { return }
        mr_client_session_poll_clipboard(session)
    }

    private func refreshTelemetryAndClipboard() {
        guard let session, phase == .connected else { return }
        pollClipboard()
        var next = telemetry
        next.displayed = metalView?.presentationStats.snapshot(now: CACurrentMediaTime()) ?? .unavailable
        var t = MRClientTelemetry()
        if mr_client_session_try_get_telemetry(session, &t) {
            next.fps = t.fps
            next.bytesPerSec = t.bytesPerSec
            next.transportUDP = t.transportUdpReady
            next.codecLabel = withUnsafeBytes(of: t.codecLabel) { raw in
                let ptr = raw.bindMemory(to: CChar.self).baseAddress!
                return String(cString: ptr)
            }
        }
        if next != telemetry { telemetry = next }
    }

    private static func localizeCoreStatus(_ raw: String) -> String {
        switch raw {
        case "Connecting…":
            return L10n.tr("session.status.connecting", default: "Connecting…")
        case "Reconnecting…":
            return L10n.tr("session.status.reconnecting", default: "Reconnecting…")
        case "Connected":
            return L10n.tr("session.status.connected", default: "Connected")
        case "Disconnected":
            return L10n.tr("session.status.disconnected", default: "Disconnected")
        case "Switching to Low Bandwidth…":
            return L10n.tr("session.status.switchingLow", default: "Switching to Low Bandwidth…")
        case "Switching to High Bandwidth…":
            return L10n.tr("session.status.switchingHigh", default: "Switching to High Bandwidth…")
        case "Connection failed":
            return L10n.tr("session.error.connectionFailed", default: "Connection failed")
        case "Portal connection failed. Reopen the connection from the portal.":
            return L10n.tr("session.error.portalConnectionFailed", default: "Portal connection failed. Reopen the connection from the portal.")
        case "Session disconnected":
            return L10n.tr("session.error.sessionDisconnected", default: "Session disconnected")
        default:
            if raw.hasPrefix("Reconnecting over TCP ("), raw.hasSuffix(")…") {
                let inner = raw.dropFirst("Reconnecting over TCP (".count).dropLast(")…".count)
                let parts = inner.split(separator: "/")
                if parts.count == 2, let attempt = Int(parts[0]), let total = Int(parts[1]) {
                    return L10n.tr("session.status.reconnectingTCPAttempt", default: "Reconnecting over TCP (%d/%d)…", attempt, total)
                }
            } else if raw.hasPrefix("Reconnecting ("), raw.hasSuffix(")…") {
                let inner = raw.dropFirst("Reconnecting (".count).dropLast(")…".count)
                let parts = inner.split(separator: "/")
                if parts.count == 2, let attempt = Int(parts[0]), let total = Int(parts[1]) {
                    return L10n.tr("session.status.reconnectingAttempt", default: "Reconnecting (%d/%d)…", attempt, total)
                }
            }
            return raw
        }
    }

    private func handleStateChange(state: MRClientState, message: String) {
        let localized = Self.localizeCoreStatus(message)
        statusMessage = localized
        switch state {
        case MR_CLIENT_STATE_IDLE:         phase = .idle
        case MR_CLIENT_STATE_CONNECTING:   phase = .connecting
        case MR_CLIENT_STATE_CONNECTED:    phase = .connected
        case MR_CLIENT_STATE_RECONNECTING: phase = .reconnecting
        case MR_CLIENT_STATE_DISCONNECTED: phase = .disconnected
        case MR_CLIENT_STATE_FAILED:       phase = .failed(localized)
        default:                           phase = .failed(localized)
        }
        if phase == .connected {
            // A first paint can be coalesced before the state callback runs.
            frameSignal.notify()
        } else {
            resetStagingRetry()
            metalView?.resetPresentation()
            hasCurrentFrame = false
            if telemetry != Telemetry() { telemetry = Telemetry() }
        }
        onPhaseChanged?(phase)
    }

    nonisolated private func promptCertificateTrustSync(
        host: String,
        port: UInt16,
        commonName: String,
        fingerprint: String,
        isChanged: Bool
    ) -> MRCertDecision {
        let runPrompt: () -> MRCertDecision = {
            MainActor.assumeIsolated {
                guard self.session != nil else { return MR_CERT_REJECT }
                let alert = NSAlert()
                alert.alertStyle = isChanged ? .critical : .informational
                alert.messageText = isChanged
                    ? L10n.tr("cert.title.changed", default: "Remote Host Certificate Changed")
                    : L10n.tr("cert.title.verify", default: "Verify Remote Host Certificate")
                let displayCN = commonName.isEmpty ? L10n.tr("cert.none", default: "(none)") : commonName
                let promptTail = isChanged
                    ? L10n.tr("cert.warning.changed", default: "WARNING: This host's certificate changed since your last trusted connection.")
                    : L10n.tr("cert.prompt.trust", default: "Trust this certificate to continue connecting?")
                alert.informativeText = L10n.tr(
                    "cert.body",
                    default: "Host: %@:%u\nCommon Name: %@\nSHA-256: %@\n\n%@",
                    host,
                    UInt(port),
                    displayCN,
                    fingerprint,
                    promptTail
                )
                alert.addButton(withTitle: L10n.tr("cert.button.trustRemember", default: "Trust & Remember"))
                alert.addButton(withTitle: L10n.tr("cert.button.trustOnce", default: "Trust Once"))
                alert.addButton(withTitle: L10n.tr("common.cancel", default: "Cancel"))

                NSApp.activate(ignoringOtherApps: true)
                self.certificateWindow = alert.window
                defer { self.certificateWindow = nil }
                let response = alert.runModal()
                guard self.session != nil else { return MR_CERT_REJECT }
                if response == .alertFirstButtonReturn {
                    if let id = self.payload.profileID {
                        try? ClientProfileStore().updateTrustedFingerprint(fingerprint, for: id)
                    }
                    return MR_CERT_ACCEPT_PERMANENT
                } else if response == .alertSecondButtonReturn {
                    return MR_CERT_ACCEPT_TEMPORARY
                } else {
                    return MR_CERT_REJECT
                }
            }
        }

        if Thread.isMainThread {
            return runPrompt()
        } else {
            return DispatchQueue.main.sync(execute: runPrompt)
        }
    }

    var resolutionLabel: String {
        let w = Int(remoteSize.width.rounded())
        let h = Int(remoteSize.height.rounded())
        guard w > 0, h > 0 else { return "" }
        return "\(w)×\(h)"
    }

    var telemetryLine: String {
        let displayed = telemetry.displayed
        let rate = displayed.fps.map { "\($0) fps" } ?? "N/A fps"
        let delay = displayed.p95Ms.map { "\($0) ms" } ?? "N/A"
        return "\(rate) · \(formattedRate) · Metal P95 \(delay)"
    }

    var paintRateLine: String {
        let fps = telemetry.fps.map { String($0) } ?? "N/A"
        return "GDI \(fps) fps"
    }

    var formattedRate: String {
        let bytesPerSec = telemetry.bytesPerSec
        guard bytesPerSec >= 0 else { return "—" }
        if bytesPerSec >= 1_000_000 {
            return String(format: "%.1f MB/s", Double(bytesPerSec) / 1_000_000.0)
        }
        return "\(Int((Double(bytesPerSec) / 1000.0).rounded())) KB/s"
    }
}

typealias FrameConsumer = (UnsafePointer<UInt8>, UInt32, UInt32, UInt32, UInt64, UInt64, Bool, UnsafePointer<MRClientDirtyRect>, Int) -> Void

private struct FrameConsumerBox {
    let closure: FrameConsumer
}

private func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let string, !string.isEmpty else { return body(nil) }
    return string.withCString(body)
}

// MARK: - HUD State & Preferences

@MainActor
private final class HUDState: ObservableObject {
    private static let pinnedKey = "client.hud.pinned"
    private static let miniStatsKey = "client.hud.miniStats"

    @Published var barVisible: Bool = true
    @Published var isPinned: Bool {
        didSet { UserDefaults.standard.set(isPinned, forKey: Self.pinnedKey) }
    }
    @Published var showMiniStats: Bool {
        didSet { UserDefaults.standard.set(showMiniStats, forKey: Self.miniStatsKey) }
    }
    @Published var miniStatsExpanded: Bool = false

    init() {
        self.isPinned = UserDefaults.standard.bool(forKey: Self.pinnedKey)
        self.showMiniStats = UserDefaults.standard.bool(forKey: Self.miniStatsKey)
    }
}

// MARK: - Floating Capsule HUD & Mini Telemetry Badge

private enum HUDTheme {
    static let accent = MR.p500
    static let glassFill = Color(red: 0.07, green: 0.07, blue: 0.08, opacity: 0.72)
    static let glassStroke = Color.white.opacity(0.14)
    static let divider = Color.white.opacity(0.14)
    static let primaryText = Color.white.opacity(0.95)
    static let secondaryText = Color.white.opacity(0.68)
    static let tertiaryText = Color.white.opacity(0.46)
}

private struct BandwidthModePillSwitcher: View {
    let selection: BandwidthMode
    let onSelect: (BandwidthMode) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(BandwidthMode.allCases) { mode in
                let active = (selection == mode)
                Button {
                    onSelect(mode)
                } label: {
                    Text(mode.compactLabel)
                        .font(.system(size: 11, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? MR.p900 : HUDTheme.secondaryText)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(
                            active ? HUDTheme.accent : Color.clear,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Color.white.opacity(0.08), in: Capsule())
        .help(L10n.tr("hud.bandwidth.help", default: "Switch between High Bandwidth (AVC444v2 · HiDPI) and Low Bandwidth (AVC420 · 1080p cap)"))
    }
}

private struct HUDIconButton: View {
    let systemName: String
    let active: Bool
    let tint: Color
    let helpText: String
    let action: () -> Void

    init(
        systemName: String,
        active: Bool = false,
        tint: Color = HUDTheme.accent,
        helpText: String,
        action: @escaping () -> Void
    ) {
        self.systemName = systemName
        self.active = active
        self.tint = tint
        self.helpText = helpText
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active ? tint : HUDTheme.primaryText.opacity(0.85))
                .frame(width: 24, height: 22)
                .background(
                    active ? tint.opacity(0.20) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
    }
}

private struct SessionFloatingHUD: View {
    @ObservedObject var bridge: ClientSessionBridge
    @ObservedObject var gameInput: GameInputController
    @ObservedObject var hud: HUDState
    let onTogglePin: () -> Void
    let onToggleFullscreen: () -> Void
    let onDisconnect: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(bridge.payload.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HUDTheme.primaryText)
                    .lineLimit(1)
            }

            dividerBar

            BandwidthModePillSwitcher(selection: bridge.bandwidthMode) { next in
                bridge.switchBandwidthMode(next)
            }

            dividerBar

            if bridge.phase == .connected {
                HStack(spacing: 6) {
                    transportBadge
                    Text(bridge.telemetryLine)
                        .help(L10n.tr("hud.presentation.help", default: "FPS counts remote updates shown in the last second. Metal P95 measures local time from frame staging to display. Network delay is excluded. The rate counts encoded graphics only."))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(HUDTheme.secondaryText)
                        .lineLimit(1)
                        .fixedSize()
                    if !bridge.resolutionLabel.isEmpty || !bridge.codecLabel.isEmpty {
                        let meta = [bridge.resolutionLabel, bridge.codecLabel]
                            .filter { !$0.isEmpty }
                            .joined(separator: " · ")
                        Text(meta)
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(HUDTheme.tertiaryText)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            } else {
                HStack(spacing: 5) {
                    if bridge.phase == .connecting || bridge.phase == .reconnecting {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(bridge.statusMessage)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HUDTheme.secondaryText)
                        .lineLimit(1)
                }
            }

            dividerBar

            HStack(spacing: 3) {
                HUDIconButton(
                    systemName: "gauge.with.dots.needle.bottom.50percent",
                    active: hud.showMiniStats,
                    helpText: L10n.tr("hud.miniStats.help", default: "Toggle corner performance badge (⌃⌥I)")
                ) {
                    hud.showMiniStats.toggle()
                }

                HUDIconButton(
                    systemName: hud.isPinned ? "pin.fill" : "pin",
                    active: hud.isPinned,
                    helpText: L10n.tr("hud.pin.help", default: "Pin or auto-hide top toolbar (⌃⌥H)"),
                    action: onTogglePin
                )

                HUDIconButton(
                    systemName: "gamecontroller.fill",
                    active: gameInput.isPointerLocked,
                    helpText: L10n.tr("hud.gameInput.help", default: "Game mouse lock & system shortcuts (⌃⌥G)")
                ) {
                    gameInput.toggleGameMode()
                }

                Button {
                    bridge.useHiDPI.toggle()
                    bridge.metalView?.useHiDPI = bridge.useHiDPI
                } label: {
                    Text(bridge.useHiDPI ? "HiDPI" : "1x")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(bridge.useHiDPI ? HUDTheme.primaryText : HUDTheme.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("hud.hidpi.help", default: "Toggle native Retina HiDPI vs 1x logical scaling"))

                HUDIconButton(
                    systemName: "arrow.up.left.and.arrow.down.right",
                    helpText: L10n.tr("hud.fullscreen.help", default: "Toggle Full Screen"),
                    action: onToggleFullscreen
                )

                Button(action: onDisconnect) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(HUDTheme.accent)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(L10n.tr("hud.disconnect.help", default: "Disconnect"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background {
            ZStack {
                Capsule().fill(.ultraThinMaterial)
                Capsule().fill(HUDTheme.glassFill)
            }
        }
        .overlay(
            Capsule().strokeBorder(HUDTheme.glassStroke, lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.32), radius: 14, y: 5)
        .environment(\.colorScheme, .dark)
    }

    private var dividerBar: some View {
        Rectangle()
            .fill(HUDTheme.divider)
            .frame(width: 1, height: 14)
    }

    private var transportBadge: some View {
        Text(bridge.transportUDP ? "UDP" : "TCP")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(bridge.transportUDP ? Color.green.opacity(0.95) : HUDTheme.secondaryText)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                (bridge.transportUDP ? Color.green : Color.white).opacity(0.14),
                in: Capsule()
            )
    }

    private var statusColor: Color {
        switch bridge.phase {
        case .connected: return .green
        case .connecting, .reconnecting: return HUDTheme.accent
        case .failed: return .red
        case .idle, .disconnected: return .secondary
        }
    }
}

private struct MiniTelemetryBadge: View {
    @ObservedObject var bridge: ClientSessionBridge
    @ObservedObject var hud: HUDState
    let interactive: Bool

    var body: some View {
        let content = HStack(spacing: 6) {
            Circle()
                .fill(bridge.transportUDP ? Color.green : HUDTheme.accent)
                .frame(width: 5.5, height: 5.5)

            VStack(alignment: .leading, spacing: 2) {
                Text(compactLine)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(HUDTheme.primaryText.opacity(0.90))
                if hud.miniStatsExpanded {
                    Text(bridge.paintRateLine)
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(HUDTheme.secondaryText)
                }
            }
            .fixedSize()

            if hud.miniStatsExpanded {
                if !bridge.resolutionLabel.isEmpty {
                    Text(bridge.resolutionLabel)
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(HUDTheme.secondaryText)
                }
                if !bridge.codecLabel.isEmpty {
                    Text(bridge.codecLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(HUDTheme.secondaryText)
                }
                Text(bridge.bandwidthMode.compactLabel)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(HUDTheme.accent)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background {
            ZStack {
                Capsule().fill(.ultraThinMaterial)
                Capsule().fill(HUDTheme.glassFill)
            }
        }
        .overlay(
            Capsule().strokeBorder(HUDTheme.glassStroke, lineWidth: 0.6)
        )
        .shadow(color: .black.opacity(0.24), radius: 8, y: 3)
        .environment(\.colorScheme, .dark)

        if interactive {
            Button {
                hud.miniStatsExpanded.toggle()
            } label: {
                content
            }
            .buttonStyle(.plain)
            .help(L10n.tr("hud.miniStats.expandHelp", default: "Click to expand/collapse codec details · ⌃⌥I to hide"))
        } else {
            content
                .allowsHitTesting(false)
        }
    }

    private var compactLine: String {
        bridge.telemetryLine + (bridge.transportUDP ? " · UDP" : " · TCP")
    }
}

private struct SessionOverlayContainer: View {
    @ObservedObject var bridge: ClientSessionBridge
    @ObservedObject var gameInput: GameInputController
    @ObservedObject var hud: HUDState
    let onRevealHUD: () -> Void
    let onTogglePin: () -> Void
    let onToggleFullscreen: () -> Void
    let onReconnect: () -> Void
    let onDisconnect: () -> Void

    private var shouldShowFullBar: Bool {
        if gameInput.isPointerLocked { return false }
        if bridge.phase != .connected { return true }
        return hud.isPinned || hud.barVisible
    }

    private var endTitle: String? {
        switch bridge.phase {
        case .failed:
            return L10n.tr("session.interrupted.title", default: "Connection Interrupted")
        case .disconnected:
            return L10n.tr("session.status.disconnected", default: "Disconnected")
        default:
            return nil
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear

            if shouldShowFullBar {
                SessionFloatingHUD(
                    bridge: bridge,
                    gameInput: gameInput,
                    hud: hud,
                    onTogglePin: onTogglePin,
                    onToggleFullscreen: onToggleFullscreen,
                    onDisconnect: onDisconnect
                )
                .padding(.top, 10)
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if bridge.phase == .connected && !gameInput.isPointerLocked {
                // Unobtrusive top-center grabber notch indicating hover-to-reveal toolbar.
                Button(action: onRevealHUD) {
                    Capsule()
                        .fill(Color.white.opacity(0.36))
                        .frame(width: 40, height: 3.5)
                        .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("hud.reveal.help", default: "Hover top edge or press ⌃⌥H to show toolbar"))
            }

            // Corner mini telemetry pill (when enabled and main toolbar is hidden).
            if bridge.phase == .connected && hud.showMiniStats && !shouldShowFullBar {
                HStack {
                    Spacer()
                    MiniTelemetryBadge(
                        bridge: bridge,
                        hud: hud,
                        interactive: !gameInput.isPointerLocked
                    )
                }
                .padding(.top, 10)
                .padding(.trailing, 12)
                .transition(.opacity)
            }

            if gameInput.isPointerLocked {
                Text(L10n.tr("hud.gameInputLocked", default: "Game Input Locked · ⌃⌥G to release"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(HUDTheme.primaryText.opacity(0.90))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background {
                        ZStack {
                            Capsule().fill(.ultraThinMaterial)
                            Capsule().fill(HUDTheme.glassFill)
                        }
                    }
                    .overlay(Capsule().strokeBorder(HUDTheme.glassStroke, lineWidth: 0.6))
                    .padding(.top, 10)
                    .allowsHitTesting(false)
                    .environment(\.colorScheme, .dark)
            }

            if let endTitle {
                VStack(spacing: 12) {
                    Image(systemName: bridge.phase == .disconnected ? "display" : "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(HUDTheme.accent)
                    Text(endTitle)
                        .font(.headline)
                        .foregroundStyle(HUDTheme.primaryText)
                    if case .failed(let reason) = bridge.phase {
                        Text(reason)
                            .font(.callout)
                            .foregroundStyle(HUDTheme.secondaryText)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                    }
                    HStack(spacing: 10) {
                        Button(L10n.tr("common.close", default: "Close"), action: onDisconnect)
                            .buttonStyle(MRSecondaryButtonStyle(compact: false))
                        if bridge.canReconnect {
                            Button(L10n.tr("session.reconnect", default: "Reconnect"), action: onReconnect)
                                .buttonStyle(MRPrimaryButtonStyle())
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(22)
                .frame(maxWidth: 360)
                .background {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.ultraThinMaterial)
                        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(HUDTheme.glassFill)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(HUDTheme.glassStroke, lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.36), radius: 18, y: 8)
                .environment(\.colorScheme, .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if bridge.phase == .connecting || bridge.phase == .reconnecting ||
                      (bridge.phase == .connected && !bridge.hasCurrentFrame) {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text(bridge.phase == .connected
                        ? L10n.tr("session.status.waitingFrame", default: "Waiting for the remote desktop…")
                        : bridge.statusMessage)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(HUDTheme.primaryText)
                }
                .padding(20)
                .background {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.ultraThinMaterial)
                        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(HUDTheme.glassFill)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(HUDTheme.glassStroke, lineWidth: 0.75)
                )
                .environment(\.colorScheme, .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.20), value: shouldShowFullBar)
        .animation(.easeInOut(duration: 0.16), value: hud.showMiniStats)
    }
}

// MARK: - Window Controller

@MainActor
final class SessionWindowController: NSWindowController, NSWindowDelegate {
    let bridge: ClientSessionBridge
    let gameInput = GameInputController()
    private let metalView: MetalSessionView
    private let hudState = HUDState()
    private var revealWork: DispatchWorkItem?
    private var hideWork: DispatchWorkItem?
    private var localEventMonitor: Any?
    private var onCloseCallback: (() -> Void)?

    private static let savedFrameKey = "client.window.frame"

    private static func preferredInitialWindowRect() -> (rect: NSRect, shouldCenter: Bool) {
        if let raw = UserDefaults.standard.string(forKey: savedFrameKey) {
            let saved = NSRectFromString(raw)
            if saved.width >= 640, saved.height >= 480 {
                let onAnyScreen = NSScreen.screens.contains { screen in
                    screen.visibleFrame.intersects(saved)
                }
                if onAnyScreen {
                    return (saved, false)
                }
            }
        }
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vis = screen.visibleFrame
            let w = max(960.0, (vis.width * 0.85).rounded())
            let h = max(600.0, (vis.height * 0.85).rounded())
            let x = (vis.minX + (vis.width - w) / 2.0).rounded()
            let y = (vis.minY + (vis.height - h) / 2.0).rounded()
            return (NSRect(x: x, y: y, width: w, height: h), false)
        }
        return (NSRect(x: 0, y: 0, width: 1280, height: 800), true)
    }

    init(payload: ClientLaunchPayload, credentials: SessionCredentials = .empty, onClose: @escaping () -> Void) {
        self.bridge = ClientSessionBridge(payload: payload, credentials: credentials)
        self.onCloseCallback = onClose

        let initial = Self.preferredInitialWindowRect()
        let contentBounds = NSRect(origin: .zero, size: initial.rect.size)
        let style: NSWindow.StyleMask = [
            .titled, .closable, .miniaturizable, .resizable, .fullSizeContentView
        ]
        let window = NSWindow(
            contentRect: initial.rect,
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        window.title = payload.name
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.backgroundColor = NSColor(calibratedWhite: 0.07, alpha: 1.0)
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.fullScreenPrimary]
        if initial.shouldCenter {
            window.center()
        }

        let metal = MetalSessionView(frame: contentBounds, sessionBridge: bridge)
        metal.autoresizingMask = [.width, .height]
        self.metalView = metal
        self.bridge.metalView = metal

        super.init(window: window)
        window.delegate = self

        metal.gameInput = gameInput
        gameInput.configure(
            window: window,
            onForwardKey: { [weak self] keyCode, isDown in
                self?.bridge.sendKey(macKeyCode: keyCode, isDown: isDown)
            },
            beforeToggle: { [weak self] in
                self?.bridge.releaseInput()
            }
        )

        let container = NSView(frame: contentBounds)
        container.autoresizingMask = [.width, .height]
        container.addSubview(metal)

        let hudRoot = NSHostingView(rootView: SessionOverlayContainer(
            bridge: bridge,
            gameInput: gameInput,
            hud: hudState,
            onRevealHUD: { [weak self] in self?.revealHUDImmediately() },
            onTogglePin: { [weak self] in self?.toggleHUDPin() },
            onToggleFullscreen: { [weak window] in window?.toggleFullScreen(nil) },
            onReconnect: { [weak self] in self?.bridge.reconnect() },
            onDisconnect: { [weak self] in self?.close() }
        ))
        hudRoot.frame = contentBounds
        hudRoot.autoresizingMask = [.width, .height]
        container.addSubview(hudRoot)
        window.contentView = container

        bridge.onPhaseChanged = { [weak self] phase in
            self?.handlePhaseChanged(phase)
        }

        metal.onDesiredResize = { [weak self] w, h, scale in
            self?.bridge.requestResize(width: w, height: h, scalePercent: scale)
        }

        installWindowEventMonitor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func startSession() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(metalView)
        NSApp.activate(ignoringOtherApps: true)

        bridge.setVisible(window?.occlusionState.contains(.visible) == true)
        let scale = window?.backingScaleFactor ?? 2.0
        let useHiDPI = bridge.bandwidthMode == .high
        bridge.useHiDPI = useHiDPI
        metalView.useHiDPI = useHiDPI
        let effectiveScale = useHiDPI ? scale : 1.0
        let w = max(640, UInt32((metalView.bounds.width * effectiveScale).rounded()))
        let h = max(480, UInt32((metalView.bounds.height * effectiveScale).rounded()))
        let scalePct = useHiDPI ? UInt32((scale * 100.0).rounded()) : 100
        bridge.start(initialWidth: w, initialHeight: h, scalePercent: scalePct)
    }

    private func handlePhaseChanged(_ phase: ClientSessionPhase) {
        if phase == .connected {
            if !hudState.isPinned {
                scheduleAutoHide(after: 2.5)
            }
        } else {
            metalView.resetInputState()
            if gameInput.isPointerLocked { gameInput.deactivate() }
            cancelHoverTimers()
            hudState.barVisible = true
        }
    }

    private func installWindowEventMonitor() {
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .keyDown]) { [weak self] event in
            guard let self, let win = self.window, event.window === win else {
                return event
            }
            if event.type == .mouseMoved {
                self.handleWindowMouseMoved(event)
                return event
            }
            if event.type == .keyDown {
                if self.handleHUDShortcut(event) {
                    return nil
                }
            }
            return event
        }
    }

    private func handleHUDShortcut(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.control, .option, .command, .shift])
        guard mods == [.control, .option] else { return false }
        // ⌃⌥I (keyCode 34): toggle corner telemetry badge
        if event.keyCode == 34 {
            hudState.showMiniStats.toggle()
            return true
        }
        // ⌃⌥H (keyCode 4): pin/unpin top toolbar
        if event.keyCode == 4 {
            toggleHUDPin()
            return true
        }
        return false
    }

    private func handleWindowMouseMoved(_ event: NSEvent) {
        guard bridge.phase == .connected,
              !gameInput.isPointerLocked,
              !hudState.isPinned,
              let contentView = window?.contentView else {
            return
        }
        let loc = contentView.convert(event.locationInWindow, from: nil)
        let bounds = contentView.bounds
        let yFromTop = bounds.height - loc.y
        let xFromCenter = abs(loc.x - bounds.width / 2.0)

        let inRevealStrip = (yFromTop >= -2.0 && yFromTop <= 14.0 && xFromCenter <= 340.0)
        let inBarBand = (yFromTop >= -2.0 && yFromTop <= 64.0 && xFromCenter <= 380.0)

        if hudState.barVisible {
            if inBarBand {
                hideWork?.cancel()
                hideWork = nil
            } else if hideWork == nil {
                scheduleAutoHide(after: 1.2)
            }
        } else {
            if inRevealStrip {
                if revealWork == nil {
                    let work = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.revealWork = nil
                        self.hudState.barVisible = true
                    }
                    revealWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
                }
            } else {
                revealWork?.cancel()
                revealWork = nil
            }
        }
    }

    private func revealHUDImmediately() {
        cancelHoverTimers()
        hudState.barVisible = true
    }

    private func toggleHUDPin() {
        hudState.isPinned.toggle()
        cancelHoverTimers()
        if hudState.isPinned {
            hudState.barVisible = true
        } else if bridge.phase == .connected {
            scheduleAutoHide(after: 1.0)
        }
    }

    private func scheduleAutoHide(after seconds: TimeInterval) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hideWork = nil
            if !self.hudState.isPinned && self.bridge.phase == .connected {
                self.hudState.barVisible = false
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func cancelHoverTimers() {
        revealWork?.cancel()
        revealWork = nil
        hideWork?.cancel()
        hideWork = nil
    }

    private func saveWindowFrameIfNormal() {
        guard let win = window, !win.styleMask.contains(.fullScreen) else { return }
        let frame = win.frame
        if frame.width >= 640, frame.height >= 480 {
            UserDefaults.standard.set(NSStringFromRect(frame), forKey: Self.savedFrameKey)
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        bridge.setVisible(window?.isMiniaturized == false && window?.occlusionState.contains(.visible) == true)
    }

    func windowDidMiniaturize(_ notification: Notification) {
        bridge.setVisible(false)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        bridge.setVisible(window?.occlusionState.contains(.visible) == true)
        metalView.flushDeferredResize()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        metalView.scheduleResizeRequest(immediate: true)
        saveWindowFrameIfNormal()
    }

    func windowDidResize(_ notification: Notification) {
        if window?.inLiveResize != true { saveWindowFrameIfNormal() }
    }

    func windowDidMove(_ notification: Notification) {
        if window?.inLiveResize != true { saveWindowFrameIfNormal() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        bridge.pollClipboard()
    }

    func windowDidResignKey(_ notification: Notification) {
        gameInput.deactivate()
        bridge.releaseInput()
    }

    func windowWillMiniaturize(_ notification: Notification) {
        gameInput.deactivate()
        bridge.releaseInput()
    }

    func windowWillClose(_ notification: Notification) {
        saveWindowFrameIfNormal()
        cancelHoverTimers()
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
        gameInput.deactivate()
        bridge.disconnect()
        onCloseCallback?()
        onCloseCallback = nil
    }
}

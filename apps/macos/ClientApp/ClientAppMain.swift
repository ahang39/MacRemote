import AppKit
import SwiftUI

@main
struct MacRemoteClientApp {
    private static func configureBundledOpenSSLModules() {
        guard let frameworksURL = Bundle.main.privateFrameworksURL else { return }
        let modulesURL = frameworksURL.appendingPathComponent("ossl-modules", isDirectory: true)
        let legacyURL = modulesURL.appendingPathComponent("legacy.dylib")
        if FileManager.default.isReadableFile(atPath: legacyURL.path) {
            setenv("OPENSSL_MODULES", modulesURL.path, 1)
        }
        // Bundled OpenSSL's compiled-in default points to the build machine.
        // Use the system CA bundle without disabling certificate verification.
        let caPath = "/private/etc/ssl/cert.pem"
        if getenv("SSL_CERT_FILE") == nil && FileManager.default.isReadableFile(atPath: caPath) {
            setenv("SSL_CERT_FILE", caPath, 0)
        }
    }

    @MainActor static func main() {
        configureBundledOpenSSLModules()
        if CommandLine.arguments.contains("--crypto-self-test") {
            exit(mr_client_crypto_self_test() && mr_client_gateway_self_test() ? 0 : 1)
        }
        let app = NSApplication.shared
        let delegate = ClientAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

@MainActor
final class ClientAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var controllers: [UUID: SessionWindowController] = [:]
    private var quickConnectWindow: NSWindow?
    private var confirmWindows: [UUID: NSWindow] = [:]
    private var launchObserver: NSObjectProtocol?
    private var terminating = false
    private var awaitingShutdown = false
    private let profileStore = ClientProfileStore()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        launchObserver = DistributedNotificationCenter.default().addObserver(
            forName: ClientAppLauncher.openLaunchNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let path = note.object as? String else { return }
            Task { @MainActor in
                self?.consumeAndOpenHandoff(path: path)
            }
        }
        processLaunchArguments(ProcessInfo.processInfo.arguments)
        if controllers.isEmpty && confirmWindows.isEmpty {
            showQuickConnectFallback()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.scheme?.lowercased() == DefaultHandlerService.rdpScheme {
                if let req = RDPLaunchRouter.parseURI(url) {
                    routeExternalRequest(req)
                } else { showConnectionError() }
            } else if url.isFileURL && url.pathExtension.lowercased() == "rdp" {
                if let req = RDPLaunchRouter.parseRDPFile(at: url) {
                    routeExternalRequest(req)
                } else { showConnectionError() }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if awaitingShutdown { return .terminateLater }
        terminating = true
        for controller in controllers.values {
            controller.bridge.disconnect()
        }
        let pending = ClientSessionBridge.pendingShutdowns
        guard pending.wait(timeout: .now()) == .timedOut else { return .terminateNow }
        awaitingShutdown = true
        pending.notify(queue: .main) { [weak self] in self?.finishTermination() }
        // Do not strand Quit on a transport that never returns from teardown.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.finishTermination()
        }
        return .terminateLater
    }

    private func finishTermination() {
        guard awaitingShutdown else { return }
        awaitingShutdown = false
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let launchObserver {
            DistributedNotificationCenter.default().removeObserver(launchObserver)
        }
        for controller in controllers.values {
            controller.bridge.disconnect()
        }
        controllers.removeAll()
    }

    private func consumeAndOpenHandoff(path: String) {
        let allowedDir = ClientProfileStore().launchesDirectory.standardizedFileURL.path
        let candidate = URL(fileURLWithPath: path).standardizedFileURL
        guard candidate.path.hasPrefix(allowedDir + "/") else { return }
        if let payload = try? ClientProfileStore.consumeLaunchPayload(at: candidate) {
            openSession(payload: payload)
        }
    }

    private func processLaunchArguments(_ args: [String]) {
        var idx = 1
        while idx < args.count {
            if args[idx] == "--launch", idx + 1 < args.count {
                let path = args[idx + 1]
                idx += 2
                consumeAndOpenHandoff(path: path)
            } else if args[idx].lowercased().hasPrefix("rdp://") {
                if let req = RDPLaunchRouter.parseURIString(args[idx]) {
                    routeExternalRequest(req)
                }
                idx += 1
            } else if args[idx].lowercased().hasSuffix(".rdp") {
                if let req = RDPLaunchRouter.parseRDPFile(at: URL(fileURLWithPath: args[idx])) {
                    routeExternalRequest(req)
                }
                idx += 1
            } else {
                idx += 1
            }
        }
    }

    private func routeExternalRequest(_ request: ExternalRDPRequest, prefill: ClientLaunchPayload? = nil) {
        let profiles = profileStore.loadProfiles()
        let matchingProfiles = profiles.filter { profile in
            guard let prefill, !prefill.username.isEmpty else { return true }
            return profile.matchesIdentity(host: request.host, port: request.port,
                                           domain: prefill.domain, username: prefill.username)
        }
        let matched = RDPLaunchRouter.isWhitelisted(request, profiles: matchingProfiles)
        let storedPassword = prefill.flatMap { $0.password.isEmpty ? nil : $0.password }
            ?? matched.flatMap { profileStore.loadPassword(for: $0.id) } ?? ""

        // Non-whitelisted hosts, hosts requesting drive redirection, or missing credentials
        // ALWAYS require explicit user confirmation before any network/credential submission.
        if request.canConnect, prefill == nil, request.rdpFilePath == nil || request.requiresPortal,
           let matched, matched.rdpFilePath == nil, !storedPassword.isEmpty, !request.driveRedirectionRequested {
            var updated = matched
            updated.lastUsedAt = Date()
            _ = try? profileStore.upsert(updated)
            var payload = ClientLaunchPayload(profile: updated, password: storedPassword)
            payload.redirectClipboard = request.clipboardRedirectionRequested
            payload.audioLocalPlayback = request.audioLocalPlayback
            openSession(payload: payload, credentials: request.credentials)
            return
        }

        let confirmID = UUID()
        let model = ExternalLaunchConfirmModel(
            request: request,
            profiles: profiles,
            matchedProfile: matched,
            storedPassword: storedPassword,
            prefill: prefill
        )
        let view = ExternalLaunchConfirmationView(
            model: model,
            onConfirm: { [weak self] confirmed, remember in
                guard let self, request.canConnect else { return }
                var payload = confirmed
                if remember && (!request.requiresPortal || !payload.password.isEmpty) {
                    let profile = ClientConnectionProfile(
                        id: payload.profileID ?? UUID(),
                        name: payload.name,
                        host: payload.host,
                        port: payload.port,
                        domain: payload.domain,
                        username: payload.username,
                        bandwidthMode: payload.bandwidthMode,
                        trustedCertFingerprint: payload.trustedCertFingerprint,
                        gateway: payload.gateway,
                        lastUsedAt: Date()
                    )
                    _ = try? self.profileStore.upsert(profile)
                    if !payload.password.isEmpty {
                        self.profileStore.savePassword(payload.password, for: profile.id)
                    }
                } else if request.requiresPortal {
                    // Unchecking remember forgets this account, not another matched account.
                    if !remember, let id = payload.profileID, id == matched?.id {
                        _ = try? self.profileStore.delete(id: id)
                    }
                    payload.profileID = nil
                }
                self.confirmWindows.removeValue(forKey: confirmID)?.close()
                self.openSession(payload: payload, credentials: request.credentials)
            },
            onCancel: { [weak self] in
                self?.confirmWindows.removeValue(forKey: confirmID)?.close()
            }
        )

        quickConnectWindow?.close()
        quickConnectWindow = nil

        let hosting = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: hosting)
        win.delegate = self
        win.title = L10n.tr("client.window.confirmTitle", default: "Confirm RDP Connection")
        win.styleMask = [.titled, .closable]
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        confirmWindows[confirmID] = win
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = confirmWindows.first(where: { $0.value === window })?.key else { return }
        confirmWindows.removeValue(forKey: id)
    }

    private func openSession(payload: ClientLaunchPayload, credentials: SessionCredentials = .empty) {
        guard !terminating else { return }
        // Existing menu-bar imports hand off a path. Parse once in this process,
        // require confirmation of the resolved route, and never pass the file to C.
        if let path = payload.rdpFilePath {
            guard let request = RDPLaunchRouter.parseRDPFile(at: URL(fileURLWithPath: path)),
                  request.host.caseInsensitiveCompare(payload.host) == .orderedSame,
                  request.port == payload.port else {
                showConnectionError()
                return
            }
            routeExternalRequest(request, prefill: payload)
            return
        }
        if let gateway = payload.gateway {
            guard gateway.isSupported,
                  gateway.requiresPortal == (credentials.gatewayAccessToken != nil) else {
                showConnectionError()
                return
            }
        } else if credentials.gatewayAccessToken != nil {
            showConnectionError()
            return
        }
        quickConnectWindow?.close()
        quickConnectWindow = nil

        let sessionID = UUID()
        let controller = SessionWindowController(payload: payload, credentials: credentials) { [weak self] in
            self?.controllers.removeValue(forKey: sessionID)
        }
        controllers[sessionID] = controller
        controller.startSession()
    }

    private func showConnectionError() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr("external.gateway.connectionError", default: "Connection settings changed or authorization is missing. Open the original RDP link or file again.")
        alert.addButton(withTitle: L10n.tr("common.cancel", default: "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func showQuickConnectFallback(
        prefillHost: String = "",
        prefillDomain: String = "",
        prefillUser: String = "",
        rdpFilePath: String? = nil
    ) {
        let view = StandaloneQuickConnectView(
            initialHost: prefillHost,
            initialDomain: prefillDomain,
            initialUser: prefillUser,
            rdpFilePath: rdpFilePath
        ) { [weak self] payload in
            self?.openSession(payload: payload)
        }
        let hosting = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: hosting)
        win.title = L10n.tr("client.window.mainTitle", default: "MacRemote Client")
        win.styleMask = [.titled, .closable, .miniaturizable]
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        quickConnectWindow = win
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L10n.tr("client.menu.quit", default: "Quit MacRemote Client"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        mainMenu.addItem(TextEditingMenu.makeItem())

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: L10n.tr("client.menu.window", default: "Window"))
        let closeItem = NSMenuItem(
            title: L10n.tr("client.menu.closeSession", default: "Close Session Window"),
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        closeItem.keyEquivalentModifierMask = [.control, .option]
        windowMenu.addItem(closeItem)
        windowMenu.addItem(withTitle: L10n.tr("client.menu.minimize", default: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
    }
}

@MainActor
private final class StandaloneQuickConnectModel: ObservableObject {
    @Published var address: String
    @Published var accountType: ClientAccountType
    @Published var domain: String
    @Published var username: String
    @Published var password: String = ""
    @Published var mode: BandwidthMode = .high
    @Published var errorText: String?
    let rdpFilePath: String?

    init(initialHost: String, initialDomain: String, initialUser: String, rdpFilePath: String?) {
        self.address = initialHost
        self.domain = initialDomain
        self.username = initialUser
        self.accountType = (initialDomain.isEmpty && initialUser.isEmpty)
            ? .microsoft
            : ClientAccountType.infer(domain: initialDomain, username: initialUser)
        self.rdpFilePath = rdpFilePath
    }
}

private struct StandaloneQuickConnectView: View {
    @ObservedObject var model: StandaloneQuickConnectModel
    let onConnect: (ClientLaunchPayload) -> Void

    init(
        initialHost: String,
        initialDomain: String,
        initialUser: String,
        rdpFilePath: String?,
        onConnect: @escaping (ClientLaunchPayload) -> Void
    ) {
        self.model = StandaloneQuickConnectModel(
            initialHost: initialHost,
            initialDomain: initialDomain,
            initialUser: initialUser,
            rdpFilePath: rdpFilePath
        )
        self.onConnect = onConnect
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                MRAppTile()
                Text(L10n.tr("client.quickConnect.title", default: "Connect to Remote Computer"))
                    .font(.system(size: 15, weight: .semibold))
            }

            MRGroup {
                MRTextField(placeholder: L10n.tr("connect.hostPlaceholder", default: "Host or IP[:port]"),
                            text: $model.address, onSubmit: connect)
                    .mrRow()

                MRDivider()

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        MRSegmentedControl(
                            options: ClientAccountType.allCases,
                            selection: $model.accountType,
                            title: \.shortLabel
                        )
                        .accessibilityLabel(L10n.tr("connect.accountType", default: "Account type"))
                        MRHelpTip(text: model.accountType.helperHint)
                    }

                    if model.accountType == .domain {
                        HStack(spacing: 8) {
                            MRTextField(placeholder: L10n.tr("connect.domainPlaceholder", default: "Domain (e.g. CORP)"),
                                        text: $model.domain)
                            MRTextField(placeholder: model.accountType.usernamePlaceholder,
                                        text: $model.username)
                        }
                    } else {
                        MRTextField(placeholder: model.accountType.usernamePlaceholder,
                                    text: $model.username)
                            .onChange(of: model.username) { _, value in
                                if model.accountType == .local && value.contains("@") {
                                    model.accountType = .microsoft
                                }
                            }
                    }

                    MRTextField(placeholder: model.accountType.passwordPlaceholder,
                                text: $model.password, secure: true, onSubmit: connect)
                }
                .mrRow(vertical: 12)

                MRDivider()

                VStack(alignment: .leading, spacing: 8) {
                    MRSegmentedControl(
                        options: BandwidthMode.allCases,
                        selection: $model.mode,
                        title: \.shortLabel
                    )
                    .accessibilityLabel(L10n.tr("tab.mode", default: "Mode"))

                    let detail = model.mode == .high
                        ? L10n.tr("client.mode.highDetail", default: "Ultra-smooth LAN · AVC444v2 · RDPEUDP · native HiDPI")
                        : L10n.tr("client.mode.lowDetail", default: "Low-bandwidth smooth · AVC420 · RDPEUDP · 1080p cap")
                    MRSpecChipRow(items: detail.components(separatedBy: " · "))
                }
                .mrRow(vertical: 10)
            }

            if let errorText = model.errorText {
                MRBanner(text: errorText, tone: .error)
            }

            Button(L10n.tr("connect.button", default: "Connect"), action: connect)
                .buttonStyle(MRPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(model.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(18)
        .frame(width: 380)
    }

    private func connect() {
        guard let parsed = ClientEndpointParser.parseAddress(model.address) else {
            model.errorText = L10n.tr("connect.error.invalidAddress", default: "Enter a valid host or IP[:port].")
            return
        }
        let identity = model.accountType.resolve(domain: model.domain, username: model.username)
        let profile = ClientConnectionProfile(
            host: parsed.host,
            port: parsed.port,
            domain: identity.domain,
            username: identity.user,
            bandwidthMode: model.mode,
            rdpFilePath: model.rdpFilePath
        )
        onConnect(ClientLaunchPayload(profile: profile, password: model.password))
    }
}

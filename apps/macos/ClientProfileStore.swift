import AppKit
import Foundation
import Security

enum ClientAccountType: String, CaseIterable, Identifiable, Codable {
    case microsoft
    case local
    case domain

    var id: Self { self }

    var shortLabel: String {
        switch self {
        case .microsoft: L10n.tr("account.microsoft.short", default: "Microsoft")
        case .local: L10n.tr("account.local.short", default: "Local / Mac")
        case .domain: L10n.tr("account.domain.short", default: "Domain")
        }
    }

    var usernamePlaceholder: String {
        switch self {
        case .microsoft: L10n.tr("account.microsoft.userPlaceholder", default: "Email (name@example.com)")
        case .local: L10n.tr("account.local.userPlaceholder", default: "Username")
        case .domain: L10n.tr("account.domain.userPlaceholder", default: "Username")
        }
    }

    var passwordPlaceholder: String {
        switch self {
        case .microsoft: L10n.tr("account.microsoft.passwordPlaceholder", default: "Microsoft password (not PIN)")
        case .local: L10n.tr("account.local.passwordPlaceholder", default: "Password")
        case .domain: L10n.tr("account.domain.passwordPlaceholder", default: "Password")
        }
    }

    var helperHint: String {
        switch self {
        case .microsoft: L10n.tr("account.microsoft.hint", default: "Auto-sets domain MicrosoftAccount · use account password, not Windows Hello PIN.")
        case .local: L10n.tr("account.local.hint", default: "For Windows local accounts or macOS MacRemote hosts (no domain).")
        case .domain: L10n.tr("account.domain.hint", default: "For Active Directory / workgroup domains (DOMAIN\\user).")
        }
    }

    static func infer(domain: String, username: String) -> ClientAccountType {
        let dom = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if dom.caseInsensitiveCompare("MicrosoftAccount") == .orderedSame {
            return .microsoft
        }
        if !dom.isEmpty {
            return .domain
        }
        if user.contains("@") {
            return .microsoft
        }
        return .local
    }

    func resolve(domain rawDomain: String, username rawUsername: String) -> (domain: String, user: String) {
        let split = ClientEndpointParser.splitUserAndDomain(rawUsername, explicitDomain: rawDomain)
        switch self {
        case .microsoft:
            return ("MicrosoftAccount", split.user)
        case .local:
            return ("", split.user)
        case .domain:
            return (split.domain, split.user)
        }
    }
}

/// Non-secret, explicitly authorized RD Gateway routing configuration.
struct GatewayConfiguration: Codable, Equatable {
    let hostname: String
    let port: UInt16
    let usageMethod: UInt32
    let profileUsageMethod: UInt32?
    let credentialsSource: UInt32?
    let useSameCredentials: Bool

    var endpointLabel: String {
        let host = hostname.contains(":") ? "[\(hostname)]" : hostname
        return port == 443 ? host : "\(host):\(port)"
    }

    var requiresPortal: Bool { credentialsSource == 5 }
    var isSupported: Bool {
        !hostname.isEmpty && port > 0 && usageMethod == 1 &&
        hostname.rangeOfCharacter(from: .whitespacesAndNewlines) == nil &&
        hostname.rangeOfCharacter(from: .controlCharacters) == nil &&
        hostname.rangeOfCharacter(from: CharacterSet(charactersIn: "/@\\?#&=")) == nil &&
        (profileUsageMethod == nil || profileUsageMethod == 1) &&
        (requiresPortal ? !useSameCredentials :
            (credentialsSource == nil || credentialsSource == 0 || credentialsSource == 4) && useSameCredentials)
    }
}

struct ClientConnectionProfile: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var host: String
    var port: UInt16
    var domain: String
    var username: String
    var bandwidthMode: BandwidthMode
    var trustedCertFingerprint: String?
    var rdpFilePath: String?
    var gateway: GatewayConfiguration?
    var lastUsedAt: Date?

    init(
        id: UUID = UUID(),
        name: String = "",
        host: String,
        port: UInt16 = 3389,
        domain: String = "",
        username: String = "",
        bandwidthMode: BandwidthMode = .high,
        trustedCertFingerprint: String? = nil,
        rdpFilePath: String? = nil,
        gateway: GatewayConfiguration? = nil,
        lastUsedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.domain = domain
        self.username = username
        self.bandwidthMode = bandwidthMode
        self.trustedCertFingerprint = trustedCertFingerprint
        self.rdpFilePath = rdpFilePath
        self.gateway = gateway
        self.lastUsedAt = lastUsedAt
    }

    var requiresPortal: Bool { gateway?.requiresPortal == true }

    var displayTitle: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? host : trimmed
    }

    static func formatEndpoint(host: String, port: UInt16) -> String {
        guard port != 3389 else { return host }
        let address = host.contains(":") ? "[\(host)]" : host
        return "\(address):\(port)"
    }

    var endpointLabel: String {
        Self.formatEndpoint(host: host, port: port)
    }

    func matchesEndpoint(host: String, port: UInt16) -> Bool {
        self.host.caseInsensitiveCompare(host) == .orderedSame && self.port == port
    }

    func matchesIdentity(host: String, port: UInt16, domain: String, username: String) -> Bool {
        matchesEndpoint(host: host, port: port) &&
        self.domain.caseInsensitiveCompare(domain) == .orderedSame &&
        self.username.caseInsensitiveCompare(username) == .orderedSame
    }

    func revised(
        name: String, host: String, port: UInt16, domain: String, username: String,
        bandwidthMode: BandwidthMode, rdpFilePath: String?
    ) -> Self {
        let sameEndpoint = matchesEndpoint(host: host, port: port)
        return Self(
            id: id, name: name, host: host, port: port, domain: domain,
            username: username, bandwidthMode: bandwidthMode,
            trustedCertFingerprint: sameEndpoint ? trustedCertFingerprint : nil,
            rdpFilePath: sameEndpoint || rdpFilePath != self.rdpFilePath ? rdpFilePath : nil,
            gateway: sameEndpoint && rdpFilePath == self.rdpFilePath ? gateway : nil,
            lastUsedAt: lastUsedAt
        )
    }
}

struct ClientLaunchPayload: Codable, Equatable {
    var profileID: UUID?
    var name: String
    var host: String
    var port: UInt16
    var domain: String
    var username: String
    var password: String
    var bandwidthMode: BandwidthMode
    var trustedCertFingerprint: String?
    var rdpFilePath: String?
    var gateway: GatewayConfiguration?
    var redirectClipboard: Bool?
    var audioLocalPlayback: Bool?

    init(
        profile: ClientConnectionProfile,
        password: String
    ) {
        self.profileID = profile.id
        self.name = profile.displayTitle
        self.host = profile.host
        self.port = profile.port
        self.domain = profile.domain
        self.username = profile.username
        self.password = password
        self.bandwidthMode = profile.bandwidthMode
        self.trustedCertFingerprint = profile.trustedCertFingerprint
        self.rdpFilePath = profile.rdpFilePath
        self.gateway = profile.gateway
        self.redirectClipboard = nil
        self.audioLocalPlayback = nil
    }
}

enum ClientEndpointParser {
    static func parseAddress(_ raw: String, defaultPort: UInt16 = 3389) -> (host: String, port: UInt16)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Handle bracketed IPv6: [::1]:3389
        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            guard !host.isEmpty else { return nil }
            let rest = trimmed[trimmed.index(after: closeIdx)...]
            if rest.isEmpty {
                return (host, defaultPort)
            }
            guard rest.hasPrefix(":"),
                  let port = UInt16(rest.dropFirst()),
                  port > 0 else {
                return nil
            }
            return (host, port)
        }

        // Reject whitespace or control characters in hostnames
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return nil
        }

        let colonCount = trimmed.filter { $0 == ":" }.count
        if colonCount == 1, let sep = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<sep])
            let portStr = String(trimmed[trimmed.index(after: sep)...])
            guard !host.isEmpty, let port = UInt16(portStr), port > 0 else {
                return nil
            }
            return (host, port)
        }
        if colonCount > 1 {
            // Bare IPv6 address without port
            return (trimmed, defaultPort)
        }
        return (trimmed, defaultPort)
    }

    static func splitUserAndDomain(_ rawUser: String, explicitDomain: String) -> (domain: String, user: String) {
        let userTrimmed = rawUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let domTrimmed = explicitDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        if !domTrimmed.isEmpty {
            return (domTrimmed, userTrimmed)
        }
        if let sep = userTrimmed.firstIndex(of: "\\") {
            let d = String(userTrimmed[..<sep])
            let u = String(userTrimmed[userTrimmed.index(after: sep)...])
            return (d, u)
        }
        return ("", userTrimmed)
    }

    struct RDPFilePreview: Equatable {
        var host: String
        var port: UInt16
        var domain: String
        var username: String
    }

    static func previewRDPFile(at url: URL) -> RDPFilePreview? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let text: String
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf16) ?? ""
        } else {
            text = String(data: data, encoding: .utf8) ?? ""
        }
        var rawHost = ""
        var alternateHost = ""
        var serverPort: UInt16 = 3389
        var rawUser = ""
        var rawDomain = ""
        for line in text.components(separatedBy: .newlines) {
            let cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            let parts = cleaned.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let val = parts[2].trimmingCharacters(in: .whitespaces)
            switch key {
            case "full address":
                rawHost = val
            case "alternate full address":
                alternateHost = val
            case "server port":
                guard let port = UInt16(val), port > 0 else { return nil }
                serverPort = port
            case "username":
                rawUser = val
            case "domain":
                rawDomain = val
            default:
                break
            }
        }
        guard let parsed = parseAddress(rawHost.isEmpty ? alternateHost : rawHost, defaultPort: serverPort) else { return nil }
        let identity = splitUserAndDomain(rawUser, explicitDomain: rawDomain)
        return RDPFilePreview(
            host: parsed.host,
            port: parsed.port,
            domain: identity.domain,
            username: identity.user
        )
    }
}

final class ClientProfileStore {
    let directory: URL
    private let keychainService = "dev.macremote.client.credentials"

    static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("MacRemote", isDirectory: true)
    }

    init(directory: URL = ClientProfileStore.defaultDirectory) {
        self.directory = directory
    }

    var profilesURL: URL {
        directory.appendingPathComponent("client-profiles.json")
    }

    var launchesDirectory: URL {
        directory.appendingPathComponent("launches", isDirectory: true)
    }

    func loadProfiles() -> [ClientConnectionProfile] {
        guard let data = try? Data(contentsOf: profilesURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = (try? decoder.decode([ClientConnectionProfile].self, from: data)) ?? []
        return decoded.sorted { lhs, rhs in
            let lDate = lhs.lastUsedAt ?? .distantPast
            let rDate = rhs.lastUsedAt ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle) == .orderedAscending
        }
    }

    func saveProfiles(_ profiles: [ClientConnectionProfile]) throws {
        try ensureDirectory(directory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(profiles)
        let tmp = directory.appendingPathComponent(".client-profiles-\(UUID().uuidString).tmp")
        try data.write(to: tmp, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try FileManager.default.replaceItemAt(profilesURL, withItemAt: tmp)
    }

    func upsert(_ profile: ClientConnectionProfile) throws -> [ClientConnectionProfile] {
        var all = loadProfiles()
        if let idx = all.firstIndex(where: { $0.id == profile.id }) {
            all[idx] = profile
        } else {
            all.insert(profile, at: 0)
        }
        try saveProfiles(all)
        return loadProfiles()
    }

    func updateTrustedFingerprint(_ fingerprint: String, for profileID: UUID) throws {
        var all = loadProfiles()
        guard let idx = all.firstIndex(where: { $0.id == profileID }) else { return }
        all[idx].trustedCertFingerprint = fingerprint
        try saveProfiles(all)
    }

    func updateBandwidthMode(_ mode: BandwidthMode, for profileID: UUID) throws {
        var all = loadProfiles()
        guard let idx = all.firstIndex(where: { $0.id == profileID }) else { return }
        all[idx].bandwidthMode = mode
        try saveProfiles(all)
    }

    func delete(id: UUID) throws -> [ClientConnectionProfile] {
        var all = loadProfiles()
        all.removeAll { $0.id == id }
        try saveProfiles(all)
        deletePassword(for: id)
        return loadProfiles()
    }

    // MARK: - Keychain

    func savePassword(_ password: String, for profileID: UUID) {
        let account = profileID.uuidString
        deletePassword(for: profileID)
        guard !password.isEmpty, let data = password.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    func loadPassword(for profileID: UUID) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: profileID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func deletePassword(for profileID: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: profileID.uuidString,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - One-shot 0600 Launch Handoff (compatible with both ad-hoc and Developer ID builds)

    func writeLaunchPayload(_ payload: ClientLaunchPayload) throws -> URL {
        try ensureDirectory(directory)
        try ensureDirectory(launchesDirectory)
        let url = launchesDirectory.appendingPathComponent("launch-\(UUID().uuidString).json")
        let data = try JSONEncoder().encode(payload)
        FileManager.default.createFile(
            atPath: url.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        )
        return url
    }

    static func consumeLaunchPayload(at url: URL) throws -> ClientLaunchPayload {
        defer {
            // Overwrite and remove one-shot launch file immediately after reading.
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? Int, size > 0,
               let handle = try? FileHandle(forWritingTo: url) {
                try? handle.seek(toOffset: 0)
                try? handle.write(contentsOf: Data(repeating: 0, count: size))
                try? handle.close()
            }
            try? FileManager.default.removeItem(at: url)
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(ClientLaunchPayload.self, from: data)
    }

    private func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }
}

enum ClientAppLauncher {
    static let clientBundleIdentifier = "dev.macremote.client"
    static let openLaunchNotification = Notification.Name("dev.macremote.client.openLaunch")

    static func nestedClientAppURL(mainBundle: Bundle = .main) -> URL? {
        let candidate = mainBundle.bundleURL
            .appendingPathComponent("Contents/Helpers/MacRemoteClient.app", isDirectory: true)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    static func launch(
        payload: ClientLaunchPayload,
        store: ClientProfileStore = ClientProfileStore(),
        completion: @escaping @Sendable (Error?) -> Void
    ) {
        guard let appURL = nestedClientAppURL() else {
            completion(NSError(
                domain: "MacRemoteClientLauncher",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: L10n.tr("client.error.missingHelper", default: "MacRemoteClient.app helper is missing from this bundle.")]
            ))
            return
        }
        let handoffURL: URL
        do {
            handoffURL = try store.writeLaunchPayload(payload)
        } catch {
            completion(error)
            return
        }

        if let running = NSRunningApplication.runningApplications(
            withBundleIdentifier: clientBundleIdentifier
        ).first(where: { !$0.isTerminated }) {
            DistributedNotificationCenter.default().postNotificationName(
                openLaunchNotification,
                object: handoffURL.path,
                userInfo: nil,
                deliverImmediately: true
            )
            running.activate(options: [.activateAllWindows])
            completion(nil)
            return
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        config.arguments = ["--launch", handoffURL.path]

        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
            if error != nil {
                try? FileManager.default.removeItem(at: handoffURL)
            }
            completion(error)
        }
    }
}

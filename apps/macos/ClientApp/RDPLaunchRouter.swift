import AppKit
import Foundation
import SwiftUI

// Session-only data; never part of Codable profiles or launch handoffs.
struct SessionCredentials: Equatable {
    let gatewayAccessToken: String?
    static let empty = SessionCredentials(gatewayAccessToken: nil)
}

struct ExternalRDPRequest: Equatable {
    var sourceLabel: String
    var rdpFilePath: String?
    var host: String
    var port: UInt16
    var domain: String
    var username: String
    var gateway: GatewayConfiguration?
    var credentials: SessionCredentials
    var gatewayHostname: String { gateway?.hostname ?? "" }
    var requiresPortal: Bool { gateway?.requiresPortal == true }
    var canConnect: Bool {
        guard let gateway else { return credentials.gatewayAccessToken == nil }
        return gateway.isSupported && (gateway.requiresPortal == (credentials.gatewayAccessToken != nil))
    }
    var remoteApplicationMode: Bool
    var driveRedirectionRequested: Bool
    var clipboardRedirectionRequested: Bool
    var audioLocalPlayback: Bool

    var endpointLabel: String {
        port == 3389 ? host : "\(host):\(port)"
    }
}

enum RDPLaunchRouter {
    static func parseURI(_ url: URL) -> ExternalRDPRequest? {
        parseURIString(url.absoluteString)
    }

    /// Parse a standard Microsoft `rdp://` URI string into an untrusted external request.
    /// Rejects forbidden schemes (`ms-rd://`, `ms-avd://`) and malformed hostnames.
    static func parseURIString(_ raw: String) -> ExternalRDPRequest? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sepRange = trimmed.range(of: "://") else { return nil }
        let scheme = String(trimmed[..<sepRange.lowerBound]).lowercased()
        guard scheme == DefaultHandlerService.rdpScheme else { return nil }

        // Standard Microsoft rdp:// format:
        // rdp://full%20address=s:host:3389&username=s:CORP\alice&audiomode=i:0
        let body = String(trimmed[sepRange.upperBound...])
        guard !body.isEmpty else { return nil }

        var fields: [String: String] = [:]
        if body.contains("=") {
            for token in body.split(separator: "&", omittingEmptySubsequences: true) {
                let pair = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2 else { continue }
                guard let rawKey = String(pair[0]).removingPercentEncoding,
                      let rawVal = String(pair[1]).removingPercentEncoding else { return nil }
                let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value: String
                if rawVal.count >= 2 {
                    let idx = rawVal.index(rawVal.startIndex, offsetBy: 2)
                    let prefix = rawVal[..<idx].lowercased()
                    if prefix == "s:" || prefix == "i:" || prefix == "b:" {
                        value = String(rawVal[idx...])
                    } else {
                        value = rawVal
                    }
                } else {
                    value = rawVal
                }
                guard fields[key] == nil else { return nil }
                fields[key] = key == "gatewayaccesstoken" ? value : value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else if let url = URL(string: trimmed) {
            // Simple fallback: rdp://[user@]host[:port]
            if let host = url.host, !host.isEmpty {
                let port = url.port.flatMap { ($0 > 0 && $0 <= 65535) ? UInt16($0) : nil } ?? 3389
                fields["full address"] = port == 3389 ? host : "\(host):\(port)"
                if let user = url.user, !user.isEmpty {
                    fields["username"] = user
                }
            }
        }

        return buildRequest(
            fields: fields,
            sourceLabel: L10n.tr("external.source.rdpLink", default: "rdp:// link"),
            rdpFilePath: nil
        )
    }

    static func parseRDPFile(at url: URL) -> ExternalRDPRequest? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let text: String
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf16) ?? ""
        } else {
            text = String(data: data, encoding: .utf8) ?? ""
        }

        var fields: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            let cleaned = line.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            if cleaned.isEmpty || cleaned.hasPrefix("#") || cleaned.hasPrefix(";") { continue }
            let parts = cleaned.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            guard fields[key] == nil else { return nil }
            let val = String(parts[2])
            fields[key] = key == "gatewayaccesstoken" ? val : val.trimmingCharacters(in: .whitespaces)
        }
        return buildRequest(fields: fields, sourceLabel: url.lastPathComponent, rdpFilePath: url.path)
    }

    static func isWhitelisted(
        _ request: ExternalRDPRequest,
        profiles: [ClientConnectionProfile]
    ) -> ClientConnectionProfile? {
        let matches = profiles.filter { profile in
            profile.host.caseInsensitiveCompare(request.host) == .orderedSame &&
            profile.port == request.port &&
            profile.rdpFilePath == nil && profile.gateway == request.gateway &&
            (request.username.isEmpty || profile.username.caseInsensitiveCompare(request.username) == .orderedSame) &&
            (request.domain.isEmpty || profile.domain.caseInsensitiveCompare(request.domain) == .orderedSame)
        }
        return matches.count == 1 ? matches.first : nil
    }

    private static func buildRequest(
        fields: [String: String],
        sourceLabel: String,
        rdpFilePath: String?
    ) -> ExternalRDPRequest? {
        let rawAddr = fields["full address"] ?? fields["alternate full address"] ?? ""
        let defaultPort: UInt16
        if let value = fields["server port"] {
            guard let p = UInt16(value), p > 0 else { return nil }
            defaultPort = p
        } else { defaultPort = 3389 }
        guard let parsed = ClientEndpointParser.parseAddress(rawAddr, defaultPort: defaultPort),
              parsed.host.rangeOfCharacter(from: .controlCharacters) == nil,
              parsed.host.rangeOfCharacter(from: CharacterSet(charactersIn: "/@\\?#&=")) == nil else { return nil }

        let identity = ClientEndpointParser.splitUserAndDomain(
            fields["username"] ?? "",
            explicitDomain: fields["domain"] ?? ""
        )
        let gwHost = fields["gatewayhostname"] ?? ""
        let accessToken = fields["gatewayaccesstoken"].flatMap { $0.isEmpty ? nil : $0 }
        if let accessToken, accessToken.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return nil }
        let usage = fields["gatewayusagemethod"].flatMap { UInt32($0) }
        let profileUsage = fields["gatewayprofileusagemethod"].flatMap { UInt32($0) }
        let source = fields["gatewaycredentialssource"].flatMap { UInt32($0) }
        if fields["gatewayusagemethod"] != nil && usage == nil { return nil }
        if fields["gatewayprofileusagemethod"] != nil && profileUsage == nil { return nil }
        if fields["gatewaycredentialssource"] != nil && source == nil { return nil }
        if let prompt = fields["promptcredentialonce"], prompt != "0" && prompt != "1" { return nil }

        let gateway: GatewayConfiguration?
        if usage == 0 {
            guard accessToken == nil else { return nil }
            gateway = nil
        } else if gwHost.isEmpty {
            guard usage == nil, accessToken == nil, source == nil else { return nil }
            gateway = nil
        } else {
            let gatewayPort: UInt16
            if let value = fields["gatewayport"] {
                guard let p = UInt16(value), p > 0 else { return nil }
                gatewayPort = p
            } else { gatewayPort = 443 }
            guard let address = ClientEndpointParser.parseAddress(gwHost, defaultPort: gatewayPort),
                  !address.host.contains("/"), !address.host.contains("@"),
                  !address.host.contains("\\"), !address.host.contains("?"),
                  !address.host.contains("#"), !address.host.contains("&"),
                  !address.host.contains("="),
                  address.host.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            gateway = GatewayConfiguration(hostname: address.host.lowercased(), port: address.port,
                usageMethod: usage ?? 1, profileUsageMethod: profileUsage,
                credentialsSource: source, useSameCredentials: fields["promptcredentialonce"] == "1")
        }
        let rail = (fields["remoteapplicationmode"] ?? "0") == "1"
        let drives = !(fields["drivestoredirect"] ?? "").isEmpty && fields["drivestoredirect"] != "0"
        let clip = (fields["redirectclipboard"] ?? "1") != "0"
        let audioLocal = (fields["audiomode"] ?? "0") == "0"

        return ExternalRDPRequest(
            sourceLabel: sourceLabel,
            rdpFilePath: rdpFilePath,
            host: parsed.host,
            port: parsed.port,
            domain: identity.domain,
            username: identity.user,
            gateway: gateway,
            credentials: SessionCredentials(gatewayAccessToken: accessToken),
            remoteApplicationMode: rail,
            driveRedirectionRequested: drives,
            clipboardRedirectionRequested: clip,
            audioLocalPlayback: audioLocal
        )
    }
}

@MainActor
final class ExternalLaunchConfirmModel: ObservableObject {
    let request: ExternalRDPRequest
    let matchedProfile: ClientConnectionProfile?
    private let profiles: [ClientConnectionProfile]
    @Published var accountType: ClientAccountType {
        didSet { if oldValue != accountType { password = "" } }
    }
    @Published var domain: String {
        didSet { if oldValue != domain { password = "" } }
    }
    @Published var username: String {
        didSet { if oldValue != username { password = "" } }
    }
    @Published var password: String
    @Published var mode: BandwidthMode
    @Published var remember: Bool

    init(request: ExternalRDPRequest, profiles: [ClientConnectionProfile], matchedProfile: ClientConnectionProfile?, storedPassword: String, prefill: ClientLaunchPayload? = nil) {
        self.request = request
        self.profiles = profiles
        self.matchedProfile = matchedProfile
        let identityPrefill = prefill.flatMap { $0.username.isEmpty ? nil : $0 }
        let resolvedDomain = identityPrefill?.domain ?? (request.domain.isEmpty ? (matchedProfile?.domain ?? "") : request.domain)
        let resolvedUser = identityPrefill?.username ?? (request.username.isEmpty ? (matchedProfile?.username ?? "") : request.username)
        self.domain = resolvedDomain
        self.username = resolvedUser
        let inferredType = ClientAccountType.infer(domain: resolvedDomain, username: resolvedUser)
        self.accountType = inferredType
        let identity = inferredType.resolve(domain: resolvedDomain, username: resolvedUser)
        let matchesSavedAccount = matchedProfile?.matchesIdentity(
            host: request.host, port: request.port, domain: identity.domain, username: identity.user
        ) == true
        self.password = (prefill?.password.isEmpty == false || matchesSavedAccount) ? storedPassword : ""
        self.mode = prefill?.bandwidthMode ?? matchedProfile?.bandwidthMode ?? .high
        self.remember = matchedProfile != nil && (request.requiresPortal || (request.gateway == nil && request.rdpFilePath == nil))
    }

    func makePayload() -> ClientLaunchPayload {
        let identity = accountType.resolve(domain: domain, username: username)
        let existing = profiles.first {
            $0.gateway == request.gateway && $0.rdpFilePath == nil &&
            $0.matchesIdentity(host: request.host, port: request.port, domain: identity.domain, username: identity.user)
        }
        let profile = ClientConnectionProfile(
            id: existing?.id ?? UUID(),
            name: existing?.name ?? request.host,
            host: request.host,
            port: request.port,
            domain: identity.domain,
            username: identity.user,
            bandwidthMode: mode,
            trustedCertFingerprint: existing?.trustedCertFingerprint,
            gateway: request.gateway,
            lastUsedAt: Date()
        )
        var payload = ClientLaunchPayload(profile: profile, password: password)
        payload.redirectClipboard = request.clipboardRedirectionRequested
        payload.audioLocalPlayback = request.audioLocalPlayback
        return payload
    }
}

struct ExternalLaunchConfirmationView: View {
    @ObservedObject var model: ExternalLaunchConfirmModel
    let onConfirm: (ClientLaunchPayload, Bool) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: model.matchedProfile == nil ? "shield.lefthalf.filled" : "checkmark.shield.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(MR.p500, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.matchedProfile == nil
                         ? L10n.tr("external.title.untrusted", default: "Confirm External RDP Connection")
                         : L10n.tr("external.title.saved", default: "Connect to Saved Host"))
                        .font(.system(size: 15, weight: .semibold))
                    Text(L10n.tr("external.source", default: "Source: %@", model.request.sourceLabel))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            MRGroup {
                VStack(alignment: .leading, spacing: 7) {
                    row(L10n.tr("external.row.host", default: "Host"), model.request.endpointLabel)
                    if let gateway = model.request.gateway {
                        row(L10n.tr("external.row.rdGateway", default: "RD Gateway"), gateway.endpointLabel)
                        if gateway.requiresPortal {
                            Text(L10n.tr("external.gateway.portal", default: "Portal authentication · Session only"))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        } else if gateway.useSameCredentials {
                            Text(L10n.tr("external.gateway.sameCredentials", default: "Use the same credentials for the gateway and remote host"))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    row(L10n.tr("external.row.localDrives", default: "Local drives"), model.request.driveRedirectionRequested
                        ? L10n.tr("external.row.drivesBlocked", default: "Requested by file · Blocked for safety")
                        : L10n.tr("external.row.disabled", default: "Disabled"))
                    row(L10n.tr("external.row.clipboard", default: "Clipboard"), model.request.clipboardRedirectionRequested
                        ? L10n.tr("external.row.clipboardEnabled", default: "Enabled after confirm")
                        : L10n.tr("external.row.disabled", default: "Disabled"))
                    if model.request.remoteApplicationMode {
                        row(L10n.tr("external.row.remoteApp", default: "RemoteApp"), L10n.tr("external.row.remoteAppFullDesktop", default: "Requested · Opening full desktop"))
                    }
                }
                .mrRow(vertical: 10)
            }

            if !model.request.canConnect {
                MRBanner(text: L10n.tr("external.gateway.unsupported", default: "Unsupported gateway configuration or missing portal authorization."),
                         tone: .error)
            }

            MRGroup {
                VStack(alignment: .leading, spacing: 8) {
                    Picker(L10n.tr("connect.accountType", default: "Account type"), selection: $model.accountType) {
                        ForEach(ClientAccountType.allCases) { type in
                            Text(type.shortLabel).tag(type)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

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
                                text: $model.password, secure: true, onSubmit: {
                                    if model.request.canConnect {
                                        onConfirm(model.makePayload(), model.remember)
                                    }
                                })

                    Text(model.accountType.helperHint)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .mrRow(vertical: 10)

                MRDivider()

                VStack(alignment: .leading, spacing: 6) {
                    Picker(L10n.tr("session.bandwidthMode", default: "Bandwidth mode"), selection: $model.mode) {
                        ForEach(BandwidthMode.allCases) { option in
                            Text(option.shortLabel).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    Text(model.mode == .high
                         ? L10n.tr("external.mode.highDetail", default: "Ultra-smooth LAN · AVC444v2 · RDPEUDP · HiDPI")
                         : L10n.tr("client.mode.lowDetail", default: "Low-bandwidth smooth · AVC420 · RDPEUDP · 1080p cap"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .mrRow(vertical: 10)

                MRDivider()

                Toggle(model.request.requiresPortal
                       ? L10n.tr("external.rememberCredentials", default: "Remember login credentials")
                       : L10n.tr("external.saveWhitelist", default: "Save host to trusted whitelist"),
                       isOn: $model.remember)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .tint(MR.p500)
                    .mrRow()
            }

            HStack(spacing: 8) {
                Button(L10n.tr("common.cancel", default: "Cancel"), action: onCancel)
                    .buttonStyle(MRSecondaryButtonStyle(compact: false))
                    .keyboardShortcut(.cancelAction)
                Button(L10n.tr("connect.button", default: "Connect")) {
                    onConfirm(model.makePayload(), model.remember)
                }
                .buttonStyle(MRPrimaryButtonStyle())
                .disabled(!model.request.canConnect)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 420)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
        }
    }
}

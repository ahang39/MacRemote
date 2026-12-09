import AppKit
import Foundation
import SwiftUI

struct ExternalRDPRequest: Equatable {
    var sourceLabel: String
    var rdpFilePath: String?
    var host: String
    var port: UInt16
    var domain: String
    var username: String
    var gatewayHostname: String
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
                let rawKey = String(pair[0]).removingPercentEncoding ?? String(pair[0])
                let rawVal = String(pair[1]).removingPercentEncoding ?? String(pair[1])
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
                fields[key] = value.trimmingCharacters(in: .whitespacesAndNewlines)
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
            let cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            if cleaned.isEmpty || cleaned.hasPrefix("#") || cleaned.hasPrefix(";") { continue }
            let parts = cleaned.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let val = parts[2].trimmingCharacters(in: .whitespaces)
            fields[key] = val
        }
        return buildRequest(fields: fields, sourceLabel: url.lastPathComponent, rdpFilePath: url.path)
    }

    static func isWhitelisted(
        _ request: ExternalRDPRequest,
        profiles: [ClientConnectionProfile]
    ) -> ClientConnectionProfile? {
        profiles.first { profile in
            profile.host.caseInsensitiveCompare(request.host) == .orderedSame &&
            profile.port == request.port
        }
    }

    private static func buildRequest(
        fields: [String: String],
        sourceLabel: String,
        rdpFilePath: String?
    ) -> ExternalRDPRequest? {
        let rawAddr = fields["full address"] ?? fields["alternate full address"] ?? ""
        guard let parsed = ClientEndpointParser.parseAddress(rawAddr) else { return nil }

        let identity = ClientEndpointParser.splitUserAndDomain(
            fields["username"] ?? "",
            explicitDomain: fields["domain"] ?? ""
        )
        let gwHost = (fields["gatewayhostname"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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
            gatewayHostname: gwHost,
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
    @Published var accountType: ClientAccountType
    @Published var domain: String
    @Published var username: String
    @Published var password: String
    @Published var mode: BandwidthMode
    @Published var saveToWhitelist: Bool

    init(request: ExternalRDPRequest, matchedProfile: ClientConnectionProfile?, storedPassword: String) {
        self.request = request
        self.matchedProfile = matchedProfile
        let resolvedDomain = request.domain.isEmpty ? (matchedProfile?.domain ?? "") : request.domain
        let resolvedUser = request.username.isEmpty ? (matchedProfile?.username ?? "") : request.username
        self.domain = resolvedDomain
        self.username = resolvedUser
        self.accountType = ClientAccountType.infer(domain: resolvedDomain, username: resolvedUser)
        self.password = storedPassword
        self.mode = matchedProfile?.bandwidthMode ?? .high
        self.saveToWhitelist = (matchedProfile != nil)
    }
}

struct ExternalLaunchConfirmationView: View {
    @ObservedObject var model: ExternalLaunchConfirmModel
    let onConfirm: (ClientLaunchPayload, Bool) -> Void
    let onCancel: () -> Void

    private let accent = Color(red: 0.831, green: 0.529, blue: 0.322)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: model.matchedProfile == nil ? "shield.lefthalf.filled" : "checkmark.shield.fill")
                    .font(.title2)
                    .foregroundStyle(accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.matchedProfile == nil
                         ? L10n.tr("external.title.untrusted", default: "Confirm External RDP Connection")
                         : L10n.tr("external.title.saved", default: "Connect to Saved Host"))
                        .font(.headline)
                    Text(L10n.tr("external.source", default: "Source: %@", model.request.sourceLabel))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                row(L10n.tr("external.row.host", default: "Host"), model.request.endpointLabel)
                if !model.request.gatewayHostname.isEmpty {
                    row(L10n.tr("external.row.rdGateway", default: "RD Gateway"), model.request.gatewayHostname)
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
            .padding(10)
            .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Picker(L10n.tr("connect.accountType", default: "Account type"), selection: $model.accountType) {
                ForEach(ClientAccountType.allCases) { type in
                    Text(type.shortLabel).tag(type)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if model.accountType == .domain {
                HStack(spacing: 8) {
                    TextField(L10n.tr("connect.domainPlaceholder", default: "Domain (e.g. CORP)"), text: $model.domain)
                        .textFieldStyle(.roundedBorder)
                    TextField(model.accountType.usernamePlaceholder, text: $model.username)
                        .textFieldStyle(.roundedBorder)
                }
            } else {
                TextField(model.accountType.usernamePlaceholder, text: $model.username)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: model.username) { _, value in
                        if model.accountType == .local && value.contains("@") {
                            model.accountType = .microsoft
                        }
                    }
            }

            SecureField(model.accountType.passwordPlaceholder, text: $model.password)
                .textFieldStyle(.roundedBorder)

            Text(model.accountType.helperHint)
                .font(.caption2)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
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
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Toggle(L10n.tr("external.saveWhitelist", default: "Save host to trusted whitelist"), isOn: $model.saveToWhitelist)
                .toggleStyle(.checkbox)
                .font(.caption)

            HStack {
                Button(L10n.tr("common.cancel", default: "Cancel"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(L10n.tr("connect.button", default: "Connect")) {
                    let identity = model.accountType.resolve(
                        domain: model.domain, username: model.username
                    )
                    let profile = ClientConnectionProfile(
                        id: model.matchedProfile?.id ?? UUID(),
                        name: model.matchedProfile?.name ?? model.request.host,
                        host: model.request.host,
                        port: model.request.port,
                        domain: identity.domain,
                        username: identity.user,
                        bandwidthMode: model.mode,
                        trustedCertFingerprint: model.matchedProfile?.trustedCertFingerprint,
                        rdpFilePath: model.request.rdpFilePath,
                        lastUsedAt: Date()
                    )
                    onConfirm(ClientLaunchPayload(profile: profile, password: model.password), model.saveToWhitelist)
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 400)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
    }
}

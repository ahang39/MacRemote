import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if !condition() {
        fputs("FAIL (line \(line)): \(message)\n", stderr)
        exit(1)
    }
}

@main
struct TestClientProfileStore {
    static func main() throws {
        // 1. Endpoint parsing
        let p1 = ClientEndpointParser.parseAddress("198.51.100.50")
        check(p1?.host == "198.51.100.50" && p1?.port == 3389, "IPv4 default port")

        let p2 = ClientEndpointParser.parseAddress("workstation.local:3390")
        check(p2?.host == "workstation.local" && p2?.port == 3390, "Hostname custom port")

        let p3 = ClientEndpointParser.parseAddress("[fe80::1]:4489")
        check(p3?.host == "fe80::1" && p3?.port == 4489, "IPv6 bracketed port")

        check(ClientEndpointParser.parseAddress("bad host") == nil, "Reject whitespace")
        check(ClientEndpointParser.parseAddress("host:0") == nil, "Reject port 0")

        let id1 = ClientEndpointParser.splitUserAndDomain("MicrosoftAccount\\user@example.com", explicitDomain: "")
        check(id1.domain == "MicrosoftAccount" && id1.user == "user@example.com", "Split domain\\user")

        // 1b. Windows account type inference & resolution
        check(ClientAccountType.infer(domain: "MicrosoftAccount", username: "user@example.com") == .microsoft, "Infer MicrosoftAccount domain")
        check(ClientAccountType.infer(domain: "", username: "user@example.com") == .microsoft, "Infer email as Microsoft account")
        check(ClientAccountType.infer(domain: "", username: "alice") == .local, "Infer plain user as Local")
        check(ClientAccountType.infer(domain: "CORP", username: "alice") == .domain, "Infer explicit domain")

        let msResolved = ClientAccountType.microsoft.resolve(domain: "stale-host", username: "user@example.com")
        check(msResolved.domain == "MicrosoftAccount" && msResolved.user == "user@example.com", "Microsoft forces MicrosoftAccount domain")
        let localResolved = ClientAccountType.local.resolve(domain: "stale-host", username: "alice")
        check(localResolved.domain == "" && localResolved.user == "alice", "Local clears domain")
        let domResolved = ClientAccountType.domain.resolve(domain: "CORP", username: "alice")
        check(domResolved.domain == "CORP" && domResolved.user == "alice", "Domain preserves explicit domain")

        // 2. Profile persistence + dual bandwidth mode
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macremote-client-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ClientProfileStore(directory: tempDir)
        check(store.loadProfiles().isEmpty, "Empty initial store")

        let profile = ClientConnectionProfile(
            name: "Dev Windows",
            host: "203.0.113.10",
            port: 3389,
            domain: "MicrosoftAccount",
            username: "user@example.com",
            bandwidthMode: .high,
            lastUsedAt: Date()
        )
        let saved = try store.upsert(profile)
        check(saved.count == 1 && saved[0].bandwidthMode == .high, "Upsert LAN profile")

        try store.updateBandwidthMode(.low, for: profile.id)
        try store.updateTrustedFingerprint("AA:BB:CC", for: profile.id)
        let reloaded = store.loadProfiles()
        check(reloaded.count == 1, "Reloaded count")
        check(reloaded[0].bandwidthMode == .low, "Persisted Low-bandwidth mode")
        check(reloaded[0].trustedCertFingerprint == "AA:BB:CC", "Persisted TOFU fingerprint")

        // 3. One-shot 0600 handoff file write + consume + secure deletion
        let payload = ClientLaunchPayload(profile: reloaded[0], password: "test-ephemeral-value")
        let handoffURL = try store.writeLaunchPayload(payload)
        let attrs = try FileManager.default.attributesOfItem(atPath: handoffURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        check(perms == 0o600, "Handoff file permissions must be 0600")

        let consumed = try ClientProfileStore.consumeLaunchPayload(at: handoffURL)
        check(consumed.host == "203.0.113.10" && consumed.bandwidthMode == .low, "Consumed payload matches")
        check(!FileManager.default.fileExists(atPath: handoffURL.path), "Handoff file deleted after consume")

        // Editing must update the original UUID, not create a second computer.
        let original = reloaded[0]
        let renamed = original.revised(
            name: "Renamed", host: original.host, port: original.port,
            domain: original.domain, username: original.username,
            bandwidthMode: .high, rdpFilePath: original.rdpFilePath
        )
        check(renamed.id == original.id && renamed.trustedCertFingerprint == "AA:BB:CC",
              "Rename preserves identity and certificate trust")
        check(original.matchesIdentity(host: original.host, port: original.port,
                                       domain: original.domain, username: original.username),
              "Matching host and account retain the saved password")
        check(!original.matchesIdentity(host: original.host, port: original.port,
                                        domain: "OTHER", username: original.username),
              "Different domain is a different account")
        var imported = renamed
        imported.rdpFilePath = "/tmp/old.rdp"
        let edited = imported.revised(
            name: "", host: "2001:db8::2", port: 3391,
            domain: original.domain, username: original.username,
            bandwidthMode: .low, rdpFilePath: imported.rdpFilePath
        )
        check(edited.id == original.id && edited.name.isEmpty, "Edit preserves UUID and allows clearing nickname")
        check(edited.trustedCertFingerprint == nil && edited.rdpFilePath == nil,
              "Changed endpoint must not reuse certificate trust or stale RDP file")
        check(edited.endpointLabel == "[2001:db8::2]:3391" &&
              ClientConnectionProfile.formatEndpoint(host: "2001:db8::2", port: 3391) == "[2001:db8::2]:3391" &&
              ClientConnectionProfile.formatEndpoint(host: "2001:db8::2", port: 3389) == "2001:db8::2" &&
              ClientEndpointParser.parseAddress(edited.endpointLabel)?.port == 3391,
              "Custom IPv6 port round-trips through edit form")
        check(!original.matchesIdentity(host: edited.host, port: edited.port,
                                        domain: edited.domain, username: edited.username),
              "Changed endpoint must not silently reuse the saved password")
        let updatedProfiles = try store.upsert(edited)
        check(updatedProfiles.count == 1 && updatedProfiles[0].id == original.id &&
              updatedProfiles[0].host == edited.host, "Edit replaces the saved computer")
        let deletedProfiles = try store.delete(id: original.id)
        check(deletedProfiles.isEmpty && store.loadProfiles().isEmpty, "Deleted computer stays deleted")

        // 4. RDP file preview parsing (UTF-8)
        let rdpURL = tempDir.appendingPathComponent("sample.rdp")
        let rdpText = """
        full address:s:198.51.100.9:3391
        username:s:CORP\\alice
        smart sizing:i:1
        """
        try rdpText.write(to: rdpURL, atomically: true, encoding: .utf8)
        let preview = ClientEndpointParser.previewRDPFile(at: rdpURL)
        check(preview?.host == "198.51.100.9" && preview?.port == 3391, "Preview host/port")
        check(preview?.domain == "CORP" && preview?.username == "alice", "Preview domain/user")

        print("test_client_profile_store: PASS")
    }
}

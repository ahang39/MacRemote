import Foundation

@main
struct TestClientConnectViewModel {
    @MainActor static func main() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macremote-connect-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClientProfileStore(directory: directory)
        let first = ClientConnectionProfile(name: "First", host: "old.example.test", username: "alice")
        let second = ClientConnectionProfile(name: "Second", host: "other.example.test", username: "bob")
        _ = try store.upsert(first)
        _ = try store.upsert(second)
        let model = ClientConnectViewModel(store: store)

        model.loadIntoQuickConnect(first)
        model.address = second.host.uppercased()
        model.username = second.username
        model.connectQuick()
        precondition(model.editingProfileID == first.id && model.errorText != nil, "Reject duplicate edit")
        precondition(store.loadProfiles().contains(first), "Duplicate edit must not change saved profile")

        model.password = "synthetic-unsaved-password"
        model.profileName = "Unsaved nickname"
        model.saveProfile = true
        model.requestDelete(second)
        let invalid = directory.appendingPathComponent("invalid.rdp")
        try "not an RDP file".write(to: invalid, atomically: true, encoding: .utf8)
        model.importRDPFile(at: invalid)
        precondition(model.editingProfileID == first.id, "Invalid import must preserve current edit")

        let rdp = directory.appendingPathComponent("new.rdp")
        try "full address:s:[2001:db8::3]:3391\nusername:s:CORP\\charlie\n".write(to: rdp, atomically: true, encoding: .utf8)
        model.importRDPFile(at: rdp)
        precondition(model.editingProfileID == nil && model.pendingDeleteProfileID == nil, "Import starts a new connection")
        precondition(model.password.isEmpty && model.profileName.isEmpty && !model.saveProfile, "Import clears old credentials and save intent")
        precondition(model.address == "[2001:db8::3]:3391" && model.domain == "CORP" && model.username == "charlie", "Imported endpoint and account")
        precondition(model.rdpFilePath == rdp.path && model.errorText == nil, "Import succeeds")
        precondition(store.loadProfiles().count == 2, "Import does not write saved profiles")
        // Portal records share the existing profile store but are not launchable favorites.
        let portal = ClientConnectionProfile(
            name: "Portal", host: first.host, domain: first.domain, username: first.username,
            gateway: GatewayConfiguration(hostname: "gateway.example.test", port: 443,
                                          usageMethod: 1, profileUsageMethod: 1,
                                          credentialsSource: 5, useSameCredentials: false)
        )
        _ = try store.upsert(portal)
        model.reloadProfiles()
        precondition(Set(model.savedComputers.map(\.id)) == Set([first.id, second.id]), "Saved computers exclude portal records")
        precondition(model.portalCredentials.map(\.id) == [portal.id], "Portal credentials appear separately")
        model.loadIntoQuickConnect(portal)
        precondition(model.editingProfileID == nil, "Portal credentials cannot be edited into a direct route")
        model.connectSaved(portal)
        precondition(!model.isLaunching, "Portal credentials cannot start a connection without a portal launch")
        model.requestDelete(portal)
        model.deleteProfile(portal)
        precondition(model.portalCredentials.isEmpty && model.savedComputers.count == 2,
                     "Forgetting a portal credential leaves ordinary computers unchanged")
        print("test_client_connect_view_model: PASS")
    }
}

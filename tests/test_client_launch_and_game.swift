import AppKit
import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if !condition() {
        fputs("FAIL (line \(line)): \(message)\n", stderr)
        exit(1)
    }
}

@main
struct TestClientLaunchAndGame {
    @MainActor static func main() throws {
        // 1. Standard Microsoft rdp:// URI parsing (raw and percent-encoded colons)
        let rawURI = "rdp://full%20address=s:203.0.113.42:3390&username=s:CORP%5Calice&gatewayhostname=s:gw.example.com&drivestoredirect=s:*&remoteapplicationmode=i:1"
        let parsed = RDPLaunchRouter.parseURIString(rawURI)
        check(parsed != nil, "Valid rdp:// URI should parse")
        check(parsed?.host == "203.0.113.42" && parsed?.port == 3390, "Host and port from rdp://")
        check(parsed?.domain == "CORP" && parsed?.username == "alice", "Domain and user from rdp://")
        check(parsed?.gatewayHostname == "gw.example.com", "Gateway extracted")
        check(parsed?.driveRedirectionRequested == true, "Drive redirection flagged for safety block")
        check(parsed?.remoteApplicationMode == true, "RAIL flag detected")

        let encodedURL = URL(string: "rdp://full%20address=s%3A203.0.113.42%3A3390&username=s%3Aalice")!
        let parsedEncoded = RDPLaunchRouter.parseURI(encodedURL)
        check(parsedEncoded?.host == "203.0.113.42" && parsedEncoded?.port == 3390 && parsedEncoded?.username == "alice",
              "Percent-encoded rdp:// URL should parse")

        // 2. Simple rdp://host fallback
        let simple = RDPLaunchRouter.parseURI(URL(string: "rdp://bob@198.51.100.12:4489")!)
        check(simple?.host == "198.51.100.12" && simple?.port == 4489 && simple?.username == "bob", "Simple rdp://")

        // 3. Forbidden AVD / Windows 365 schemes MUST be rejected
        check(RDPLaunchRouter.parseURIString("ms-rd://subscribe?url=https://example.com") == nil, "Reject ms-rd://")
        check(RDPLaunchRouter.parseURIString("ms-avd://connect") == nil, "Reject ms-avd://")

        // 4. UTF-16LE .rdp file parsing + whitelist check
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macremote-phase2-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let rdpFile = tmpDir.appendingPathComponent("corp.rdp")
        let rdpContent = "full address:s:198.51.100.77\r\nusername:s:DEMO\\tester\r\ndrivestoredirect:s:\r\n"
        try rdpContent.data(using: .utf16LittleEndian)!.write(to: rdpFile)
        // Prepend UTF-16LE BOM
        var bomData = Data([0xFF, 0xFE])
        bomData.append(rdpContent.data(using: .utf16LittleEndian)!)
        try bomData.write(to: rdpFile)

        let fileReq = RDPLaunchRouter.parseRDPFile(at: rdpFile)
        check(fileReq?.host == "198.51.100.77" && fileReq?.port == 3389, "UTF-16 .rdp host")
        check(fileReq?.domain == "DEMO" && fileReq?.username == "tester", "UTF-16 .rdp identity")
        check(fileReq?.driveRedirectionRequested == false, "Empty drivestoredirect is false")

        let savedProfiles = [
            ClientConnectionProfile(host: "198.51.100.77", port: 3389, domain: "DEMO", username: "tester"),
        ]
        check(RDPLaunchRouter.isWhitelisted(fileReq!, profiles: savedProfiles) != nil, "Whitelisted host matched")
        check(RDPLaunchRouter.isWhitelisted(parsed!, profiles: savedProfiles) == nil, "Unknown host not whitelisted")

        // RD Gateway: public synthetic fixture, never an actual session credential.
        let gatewayURI = "rdp://full%20address=s:desktop.example.com&server%20port=i:3391&gatewayhostname=s:GW.example.com:444&gatewaycredentialssource=i:5&gatewayprofileusagemethod=i:1&gatewayusagemethod=i:1&gatewayaccesstoken=s:fixture%2Bvalue%3D"
        let portal = RDPLaunchRouter.parseURIString(gatewayURI)!
        check(portal.canConnect, "Explicit portal gateway supported")
        check(portal.port == 3391 && portal.gateway?.port == 444, "Separate target and gateway ports")
        check(portal.gatewayHostname == "gw.example.com", "Gateway canonicalized")
        check(portal.credentials.gatewayAccessToken == "fixture+value=", "Preserve decoded opaque value")
        let portalProfile = ClientConnectionProfile(host: portal.host, port: portal.port, gateway: portal.gateway)
        let portalPayload = ClientLaunchPayload(profile: portalProfile, password: "")
        let json = String(data: try JSONEncoder().encode(portalPayload), encoding: .utf8)!
        check(!json.contains("fixture") && !json.contains("gatewayAccessToken"), "No runtime credential in handoff")
        check(RDPLaunchRouter.isWhitelisted(portal, profiles: [portalProfile]) != nil, "Exact route trusted")
        let direct = ClientConnectionProfile(host: portal.host, port: portal.port)
        check(RDPLaunchRouter.isWhitelisted(portal, profiles: [direct]) == nil, "Direct trust cannot authorize gateway")
        // A fresh portal launch must resolve the same remembered account, not the old token.
        let remembered = ClientConnectionProfile(
            host: portal.host, port: portal.port, domain: "DEMO", username: "alice", gateway: portal.gateway
        )
        let fresh = RDPLaunchRouter.parseURIString(gatewayURI.replacingOccurrences(of: "fixture%2Bvalue%3D", with: "fixture-new"))!
        check(fresh.credentials != portal.credentials, "Fresh portal authorization differs")
        check(RDPLaunchRouter.isWhitelisted(fresh, profiles: [remembered])?.id == remembered.id,
              "Remembered credentials match independently of portal authorization")
        let form = ExternalLaunchConfirmModel(request: fresh, profiles: [remembered], matchedProfile: remembered,
                                              storedPassword: "synthetic-password")
        check(form.remember && form.username == "alice" && form.domain == "DEMO" &&
              form.password == "synthetic-password", "Remembered portal account is prefilled")
        check(form.makePayload().profileID == remembered.id, "Same account retains credential ID")
        form.username = "bob"
        check(form.password.isEmpty && form.makePayload().profileID != remembered.id,
              "Changing account clears old password and uses a different ID")
        let another = ClientConnectionProfile(
            host: portal.host, port: portal.port, domain: "DEMO", username: "bob", gateway: portal.gateway
        )
        check(RDPLaunchRouter.isWhitelisted(fresh, profiles: [remembered, another]) == nil,
              "Ambiguous accounts must not automatically choose a saved password")
        let explicit = RDPLaunchRouter.parseURIString(gatewayURI + "&username=s:DEMO%5Cbob")!
        check(RDPLaunchRouter.isWhitelisted(explicit, profiles: [remembered, another])?.id == another.id,
              "Explicit account selects only its own credential")
        let selected = ExternalLaunchConfirmModel(request: fresh, profiles: [remembered, another],
                                                  matchedProfile: nil, storedPassword: "")
        selected.accountType = .domain
        selected.domain = "DEMO"
        selected.username = "bob"
        check(selected.makePayload().profileID == another.id && selected.password.isEmpty,
              "Explicit selection reuses record ID without borrowing another password")
        let differentPort = RDPLaunchRouter.parseURIString(gatewayURI.replacingOccurrences(of: ":444", with: ":445"))!
        check(RDPLaunchRouter.isWhitelisted(differentPort, profiles: [portalProfile]) == nil, "Gateway port changes require confirmation")
        let noToken = RDPLaunchRouter.parseURIString(gatewayURI.components(separatedBy: "&gatewayaccesstoken=").first!)!
        check(!noToken.canConnect, "Missing portal credential fails closed")
        let unsupported = RDPLaunchRouter.parseURIString(gatewayURI.replacingOccurrences(of: "gatewayusagemethod=i:1", with: "gatewayusagemethod=i:3"))!
        check(!unsupported.canConnect, "Unsupported gateway usage never silently connects direct")
        check(RDPLaunchRouter.parseURIString(gatewayURI + "&gatewayhostname=s:other.example.com") == nil,
              "Reject duplicate routing fields")
        let directExplicit = RDPLaunchRouter.parseURIString("rdp://full%20address=s:desktop.example.com:3389&server%20port=i:3391&gatewayhostname=s:gw.example.com&gatewayusagemethod=i:0")!
        check(directExplicit.port == 3389 && directExplicit.gateway == nil && directExplicit.canConnect,
              "Explicit target port and direct mode preserved")
        let sameCredentials = RDPLaunchRouter.parseURIString("rdp://full%20address=s:desktop.example.com&gatewayhostname=s:gw.example.com&gatewayusagemethod=i:1&gatewaycredentialssource=i:0&promptcredentialonce=i:1")!
        check(sameCredentials.canConnect && sameCredentials.gateway?.useSameCredentials == true,
              "Only explicitly authorized same-credential gateway supported")
        let gatewayFile = tmpDir.appendingPathComponent("gateway.rdp")
        try "full address:s:desktop.example.com\r\nserver port:i:3391\r\ngatewayhostname:s:gw.example.com\r\ngatewayusagemethod:i:1\r\ngatewaycredentialssource:i:5\r\ngatewayaccesstoken:s:fixture+value=\r\n".write(to: gatewayFile, atomically: true, encoding: .utf8)
        let gatewayFileRequest = RDPLaunchRouter.parseRDPFile(at: gatewayFile)!
        check(gatewayFileRequest.canConnect && gatewayFileRequest.port == 3391 &&
              gatewayFileRequest.gateway?.port == 443, "File route and default gateway port")
        check(ClientEndpointParser.previewRDPFile(at: gatewayFile)?.port == 3391, "File preview uses same target port")

        // 5. Verify ClientApp Info.plist does NOT register ms-rd or ms-avd
        let plistPath = CommandLine.arguments.count > 1
            ? CommandLine.arguments[1]
            : "apps/macos/ClientApp/Info.plist"
        let plistText = try String(contentsOfFile: plistPath, encoding: .utf8)
        check(plistText.contains("<string>rdp</string>"), "Info.plist registers rdp scheme")
        check(plistText.contains("com.microsoft.rdc.rdp"), "Info.plist registers .rdp UTI")
        check(!plistText.contains("ms-rd"), "Info.plist MUST NOT register ms-rd")
        check(!plistText.contains("ms-avd"), "Info.plist MUST NOT register ms-avd")

        // 6. GamePointerAnchorEngine relative delta & edge recenter
        var engine = GamePointerAnchorEngine(width: 1920, height: 1080)
        check(engine.currentPoint == (960, 540), "Starts centered")

        let step1 = engine.applyDelta(dx: 25, dy: -15)
        check(step1.count == 1 && step1[0] == (985, 525), "Normal delta emits 1 point")

        // Drive past right edge -> must recenter first, then emit delta from center
        let edgePush = engine.applyDelta(dx: 950, dy: 0)
        check(edgePush.count == 2, "Edge crossing emits recenter + offset")
        check(edgePush[0] == (960, 540), "First point recenters to middle")
        check(edgePush[1].0 > 960, "Second point applies delta from center")

        // 7. GameShortcutPolicy: intercept Cmd+Tab, never intercept Ctrl+Opt+G
        check(GameShortcutPolicy.shouldInterceptSystemShortcut(keyCode: 0x30, flags: .maskCommand), "Intercept Cmd+Tab")
        check(GameShortcutPolicy.shouldInterceptSystemShortcut(keyCode: 0x31, flags: .maskAlternate), "Intercept Opt+Space")
        check(!GameShortcutPolicy.shouldInterceptSystemShortcut(keyCode: 0x05, flags: [.maskControl, .maskAlternate]),
              "Never intercept Ctrl+Opt+G toggle")
        check(GameShortcutPolicy.isPointerLockToggle(keyCode: 0x05, flags: [.control, .option]), "Detect Ctrl+Opt+G")
        check(!GameShortcutPolicy.isPointerLockToggle(keyCode: 0x05, flags: [.command, .option]), "Reject Cmd+Opt+G")

        // 8. MacToWindowsShortcutMapper: Cmd+C -> Ctrl+C without LWin/Start popup; Cmd+E -> lazy LWin+E; Game mode raw
        var mapper = MacToWindowsShortcutMapper()
        check(mapper.handleFlagsChanged(keyCode: 0x37, flags: [.command], remapEnabled: true).isEmpty,
              "Cmd down deferred in normal mode")
        let copyDown = mapper.handleKeyDown(keyCode: 0x08, flags: [.command], remapEnabled: true)
        check(copyDown.count == 2 && copyDown[0] == (0x3B, true) && copyDown[1] == (0x08, true),
              "Cmd+C translates to LCtrl+C down")
        let copyUp = mapper.handleKeyUp(keyCode: 0x08, remapEnabled: true)
        check(copyUp.count == 2 && copyUp[0] == (0x08, false) && copyUp[1] == (0x3B, false),
              "Cmd+C release emits C up then LCtrl up")
        check(mapper.handleFlagsChanged(keyCode: 0x37, flags: [], remapEnabled: true).isEmpty,
              "Cmd release after Ctrl-translated combo emits no LWin")

        // Cmd+E lazily forwards LWin
        _ = mapper.handleFlagsChanged(keyCode: 0x37, flags: [.command], remapEnabled: true)
        let expDown = mapper.handleKeyDown(keyCode: 0x0E, flags: [.command], remapEnabled: true)
        check(expDown.count == 2 && expDown[0] == (0x37, true) && expDown[1] == (0x0E, true),
              "Cmd+E lazily emits LWin+E")
        let expUp = mapper.handleKeyUp(keyCode: 0x0E, remapEnabled: true)
        check(expUp.count == 1 && expUp[0] == (0x0E, false), "Cmd+E key up")
        let cmdUp = mapper.handleFlagsChanged(keyCode: 0x37, flags: [], remapEnabled: true)
        check(cmdUp.count == 1 && cmdUp[0] == (0x37, false), "Cmd release after LWin combo emits LWin up")

        // Game mode forwards raw Command immediately without Ctrl translation
        let rawCmdDown = mapper.handleFlagsChanged(keyCode: 0x37, flags: [.command], remapEnabled: false)
        check(rawCmdDown.count == 1 && rawCmdDown[0] == (0x37, true), "Game mode forwards raw Cmd down")
        let rawCDown = mapper.handleKeyDown(keyCode: 0x08, flags: [.command], remapEnabled: false)
        check(rawCDown.count == 1 && rawCDown[0] == (0x08, true), "Game mode forwards raw C down")

        print("test_client_launch_and_game: PASS")
    }
}

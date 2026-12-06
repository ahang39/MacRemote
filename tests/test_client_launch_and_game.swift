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
    static func main() throws {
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
            ClientConnectionProfile(host: "198.51.100.77", port: 3389, username: "tester"),
        ]
        check(RDPLaunchRouter.isWhitelisted(fileReq!, profiles: savedProfiles) != nil, "Whitelisted host matched")
        check(RDPLaunchRouter.isWhitelisted(parsed!, profiles: savedProfiles) == nil, "Unknown host not whitelisted")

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

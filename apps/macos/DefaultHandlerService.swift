import AppKit
import Foundation
import UniformTypeIdentifiers

enum DefaultHandlerOwner: Equatable {
    case macRemote
    case windowsApp(URL)
    case other(name: String, url: URL)
    case unassigned

    var displayName: String {
        switch self {
        case .macRemote: return "MacRemote"
        case .windowsApp: return "Windows App"
        case .other(let name, _): return name
        case .unassigned: return L10n.tr("handler.owner.unassigned", default: "Not set")
        }
    }

    var isMacRemote: Bool {
        if case .macRemote = self { return true }
        return false
    }
}

struct DefaultHandlerSnapshot: Equatable {
    let rdpFileOwner: DefaultHandlerOwner
    let rdpSchemeOwner: DefaultHandlerOwner
    let windowsAppURL: URL?

    var isFullyTakenOver: Bool {
        rdpFileOwner.isMacRemote && rdpSchemeOwner.isMacRemote
    }

    var summaryLabel: String {
        if isFullyTakenOver {
            return L10n.tr("handler.summary.takenOver", default: "MacRemote opens .rdp files & rdp://")
        }
        if rdpFileOwner == rdpSchemeOwner {
            return L10n.tr("handler.summary.single", default: "Currently: %@", rdpFileOwner.displayName)
        }
        return L10n.tr(
            "handler.summary.split",
            default: ".rdp → %@ · rdp:// → %@",
            rdpFileOwner.displayName,
            rdpSchemeOwner.displayName
        )
    }
}

final class DefaultHandlerService {
    static let rdpScheme = "rdp"
    static let rdpUTIIdentifier = "com.microsoft.rdc.rdp"
    static let windowsAppBundleIdentifiers: Set<String> = [
        "com.microsoft.rdc.macos",
        "com.microsoft.rdc.osx.beta",
    ]
    // Explicitly forbidden schemes in Phase 2 (AVD / Windows 365 require Entra ID & broker).
    static let forbiddenSchemes: Set<String> = ["ms-rd", "ms-avd"]

    private static var rdpContentType: UTType {
        UTType(rdpUTIIdentifier) ?? UTType(filenameExtension: "rdp") ?? .data
    }

    private static var probeSchemeURL: URL {
        URL(string: "\(rdpScheme)://probe.invalid")!
    }

    static func inspect() -> DefaultHandlerSnapshot {
        let ws = NSWorkspace.shared
        let fileApp = ws.urlForApplication(toOpen: rdpContentType)
        let schemeApp = ws.urlForApplication(toOpen: probeSchemeURL)
        let winApp = locateWindowsApp()
        return DefaultHandlerSnapshot(
            rdpFileOwner: classify(appURL: fileApp),
            rdpSchemeOwner: classify(appURL: schemeApp),
            windowsAppURL: winApp
        )
    }

    static func classify(appURL: URL?) -> DefaultHandlerOwner {
        guard let appURL else { return .unassigned }
        let bundleID = Bundle(url: appURL)?.bundleIdentifier ?? ""
        if bundleID == ClientAppLauncher.clientBundleIdentifier ||
            bundleID == "dev.macremote.app" ||
            appURL.lastPathComponent == "MacRemoteClient.app" {
            return .macRemote
        }
        if windowsAppBundleIdentifiers.contains(bundleID) ||
            appURL.lastPathComponent.localizedCaseInsensitiveContains("Windows App") ||
            appURL.lastPathComponent.localizedCaseInsensitiveContains("Microsoft Remote Desktop") {
            return .windowsApp(appURL)
        }
        let name = appURL.deletingPathExtension().lastPathComponent
        return .other(name: name.isEmpty ? appURL.lastPathComponent : name, url: appURL)
    }

    static func locateWindowsApp() -> URL? {
        let ws = NSWorkspace.shared
        for bundleID in windowsAppBundleIdentifiers {
            if let url = ws.urlForApplication(withBundleIdentifier: bundleID) {
                return url
            }
        }
        let standardPaths = [
            "/Applications/Windows App.app",
            "/Applications/Microsoft Remote Desktop.app",
        ]
        for path in standardPaths where FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    static func takeOverDefaults(
        clientAppURL: URL? = ClientAppLauncher.nestedClientAppURL(),
        completion: @escaping @Sendable (Error?) -> Void
    ) {
        guard let clientAppURL else {
            completion(NSError(
                domain: "MacRemoteDefaultHandler",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: L10n.tr("handler.error.missingClient", default: "MacRemoteClient.app helper was not found.")]
            ))
            return
        }
        applyDefaultApplication(at: clientAppURL, completion: completion)
    }

    static func restoreWindowsApp(completion: @escaping @Sendable (Error?) -> Void) {
        guard let winApp = locateWindowsApp() else {
            completion(NSError(
                domain: "MacRemoteDefaultHandler",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: L10n.tr("handler.error.missingWindowsApp", default: "Windows App is not installed in /Applications.")]
            ))
            return
        }
        applyDefaultApplication(at: winApp, completion: completion)
    }

    private static func applyDefaultApplication(
        at appURL: URL,
        completion: @escaping @Sendable (Error?) -> Void
    ) {
        let type = rdpContentType
        Task {
            do {
                let ws = NSWorkspace.shared
                try await ws.setDefaultApplication(at: appURL, toOpenURLsWithScheme: rdpScheme)
                try await ws.setDefaultApplication(at: appURL, toOpen: type)
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }
}

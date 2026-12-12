import AppKit
import Sparkle

@main
struct MacRemoteApp {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--update-self-test") {
            let framework = Bundle(for: SPUUpdater.self)
            guard let version = framework.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                  Bundle.main.object(forInfoDictionaryKey: "SURequireSignedFeed") as? Bool == true else {
                fputs("Sparkle runtime configuration invalid\n", stderr)
                exit(1)
            }
            print("Sparkle runtime: \(version)")
            return
        }
        let app = NSApplication.shared
        let delegate = MacRemoteDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

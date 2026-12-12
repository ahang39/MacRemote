import AppKit
import Sparkle

@main
struct MacRemoteApp {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--update-self-test") {
            // Exercise the actual updater startup, not just framework loading.
            // Sparkle schedules its first check on the next main runloop turn;
            // this synchronous self-test exits before any network/UI activity.
            let driver = SPUStandardUpdaterController(
                startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
            )
            do {
                try driver.updater.start()
                print("Sparkle updater initialization: PASS")
            } catch {
                fputs("Sparkle updater initialization failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            return
        }
        let app = NSApplication.shared
        let delegate = MacRemoteDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

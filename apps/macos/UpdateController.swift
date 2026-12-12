import AppKit
import Sparkle

/// One updater for the outer app; Sparkle replaces the entire nested client/server bundle.
@MainActor
final class UpdateController: NSObject, SPUUpdaterDelegate {
    static let shared = UpdateController()
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil
    )

    func start() {
        controller.startUpdater()
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        // Restore an explicitly running server after the user-approved update relaunch.
        if MacRemoteController.shared.wantsServer {
            UserDefaults.standard.set(item.versionString, forKey: "RestartServerAfterUpdate")
        } else {
            UserDefaults.standard.removeObject(forKey: "RestartServerAfterUpdate")
        }
    }
}

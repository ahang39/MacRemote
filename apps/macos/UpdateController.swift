import AppKit
import Sparkle

/// One updater for the outer app; Sparkle replaces the entire nested client/server bundle.
@MainActor
final class UpdateController {
    static let shared = UpdateController()
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
    )

    func start() {
        controller.startUpdater()
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }
}

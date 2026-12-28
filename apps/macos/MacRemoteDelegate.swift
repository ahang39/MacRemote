import AppKit
import Combine
import Foundation
import ServiceManagement
import SwiftUI

@MainActor
final class MacRemoteDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem?
    private var settingsPopover: NSPopover?
    private var outsideClickMonitor: Any?
    private var localClickMonitor: Any?
    private var wakeObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var reanchorWork: DispatchWorkItem?
    private var shouldReopenAfterModeChange = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        mainMenu.addItem(appItem)
        mainMenu.addItem(TextEditingMenu.makeItem())
        NSApp.mainMenu = mainMenu

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(
                systemSymbolName: "desktopcomputer",
                accessibilityDescription: "MacRemote"
            )
            button.image?.isTemplate = true
            button.toolTip = L10n.tr("statusItem.tooltip", default: "MacRemote settings")
            button.target = self
            button.action = #selector(toggleSettingsPopover)
        }
        statusItem = item
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in MacRemoteController.shared.refresh() }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reanchorSettingsAfterDisplayChange() }
        }
        LoginItemSettings.shared.registerDefault()
        MacRemoteController.shared.startMonitoringFileAccess()
        MacRemoteController.shared.refresh()
        UpdateController.shared.start()
        // Consume the one-time restart marker written by older Sparkle builds.
        let restartVersion = UserDefaults.standard.string(forKey: "RestartServerAfterUpdate")
        let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let restartAfterUpdate = UserDefaults.standard.object(forKey: "serverEnabled") == nil &&
            restartVersion != nil && restartVersion == currentVersion
        UserDefaults.standard.removeObject(forKey: "RestartServerAfterUpdate")
        if MacRemoteController.shared.serverEnabled || restartAfterUpdate ||
            ProcessInfo.processInfo.arguments.contains("--start-server") {
            DispatchQueue.main.async {
                MacRemoteController.shared.start()
            }
        }
        // A running app receives applicationShouldHandleReopen instead.
        if CommandLine.arguments.contains("--show-settings") {
            DispatchQueue.main.async { [weak self] in self?.showSettingsPopover() }
        }
    }

    // macOS may keep an NSPopover's old screen-relative anchor after a
    // HiDPI mode switch. Recreate it only once the menu bar has settled.
    private func reanchorSettingsAfterDisplayChange() {
        DisplayOutputSettings.shared.refreshDisplayState()
        shouldReopenAfterModeChange = shouldReopenAfterModeChange ||
            (settingsPopover?.isShown == true)
        reanchorWork?.cancel()
        settingsPopover?.close()
        settingsPopover = nil
        removeOutsideClickMonitors()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reanchorWork = nil
            if self.shouldReopenAfterModeChange {
                self.shouldReopenAfterModeChange = false
                self.showSettingsPopover()
            }
        }
        reanchorWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    @objc private func toggleSettingsPopover() {
        reanchorWork?.cancel()
        reanchorWork = nil
        shouldReopenAfterModeChange = false
        if settingsPopover?.isShown == true {
            settingsPopover?.performClose(nil)
        } else {
            showSettingsPopover()
        }
    }

    private func showSettingsPopover() {
        guard let button = statusItem?.button else { return }
        if settingsPopover?.isShown == true { return }

        MacRemoteController.shared.refresh()
        if settingsPopover == nil {
            let popover = NSPopover()
            popover.behavior = .transient
            popover.delegate = self
            let hosting = NSHostingController(rootView: MacRemoteMenu())
            hosting.sizingOptions = [.preferredContentSize]
            popover.contentViewController = hosting
            settingsPopover = popover
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsPopover?.show(
            relativeTo: button.bounds, of: button, preferredEdge: .minY
        )
        settingsPopover?.contentViewController?.view.window?.makeKey()
        monitorOutsideClicks()
    }

    private func monitorOutsideClicks() {
        removeOutsideClickMonitors()
        let clicks: NSEvent.EventTypeMask =
            [.leftMouseDown, .rightMouseDown, .otherMouseDown]

        // NSPopover.transient handles standard focus changes. A menu bar
        // accessory app can remain inactive while the user clicks in a
        // different app; explicitly close in that situation as well.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) {
            [weak self] _ in
            self?.settingsPopover?.performClose(nil)
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) {
            [weak self] event in
            guard let self = self, self.settingsPopover?.isShown == true else {
                return event
            }
            let popoverWindow = self.settingsPopover?.contentViewController?.view.window
            let statusWindow = self.statusItem?.button?.window
            if event.window !== popoverWindow && event.window !== statusWindow {
                self.settingsPopover?.performClose(nil)
            }
            return event
        }
    }

    private func removeOutsideClickMonitors() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        if let monitor = localClickMonitor {
            NSEvent.removeMonitor(monitor)
            localClickMonitor = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        removeOutsideClickMonitors()
        ClientConnectViewModel.shared.clearPendingDelete()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication, hasVisibleWindows flag: Bool
    ) -> Bool {
        // Finder/Spotlight and the menu bar icon use the same dismissible UI.
        showSettingsPopover()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        reanchorWork?.cancel()
        removeOutsideClickMonitors()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        MacRemoteController.shared.shutdown()
    }
}


@MainActor
final class LoginItemSettings: ObservableObject {
    static let shared = LoginItemSettings()
    private let service = SMAppService.mainApp
    private let initializedKey = "loginItemInitialized"

    @Published private(set) var status: SMAppService.Status = .notRegistered
    @Published private(set) var errorText: String?

    func refresh() {
        status = service.status
    }

    // Opt in once on first launch. Respect subsequent changes in System Settings.
    func registerDefault() {
        refresh()
        guard !UserDefaults.standard.bool(forKey: initializedKey) else { return }
        UserDefaults.standard.set(true, forKey: initializedKey)
        if status == .notRegistered { setEnabled(true) }
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(true, forKey: initializedKey)
        refresh()
        do {
            if enabled {
                if status != .enabled && status != .requiresApproval { try service.register() }
            } else if status == .enabled || status == .requiresApproval {
                try service.unregister()
            }
            errorText = nil
        } catch {
            errorText = error.localizedDescription
            NSLog("MacRemote login item registration: %@", error.localizedDescription)
        }
        refresh()
    }

    func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

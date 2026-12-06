import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Converts relative mouse deltas into bounded RDP absolute cursor coordinates using
/// center-anchor recentering so 3D camera rotation never stalls at screen edges.
struct GamePointerAnchorEngine {
    private(set) var remoteWidth: Int
    private(set) var remoteHeight: Int
    private(set) var cursorX: Double
    private(set) var cursorY: Double
    var sensitivity: Double = 1.0
    var edgeMargin: Double = 48.0

    init(width: Int = 1920, height: Int = 1080) {
        self.remoteWidth = max(200, width)
        self.remoteHeight = max(200, height)
        self.cursorX = Double(self.remoteWidth) / 2.0
        self.cursorY = Double(self.remoteHeight) / 2.0
    }

    mutating func updateDimensions(width: Int, height: Int) {
        remoteWidth = max(200, width)
        remoteHeight = max(200, height)
        recenter()
    }

    mutating func recenter() {
        cursorX = Double(remoteWidth) / 2.0
        cursorY = Double(remoteHeight) / 2.0
    }

    /// Returns 1 or 2 absolute coordinates to emit. When approaching an edge,
    /// emits a recenter jump first followed by the offset delta from center.
    mutating func applyDelta(dx: Double, dy: Double) -> [(UInt16, UInt16)] {
        let sdx = dx * sensitivity
        let sdy = dy * sensitivity
        if sdx == 0 && sdy == 0 {
            return []
        }

        let nextX = cursorX + sdx
        let nextY = cursorY + sdy

        let minX = min(edgeMargin, Double(remoteWidth) * 0.25)
        let maxX = Double(remoteWidth - 1) - minX
        let minY = min(edgeMargin, Double(remoteHeight) * 0.25)
        let maxY = Double(remoteHeight - 1) - minY

        if nextX < minX || nextX > maxX || nextY < minY || nextY > maxY {
            let cx = Double(remoteWidth) / 2.0
            let cy = Double(remoteHeight) / 2.0
            let afterX = min(max(cx + sdx, 0.0), Double(remoteWidth - 1))
            let afterY = min(max(cy + sdy, 0.0), Double(remoteHeight - 1))
            cursorX = afterX
            cursorY = afterY
            return [
                (UInt16(cx.rounded()), UInt16(cy.rounded())),
                (UInt16(afterX.rounded()), UInt16(afterY.rounded())),
            ]
        }

        cursorX = nextX
        cursorY = nextY
        return [(UInt16(nextX.rounded()), UInt16(nextY.rounded()))]
    }

    var currentPoint: (UInt16, UInt16) {
        (
            UInt16(min(max(cursorX.rounded(), 0), Double(remoteWidth - 1))),
            UInt16(min(max(cursorY.rounded(), 0), Double(remoteHeight - 1)))
        )
    }
}

enum GameShortcutPolicy {
    /// Local emergency toggle (Ctrl+Opt+G, kVK_ANSI_G = 0x05) is NEVER forwarded to remote.
    static func isPointerLockToggle(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        let relevant = flags.intersection([.control, .option, .command, .shift])
        return keyCode == 0x05 && relevant == [.control, .option]
    }

    /// System shortcuts intercepted when passthrough is enabled and session window is key.
    static func shouldInterceptSystemShortcut(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        let cmd = flags.contains(.maskCommand)
        let opt = flags.contains(.maskAlternate)
        let ctrl = flags.contains(.maskControl)

        // Never intercept Ctrl+Opt+G toggle
        if keyCode == 0x05 && ctrl && opt && !cmd {
            return false
        }
        // Cmd+Tab (0x30), Cmd+H (0x04), Cmd+M (0x2E), Cmd+Q (0x0C), Cmd+Space (0x31)
        if cmd && (keyCode == 0x30 || keyCode == 0x04 || keyCode == 0x2E || keyCode == 0x0C || keyCode == 0x31) {
            return true
        }
        // Opt+Space (0x31)
        if opt && !cmd && !ctrl && keyCode == 0x31 {
            return true
        }
        // Ctrl+Left / Ctrl+Right / Ctrl+Up / Ctrl+Down (Spaces / Mission Control)
        if ctrl && !cmd && (keyCode == 0x7B || keyCode == 0x7C || keyCode == 0x7D || keyCode == 0x7E) {
            return true
        }
        return false
    }
}

/// Translates common macOS Command editing/browser shortcuts (Cmd+C/V/X/A/Z/W/F/L/...)
/// into Windows Ctrl+key while keeping raw physical scancodes during Game Mode.
/// Lazily defers LWin press so Cmd+C never pops open the Windows Start Menu.
struct MacToWindowsShortcutMapper {
    static let leftControlKeyCode: UInt16 = 0x3B
    static let macCommandToCtrlKeys: Set<UInt16> = [
        0x00, // A (Select All)
        0x01, // S (Save)
        0x03, // F (Find)
        0x06, // Z (Undo / Redo with Shift)
        0x07, // X (Cut)
        0x08, // C (Copy)
        0x09, // V (Paste)
        0x0B, // B (Bold)
        0x0D, // W (Close Tab)
        0x0F, // R (Reload)
        0x10, // Y (Redo)
        0x11, // T (New Tab)
        0x18, // =/+ (Zoom In)
        0x1B, // - (Zoom Out)
        0x1D, // 0 (Reset Zoom)
        0x1F, // O (Open)
        0x20, // U (Underline / View Source)
        0x22, // I (Italic)
        0x23, // P (Print)
        0x24, // Return (Submit)
        0x25, // L (Focus Address Bar — avoids Win+L locking Windows!)
        0x28, // K (Search / Link)
        0x2C, // / (Toggle Comment)
        0x2D, // N (New Window/File)
    ]

    private var commandDownKeyCode: UInt16?
    private var commandForwardedAsWin = false
    private var physicalControlDown = false
    private var syntheticControlDown = false
    private var translatedKeysDown: Set<UInt16> = []

    mutating func reset() {
        commandDownKeyCode = nil
        commandForwardedAsWin = false
        physicalControlDown = false
        syntheticControlDown = false
        translatedKeysDown.removeAll()
    }

    mutating func handleFlagsChanged(
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        remapEnabled: Bool
    ) -> [(UInt16, Bool)] {
        switch keyCode {
        case 0x3B, 0x3E:
            let down = flags.contains(.control)
            physicalControlDown = down
            if !down && syntheticControlDown {
                return []
            }
            return [(keyCode, down)]

        case 0x37, 0x36:
            let down = flags.contains(.command)
            if !remapEnabled {
                commandDownKeyCode = down ? keyCode : nil
                commandForwardedAsWin = down
                return [(keyCode, down)]
            }
            if down {
                commandDownKeyCode = keyCode
                commandForwardedAsWin = false
                return []
            } else {
                var events: [(UInt16, Bool)] = []
                if commandForwardedAsWin, let winCode = commandDownKeyCode {
                    events.append((winCode, false))
                }
                if syntheticControlDown && !physicalControlDown {
                    events.append((Self.leftControlKeyCode, false))
                    syntheticControlDown = false
                }
                commandDownKeyCode = nil
                commandForwardedAsWin = false
                return events
            }

        case 0x38, 0x3C:
            return [(keyCode, flags.contains(.shift))]
        case 0x3A, 0x3D:
            return [(keyCode, flags.contains(.option))]
        case 0x39:
            return [(keyCode, flags.contains(.capsLock))]
        default:
            return []
        }
    }

    mutating func handleKeyDown(
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        remapEnabled: Bool
    ) -> [(UInt16, Bool)] {
        guard remapEnabled else {
            return [(keyCode, true)]
        }

        let hasCmd = flags.contains(.command)
        let hasCtrl = flags.contains(.control)
        let hasOpt = flags.contains(.option)

        if hasCmd && !hasCtrl && !hasOpt && Self.macCommandToCtrlKeys.contains(keyCode) {
            var events: [(UInt16, Bool)] = []
            if commandForwardedAsWin, let winCode = commandDownKeyCode {
                events.append((winCode, false))
                commandForwardedAsWin = false
            }
            if !physicalControlDown && !syntheticControlDown {
                events.append((Self.leftControlKeyCode, true))
                syntheticControlDown = true
            }
            translatedKeysDown.insert(keyCode)
            events.append((keyCode, true))
            return events
        }

        // Other Command combos (e.g. Cmd+E Explorer, Cmd+D Desktop) lazily forward LWin.
        if hasCmd && !commandForwardedAsWin {
            let winCode = commandDownKeyCode ?? 0x37
            commandDownKeyCode = winCode
            commandForwardedAsWin = true
            return [(winCode, true), (keyCode, true)]
        }

        return [(keyCode, true)]
    }

    mutating func handleKeyUp(keyCode: UInt16, remapEnabled: Bool) -> [(UInt16, Bool)] {
        if translatedKeysDown.remove(keyCode) != nil {
            var events: [(UInt16, Bool)] = [(keyCode, false)]
            if translatedKeysDown.isEmpty && syntheticControlDown && !physicalControlDown {
                events.append((Self.leftControlKeyCode, false))
                syntheticControlDown = false
            }
            return events
        }
        if !remapEnabled {
            return [(keyCode, false)]
        }
        return [(keyCode, false)]
    }
}

@MainActor
final class GameInputController: ObservableObject {
    @Published private(set) var isPointerLocked = false
    @Published private(set) var isShortcutPassthroughActive = false
    @Published private(set) var accessibilityHint: String?

    private var anchorEngine = GamePointerAnchorEngine()
    private nonisolated(unsafe) var cursorHidden = false
    private nonisolated(unsafe) var pointerDisassociated = false
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private weak var targetWindow: NSWindow?
    private var onForwardKey: ((UInt16, Bool) -> Void)?
    private var onToggleRequested: (() -> Void)?

    func configure(
        window: NSWindow,
        onForwardKey: @escaping (UInt16, Bool) -> Void,
        onToggleRequested: @escaping () -> Void
    ) {
        self.targetWindow = window
        self.onForwardKey = onForwardKey
        self.onToggleRequested = onToggleRequested
    }

    func updateRemoteDimensions(width: Int, height: Int) {
        anchorEngine.updateDimensions(width: width, height: height)
    }

    func toggleGameMode() {
        if isPointerLocked {
            deactivate()
        } else {
            activate()
        }
    }

    func activate() {
        guard !isPointerLocked else { return }

        if let window = targetWindow, let screen = window.screen ?? NSScreen.main {
            let winFrame = window.frame
            let centerCocoa = CGPoint(x: winFrame.midX, y: winFrame.midY)
            // Convert AppKit bottom-left coordinates to Quartz top-left coordinates.
            let screenHeight = screen.frame.maxY
            let centerQuartz = CGPoint(x: centerCocoa.x, y: screenHeight - centerCocoa.y)
            CGWarpMouseCursorPosition(centerQuartz)
        }

        CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
        pointerDisassociated = true
        if !cursorHidden {
            CGDisplayHideCursor(CGMainDisplayID())
            cursorHidden = true
        }
        anchorEngine.recenter()
        isPointerLocked = true
        startShortcutTapIfTrusted()
    }

    func deactivate() {
        stopShortcutTap()
        if pointerDisassociated {
            CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
            pointerDisassociated = false
        }
        isPointerLocked = false
        if cursorHidden {
            CGDisplayShowCursor(CGMainDisplayID())
            cursorHidden = false
        }
    }

    func consumeRelativeDelta(dx: Double, dy: Double) -> [(UInt16, UInt16)] {
        anchorEngine.applyDelta(dx: dx, dy: dy)
    }

    var lockedCursorPoint: (UInt16, UInt16) {
        anchorEngine.currentPoint
    }

    private func startShortcutTapIfTrusted() {
        guard eventTap == nil else { return }
        guard AXIsProcessTrusted() else {
            isShortcutPassthroughActive = false
            accessibilityHint = "Grant Accessibility permission to forward Cmd+Tab"
            return
        }
        accessibilityHint = nil

        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let controller = Unmanaged<GameInputController>.fromOpaque(userInfo).takeUnretainedValue()
                return controller.handleTapEvent(type: type, event: event)
            },
            userInfo: refcon
        ) else {
            isShortcutPassthroughActive = false
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
        isShortcutPassthroughActive = true
    }

    private func stopShortcutTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        isShortcutPassthroughActive = false
    }

    private nonisolated func handleTapEvent(
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            DispatchQueue.main.async {
                if let tap = self.eventTap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        let isDown = (type == .keyDown)

        // Check if our window is currently key on the main thread (tap callback runs on main runloop).
        return MainActor.assumeIsolated {
            guard self.isPointerLocked, self.targetWindow?.isKeyWindow == true else {
                return Unmanaged.passUnretained(event)
            }

            // Local toggle Ctrl+Opt+G exits lock cleanly.
            if isDown && keyCode == 0x05 &&
                flags.contains(.maskControl) && flags.contains(.maskAlternate) && !flags.contains(.maskCommand) {
                self.onToggleRequested?()
                return nil
            }

            if GameShortcutPolicy.shouldInterceptSystemShortcut(keyCode: keyCode, flags: flags) {
                self.onForwardKey?(keyCode, isDown)
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
    }

    deinit {
        if cursorHidden {
            CGDisplayShowCursor(CGMainDisplayID())
        }
        if pointerDisassociated {
            CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        }
    }
}

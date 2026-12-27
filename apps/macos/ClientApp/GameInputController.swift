import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.hidsystem

/// Suppress only identical hover coordinates during a short burst. A new
/// position never waits for a timer, and a failed send remains retryable.
struct PointerMotionFilter {
    private var last: (x: UInt16, y: UInt16, timestamp: TimeInterval)?

    mutating func forward(x: UInt16, y: UInt16, timestamp: TimeInterval,
                          send: () -> Bool) {
        if let last, last.x == x, last.y == y, timestamp >= last.timestamp,
           timestamp - last.timestamp < 1.0 / 60.0 {
            return
        }
        last = send() ? (x, y, timestamp) : nil
    }
}

func quartzWindowCenter(_ frame: CGRect, primaryTop: CGFloat) -> CGPoint {
    // All displays share the primary display's top-left Quartz origin.
    CGPoint(x: frame.midX, y: primaryTop - frame.midY)
}

/// Carry fractional trackpad motion between events without mixing axes.
struct WheelAccumulator {
    private var remainder = 0.0

    mutating func consume(_ delta: Double, precise: Bool) -> Int32 {
        guard delta.isFinite else { return 0 }
        let scaled = delta * (precise ? 2.5 : 30.0) + (precise ? remainder : 0)
        let bounded = max(-960.0, min(960.0, scaled))
        let units = bounded.rounded(.toNearestOrEven)
        remainder = precise ? bounded - units : 0
        return Int32(units)
    }
}

/// Converts relative mouse deltas into bounded RDP absolute cursor coordinates using
/// center-anchor recentering so 3D camera rotation never stalls at screen edges.
struct GamePointerAnchorEngine {
    struct Motion {
        let center: (UInt16, UInt16)?
        let target: (UInt16, UInt16)
    }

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

    /// A rejected move must not change the coordinates of the next click.
    mutating func forwardDelta(dx: Double, dy: Double, send: (Motion) -> Bool) {
        let sdx = dx * sensitivity
        let sdy = dy * sensitivity
        guard sdx.isFinite, sdy.isFinite, sdx != 0 || sdy != 0 else { return }

        let nextX = cursorX + sdx
        let nextY = cursorY + sdy

        let minX = min(edgeMargin, Double(remoteWidth) * 0.25)
        let maxX = Double(remoteWidth - 1) - minX
        let minY = min(edgeMargin, Double(remoteHeight) * 0.25)
        let maxY = Double(remoteHeight - 1) - minY

        let crossesEdge = nextX < minX || nextX > maxX || nextY < minY || nextY > maxY
        let cx = Double(remoteWidth) / 2.0
        let cy = Double(remoteHeight) / 2.0
        let x = crossesEdge ? min(max(cx + sdx, 0), Double(remoteWidth - 1)) : nextX
        let y = crossesEdge ? min(max(cy + sdy, 0), Double(remoteHeight - 1)) : nextY
        let target = (UInt16(x.rounded()), UInt16(y.rounded()))
        // Accumulate subpixel motion locally until a coordinate changes.
        if crossesEdge || target != currentPoint {
            let motion = Motion(center: crossesEdge ? (UInt16(cx.rounded()), UInt16(cy.rounded())) : nil,
                                target: target)
            guard send(motion) else { return }
        }
        cursorX = x
        cursorY = y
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
    private var heldModifiers: Set<UInt16> = []
    private var physicalLeftControlDown: Bool { heldModifiers.contains(Self.leftControlKeyCode) }
    private var syntheticControlDown = false
    private var commandShortcutKey: UInt16?

    mutating func reset() {
        commandDownKeyCode = nil
        commandForwardedAsWin = false
        heldModifiers.removeAll()
        syntheticControlDown = false
        commandShortcutKey = nil
    }

    // A handled key equivalent can reach us without its matching keyUp.
    // Release the shortcut before changing its modifier or ending the chord.
    private mutating func finishShortcut() -> [(UInt16, Bool)] {
        var events: [(UInt16, Bool)] = []
        if let key = commandShortcutKey {
            events.append((key, false))
            commandShortcutKey = nil
        }
        if syntheticControlDown {
            if !physicalLeftControlDown { events.append((Self.leftControlKeyCode, false)) }
            syntheticControlDown = false
        }
        return events
    }

    // The event's device bits survive a focus change that reset our history.
    // Synthetic events may carry only the aggregate flag.
    private mutating func modifierDown(_ code: UInt16, flags: NSEvent.ModifierFlags,
                                       aggregate: NSEvent.ModifierFlags,
                                       left: UInt16, masks: (UInt, UInt)) -> Bool {
        let sides = flags.rawValue & (masks.0 | masks.1)
        let down = flags.contains(aggregate) && (sides == 0
            ? !heldModifiers.contains(code)
            : sides & (code == left ? masks.0 : masks.1) != 0)
        if down { heldModifiers.insert(code) } else { heldModifiers.remove(code) }
        return down
    }

    mutating func handleFlagsChanged(
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        remapEnabled: Bool
    ) -> [(UInt16, Bool)] {
        switch keyCode {
        case 0x3B, 0x3E:
            let down = modifierDown(keyCode, flags: flags, aggregate: .control, left: Self.leftControlKeyCode,
                                    masks: (UInt(NX_DEVICELCTLKEYMASK), UInt(NX_DEVICERCTLKEYMASK)))
            if keyCode == Self.leftControlKeyCode && syntheticControlDown { return [] }
            return [(keyCode, down)]

        case 0x37, 0x36:
            let down = flags.contains(.command)
            if !remapEnabled {
                return [(keyCode, modifierDown(keyCode, flags: flags, aggregate: .command, left: 0x37,
                                               masks: (UInt(NX_DEVICELCMDKEYMASK), UInt(NX_DEVICERCMDKEYMASK))))]
            }
            if down {
                if commandDownKeyCode == nil { commandDownKeyCode = keyCode }
                return []
            } else {
                var events = finishShortcut()
                if commandForwardedAsWin, let winCode = commandDownKeyCode {
                    events.append((winCode, false))
                }
                commandDownKeyCode = nil
                commandForwardedAsWin = false
                return events
            }

        case 0x38, 0x3C:
            return [(keyCode, modifierDown(keyCode, flags: flags, aggregate: .shift, left: 0x38,
                                           masks: (UInt(NX_DEVICELSHIFTKEYMASK), UInt(NX_DEVICERSHIFTKEYMASK))))]
        case 0x3A, 0x3D:
            return [(keyCode, modifierDown(keyCode, flags: flags, aggregate: .option, left: 0x3A,
                                           masks: (UInt(NX_DEVICELALTKEYMASK), UInt(NX_DEVICERALTKEYMASK))))]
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

        let translate = hasCmd && !hasCtrl && !hasOpt && Self.macCommandToCtrlKeys.contains(keyCode)
        var events: [(UInt16, Bool)] = []
        if let previous = commandShortcutKey,
           previous != keyCode || translate != syntheticControlDown || !hasCmd {
            events = finishShortcut()
        }
        if hasCmd { commandShortcutKey = keyCode }
        if translate {
            if commandForwardedAsWin, let winCode = commandDownKeyCode {
                events.append((winCode, false))
                commandForwardedAsWin = false
            }
            if !physicalLeftControlDown && !syntheticControlDown {
                events.append((Self.leftControlKeyCode, true))
                syntheticControlDown = true
            }
        } else if hasCmd && !commandForwardedAsWin {
            let winCode = commandDownKeyCode ?? 0x37
            commandDownKeyCode = winCode
            commandForwardedAsWin = true
            events.append((winCode, true))
        }

        events.append((keyCode, true))
        return events
    }

    mutating func handleKeyUp(keyCode: UInt16, remapEnabled: Bool) -> [(UInt16, Bool)] {
        if remapEnabled && commandShortcutKey == keyCode { return finishShortcut() }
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
    private var beforeToggle: (() -> Void)?

    func configure(
        window: NSWindow,
        onForwardKey: @escaping (UInt16, Bool) -> Void,
        beforeToggle: @escaping () -> Void
    ) {
        self.targetWindow = window
        self.onForwardKey = onForwardKey
        self.beforeToggle = beforeToggle
    }

    func updateRemoteDimensions(width: Int, height: Int) {
        anchorEngine.updateDimensions(width: width, height: height)
    }

    func toggleGameMode() {
        beforeToggle?()
        if isPointerLocked {
            deactivate()
        } else {
            activate()
        }
    }

    func activate() {
        guard !isPointerLocked else { return }

        if let window = targetWindow, let primary = NSScreen.screens.first {
            CGWarpMouseCursorPosition(quartzWindowCenter(window.frame, primaryTop: primary.frame.maxY))
        }

        guard CGAssociateMouseAndMouseCursorPosition(boolean_t(0)) == .success else { return }
        pointerDisassociated = true
        if !cursorHidden, CGDisplayHideCursor(CGMainDisplayID()) == .success {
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

    func forwardRelativeDelta(dx: Double, dy: Double, send: (GamePointerAnchorEngine.Motion) -> Bool) {
        anchorEngine.forwardDelta(dx: dx, dy: dy, send: send)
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
                self.toggleGameMode()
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

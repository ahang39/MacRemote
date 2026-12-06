import CoreGraphics
import Foundation
import Darwin

struct DisplayModeService {
    private static let unknownVendorID: UInt32 = 0x756e6b6e // 'unkn' / kDisplayVendorIDUnknown
    private static let genericProductID: UInt32 = 0x717     // kDisplayProductIDGeneric
    private static let invalidDisplayID: UInt32 = 0xffff_ffff

    static func isRecognizedVirtualDisplay(vendor: UInt32, product: UInt32) -> Bool {
        product == 0x76697274 || (vendor == 0x4d52 && product == 0x4844)
    }

    // Built-in panels use Apple-owned mode tables; virtual displays belong
    // to their creator; unknown/generic IDs act as system-wide fallbacks.
    // Never generate persistent overrides for any of them.
    static func allowsOverride(isBuiltin: Bool, vendor: UInt32, product: UInt32) -> Bool {
        !isBuiltin &&
            vendor != 0 && vendor != unknownVendorID && vendor != invalidDisplayID &&
            product != 0 && product != genericProductID && product != invalidDisplayID &&
            !isRecognizedVirtualDisplay(vendor: vendor, product: product)
    }

    static func allowsOverride(for display: CGDirectDisplayID) -> Bool {
        allowsOverride(isBuiltin: CGDisplayIsBuiltin(display) != 0,
                       vendor: CGDisplayVendorNumber(display),
                       product: CGDisplayModelNumber(display))
    }

    var allowsOverrideInstallation: Bool {
        Self.allowsOverride(for: CGMainDisplayID())
    }

    // WindowServer can revert a transient CGDisplaySetDisplayMode call.
    func applyPersistentMode(_ mode: CGDisplayMode) -> CGError {
        let display = CGMainDisplayID()
        // BetterDisplay/other virtual display modes belong to their creator.
        if Self.isRecognizedVirtualDisplay(vendor: CGDisplayVendorNumber(display),
                                           product: CGDisplayModelNumber(display)) {
            return .failure
        }
        var config: CGDisplayConfigRef?
        let begun = CGBeginDisplayConfiguration(&config)
        guard begun == .success, let config else {
            return begun == .success ? .failure : begun
        }
        let result = CGConfigureDisplayWithDisplayMode(
            config, CGMainDisplayID(), mode, nil)
        guard result == .success else {
            CGCancelDisplayConfiguration(config)
            return result
        }
        return CGCompleteDisplayConfiguration(config, .permanently)
    }

    func availableModes() -> [CGDisplayMode] {
        let options: CFDictionary = [
            kCGDisplayShowDuplicateLowResolutionModes as String: true
        ] as CFDictionary
        return CGDisplayCopyAllDisplayModes(
            CGMainDisplayID(), options) as? [CGDisplayMode] ?? []
    }

    func supportedHiDPI(_ target: DisplaySize) -> CGDisplayMode? {
        let refresh = CGDisplayCopyDisplayMode(CGMainDisplayID())?.refreshRate ?? 60
        return availableModes()
            .filter { $0.hiDPISize == target }
            .min { abs($0.refreshRate - refresh) < abs($1.refreshRate - refresh) }
    }

    func supportedMode(_ target: DisplaySize, allowNative1x: Bool) -> CGDisplayMode? {
        if let hidpi = supportedHiDPI(target) { return hidpi }
        guard allowNative1x else { return nil }
        let refresh = CGDisplayCopyDisplayMode(CGMainDisplayID())?.refreshRate ?? 60
        return availableModes()
            .filter { $0.native1xSize == target }
            .min { abs($0.refreshRate - refresh) < abs($1.refreshRate - refresh) }
    }

    private func overridePath() -> String? {
        let display = CGMainDisplayID()
        let vendor = CGDisplayVendorNumber(display)
        let product = CGDisplayModelNumber(display)
        guard vendor > 0 && product > 0 else { return nil }
        return String(format:
            "/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-%x/DisplayProductID-%x",
            vendor, product)
    }

    func configuredModeEntries() -> [Data] {
        guard let path = overridePath(),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let dictionary = try? PropertyListSerialization.propertyList(
                from: data, format: nil) as? [String: Any],
              let definitions = dictionary["scale-resolutions"] as? [Data]
        else { return [] }
        return definitions
    }

    static func overrideNeedsRestart(modified: Date, booted: Date) -> Bool {
        modified >= booted
    }

    func overrideUpdatedSinceBoot() -> Bool {
        // If metadata cannot be obtained, prefer the conservative restart
        // guidance over an unsupported verdict.
        guard let path = overridePath(),
              let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attributes[.modificationDate] as? Date else { return true }
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 else { return true }
        return Self.overrideNeedsRestart(
            modified: modified,
            booted: Date(timeIntervalSince1970: TimeInterval(boot.tv_sec)))
    }
}

extension CGDisplayMode {
    var logicalSize: DisplaySize { DisplaySize(width, height) }
    var hiDPISize: DisplaySize? {
        pixelWidth == width * 2 && pixelHeight == height * 2 ? logicalSize : nil
    }
    var native1xSize: DisplaySize? {
        pixelWidth == width && pixelHeight == height ? logicalSize : nil
    }
}

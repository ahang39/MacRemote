import CoreGraphics
import Foundation
import Combine

@MainActor
final class DisplayOutputSettings: ObservableObject {
    static let shared = DisplayOutputSettings()

    @Published var outputText: String
    @Published var scaleStep: Int
    @Published var draftWidthText: String
    @Published var draftHeightText: String
    @Published var draftScaleStep: Int
    private let reuseTolerancePercent = DisplayScalePlan.defaultReuseTolerance
    @Published var message: String?
    @Published private var observedMode: CGDisplayMode?
    @Published private(set) var offeredResolutions: [DisplaySize] = []
    @Published var isActivating = false
    @Published private(set) var availableHiDPIModes: Set<DisplaySize> = []
    @Published private(set) var availableNative1xModes: Set<DisplaySize> = []
    private var configuredModeEntries: [Data] = []
    private var overrideUpdatedSinceBoot = true

    static let standardPresets: [DisplaySize] = [
        DisplaySize(3840, 2160),
        DisplaySize(3440, 1440),
        DisplaySize(2560, 1440),
        DisplaySize(2304, 1296),
        DisplaySize(1920, 1080),
        DisplaySize(1600, 900),
        DisplaySize(1280, 720),
    ]

    var offeredSizes: [String] { offeredResolutions.map(\.label) }
    var draftOutputSize: DisplaySize? {
        DisplaySize(widthText: draftWidthText, heightText: draftHeightText)
    }
    var draftOutputText: String {
        "\(draftWidthText.trimmingCharacters(in: .whitespaces)) × \(draftHeightText.trimmingCharacters(in: .whitespaces))"
    }
    var hasPendingDraft: Bool {
        guard let current = chosenOutput else { return true }
        let widthChanged = draftWidthText.trimmingCharacters(in: .whitespacesAndNewlines) != String(current.width)
        let heightChanged = draftHeightText.trimmingCharacters(in: .whitespacesAndNewlines) != String(current.height)
        return widthChanged || heightChanged || draftScaleStep != scaleStep || !chosenModeApplied
    }

    func setDraftOutput(_ size: DisplaySize) {
        draftWidthText = String(size.width)
        draftHeightText = String(size.height)
    }

    var actualMode: DisplaySize? { observedMode?.logicalSize }

    private let configuration: DisplayConfigurationStore
    private let modeService = DisplayModeService()
    private let preferences: ClientDevicePreferences
    private var modeVerification: DispatchWorkItem?

    private func validateDisplaySwitch(_ expected: DisplaySize, step: Int) {
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.modeVerification = nil
            self.refreshDisplayState()
            if !self.isObservedModeApplied(expected, step: step) {
                let actualLabel = self.actualMode?.label
                    ?? L10n.tr("display.msg.unknownMode", default: "unknown")
                self.message = L10n.tr(
                    "display.msg.reverted",
                    default: "macOS reverted to %@. Your selected %@ preference is preserved.",
                    actualLabel,
                    expected.label
                )
            }
        }
        modeVerification = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: item)
    }

    var chosenOutput: DisplaySize? { DisplaySize(text: outputText) }
    var modes: [DisplaySize] { chosenOutput.map { DisplayScalePlan.modes(base: $0) } ?? [] }
    var chosenMode: DisplaySize? {
        chosenOutput.flatMap {
            DisplayScalePlan.resolution(base: $0, step: scaleStep,
                existing: supportedSet(for: scaleStep), tolerance: reuseTolerancePercent)?.selected
        }
    }

    private func supportedSet(for step: Int) -> Set<DisplaySize> {
        step == 0 ? availableHiDPIModes.union(availableNative1xModes) : availableHiDPIModes
    }

    private func isObservedModeApplied(_ target: DisplaySize, step: Int) -> Bool {
        if availableHiDPIModes.contains(target) {
            return observedMode?.hiDPISize == target
        }
        return step == 0 && availableNative1xModes.contains(target) &&
            observedMode?.native1xSize == target
    }

    func resolvedScale(output: String, step: Int) -> DisplayScaleResolution? {
        DisplaySize(text: output).flatMap {
            DisplayScalePlan.resolution(base: $0, step: step,
                existing: supportedSet(for: step),
                tolerance: DisplayScalePlan.defaultReuseTolerance)
        }
    }

    init(configuration: DisplayConfigurationStore = DisplayConfigurationStore()) {
        self.configuration = configuration
        preferences = ClientDevicePreferences(directory: configuration.directory)
        let output = configuration.initialOutput()
        let savedStep = Self.savedScaleStep(for: output, configuration: configuration)
        outputText = output.label
        scaleStep = savedStep
        draftWidthText = String(output.width)
        draftHeightText = String(output.height)
        draftScaleStep = savedStep
        refreshDisplayState()
        if let mode = chosenMode, !supportedSet(for: scaleStep).contains(mode) {
            message = L10n.tr(
                "display.msg.hidpiNotAvailable",
                default: "HiDPI mode %@ is not available. Select it to see the required action.",
                mode.label
            )
        }
    }

    private static func savedScaleStep(for output: DisplaySize,
                                       configuration: DisplayConfigurationStore) -> Int {
        let preferences = ClientDevicePreferences(directory: configuration.directory)
        if let profile = preferences.displayProfile(fallbackOutput: output), profile.output == output {
            if let percent = profile.nominalPercent,
               let step = DisplayScalePlan.percentages.firstIndex(of: percent) {
                return step
            }
            let choices = DisplayScalePlan.modes(base: output)
            // Preserve the visual size of previously saved legacy HiDPI modes.
            if let exact = choices.firstIndex(of: profile.mode) { return exact }
            guard profile.mode.width > 0 else { return configuration.initialScaleStep() }
            let previous = Double(output.width) / Double(profile.mode.width)
            return choices.indices.min(by: {
                abs(log(Double(output.width) / Double(choices[$0].width) / previous)) <
                abs(log(Double(output.width) / Double(choices[$1].width) / previous))
            }) ?? configuration.initialScaleStep()
        }
        return configuration.initialScaleStep()
    }

    func reloadSelection() {
        let output = configuration.initialOutput()
        outputText = output.label
        scaleStep = Self.savedScaleStep(for: output, configuration: configuration)
        draftWidthText = String(output.width)
        draftHeightText = String(output.height)
        draftScaleStep = scaleStep
        refreshDisplayState()
    }

    func refreshDisplayState() {
        let availableModes = modeService.availableModes()
        var resolutions = Set(availableModes.map(\.logicalSize).filter { $0.isValid && $0.width >= 1280 })
        resolutions.formUnion(Self.standardPresets)
        offeredResolutions = resolutions.sorted(by: >)
        observedMode = CGDisplayCopyDisplayMode(CGMainDisplayID())

        let entries = modeService.configuredModeEntries()
        let supported = Set(availableModes.compactMap(\.hiDPISize))
        availableHiDPIModes = supported
        availableNative1xModes = Set(availableModes.compactMap(\.native1xSize))
        configuredModeEntries = entries
        overrideUpdatedSinceBoot = modeService.overrideUpdatedSinceBoot()
    }

    var chosenModeApplied: Bool {
        guard let mode = chosenMode else { return false }
        return isObservedModeApplied(mode, step: scaleStep)
    }

    func action(for output: String, step: Int) -> DisplayChoiceAction {
        let choice = resolvedScale(output: output, step: step)
        let supported = supportedSet(for: step)
        return DisplayChoiceAction.next(
            target: choice?.selected, supported: supported,
            configured: choice.map {
                DisplayModeDefinitions.contains($0.selected, entries: configuredModeEntries)
                    ? [$0.selected] : []
            } ?? [],
            selectionChanged: DisplaySize(text: output) != chosenOutput || step != scaleStep,
            modeApplied: choice.map { isObservedModeApplied($0.selected, step: step) } ?? false,
            overrideUpdatedSinceBoot: overrideUpdatedSinceBoot,
            allowsOverride: modeService.allowsOverrideInstallation)
    }

    enum CommitResult {
        case rejected
        case saved
        case applied
        case restartRequired
    }

    @discardableResult
    func commit(widthText: String, heightText: String, step: Int, serverRunning: Bool) -> CommitResult {
        guard let base = DisplaySize(widthText: widthText, heightText: heightText) else {
            message = DisplaySize.validationHint(widthText: widthText, heightText: heightText)
            return .rejected
        }
        return commit(output: base.label, step: step, serverRunning: serverRunning)
    }

    @discardableResult
    func commit(output: String, step: Int, serverRunning: Bool) -> CommitResult {
        guard let base = DisplaySize(text: output) else {
            refreshDisplayState()
            message = L10n.tr("display.msg.invalidEvenResolution", default: "Use a valid even resolution, e.g. 2304 × 1296 or 3440 × 1440.")
            return .rejected
        }

        guard let resolved = resolvedScale(output: output, step: step) else {
            message = L10n.tr("display.msg.invalidScale", default: "Invalid scaling level.")
            return .rejected
        }
        let previousOutput = configuration.runningOutput()
        let target = resolved.selected
        guard let nativeMode = modeService.supportedMode(target, allowNative1x: step == 0) else {
            refreshDisplayState()
            message = modeService.allowsOverrideInstallation
                ? L10n.tr("display.msg.hidpiCreateOrRestart", default: "HiDPI mode %@ is unavailable. Create it or restart macOS to load it.", target.label)
                : L10n.tr("display.msg.hidpiChooseExisting", default: "HiDPI mode %@ is unavailable on this display. Choose an existing macOS display mode.", target.label)
            return .rejected
        }

        let current = CGDisplayCopyDisplayMode(CGMainDisplayID())
        let needsModeSwitch = !(current?.width == nativeMode.width &&
            current?.height == nativeMode.height &&
            current?.pixelWidth == nativeMode.pixelWidth &&
            current?.pixelHeight == nativeMode.pixelHeight)

        // Apply the macOS display mode and publish capture-logical.conf BEFORE
        // updating display-output.conf so macremote-server never observes the
        // new RDP output paired with stale logical display dimensions.
        if needsModeSwitch {
            guard modeService.applyPersistentMode(nativeMode) == .success else {
                refreshDisplayState()
                message = nativeMode.hiDPISize != nil
                    ? L10n.tr("display.msg.rejectedHiDPI", default: "macOS rejected %@ HiDPI.", target.label)
                    : L10n.tr("display.msg.rejected", default: "macOS rejected %@.", target.label)
                return .rejected
            }
        }

        var captureSyncFailed = false
        do {
            try configuration.saveCaptureGeometry(
                displayID: CGMainDisplayID(), width: nativeMode.width, height: nativeMode.height)
        } catch {
            captureSyncFailed = true
        }

        var savedForClient = false
        do {
            savedForClient = try preferences.saveDisplay(output: base, mode: nativeMode,
                                                           previousOutput: previousOutput,
                                                           nominalPercent: DisplayScalePlan.percentages[step])
            try configuration.save(output: base, scaleStep: step)
        } catch {
            outputText = configuration.initialOutput().label
            refreshDisplayState()
            message = L10n.tr("display.msg.saveFailed", default: "Could not save display preference: %@", error.localizedDescription)
            return .rejected
        }

        modeVerification?.cancel()
        modeVerification = nil
        outputText = base.label
        scaleStep = step
        draftWidthText = String(base.width)
        draftHeightText = String(base.height)
        draftScaleStep = step
        refreshDisplayState()

        let outputChanged = previousOutput != base
        if !needsModeSwitch {
            if outputChanged && serverRunning {
                message = L10n.tr("display.msg.updatedLive", default: "RDP output updated to %@ (applying live…).", base.label)
            } else if resolved.isReused {
                message = L10n.tr("display.msg.reusedExisting", default: "Reused existing %@ HiDPI (actual %.1f%% scale).", target.label, resolved.actualPercent)
            } else {
                message = savedForClient
                    ? L10n.tr("display.msg.savedForDevice", default: "Display preference saved for this device.")
                    : L10n.tr("display.msg.saved", default: "Display preference saved.")
            }
            return outputChanged && serverRunning ? .applied : .saved
        }

        if captureSyncFailed {
            message = L10n.tr("display.msg.captureSyncFailed", default: "Display mode changed, but capture geometry could not be synchronized.")
        } else {
            let isHiDPI = nativeMode.hiDPISize != nil
            if resolved.isReused {
                message = isHiDPI
                    ? L10n.tr("display.msg.appliedHiDPIReused", default: "Display: %@ HiDPI · RDP output: %@ · Reused (%.1f%%)", target.label, base.label, resolved.actualPercent)
                    : L10n.tr("display.msg.appliedReused", default: "Display: %@ · RDP output: %@ · Reused (%.1f%%)", target.label, base.label, resolved.actualPercent)
            } else {
                message = isHiDPI
                    ? L10n.tr("display.msg.appliedHiDPI", default: "Display: %@ HiDPI · RDP output: %@", target.label, base.label)
                    : L10n.tr("display.msg.applied", default: "Display: %@ · RDP output: %@", target.label, base.label)
            }
        }
        validateDisplaySwitch(target, step: step)
        return .applied
    }

    func requestMissingModeInstallation(output: String, step: Int) {
        refreshDisplayState()
        guard !isActivating, action(for: output, step: step) == .install,
              let target = resolvedScale(output: output, step: step)?.selected else { return }
        isActivating = true
        message = L10n.tr("display.msg.requestingAdmin", default: "Requesting administrator authorization for %@ HiDPI…", target.label)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: String
            do {
                try DisplayModeOperations.install([target])
                result = L10n.tr("display.msg.hidpiSavedRestart", default: "HiDPI mode %@ saved. Restart macOS to load the new resolution.", target.label)
            } catch {
                result = L10n.tr("display.msg.installFailed", default: "Install not completed: %@", error.localizedDescription)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshDisplayState()
                self.isActivating = false
                self.message = result
            }
        }
    }

}

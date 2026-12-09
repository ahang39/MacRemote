import Foundation

enum L10n {
    /// Resolves a localized string from `Localizable.strings` in `bundle` (defaults to `.main`).
    /// macOS automatically selects the matching `.lproj` from the user's preferred system
    /// languages (including per-app language overrides and `-AppleLanguages`).
    /// When running standalone unit test binaries outside an `.app` bundle, `defaultValue`
    /// (English) is returned.
    static func tr(
        _ key: String,
        default defaultValue: String,
        bundle: Bundle = .main
    ) -> String {
        bundle.localizedString(forKey: key, value: defaultValue, table: "Localizable")
    }

    static func tr(
        _ key: String,
        default defaultValue: String,
        bundle: Bundle = .main,
        _ arguments: CVarArg...
    ) -> String {
        let format = tr(key, default: defaultValue, bundle: bundle)
        return String(format: format, locale: Locale.current, arguments: arguments)
    }
}

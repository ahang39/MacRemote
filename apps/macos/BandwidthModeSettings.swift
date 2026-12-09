import Foundation

/// Single source of truth for MacRemote's two bandwidth modes on the macOS app side.
/// Mirrors src/stream/stream_profile.c. New devices default to `.high`.
enum BandwidthMode: String, CaseIterable, Identifiable, Codable {
    case high
    case low

    var id: Self { self }

    var shortLabel: String {
        switch self {
        case .high: L10n.tr("bandwidth.high.short", default: "High Bandwidth")
        case .low: L10n.tr("bandwidth.low.short", default: "Low Bandwidth")
        }
    }

    var compactLabel: String {
        switch self {
        case .high: L10n.tr("bandwidth.high.compact", default: "High")
        case .low: L10n.tr("bandwidth.low.compact", default: "Low")
        }
    }

    var summary: String {
        switch self {
        case .high: L10n.tr("bandwidth.high.summary", default: "60 fps · up to 100 Mbps · lossless PCM audio")
        case .low: L10n.tr("bandwidth.low.summary", default: "30 fps · avg <200 KB/s · 48–64 kbps audio")
        }
    }

    var clientSummary: String {
        switch self {
        case .high: L10n.tr("bandwidth.high.clientSummary", default: "Best quality & smoothness · AVC444v2 · HiDPI")
        case .low: L10n.tr("bandwidth.low.clientSummary", default: "Data-saving smooth mode · AVC420 · 1080p cap")
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: "bandwidthMode") ?? "") ?? .high
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: "bandwidthMode")
    }
}

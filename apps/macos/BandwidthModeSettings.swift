import Foundation

/// Single source of truth for MacRemote's two bandwidth modes on the macOS app side.
/// Mirrors src/stream/stream_profile.c. New devices default to `.high`.
enum BandwidthMode: String, CaseIterable, Identifiable, Codable {
    case high
    case low

    var id: Self { self }

    var shortLabel: String {
        switch self {
        case .high: "High Bandwidth"
        case .low: "Low Bandwidth"
        }
    }

    var compactLabel: String {
        switch self {
        case .high: "High"
        case .low: "Low"
        }
    }

    var summary: String {
        switch self {
        case .high: "60 fps · up to 100 Mbps · lossless PCM audio"
        case .low: "30 fps · avg <200 KB/s · 48–64 kbps audio"
        }
    }

    var clientSummary: String {
        switch self {
        case .high: "Best quality & smoothness · AVC444v2 · HiDPI"
        case .low: "Data-saving smooth mode · AVC420 · 1080p cap"
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: "bandwidthMode") ?? "") ?? .high
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: "bandwidthMode")
    }
}

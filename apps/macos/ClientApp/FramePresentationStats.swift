import Foundation

/// A static desktop may never produce another paint to wake the renderer.
/// A newer submission or connection invalidates both delayed callbacks and timers.
struct PresentationRetry {
    private(set) var ticket: UInt64 = 0
    private var delayMs = 16

    mutating func reset() {
        ticket &+= 1
        delayMs = 16
    }

    mutating func begin() -> UInt64 {
        ticket &+= 1
        return ticket
    }

    mutating func failed(_ attempt: UInt64) -> Int? {
        guard attempt == ticket else { return nil }
        ticket &+= 1
        // Stop after five attempts. New damage or window restoration resets the budget.
        guard delayMs <= 256 else { return nil }
        defer { delayMs *= 2 }
        return delayMs
    }
}

/// Metal calls back off the main thread. Each surface generation owns its own
/// history, so delayed callbacks cannot contribute to a resized desktop.
final class FramePresentationStats: @unchecked Sendable {
    struct Snapshot: Equatable {
        let fps: Int?
        let p95Ms: Int?

        static let unavailable = Snapshot(fps: nil, p95Ms: nil)
    }

    private struct Sample {
        let presented: Double
        let delayMs: Double?
    }

    private let lock = NSLock()
    private var samples = [Sample?](repeating: nil, count: 256)
    private var cursor = 0
    private let visibleSince: Double

    init(visibleSince: Double = 0) {
        self.visibleSince = visibleSince
    }

    /// Called once for each submitted remote update, never for AppKit redraws.
    func record(commitNs: UInt64, presented: Double) {
        guard commitNs > 0, presented.isFinite, presented > 0 else { return }
        let committed = Double(commitNs) / 1e9
        let delay = (presented - committed) * 1000
        guard delay >= 0, delay < Double(Int.max) else { return }
        lock.lock()
        // A frame held behind another window counts on restore, but the
        // intentionally hidden interval is not a rendering latency sample.
        samples[cursor] = Sample(presented: presented, delayMs: committed >= visibleSince ? delay : nil)
        cursor = (cursor + 1) % samples.count
        lock.unlock()
    }

    func snapshot(now: Double) -> Snapshot {
        lock.lock()
        let history = samples
        lock.unlock()
        let recent = history.compactMap { $0 }.filter {
            $0.presented > now - 1 && $0.presented <= now
        }
        guard !recent.isEmpty else {
            return history[0] == nil ? .unavailable : Snapshot(fps: 0, p95Ms: nil)
        }
        let delays = recent.compactMap(\.delayMs).sorted()
        guard !delays.isEmpty else { return Snapshot(fps: recent.count, p95Ms: nil) }
        let p95 = delays[(delays.count * 95 - 1) / 100]
        return Snapshot(fps: recent.count, p95Ms: Int(p95.rounded()))
    }
}

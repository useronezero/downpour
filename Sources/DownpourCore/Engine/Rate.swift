import Foundation

func monotonicNow() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

/// Shares a speed limit between any number of connections.
public final class RateLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytesPerSecond: Double = 0
    private var paidUntil: Double = 0

    public init(bytesPerSecond: Int64 = 0) { self.bytesPerSecond = Double(bytesPerSecond) }

    /// Zero means unlimited.
    public var limit: Int64 {
        get { lock.withLock { Int64(exactly: bytesPerSecond.rounded()) ?? .max } }
        set { lock.withLock { bytesPerSecond = Double(max(0, newValue)); paidUntil = 0 } }
    }

    /// Accounts for bytes already received and returns how long to wait before asking for more.
    func charge(_ bytes: Int) -> Double {
        lock.withLock {
            guard bytesPerSecond > 0 else { return 0 }
            let now = monotonicNow()
            paidUntil = max(paidUntil, now) + Double(bytes) / bytesPerSecond
            return paidUntil - now
        }
    }
}

/// Smoothed transfer speed.
struct SpeedMeter {
    private(set) var rate: Double = 0
    private var last: (time: Double, bytes: Int64)?
    /// For how long something has been arriving.
    private var age = 0.0
    var smoothing = 1.5

    mutating func sample(_ bytes: Int64, at now: Double = monotonicNow()) {
        defer { last = (now, bytes) }
        guard let last, now > last.time else { return }
        let dt = now - last.time
        let instant = Double(max(0, bytes - last.bytes)) / dt
        // Connections start slowly. An average over all that would show less than the truth for many seconds, so at the beginning it
        // only reaches back a third of the way.
        if rate > 0 { age += dt }
        rate = rate == 0 ? instant : rate + (1 - exp(-dt / min(smoothing, max(0.2, age / 3)))) * (instant - rate)
        if rate < 1 { rate = 0; age = 0 }
    }

    mutating func reset() { rate = 0; age = 0; last = nil }
    /// The time until the next sample doesn't count.
    mutating func pause() { last = nil }
}

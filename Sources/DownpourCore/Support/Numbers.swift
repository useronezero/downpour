import Foundation

// Numbers that come from servers and files can be anything. Swift stops the whole app when one doesn't fit
// where it is put, so everything from outside goes through these.

extension Int64 {
    /// Nil if it isn't a number that fits.
    init?(checked d: Double) {
        guard d.isFinite, d > -9.2e18, d < 9.2e18 else { return nil }
        self = Int64(d)
    }

    /// Stops at the largest number instead of overflowing.
    public func plus(_ other: Int64) -> Int64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? (other > 0 ? .max : .min) : sum
    }
}

extension Double {
    /// What it is if that makes sense, or else the nearest end of the range. Not-a-number becomes the lower end.
    func within(_ range: ClosedRange<Double>) -> Double { isNaN ? range.lowerBound : min(max(self, range.lowerBound), range.upperBound) }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}

/// `count` bytes from `start`, or nil if no file could have them.
func byteRange(_ start: Int64, _ count: Int64) -> Range<Int64>? {
    guard start >= 0, count > 0, start <= 1 << 60, count <= 1 << 60 else { return nil }
    return start..<start + count
}

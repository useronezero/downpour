import Foundation

/// The byte ranges of one file, and which connection is fetching each of them.
///
/// Invariants, which the tests check after every operation:
/// - segments are sorted, contiguous, and cover exactly `0..<total`
/// - `start <= written <= reserved <= end` for every segment
public struct SegmentMap: Equatable {
    public struct Segment: Equatable, Identifiable {
        public let id: Int
        public fileprivate(set) var start: Int64
        /// Exclusive. Shrinks when another connection takes over the tail.
        public fileprivate(set) var end: Int64
        /// Everything in `start..<written` is in the file.
        public fileprivate(set) var written: Int64
        /// Bytes up to here have been handed to a writer but may not be in the file yet.
        fileprivate var reserved: Int64
        public fileprivate(set) var owner: Int?

        public var isDone: Bool { written >= end }
        public var remaining: Int64 { end - written }
        fileprivate var splittable: Int64 { end - reserved }
    }

    public struct Claim: Equatable {
        public let segment: Segment
        /// A connection that lost this segment and must be told to stop.
        public let evicted: Int?
    }

    public let total: Int64
    public private(set) var segments: [Segment]
    private var nextID: Int

    public init(total: Int64) {
        precondition(total >= 0)
        self.total = total
        segments = total == 0 ? [] : [Segment(id: 0, start: 0, end: total, written: 0, reserved: 0, owner: nil)]
        nextID = 1
    }

    public var received: Int64 { segments.reduce(0) { $0 + $1.written - $1.start } }
    public var isComplete: Bool { segments.allSatisfy(\.isDone) }
    public func segment(ownedBy owner: Int) -> Segment? { segments.first { $0.owner == owner } }

    // MARK: Handing out work

    /// Finds the most useful range for an idle connection to fetch.
    ///
    /// Abandoned ranges come first. Otherwise the range that would finish *last* is split, in
    /// proportion to how fast the two connections are, so that both should finish together. A
    /// crawling connection near the end of a file loses its range entirely.
    ///
    /// - Parameters:
    ///   - overdue: connections that have been silent for unusually long. They lose their range as well.
    ///   - delay: how many seconds it will take until this connection gets anything.
    ///   - worth: how many seconds of work there must be on top of that, so that another request is worth it.
    ///   - speedOf: bytes per second of a connection, or nil if it is too new to judge.
    public mutating func claim(by owner: Int, minSplit: Int64, overdue: Set<Int> = [], delay: Double = 0, worth: Double = 1, speedOf: (Int) -> Double?) -> Claim? {
        func isFree(_ s: Segment) -> Bool { !s.isDone && s.owner == nil }
        func isStuck(_ s: Segment) -> Bool { !s.isDone && s.owner.map { $0 != owner && overdue.contains($0) } == true }
        if let i = segments.firstIndex(where: isFree) ?? segments.firstIndex(where: isStuck) {
            let loser = segments[i].owner
            segments[i].owner = owner
            segments[i].reserved = segments[i].written
            return Claim(segment: segments[i], evicted: loser)
        }

        let known = segments.compactMap { $0.isDone ? nil : $0.owner.flatMap(speedOf) }
        let average = known.isEmpty ? nil : known.reduce(0, +) / Double(known.count)

        var victim: Int?
        var longest = 0.0
        for (i, s) in segments.enumerated() where s.owner != nil && s.owner != owner && s.splittable > 0 {
            let speed = max(s.owner.flatMap(speedOf) ?? average ?? 1, (average ?? 1) * 0.01, 1)
            let eta = Double(s.splittable) / speed
            if eta > longest { longest = eta; victim = i }
        }
        guard let v = victim, let victimOwner = segments[v].owner else { return nil }
        let left = segments[v].splittable

        // While connections are still ramping up nobody has a speed yet: halve by size.
        guard let average, average > 0 else {
            return left >= 2 * minSplit ? split(v, keeping: left / 2, for: owner) : nil
        }

        // Another request costs a few round trips, so leave alone anything that is about to finish.
        guard longest >= worth + delay else { return nil }

        let victimSpeed = speedOf(victimOwner) ?? average
        let mySpeed = max(speedOf(owner) ?? average, 1)
        // Until this one gets anything, the other one goes on alone.
        let keep = Int64((Double(left) + delay * mySpeed) * victimSpeed / (victimSpeed + mySpeed))

        if keep < max(64 << 10, Int64(victimSpeed * worth / 2)) {
            guard mySpeed > victimSpeed * 2, longest > delay * 2 else { return nil }
            segments[v].owner = owner
            segments[v].reserved = segments[v].written
            return Claim(segment: segments[v], evicted: victimOwner)
        }
        guard left - keep >= min(minSplit, 64 << 10) else { return nil }
        return split(v, keeping: keep, for: owner)
    }

    private mutating func split(_ i: Int, keeping keep: Int64, for owner: Int) -> Claim? {
        let page: Int64 = 16 << 10
        var cut = segments[i].reserved + keep
        cut = (cut + page - 1) / page * page
        guard cut > segments[i].reserved, cut < segments[i].end else { return nil }
        let tail = Segment(id: nextID, start: cut, end: segments[i].end, written: cut, reserved: cut, owner: owner)
        nextID += 1
        segments[i].end = cut
        segments.insert(tail, at: i + 1)
        return Claim(segment: tail, evicted: nil)
    }

    // MARK: Recording progress

    /// Claims the right to write `count` bytes that arrived for absolute position `offset`, or returns
    /// nil if this connection should stop. May want fewer bytes than offered, when the tail of the
    /// range has been handed to someone else.
    ///
    /// The position comes from the connection's own request, not from the map. If the two ever
    /// disagree the bytes are refused, so nothing can be written in the wrong place.
    public mutating func reserve(_ offset: Int64, count: Int, for owner: Int) -> Int? {
        guard let i = segments.firstIndex(where: { $0.owner == owner }), segments[i].written == offset else { return nil }
        let wanted = Int(min(Int64(count), segments[i].end - segments[i].written))
        guard wanted > 0 else { return nil }
        segments[i].reserved = offset + Int64(wanted)
        return wanted
    }

    /// Records that the last reservation is in the file. Returns true when the range is finished.
    @discardableResult
    public mutating func commit(for owner: Int) -> Bool {
        guard let i = segments.firstIndex(where: { $0.owner == owner }) else { return true }
        segments[i].written = segments[i].reserved
        return segments[i].isDone
    }

    /// For a stream that has reached the end of its range and goes on past it: gives it the next range as well, as long
    /// as nobody has got anything of that. Some links only work once, and then nobody else ever will.
    public mutating func extend(_ owner: Int) -> Claim? {
        guard let i = segments.firstIndex(where: { $0.owner == owner }), segments[i].isDone, i + 1 < segments.count,
              segments[i + 1].reserved == segments[i + 1].start, !segments[i + 1].isDone else { return nil }
        let next = segments.remove(at: i + 1)
        segments[i].end = next.end
        return Claim(segment: segments[i], evicted: next.owner)
    }

    /// Makes one range out of neighbours that nobody has. Where only one connection is left to fetch them all, it then needs a single request.
    public mutating func joinFree() {
        for i in segments.indices.dropLast().reversed() {
            let next = segments[i + 1]
            guard segments[i].owner == nil, !segments[i].isDone, next.owner == nil, !next.isDone, next.reserved == next.start else { continue }
            segments[i].end = next.end
            segments.remove(at: i + 1)
        }
    }

    /// Gives up whatever this connection was working on. Its progress is kept.
    public mutating func release(_ owner: Int) {
        for i in segments.indices where segments[i].owner == owner {
            segments[i].owner = nil
            segments[i].reserved = segments[i].written
        }
        compact()
    }

    // MARK: Checking joins

    /// True if every byte of the range is in the file.
    public func holds(_ range: Range<Int64>) -> Bool {
        for s in segments where s.end > range.lowerBound {
            if s.written >= range.upperBound { return true }
            if !s.isDone { return false }
        }
        return range.upperBound <= total
    }

    /// Forgets what this connection's range contains, because it turned out to be wrong.
    public mutating func rewind(_ owner: Int) {
        guard let i = segments.firstIndex(where: { $0.owner == owner }) else { return }
        segments[i].written = segments[i].start
        segments[i].reserved = segments[i].start
    }

    /// Marks a finished stretch as missing, so that it is fetched again.
    public mutating func discard(_ range: Range<Int64>) {
        var result: [Segment] = []
        func add(_ start: Int64, _ end: Int64, written: Int64, reserved: Int64, owner: Int?) {
            guard start < end else { return }
            result.append(Segment(id: nextID, start: start, end: end, written: written, reserved: reserved, owner: owner))
            nextID += 1
        }
        for s in segments {
            let a = max(s.start, range.lowerBound), b = min(s.end, range.upperBound)
            guard a < b, s.written > a else { result.append(s); continue }
            add(s.start, a, written: a, reserved: a, owner: nil)
            add(a, b, written: a, reserved: a, owner: nil)
            add(b, s.end, written: max(b, s.written), reserved: max(b, s.reserved), owner: s.isDone ? nil : s.owner)
        }
        segments = result
    }

    /// Takes back the last bytes of a finished stretch, because nobody has compared it with its neighbour yet. Whoever fetches them
    /// again compares what comes before them first, and so finds out if the stretch arrived damaged.
    public mutating func reopen(_ range: Range<Int64>, last count: Int64) {
        guard let i = segments.firstIndex(where: { $0.start < range.upperBound && $0.end >= range.upperBound }), segments[i].isDone else { return }
        let s = segments[i], start = max(s.start, range.lowerBound), end = range.upperBound, kept = max(start, end - count)
        var parts: [Segment] = []
        func add(_ a: Int64, _ b: Int64, written: Int64) {
            guard a < b else { return }
            parts.append(Segment(id: nextID, start: a, end: b, written: written, reserved: written, owner: nil))
            nextID += 1
        }
        add(s.start, start, written: start)
        add(start, end, written: kept)
        add(end, s.end, written: s.end)
        segments.replaceSubrange(i...i, with: parts)
    }

    /// Merges finished neighbours so the list stays short on very long downloads.
    private mutating func compact() {
        var merged: [Segment] = []
        for s in segments {
            if let last = merged.last, last.isDone, s.isDone, last.owner == nil, s.owner == nil {
                merged[merged.count - 1].end = s.end
                merged[merged.count - 1].written = s.end
                merged[merged.count - 1].reserved = s.end
            } else {
                merged.append(s)
            }
        }
        segments = merged
    }
}

// Saved as [[start, end, written], ...]. Ownership is meaningless after a restart, so it is dropped.
extension SegmentMap: Codable {
    private enum CodingKeys: String, CodingKey { case total, segments }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        total = try c.decode(Int64.self, forKey: .total)
        let rows = try c.decode([[Int64]].self, forKey: .segments)
        var expected: Int64 = 0
        segments = []
        for (i, r) in rows.enumerated() {
            guard r.count == 3, r[0] == expected, r[1] > r[0], r[2] >= r[0], r[2] <= r[1] else {
                throw DecodingError.dataCorruptedError(forKey: .segments, in: c, debugDescription: "bad segment \(i)")
            }
            segments.append(Segment(id: i, start: r[0], end: r[1], written: r[2], reserved: r[2], owner: nil))
            expected = r[1]
        }
        guard expected == total else {
            throw DecodingError.dataCorruptedError(forKey: .segments, in: c, debugDescription: "segments do not cover the file")
        }
        nextID = segments.count
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(total, forKey: .total)
        try c.encode(segments.map { [$0.start, $0.end, $0.written] }, forKey: .segments)
    }
}

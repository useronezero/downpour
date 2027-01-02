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
        /// Up to here, it has been compared with what came after it. Zero if nobody has done that yet.
        fileprivate var sound: Int64 = 0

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
    /// Where nobody has been yet, if the connections have to stay together, see `keepTogether`, and how much of that is given out at a time.
    private var frontier: Int64?, stride: Int64 = 0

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
    ///   - pending: how many seconds it will take until a connection that has a range already gets anything.
    ///   - speedOf: bytes per second of a connection, or nil if it is too new to judge.
    public mutating func claim(by owner: Int, minSplit: Int64, overdue: Set<Int> = [], delay: Double = 0, worth: Double = 1, pending: (Int) -> Double = { _ in 0 }, speedOf: (Int) -> Double?) -> Claim? {
        func isFree(_ s: Segment) -> Bool { !s.isDone && s.owner == nil && s.start != frontier }
        func isStuck(_ s: Segment) -> Bool { !s.isDone && s.owner.map { $0 != owner && overdue.contains($0) } == true }
        if let i = freeOne(isFree) ?? advance() ?? segments.firstIndex(where: isStuck) {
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
            let eta = (s.owner.map(pending) ?? 0) + Double(s.splittable) / speed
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

        // Nobody is faster than somebody else because neither has got anything yet. Otherwise they would take it from each other for ever.
        let victimSpeed = max(speedOf(victimOwner) ?? average, 1)
        let mySpeed = max(speedOf(owner) ?? average, 1)
        // Until this one gets anything, the other one goes on alone. But that one may still be on its way itself.
        let ahead = pending(victimOwner), keep = Int64((Double(left) + (delay - ahead) * mySpeed) * victimSpeed / (victimSpeed + mySpeed))

        if keep < max(64 << 10, Int64(victimSpeed * worth / 2)) {
            // Far from here, a new connection takes seconds to get going. If one that stands already has nothing to do, it can be done with the last
            // piece before the other one has begun.
            guard mySpeed > victimSpeed * 2 && longest > delay * 2 || ahead > delay && delay + Double(left) / mySpeed < longest * 0.7 else { return nil }
            segments[v].owner = owner
            segments[v].reserved = segments[v].written
            return Claim(segment: segments[v], evicted: victimOwner)
        }
        guard left - keep >= min(minSplit, 64 << 10) else { return nil }
        return split(v, keeping: keep, for: owner)
    }

    /// Some disks can't leave gaps in a file: macOS fills everything in front of the farthest byte with zeros before it goes on. There, the connections
    /// go through the file from the front, next to each other.
    /// - Parameter stride: how much each of them gets at a time.
    public mutating func keepTogether(stride: Int64) {
        guard let last = segments.last, !last.isDone else { return }
        self.stride = max(1, stride)
        guard last.owner != nil || last.reserved > last.start else { frontier = last.start; return }
        // After a pause, whoever was in front has all that nobody has seen as well. Those who come would share that, all over the file.
        let cut = last.reserved + self.stride
        guard last.end - cut > self.stride / 2 else { return }
        segments[segments.count - 1].end = cut
        segments.append(Segment(id: nextID, start: cut, end: last.end, written: cut, reserved: cut, owner: nil))
        nextID += 1
        frontier = cut
    }

    /// The next one that nobody has seen.
    private mutating func advance() -> Int? {
        guard let f = frontier, let last = segments.last, last.start == f, last.owner == nil else { return nil }
        // No crumbs at the end.
        guard last.end - f > stride + stride / 2 else { frontier = nil; return segments.count - 1 }
        segments[segments.count - 1].end = f + stride
        segments.append(Segment(id: nextID, start: f + stride, end: last.end, written: f + stride, reserved: f + stride, owner: nil))
        nextID += 1
        frontier = f + stride
        return segments.count - 2
    }

    /// Of all the ranges that nobody has, the one to begin with. A stream that reaches the end of its own may go on with the next (see `extend`), and
    /// whoever had just asked for that would have asked in vain. So it isn't the one right behind somebody, but one in the middle of the longest row.
    private func freeOne(_ isFree: (Segment) -> Bool) -> Int? {
        var best: (index: Int, size: Int64)?, first: Int?
        for i in 0...segments.count {
            if i < segments.count, isFree(segments[i]) { first = first ?? i; continue }
            guard let a = first else { continue }
            first = nil
            let size = segments[a..<i].reduce(0) { $0 + $1.remaining }, isBehind = a > 0 && segments[a - 1].owner != nil && !segments[a - 1].isDone
            if size > best?.size ?? 0 { best = (isBehind ? a + (i - a) / 2 : a, size) }
        }
        return best?.index
    }

    /// Cuts what is left into as many ranges as there may be connections in the end. Whoever is at work keeps the beginning of what they have,
    /// and the rest is there for those who come. Otherwise, each of them would cut off a part of what somebody else has asked for already.
    public mutating func divide(into count: Int, minSplit: Int64) {
        let page: Int64 = 16 << 10, open = segments.filter { !$0.isDone }, all = open.reduce(0) { $0 + $1.splittable }
        guard frontier == nil, open.count < count, all >= 2 * minSplit else { return }
        let size = max(minSplit, all / Int64(count))
        segments = segments.flatMap { s -> [Segment] in
            let parts = s.isDone ? 1 : (s.splittable + size / 2) / size
            guard parts > 1 else { return [s] }
            var cuts = (1..<parts).map { (s.reserved + s.splittable * $0 / parts + page - 1) / page * page }.filter { $0 > s.reserved && $0 < s.end }
            cuts = cuts.enumerated().filter { $0.offset == 0 || $0.element > cuts[$0.offset - 1] }.map(\.element)
            var all = [s]
            for (i, cut) in cuts.enumerated() {
                all[all.count - 1].end = cut
                all.append(Segment(id: nextID, start: cut, end: i + 1 < cuts.count ? cuts[i + 1] : s.end, written: cut, reserved: cut, owner: nil))
                nextID += 1
            }
            return all
        }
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
        if segments[i + 1].start == frontier { _ = advance() }
        let next = segments.remove(at: i + 1)
        segments[i].end = next.end
        return Claim(segment: segments[i], evicted: next.owner)
    }

    /// Makes one range out of neighbours that nobody has. Where only one connection is left to fetch them all, it then needs a single request.
    public mutating func joinFree() {
        // Whoever is alone goes from the front to the end anyway. Until somebody else comes, see `keepTogether`.
        frontier = nil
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

    /// A stream goes on bringing what has been cut off its range in the meantime. If whoever got that leaves it without having fetched any of it, the stream
    /// keeps it after all, and nobody has to ask again.
    /// - Parameter reach: up to where a connection has asked.
    public mutating func takeBack(reach: (Int) -> Int64) {
        for i in segments.indices.reversed() {
            guard let owner = segments[i].owner, segments[i].splittable > 0 else { continue }
            let end = reach(owner)
            while i + 1 < segments.count, case let next = segments[i + 1], next.owner == nil, !next.isDone, next.reserved == next.start, next.start != frontier, next.end <= end {
                segments[i].end = next.end
                segments.remove(at: i + 1)
            }
        }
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

    /// Notes that what this connection's range contains, up to `offset`, lines up with what has come after it.
    public mutating func confirm(_ owner: Int, upTo offset: Int64) {
        guard let i = segments.firstIndex(where: { $0.owner == owner }), segments[i].written == offset else { return }
        segments[i].sound = offset
    }

    /// Forgets what this connection's range contains, because it turned out to be wrong. What had been found to be sound before that stays. If
    /// nothing has come since then, it can't have been that sound after all.
    /// - Returns: what has to come again.
    @discardableResult
    public mutating func rewind(_ owner: Int) -> Range<Int64> {
        guard let i = segments.firstIndex(where: { $0.owner == owner }) else { return 0..<0 }
        let s = segments[i], back = s.sound < s.written ? max(s.start, s.sound) : s.start
        segments[i].written = back
        segments[i].reserved = back
        if back == s.start { segments[i].sound = 0 }
        return back..<s.written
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

    /// Takes back the last bytes of everything that is complete, because nobody knows whether it still belongs to the same file. Whoever fetches them again
    /// compares what comes before them first. If that is different, all of that stretch comes again.
    public mutating func doubtAll(last count: Int64) {
        compact()
        for i in segments.indices where segments[i].isDone && segments[i].owner == nil {
            segments[i].written = max(segments[i].start, segments[i].end - count)
            segments[i].reserved = segments[i].written
            segments[i].sound = 0
        }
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

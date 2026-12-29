import XCTest
@testable import DownpourCore

final class SegmentMapTests: XCTestCase {
    private func assertSound(_ map: SegmentMap, file: StaticString = #filePath, line: UInt = #line) {
        var expected: Int64 = 0
        for s in map.segments {
            XCTAssertEqual(s.start, expected, "gap or overlap", file: file, line: line)
            XCTAssertGreaterThan(s.end, s.start, file: file, line: line)
            XCTAssert(s.written >= s.start && s.written <= s.end, file: file, line: line)
            expected = s.end
        }
        XCTAssertEqual(expected, map.total, file: file, line: line)
        let owners = map.segments.compactMap(\.owner)
        XCTAssertEqual(owners.count, Set(owners).count, "a connection owns two ranges", file: file, line: line)
    }

    /// Simulates many random downloads: connections of different speeds joining, dying and being evicted.
    func testRandomDownloadsAlwaysProduceTheRightFile() throws {
        for seed in 1...300 {
            var random = Generator(seed: UInt64(seed))
            let size = Int.random(in: 1...600_000, using: &random)
            let source = Array((0..<size / 8 + 1).flatMap { _ in withUnsafeBytes(of: random.next()) { Array($0) } }.prefix(size))
            var output = [UInt8](repeating: 0, count: size)
            var map = SegmentMap(total: Int64(size))
            let speeds = (0..<8).map { _ in Double.random(in: 1000...1_000_000, using: &random) }
            var speedsKnown = false
            var steps = 0

            while !map.isComplete {
                steps += 1
                XCTAssertLessThan(steps, 200_000, "never finishes")
                let me = Int.random(in: 0..<8, using: &random)
                if Int.random(in: 0..<200, using: &random) == 0 { speedsKnown = true }

                if map.segment(ownedBy: me) == nil {
                    if let claim = map.claim(by: me, minSplit: 4096, overdue: Int.random(in: 0..<20, using: &random) == 0 ? [Int.random(in: 0..<8, using: &random)] : [], delay: Double.random(in: 0...2, using: &random), speedOf: { speedsKnown ? speeds[$0] : nil }) {
                        XCTAssertEqual(claim.segment.owner, me)
                        if let e = claim.evicted { XCTAssertNil(map.segment(ownedBy: e)) }
                    }
                } else if Int.random(in: 0..<40, using: &random) == 0 {
                    map.release(me)
                } else if Int.random(in: 0..<150, using: &random) == 0 {
                    // Found to be damaged: wipe it, as if it had never arrived.
                    let mine = map.segment(ownedBy: me)!
                    output.replaceSubrange(Int(mine.start)..<Int(mine.written), with: repeatElement(0, count: Int(mine.written - mine.start)))
                    map.rewind(me)
                } else if Int.random(in: 0..<150, using: &random) == 0, let done = map.segments.filter(\.isDone).randomElement(using: &random) {
                    let a = Int64.random(in: done.start..<done.end, using: &random), b = Int64.random(in: a + 1...done.end, using: &random)
                    output.replaceSubrange(Int(a)..<Int(b), with: repeatElement(0, count: Int(b - a)))
                    map.discard(a..<b)
                    XCTAssertFalse(map.holds(a..<b)); assertSound(map)
                } else if Int.random(in: 0..<150, using: &random) == 0, let done = map.segments.filter({ $0.isDone && $0.owner == nil }).randomElement(using: &random) {
                    // Not compared before a pause: its last bytes are fetched again.
                    let a = Int64.random(in: done.start..<done.end, using: &random), b = Int64.random(in: a + 1...done.end, using: &random), count = Int64.random(in: 1...9000, using: &random)
                    let before = map.received
                    map.reopen(a..<b, last: count)
                    XCTAssertEqual(before - map.received, min(count, b - a)); XCTAssertFalse(map.holds(b - 1..<b)); assertSound(map)
                } else if Int.random(in: 0..<60, using: &random) == 0 {
                    // Only one is left, and gets as much as possible at once.
                    let before = map.received
                    map.joinFree()
                    XCTAssertEqual(map.received, before); assertSound(map)
                    for (a, b) in zip(map.segments, map.segments.dropFirst()) where a.owner == nil && b.owner == nil && !a.isDone && !b.isDone { XCTAssertGreaterThan(b.written, b.start) }
                } else if let at = map.segment(ownedBy: me)?.written, let n = map.reserve(at, count: Int.random(in: 1...14_000, using: &random), for: me) {
                    output.replaceSubrange(Int(at)..<Int(at) + n, with: source[Int(at)..<Int(at) + n])
                    // Another connection may take part of the tail between these two steps.
                    if Bool.random(using: &random) {
                        let other = (me + 1) % 8
                        if map.segment(ownedBy: other) == nil { _ = map.claim(by: other, minSplit: 16384, speedOf: { speedsKnown ? speeds[$0] : nil }) }
                    }
                    if map.commit(for: me) {
                        // Its stream may bring what comes next as well.
                        if Bool.random(using: &random), let more = map.extend(me) {
                            if let e = more.evicted { XCTAssertNil(map.segment(ownedBy: e)) }
                            assertSound(map)
                        } else { map.release(me) }
                    }
                }
                if steps % 50 == 0 { assertSound(map) }
            }
            assertSound(map)
            XCTAssertEqual(output, source, "seed \(seed)")
        }
    }

    func testBytesForTheWrongPlaceAreRefused() {
        var map = SegmentMap(total: 1_000_000)
        _ = map.claim(by: 0, minSplit: 1024) { _ in nil }
        XCTAssertEqual(map.reserve(0, count: 100, for: 0), 100)
        map.commit(for: 0)
        XCTAssertNil(map.reserve(0, count: 100, for: 0), "already written")
        XCTAssertNil(map.reserve(500, count: 100, for: 0), "would leave a hole")
        XCTAssertNil(map.reserve(100, count: 100, for: 1), "not the owner")
        XCTAssertEqual(map.received, 100)
    }

    func testTheSilentLoseTheirRange() {
        var map = SegmentMap(total: 1_000_000)
        for owner in 0...2 { _ = map.claim(by: owner, minSplit: 1024) { _ in nil } }
        let silent = map.segment(ownedBy: 1)!
        _ = map.reserve(silent.start, count: 1000, for: 1); map.commit(for: 1)
        let claim = map.claim(by: 3, minSplit: 1 << 30, overdue: [1]) { _ in nil }
        XCTAssertEqual(claim?.evicted, 1)
        XCTAssertEqual(claim?.segment.written, silent.start + 1000, "what it has fetched stays")
        XCTAssertNil(map.claim(by: 1, minSplit: 1 << 30, overdue: [1]) { _ in nil }, "nothing is left for it")
        // What nobody has comes first.
        map.release(0)
        XCTAssertNil(map.claim(by: 1, minSplit: 1 << 30, overdue: [2]) { _ in nil }?.evicted)
    }

    func testAStreamGoesOnWhereNobodyHasBegun() {
        var map = SegmentMap(total: 1_000_000)
        for owner in 0...2 { _ = map.claim(by: owner, minSplit: 1024) { _ in nil } }
        let first = map.segment(ownedBy: 0)!, second = map.segments[1], third = map.segments[2]
        XCTAssertNil(map.extend(0), "it isn't at the end of its own yet")
        _ = map.reserve(0, count: Int(first.end), for: 0); map.commit(for: 0)
        XCTAssertEqual(map.extend(0)?.evicted, second.owner)
        XCTAssertEqual(map.segment(ownedBy: 0)?.end, second.end)
        XCTAssertNil(map.segment(ownedBy: second.owner!))
        _ = map.reserve(first.end, count: Int(second.end - second.start), for: 0); map.commit(for: 0)
        _ = map.reserve(third.start, count: 1, for: third.owner!)
        XCTAssertNil(map.extend(0), "something of the next one is on its way into the file")
        map.commit(for: third.owner!)
        XCTAssertNil(map.extend(0), "somebody has begun with the next one")
    }

    func testKnowingWhatIsThere() {
        var map = SegmentMap(total: 1000)
        _ = map.claim(by: 0, minSplit: 1) { _ in nil }
        _ = map.reserve(0, count: 300, for: 0); map.commit(for: 0)
        XCTAssertTrue(map.holds(0..<300)); XCTAssertTrue(map.holds(299..<300))
        XCTAssertFalse(map.holds(299..<301)); XCTAssertFalse(map.holds(500..<600))
        _ = map.reserve(300, count: 700, for: 0); map.commit(for: 0); map.release(0)
        XCTAssertTrue(map.holds(0..<1000)); XCTAssertFalse(map.holds(900..<1001))
        map.discard(400..<500)
        XCTAssertEqual(map.received, 900)
        XCTAssertEqual(map.segments.map { [$0.start, $0.end, $0.written] }, [[0, 400, 400], [400, 500, 400], [500, 1000, 1000]])
    }

    func testRampUpDividesEvenly() {
        var map = SegmentMap(total: 160 << 20)
        for i in 0..<16 { XCTAssertNotNil(map.claim(by: i, minSplit: 256 << 10) { _ in nil }) }
        XCTAssertEqual(Set(map.segments.map { $0.end - $0.start }), [10 << 20])
    }

    func testSmallFilesAreNotSplit() {
        var map = SegmentMap(total: 300_000)
        XCTAssertNotNil(map.claim(by: 0, minSplit: 256 << 10) { _ in nil })
        XCTAssertNil(map.claim(by: 1, minSplit: 256 << 10) { _ in nil })
    }

    func testFastConnectionTakesOverFromACrawlingOne() {
        var map = SegmentMap(total: 1_000_000)
        _ = map.claim(by: 0, minSplit: 256 << 10) { _ in nil }
        let claim = map.claim(by: 1, minSplit: 256 << 10) { $0 == 0 ? 5_000 : 5_000_000 }
        XCTAssertEqual(claim?.evicted, 0)
        // And the slow one must not take it straight back.
        XCTAssertNil(map.claim(by: 0, minSplit: 256 << 10) { $0 == 0 ? 5_000 : 5_000_000 })
    }

    func testSplitsInProportionToSpeed() throws {
        var map = SegmentMap(total: 100 << 20)
        _ = map.claim(by: 0, minSplit: 256 << 10) { _ in nil }
        let claim = try XCTUnwrap(map.claim(by: 1, minSplit: 256 << 10) { $0 == 0 ? 1_000_000 : 3_000_000 })
        XCTAssertEqual(Double(claim.segment.remaining) / Double(100 << 20), 0.75, accuracy: 0.01)
    }

    func testSavingAndDamagedFiles() throws {
        var map = SegmentMap(total: 10 << 20)
        for i in 0..<4 { _ = map.claim(by: i, minSplit: 1024) { _ in nil } }
        for i in 0..<4 { _ = map.reserve(map.segment(ownedBy: i)!.written, count: 5000 * (i + 1), for: i); map.commit(for: i) }
        let back = try JSONDecoder().decode(SegmentMap.self, from: JSONEncoder().encode(map))
        XCTAssertEqual(back.received, map.received)
        XCTAssertNil(back.segments.first { $0.owner != nil })
        for bad in [#"{"total":10,"segments":[[0,5,0]]}"#, #"{"total":10,"segments":[[0,5,0],[6,10,6]]}"#, #"{"total":10,"segments":[[0,10,11]]}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(SegmentMap.self, from: Data(bad.utf8)))
        }
    }
}

struct Generator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 | 1 }
    mutating func next() -> UInt64 { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return state }
}

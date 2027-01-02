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
            // On some disks, they have to stay together.
            if seed % 3 == 0 { map.keepTogether(stride: Int64.random(in: 1...100_000, using: &random)) }
            let speeds = (0..<8).map { _ in Double.random(in: 1000...1_000_000, using: &random) }
            var speedsKnown = false
            var steps = 0

            while !map.isComplete {
                steps += 1
                XCTAssertLessThan(steps, 200_000, "never finishes")
                let me = Int.random(in: 0..<8, using: &random)
                if Int.random(in: 0..<200, using: &random) == 0 { speedsKnown = true }

                if map.segment(ownedBy: me) == nil {
                    let ways = (0..<8).map { _ in max(0, Double.random(in: -3...3, using: &random)) }
                    if let claim = map.claim(by: me, minSplit: 4096, overdue: Int.random(in: 0..<20, using: &random) == 0 ? [Int.random(in: 0..<8, using: &random)] : [], delay: Double.random(in: 0...2, using: &random), pending: { ways[$0] }, speedOf: { speedsKnown ? speeds[$0] : nil }) {
                        XCTAssertEqual(claim.segment.owner, me)
                        if let e = claim.evicted { XCTAssertNil(map.segment(ownedBy: e)) }
                    }
                } else if Int.random(in: 0..<40, using: &random) == 0 {
                    map.release(me)
                } else if Int.random(in: 0..<150, using: &random) == 0 {
                    // Found to be damaged: wipe it, as if it had never arrived.
                    let mine = map.segment(ownedBy: me)!, lost = map.rewind(me)
                    XCTAssertEqual(lost.upperBound, mine.written); XCTAssertEqual(map.segment(ownedBy: me)?.written, lost.lowerBound); assertSound(map)
                    output.replaceSubrange(Int(lost.lowerBound)..<Int(lost.upperBound), with: repeatElement(0, count: lost.count))
                } else if Int.random(in: 0..<100, using: &random) == 0, let mine = map.segment(ownedBy: me) {
                    map.confirm(me, upTo: mine.written)
                    XCTAssertEqual(map.segment(ownedBy: me)?.written, mine.written)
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
                } else if Int.random(in: 0..<400, using: &random) == 0 {
                    // Nobody knows whether it is still the same file, so the last bytes of what is complete come again.
                    let before = map
                    map.doubtAll(last: Int64.random(in: 1...9000, using: &random))
                    XCTAssertLessThanOrEqual(map.received, before.received); assertSound(map); XCTAssertFalse(map.segments.contains { $0.isDone && $0.owner == nil })
                    for s in map.segments where s.owner == nil && s.written > s.start { XCTAssertTrue(before.holds(s.start..<s.written)) }
                } else if Int.random(in: 0..<80, using: &random) == 0 {
                    let before = map.received
                    map.divide(into: Int.random(in: 1...12, using: &random), minSplit: 4096)
                    XCTAssertEqual(map.received, before); assertSound(map)
                } else if Int.random(in: 0..<60, using: &random) == 0 {
                    // Only one is left, and gets as much as possible at once.
                    let before = map.received
                    map.joinFree()
                    XCTAssertEqual(map.received, before); assertSound(map)
                    if seed % 3 != 0 { for (a, b) in zip(map.segments, map.segments.dropFirst()) where a.owner == nil && b.owner == nil && !a.isDone && !b.isDone { XCTAssertGreaterThan(b.written, b.start) } }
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

    /// Under a speed limit, a range is fetched in many small pieces. One that arrives damaged must not cost all those before it.
    func testOnlyWhatIsInDoubtComesAgain() {
        var map = SegmentMap(total: 1000)
        _ = map.claim(by: 1, minSplit: 10) { _ in nil }
        func arrives(_ count: Int) { let at = map.segment(ownedBy: 1)!.written; XCTAssertEqual(map.reserve(at, count: count, for: 1), count); map.commit(for: 1) }
        arrives(100); XCTAssertEqual(map.rewind(1), 0..<100, "nobody has compared any of it")
        arrives(100); map.confirm(1, upTo: 99); XCTAssertEqual(map.rewind(1), 0..<100, "that is somewhere else")
        arrives(100); map.confirm(1, upTo: 100); arrives(50)
        XCTAssertEqual(map.rewind(1), 100..<150); XCTAssertEqual(map.received, 100)
        // Whoever goes on with it later knows as well.
        arrives(50); map.release(1); _ = map.claim(by: 1, minSplit: 10) { _ in nil }
        XCTAssertEqual(map.rewind(1), 100..<150)
        XCTAssertEqual(map.rewind(1), 0..<100, "twice in a row in the same place: it is what comes before that is wrong")
        XCTAssertEqual(map.rewind(1), 0..<0); XCTAssertEqual(map.rewind(2), 0..<0)
        // Nothing of that counts for what has been fetched anew.
        arrives(1000); map.confirm(1, upTo: 1000); map.release(1); map.discard(400..<600)
        _ = map.claim(by: 1, minSplit: 10) { _ in nil }; arrives(100)
        XCTAssertEqual(map.rewind(1), 400..<500)
    }

    /// On a disk that can't leave gaps, everybody begins right behind the others.
    func testStayingTogether() throws {
        var map = SegmentMap(total: 100_000)
        map.keepTogether(stride: 10_000)
        func claim(_ owner: Int) -> Range<Int64>? { map.claim(by: owner, minSplit: 1000) { _ in nil }.map { $0.segment.start..<$0.segment.end } }
        for owner in 0..<4 { XCTAssertEqual(claim(owner), Int64(owner) * 10_000..<Int64(owner + 1) * 10_000) }
        map.divide(into: 16, minSplit: 1000)
        XCTAssertEqual(map.segments.count, 5, "that would spread them over the file")
        // Whoever has got something and goes leaves it for the next one.
        _ = map.reserve(10_000, count: 4000, for: 1); map.commit(for: 1); map.release(1)
        XCTAssertEqual(map.claim(by: 5, minSplit: 1000) { _ in nil }?.segment.written, 14_000)
        // A stream that has no end goes on, but not past everybody else.
        _ = map.reserve(30_000, count: 10_000, for: 3); XCTAssertTrue(map.commit(for: 3))
        XCTAssertEqual(map.extend(3)?.segment.end, 50_000)
        XCTAssertEqual(claim(6), 50_000..<60_000)
        // It goes on like that after a pause.
        var later = try JSONDecoder().decode(SegmentMap.self, from: JSONEncoder().encode(map))
        later.keepTogether(stride: 10_000)
        let starts = (0..<20).compactMap { later.claim(by: $0, minSplit: 1 << 20) { _ in nil }?.segment.start }
        XCTAssertEqual(starts.max(), 90_000); XCTAssertEqual(Set(starts).count, starts.count)
        // Also when the first who comes back has made one range of what the last one had and everything behind that.
        var paused = SegmentMap(total: 1_000_000)
        paused.keepTogether(stride: 10_000)
        for owner in 0..<4 { _ = paused.claim(by: owner, minSplit: 1000) { _ in nil }; _ = paused.reserve(Int64(owner) * 10_000, count: 4000, for: owner); paused.commit(for: owner); paused.release(owner) }
        for (isAlone, isLast) in [(true, false), (false, false), (true, true)] {
            var map = try JSONDecoder().decode(SegmentMap.self, from: JSONEncoder().encode(paused))
            if isLast { for owner in 0..<3 { _ = map.claim(by: owner, minSplit: 1000) { _ in nil }; let s = map.segment(ownedBy: owner)!; _ = map.reserve(s.written, count: 6000, for: owner); map.commit(for: owner); map.release(owner) } }
            if isAlone { map.joinFree() }
            // A server that only takes one often counts the requests as well.
            let first = try XCTUnwrap(map.claim(by: 10, minSplit: 1000) { _ in nil }).segment
            if isAlone, isLast { XCTAssertEqual(first.end, map.total) }
            map.keepTogether(stride: 10_000)
            map.divide(into: 16, minSplit: 1000)
            let starts = (11..<26).compactMap { map.claim(by: $0, minSplit: 1000) { _ in nil }?.segment.start }
            XCTAssertEqual(starts.count, 15); XCTAssertLessThan(starts.max()!, 200_000, "somebody is far ahead of the others")
            assertSound(map)
        }
        // No crumbs at the end, and then everything is as always.
        var small = SegmentMap(total: 1_400_000)
        small.keepTogether(stride: 1_000_000)
        XCTAssertEqual(small.claim(by: 0, minSplit: 1000) { _ in nil }?.segment.end, 1_400_000)
        XCTAssertEqual(small.claim(by: 1, minSplit: 1000) { _ in nil }?.segment.end, 1_400_000)
        XCTAssertEqual(small.segments.count, 2)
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

    /// Under a speed limit, most connections have nothing to do most of the time.
    func testTwoThatHaveNothingDoNotTakeItFromEachOther() {
        var map = SegmentMap(total: 100_000)
        for owner in 0...1 { _ = map.claim(by: owner, minSplit: 1024) { _ in nil } }
        let speeds = [0: 0.0, 1: 5000, 2: 0, 3: 900]
        XCTAssertNil(map.claim(by: 2, minSplit: 1024, speedOf: { speeds[$0] }))
        XCTAssertEqual(map.claim(by: 3, minSplit: 1024, speedOf: { speeds[$0] })?.evicted, 0, "somebody who really is faster may")
        XCTAssertNil(map.claim(by: 0, minSplit: 1024, speedOf: { speeds[$0] }))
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

    /// What has been cut off a stream's range comes with the stream all the same.
    func testAStreamKeepsWhatNobodyHasFetched() {
        func divided() -> SegmentMap {
            var map = SegmentMap(total: 16_000_000)
            for owner in 0...2 { _ = map.claim(by: owner, minSplit: 1024) { _ in nil } }
            XCTAssertEqual(map.segments.map(\.owner), [0, 2, 1])
            return map
        }
        // The first has asked for everything, and the others have gone without having got any of it.
        var map = divided()
        map.release(2); map.release(1); map.takeBack { _ in 16_000_000 }
        assertSound(map); XCTAssertEqual(map.segments.map(\.owner), [0]); XCTAssertEqual(map.segment(ownedBy: 0)?.end, 16_000_000)
        // Somebody is still at work behind that.
        map = divided()
        let end = map.segments[1].end
        map.release(2); map.takeBack { [0: 16_000_000, 1: 16_000_000][$0]! }
        assertSound(map); XCTAssertEqual(map.segments.map(\.owner), [0, 1]); XCTAssertEqual(map.segment(ownedBy: 0)?.end, end)
        // It hasn't asked for that much, it is at the end of its range already, or something of the next one is there.
        for (name, reach, change) in [("reach", 15_999_999, { _ in }), ("end", 16_000_000, { m in _ = m.reserve(0, count: 16_000_000, for: 0) }), ("begun", 16_000_000, { m in _ = m.reserve(m.segments[1].start, count: 1, for: 2); m.commit(for: 2) })] as [(String, Int64, (inout SegmentMap) -> Void)] {
            map = divided(); map.release(1); change(&map); map.release(2)
            let before = map
            map.takeBack { _ in reach }
            if name == "reach" { XCTAssertEqual(map.segments.map(\.owner), [0, nil], name) } else { XCTAssertEqual(map, before, name) }
            assertSound(map)
        }
        // Nobody is sent ahead where they have to stay together.
        map = SegmentMap(total: 100_000); map.keepTogether(stride: 10_000); _ = map.claim(by: 0, minSplit: 1000) { _ in nil }
        let together = map
        map.takeBack { _ in 100_000 }
        XCTAssertEqual(map, together)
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

    /// Everybody finds their share ready, whoever comes first, and nobody has to cut off what another one has asked for.
    func testDividedBeforeTheyCome() {
        for (total, count) in [(16_000_000, 16), (100_000_001, 16), (3_000_000, 8), (50_000_000, 5), (900_000, 32)] as [(Int64, Int)] {
            var map = SegmentMap(total: total)
            _ = map.claim(by: 0, minSplit: 256 << 10) { _ in nil }
            _ = map.reserve(0, count: 100_000, for: 0); map.commit(for: 0)
            map.divide(into: count, minSplit: 256 << 10)
            assertSound(map); XCTAssertEqual(map.received, 100_000)
            let sizes = map.segments.map(\.remaining), n = map.segments.count
            XCTAssertLessThanOrEqual(n, count); XCTAssertEqual(n, min(count, max(1, Int((Double(total - 100_000) / Double(256 << 10)).rounded()))), accuracy: 1, "\(total) for \(count)")
            XCTAssertLessThan(sizes.max()! - sizes.min()!, max(40_000, sizes.max()! / 2), "equal shares: \(sizes)")
            XCTAssertEqual(map.segments[0].owner, 0); XCTAssertTrue(map.segments.dropFirst().allSatisfy { $0.owner == nil && $0.written == $0.start })
            let before = map; map.divide(into: count, minSplit: 256 << 10); if n == count { XCTAssertEqual(map, before, "once is enough") }
            for i in 1..<n { XCTAssertEqual(map.claim(by: i, minSplit: 256 << 10) { _ in nil }?.evicted, nil) }
            XCTAssertEqual(Set(map.segments.prefix(n).compactMap(\.owner)).count, n)
        }
        // Too little for two, and nothing at all.
        var small = SegmentMap(total: 300_000); _ = small.claim(by: 0, minSplit: 256 << 10) { _ in nil }; small.divide(into: 16, minSplit: 256 << 10); XCTAssertEqual(small.segments.count, 1)
        var none = SegmentMap(total: 0); none.divide(into: 16, minSplit: 1); XCTAssertEqual(none.segments.count, 0)
        // Something is there already, from before a pause: only what is missing counts.
        var later = SegmentMap(total: 40_000_000); _ = later.claim(by: 0, minSplit: 1000) { _ in nil }; _ = later.reserve(0, count: 30_000_000, for: 0); later.commit(for: 0); later.release(0)
        later.divide(into: 4, minSplit: 256 << 10); assertSound(later); XCTAssertEqual(later.received, 30_000_000); XCTAssertEqual(later.segments.count, 4); XCTAssertTrue(later.segments.allSatisfy { $0.remaining < 3_000_000 })
    }

    /// Whoever comes takes the middle of what is free, and not what a stream will run into next.
    func testNobodyBeginsRightInFrontOfAStream() {
        var map = SegmentMap(total: 16_000_000)
        _ = map.claim(by: 0, minSplit: 1000) { _ in nil }
        map.divide(into: 16, minSplit: 1000)
        func place(_ n: Int) -> Int? { let id = map.claim(by: n, minSplit: 1000) { _ in nil }?.segment.id; return map.segments.firstIndex { $0.id == id } }
        XCTAssertEqual((1...7).map(place), [8, 4, 12, 2, 6, 10, 14])
        map.release(4)
        XCTAssertEqual(place(20), 2)
        for n in 0...20 { map.release(n) }
        XCTAssertEqual(map.claim(by: 30, minSplit: 1000) { _ in nil }?.segment.start, 0, "with nobody at work, from the beginning")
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

    /// Far away, it takes seconds until a new connection gets anything. One that stands already and has nothing to do can be done with the last piece before that.
    func testNobodyWaitsForTheLastPieceUntilSomebodyHasDialled() {
        func claim(_ total: Int64, _ pending: Double, _ delay: Double = 0.25) -> (SegmentMap.Claim?, SegmentMap) {
            var map = SegmentMap(total: total)
            _ = map.claim(by: 0, minSplit: 1024) { _ in nil }
            let c = map.claim(by: 1, minSplit: 256 << 10, delay: delay, worth: 1, pending: { $0 == 0 ? pending : 0 }) { _ in 500_000 }
            assertSound(map)
            return (c, map)
        }
        XCTAssertNil(claim(300_000, 0).0, "done in 0.6 s, which isn't worth it")
        XCTAssertEqual(claim(300_000, 0.9).0?.evicted, 0, "nothing for 0.9 s, and then it takes 0.6 s")
        XCTAssertNil(claim(300_000, 0.9, 2).0, "this one has farther to go")
        // Neither of them takes it back from the other.
        var map = claim(300_000, 0.9).1
        XCTAssertNil(map.claim(by: 0, minSplit: 256 << 10, delay: 0.25, worth: 1, pending: { $0 == 1 ? 0.25 : 0 }) { _ in 500_000 })
        // If there is a lot, both have something of it, and the one that is there sooner gets more.
        let (share, shared) = claim(10_000_000, 1.25)
        XCTAssertNil(share?.evicted); XCTAssertEqual(Double(share?.segment.remaining ?? 0), 5_250_000, accuracy: 20_000); XCTAssertEqual(shared.segments.count, 2)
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

import XCTest
@testable import DownpourCore

/// The speed that is shown, and how work is shared out so that a download ends as early as possible.
final class SpeedTests: XCTestCase {
    private struct Line {
        var meter = SpeedMeter(), bytes: Int64 = 0, time = 100.0
        init() { meter.sample(0, at: time) }
        mutating func pass(_ seconds: Double, _ megabytesPerSecond: Double) {
            for _ in 0..<Int(seconds * 4) { time += 0.25; bytes += Int64(megabytesPerSecond * 250_000); meter.sample(bytes, at: time) }
        }
        var shown: Double { meter.rate / 1e6 }
    }

    /// Connections start slowly. Nobody should have to look at that for longer than it lasts.
    func testTheSpeedShownCatchesUpWithTheTruth() {
        var line = Line()
        line.pass(0.25, 0.1); line.pass(0.25, 0.6); line.pass(0.25, 4) // as with a server far away
        line.pass(1, 12.5)
        XCTAssertGreaterThan(line.shown, 11, "a second at full speed, and still not shown")
        line.pass(10, 12.5)
        XCTAssertEqual(line.shown, 12.5, accuracy: 0.1)
        line.pass(3.5, 6) // another download has begun
        XCTAssertEqual(line.shown, 6, accuracy: 0.8)
    }

    func testTheSpeedShownDoesNotJump() {
        var line = Line()
        line.pass(8, 10)
        for _ in 0..<20 { // it comes in gusts
            line.pass(0.25, 14); XCTAssertEqual(line.shown, 10, accuracy: 1)
            line.pass(0.25, 6); XCTAssertEqual(line.shown, 10, accuracy: 1)
        }
    }

    func testAfterAPauseItStartsAnew() {
        var line = Line()
        line.pass(20, 10); line.pass(60, 0)
        XCTAssertEqual(line.shown, 0)
        line.pass(1, 10)
        XCTAssertGreaterThan(line.shown, 9)
    }

    /// Two connections with 1 MB/s each, 10 MB left, and three seconds until the new one gets anything.
    func testWhoeverHasToWaitForAnAnswerGetsLess() throws {
        var map = SegmentMap(total: 10_000_000)
        _ = map.claim(by: 0, minSplit: 256 << 10) { _ in nil }
        let late = try XCTUnwrap(map.claim(by: 1, minSplit: 256 << 10, delay: 3) { _ in 1_000_000 })
        XCTAssertEqual(Double(late.segment.start), 6_500_000, accuracy: 20_000, "both should be done after six and a half seconds")
    }

    func testNobodyIsGivenWhatIsDoneBeforeItsAnswerComes() {
        var map = SegmentMap(total: 10_000_000)
        _ = map.claim(by: 0, minSplit: 256 << 10) { _ in nil }
        XCTAssertNil(map.claim(by: 1, minSplit: 256 << 10, delay: 9.5) { _ in 1_000_000 })
        // Even somebody much faster isn't, because it would only begin when everything is there.
        XCTAssertNil(map.claim(by: 1, minSplit: 256 << 10, delay: 9.5) { $0 == 0 ? 1_000_000 : 50_000_000 })
        XCTAssertNotNil(map.claim(by: 1, minSplit: 256 << 10, delay: 0.1) { _ in 1_000_000 })
    }
}

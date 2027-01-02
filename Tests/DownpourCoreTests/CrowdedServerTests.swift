import XCTest
@testable import DownpourCore

/// Many servers only have a few places for each visitor. The first downloads take them, and the others have to wait for theirs.
@MainActor
final class CrowdedServerTests: XCTestCase {
    private var home: URL!
    private var problems: [DownloadError] = []

    override func setUp() async throws { home = FileManager.default.temporaryDirectory.appendingPathComponent("crowd-\(UUID().uuidString)") }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    private func center(_ name: String = "one", delay: Double? = nil) -> DownloadCenter {
        let c = DownloadCenter(home: home.appendingPathComponent(name))
        c.settings.folder = home.appendingPathComponent(name + " files").path
        if let delay { c.retryDelay = delay }
        c.onFailed = { [unowned self] d, error in problems.append(error) }
        return c
    }
    private func add(_ c: DownloadCenter, _ url: URL, _ name: String) -> Download { c.add(.init(request: RequestSpec(url: url), name: name)) }
    private func isDone(_ d: Download) -> Bool { d.status == .finished && d.record.ready == nil }
    private func wait(_ what: String, _ seconds: Double = 60, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() { guard Date() < end else { return XCTFail("timed out waiting for \(what)") }; try await Task.sleep(for: .milliseconds(20)) }
    }

    private nonisolated static let body: Data = { var g = Generator(seed: 7); return Data((0..<10_000).flatMap { _ in withUnsafeBytes(of: g.next()) { Array($0) } }) }()
    /// Has places for this many. Whatever has “bad” in its address isn't for anybody.
    private final class Crowded: @unchecked Sendable {
        private(set) var server: FlexServer!
        var speed: Int
        /// For how long it goes on counting somebody who has left.
        var lag: Double?
        private var left: [Double] = []
        init(_ places: Int, says status: Int = 403, speed: Int = 80_000, body: Data = CrowdedServerTests.body) throws {
            self.speed = speed
            server = try FlexServer { [unowned self] q in
                if q.path.contains("bad") { return .init(status: 403) }
                // This one only comes in one go, and takes its time.
                if q.path.contains("whole") { return .init(status: 200, headers: ["Accept-Ranges": "none"], body: Data(count: 2_500_000), speed: 50_000) }
                let now = monotonicNow(), speed = q.path.contains("slow") ? self.speed / 4 : self.speed
                left.removeAll { $0 < now }
                guard server.active <= places, left.count < places else { return .init(status: status) }
                let answer = FlexServer.file(body, q, speed: speed)
                if let lag { left.append(now + Double(answer.body.count) / Double(speed) + lag) }
                return answer
            }
        }
    }
    private func isRefused(_ d: Download) -> Bool { d.status == .failed && d.record.error == .http(403) }

    func testAQueueGetsEveryFile() async throws {
        let crowded = try Crowded(2), c = center(), list = (1...7).map { add(c, crowded.server.url("/\($0)"), "\($0).bin") }
        c.enqueue(list); c.startQueue()
        try await wait("all of them") { list.allSatisfy { isDone($0) || $0.status == .failed } }
        XCTAssertEqual(list.filter(isDone).count, 7)
        XCTAssertEqual(problems, [])
        for d in list where isDone(d) { XCTAssertEqual(try Data(contentsOf: d.record.file), Self.body) }
        try await wait("the end of the queue", 10) { !c.isRunning(queue: Queue.main) }
        XCTAssertLessThan(crowded.server.log.count, 100, "asked too often")
    }

    /// Somebody clicks on four links in a row.
    func testSoDoesWhoeverStartsThemByHand() async throws {
        let crowded = try Crowded(2), c = center(), list = (1...4).map { add(c, crowded.server.url("/\($0)"), "\($0).bin") }
        list.forEach(c.begin)
        try await wait("all of them") { list.allSatisfy { isDone($0) || $0.status == .failed } }
        XCTAssertEqual(list.filter(isDone).count, 4)
        XCTAssertEqual(problems, [])
    }

    /// Not every server says it as clearly. Some are “busy”, and some just hang up.
    func testServersThatSayItInAnotherWay() async throws {
        let busy = try Crowded(1, says: 503, speed: 16_000), deaf = try RawServer(size: 80_000)
        deaf.speed = 16_000
        deaf.answer = { [unowned deaf] r in deaf.stillThere > 1 ? [.hangUp] : [.say(r.part)] }
        let c = center(), q = center("queue"), some = [busy.server.url("/1"), deaf.url].flatMap { url in [add(c, url, "a.bin"), add(c, url, "b.bin")] }, others = (1...2).map { add(q, busy.server.url("/q\($0)"), "\($0).bin") }
        some.forEach(c.begin)
        try await wait("the first ones") { some[0].received > 0 && some[2].received > 0 }
        q.enqueue(others); q.startQueue()
        try await wait("all of them") { (some + others).allSatisfy { isDone($0) || $0.status == .failed } }
        XCTAssertEqual(some.filter(isDone).count, 4)
        XCTAssertEqual(problems.filter { if case .http(503) = $0 { false } else { true } }, [])
    }

    /// What was there already is kept, and the link is as good as ever.
    func testOneThatWasPausedBefore() async throws {
        let crowded = try Crowded(1), c = center(), d = add(c, crowded.server.url("/slow"), "d.bin"), other = add(c, crowded.server.url("/other"), "other.bin")
        c.begin(d)
        try await wait("some of it") { d.received > 8000 }
        c.pause(d); let had = d.received
        try await wait("the place") { crowded.server.active == 0 }
        c.begin(other)
        try await wait("the other one") { other.received > 0 }
        c.begin(d)
        try await wait("the refusal") { crowded.server.active == 1 && d.phase == .retrying || d.status != .running }
        XCTAssertGreaterThanOrEqual(d.received, had)
        try await wait("both") { [d, other].allSatisfy { isDone($0) || $0.status == .failed } }
        XCTAssertEqual([d, other].map(isDone), [true, true])
        XCTAssertEqual(problems, [])
    }

    /// Some of it is there, then the connection breaks off, and the server goes on counting it for a moment.
    func testItsOwnPlace() async throws {
        let server = try RawServer(size: 400_000), c = center(), no = Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".utf8)
        server.speed = 100_000
        var began = 0.0
        server.answer = { r in
            if r.number == 1 { began = monotonicNow(); return [.say(r.head()), .say(r.body.prefix(200_000)), .hangUp] }
            return monotonicNow() - began < 4.5 ? [.say(no)] : [.say(r.part)]
        }
        let d = add(c, server.url, "d.bin")
        c.begin(d)
        try await wait("the end") { isDone(d) || d.status == .failed }
        XCTAssertTrue(isDone(d))
        XCTAssertEqual(problems, [])
        if isDone(d) { XCTAssertEqual(try Data(contentsOf: d.record.file), server.body) }
    }

    func testOneThatCountsForAWhile() async throws {
        let crowded = try Crowded(1), c = center(), pair = (1...2).map { add(c, crowded.server.url("/\($0)"), "\($0).bin") }
        crowded.lag = 2
        pair.forEach(c.begin)
        try await wait("both") { pair.allSatisfy { isDone($0) || $0.status == .failed } }
        XCTAssertEqual(pair.map(isDone), [true, true])
    }

    /// The next one asks as soon as one is done, and the server still counts that for a moment.
    func testOneAfterTheOther() async throws {
        let crowded = try Crowded(1, speed: 800_000), c = center(), list = (1...4).map { add(c, crowded.server.url("/\($0)"), "\($0).bin") }
        crowded.lag = 0.6
        c.settings.queues[0].maxActive = 1
        c.enqueue(list); c.startQueue()
        try await wait("all of them") { list.allSatisfy { isDone($0) || $0.status == .failed } }
        XCTAssertEqual(list.map(isDone), [true, true, true, true])
        XCTAssertEqual(problems, [])
    }

    // MARK: What is meant as it is said

    func testARefusalIsSaidWhenNobodyElseIsThere() async throws {
        let crowded = try Crowded(1), c = center(delay: 1.5)
        func begin(_ names: [String]) -> [Download] { let list = names.map { add(c, crowded.server.url("/" + $0), $0 + ".bin") }; list.forEach(c.begin); return list }
        for n in [1, 3] {
            let list = begin((1...n).map { "bad\($0)" }), had = crowded.server.log.count
            try await wait("the answer", 10) { list.allSatisfy(isRefused) }
            XCTAssertLessThanOrEqual(crowded.server.log.count - had, n == 1 ? 3 : n * 6, "each asks in three ways, and several that were there at the same time once more alone")
        }
        let slow = begin(["slow"])[0]
        try await wait("the place") { slow.received > 0 }
        let bad = begin(["bad"])[0]
        // A window that asks where to save it says so at once, and so does the browser.
        let asking = c.add(.init(request: RequestSpec(url: crowded.server.url("/bad")), name: "asking.bin"), provisional: true)
        c.begin(asking)
        try await wait("the answer", 10) { isRefused(asking) && bad.phase == .retrying }
        XCTAssertTrue(bad.isRunning && slow.isRunning && !problems.isEmpty)
        XCTAssertTrue(bad.live.isRefused && !bad.live.isBusy, "its window says so")
        try await wait("the free place") { isDone(slow) }
        try await wait("the last answer", 10) { isRefused(bad) }
        XCTAssertEqual(problems.count, 6)
    }

    /// As many connections as one could wish for, and not one too many. So it isn't that.
    func testNextToOneWithManyConnections() async throws {
        let server = try Crowded(99, speed: 100_000, body: Data(count: 12_000_000)), c = center(), large = add(c, server.server.url("/large"), "large.bin"), bad = add(c, server.server.url("/bad"), "bad.bin")
        c.begin(large)
        try await wait("many connections") { large.live.connections.count { $0.status == .receiving } > 4 && monotonicNow() - large.begun > 3.5 }
        c.begin(bad)
        try await wait("the answer", 10) { isRefused(bad) }
        XCTAssertTrue(large.isRunning)
        c.remove(c.downloads, deleteFiles: true)
    }

    /// Each has one connection, and together they have all that there are. That is no sign of places enough.
    func testManySmallOnes() async throws {
        let crowded = try Crowded(6), c = center(), list = (1...16).map { add(c, crowded.server.url("/\($0)"), "\($0).bin") }
        list.forEach(c.begin)
        try await wait("all of them") { list.allSatisfy { isDone($0) || $0.status == .failed } }
        XCTAssertEqual(list.filter(isDone).count, 16)
        XCTAssertEqual(problems, [])
    }

    /// Somebody knows how many connections the server allows, and has chosen that many. So it never has to turn one away.
    func testAsManyConnectionsAsThereAre() async throws {
        let crowded = try Crowded(6, speed: 100_000, body: Data(count: 6_000_000)), c = center()
        c.settings.connections = 6
        let pair = (1...2).map { add(c, crowded.server.url("/\($0)"), "\($0).bin") }
        c.begin(pair[0])
        try await wait("all places") { pair[0].live.connections.count { $0.status == .receiving } == 6 && monotonicNow() - pair[0].begun > 3.5 }
        c.begin(pair[1])
        try await wait("the refusal", 10) { pair[1].phase == .retrying || !pair[1].isRunning }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(pair[0].isRunning && pair[1].isRunning && problems.isEmpty)
        crowded.speed = 4_000_000
        try await wait("both") { pair.allSatisfy { isDone($0) || $0.status == .failed } }
        XCTAssertEqual(pair.map(isDone), [true, true])
    }

    func testGoodAndBadInOneQueue() async throws {
        let crowded = try Crowded(2, speed: 400_000), c = center(delay: 3), list = (1...16).map { add(c, crowded.server.url("/\($0 % 4 == 0 ? "bad" : "good")\($0)"), "\($0).bin") }
        c.enqueue(list); c.startQueue()
        try await wait("the end of the queue") { !c.isRunning(queue: Queue.main) && c.active.isEmpty }
        try await wait("their folder", 10) { list.allSatisfy { $0.status != .finished || $0.record.ready == nil } }
        XCTAssertEqual(list.map(isDone), (1...16).map { $0 % 4 != 0 })
        XCTAssertEqual(problems.count, 4)
        XCTAssertLessThan(crowded.server.log.count, 200, "asked too often")
    }

    /// Many bad ones come first, and something else from there takes a long time. Whoever hasn't asked yet doesn't have to wait for them.
    func testBadOnesAreNotInTheWay() async throws {
        let server = try Crowded(99, speed: 16_000), c = center(), list = (["whole"] + (1...9).map { "bad\($0)" } + (1...4).map { "good\($0)" }).map { add(c, server.server.url("/" + $0), $0 + ".bin") }
        c.enqueue(list); c.startQueue()
        try await wait("the good ones", 15) { list.suffix(4).allSatisfy { $0.received > 0 } }
        XCTAssertTrue(list[0].isRunning)
        XCTAssertEqual(problems, [], "nobody can be sure yet")
        c.remove(list, deleteFiles: true)
    }

    // MARK: While it waits

    func testWhatSomebodyDoesWithOneThatWaits() async throws {
        let crowded = try Crowded(1, speed: 20_000)
        var c = center(), list = ["slow", "1", "2", "3"].map { add(c, crowded.server.url("/" + $0), $0 + ".bin") }
        c.begin(list[0])
        try await wait("the place") { list[0].received > 0 }
        list.dropFirst().forEach(c.begin)
        try await wait("the others") { list.dropFirst().allSatisfy { $0.phase == .retrying } }
        XCTAssertEqual(c.active.count, 4)
        c.pause(list[1]); c.remove([list[2]], deleteFiles: true)
        XCTAssertEqual(list[1].status, .paused)
        c.pauseAll()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(c.active.isEmpty && [list[1], list[3]].allSatisfy { $0.status == .paused && $0.job == nil })
        c.resumeAll()
        try await wait("all of them once more") { [list[1], list[3]].allSatisfy { $0.phase == .retrying } || c.downloads.count(where: { $0.phase == .retrying }) == 2 }
        // Somebody quits Downpour, and opens it again.
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
        try await wait("the server to notice") { crowded.server.active == 0 }
        crowded.speed = 400_000
        c = center(); list = c.downloads
        XCTAssertEqual(list.count, 3)
        try await wait("all of them") { list.allSatisfy { isDone($0) || $0.status == .failed } }
        XCTAssertEqual(list.map(isDone), [true, true, true])
        XCTAssertEqual(problems, [])
    }
}

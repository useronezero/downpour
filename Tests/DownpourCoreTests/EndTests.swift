import XCTest
@testable import DownpourCore

/// Every download has to come to an end, whatever happens in the middle of it.
final class EndTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("end-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private final class Run {
        let job: SegmentedDownload, limiter: RateLimiter, body: Data, hasEnded: XCTestExpectation
        private(set) var result: Result<URL, DownloadError>?
        init(_ server: MiniServer, _ connections: Int, _ limiter: RateLimiter, _ folder: URL, _ name: String) {
            var options = EngineOptions()
            options.connections = connections
            self.limiter = limiter; body = server.body; hasEnded = XCTestExpectation(description: name)
            job = SegmentedDownload(spec: RequestSpec(url: server.url), part: folder.appendingPathComponent(name + ".part"), state: folder.appendingPathComponent(name + ".state"), options: options, limiters: [limiter])
            job.onEvent = { [weak self] event in
                switch event {
                case .ready: return
                case .finished(let file): self?.result = .success(file)
                case .failed(let error): self?.result = .failure(error)
                }
                self?.hasEnded.fulfill()
            }
        }
        /// Whether somebody waits for the speed limit, and somebody before it has nothing to do.
        var hasIdlersInFront: Bool {
            let s = job.snapshot(), waits = s.connections.lastIndex { $0.status == .waiting }
            return waits.map { w in s.connections[..<w].contains { $0.status == .idle } } ?? false
        }
        var isWhole: Bool { (try? result?.get()).flatMap { try? Data(contentsOf: $0) } == body }
    }

    /// Who waits for the speed limit has no request under way. When the limit is taken away, or there are to be fewer connections, somebody has to go on
    /// with its range.
    /// Whoever wants eight connections and gets one has to know why.
    func testTheServerAllowsOnlyOne() async throws {
        let body = Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 7) })
        weak var server: FlexServer?
        let real = try FlexServer { q in (server?.active ?? 0) > 1 ? .init(status: 503) : FlexServer.file(body, q, speed: 400_000) }
        server = real
        var options = EngineOptions()
        options.connections = 8
        let job = SegmentedDownload(spec: RequestSpec(url: real.url()), part: folder.appendingPathComponent("one"), state: folder.appendingPathComponent("one.state"), options: options, limiters: [])
        async let file = job.run()
        var seen = Set<Int?>()
        while job.snapshot().received < 1_500_000 { seen.insert(job.snapshot().allowed); try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(seen.contains(1), "\(seen)")
        let got = try await Data(contentsOf: file)
        XCTAssertTrue(got == body)
        // A server without a limit has none to speak of.
        let free = try FlexServer { FlexServer.file(body, $0, speed: 400_000) }, other = SegmentedDownload(spec: RequestSpec(url: free.url()), part: folder.appendingPathComponent("two"), state: folder.appendingPathComponent("two.state"), options: options, limiters: [])
        async let whole = other.run()
        while other.snapshot().received < 1_500_000 { XCTAssertNil(other.snapshot().allowed); try await Task.sleep(for: .milliseconds(50)) }
        _ = try await whole
    }

    func testNobodyWaitsForALimitThatHasGone() async throws {
        let servers = try (0..<6).map { try MiniServer(size: 560_000 + $0 * 40_000) }
        let runs = servers.enumerated().map { Run($1, 4, RateLimiter(bytesPerSecond: 200_000), folder, "\($0)") }
        runs.forEach { $0.job.start() }
        var met = 0
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for (i, run) in runs.enumerated() {
                group.addTask {
                    while run.result == nil {
                        try await Task.sleep(for: .milliseconds(5))
                        guard run.hasIdlersInFront else { continue }
                        if i % 3 == 2 { run.job.setConnections(1) } else { run.limiter.limit = 0; run.job.limitChanged() }
                        return true
                    }
                    return false
                }
            }
            for try await isMet in group where isMet { met += 1 }
        }
        XCTAssertGreaterThan(met, 0, "it never came to that")
        await fulfillment(of: runs.map(\.hasEnded), timeout: 12)
        XCTAssertEqual(runs.map(\.isWhole), runs.map { _ in true })
    }

    /// With several downloads under one limit, everybody waits for a few seconds after each piece. Meanwhile, others can fetch the last that is missing. This
    /// takes 21 seconds, and there are three groups at once because it doesn't come to that with every file.
    func testSeveralDownloadsUnderOneLimitAllEnd() async throws {
        let servers = try (0..<12).map { try MiniServer(size: 920_000 + $0 * 21_000) }, limiters = (0..<3).map { _ in RateLimiter(bytesPerSecond: 200_000) }
        let runs = servers.enumerated().map { Run($1, 16, limiters[$0 % 3], folder, "\($0)") }
        runs.forEach { $0.job.start() }
        await fulfillment(of: runs.map(\.hasEnded), timeout: 45)
        XCTAssertEqual(runs.map(\.isWhole), runs.map { _ in true })
    }

    /// Where there is only one request for everything, it stops reading for as long as the limit wants.
    func testALimitThatHasGoneHoldsNobodyBack() async throws {
        let clip = Data(repeating: 200, count: 3_000_000), server = try PageServer(["/film.ts": .init(type: "video/mp2t", body: clip)]), limiter = RateLimiter(bytesPerSecond: 20_000)
        let part = StreamPlan.Part(url: server.base.appendingPathComponent("film.ts"), duration: 1)
        let job = PieceDownload([.init(isVideo: true, request: RequestSpec(url: server.base), parts: [part], container: "ts", id: "x")], work: folder, connections: 4, proxy: nil, limiters: [limiter])
        let begun = Date(), task = Task { try await job.run {} }
        try await Task.sleep(for: .seconds(1))
        limiter.limit = 0
        job.limitChanged()
        let files = try await task.value
        XCTAssertLessThan(Date().timeIntervalSince(begun), 5)
        XCTAssertEqual(try Data(contentsOf: files[0]), clip)
    }

    /// When a router starts again, the network is back some time before the Internet is. However long it was gone, that doesn't count as an attempt.
    func testTheTimeWithoutANetworkIsNobodysFault() async throws {
        let piece = Data(repeating: 200, count: 100_000), patience = 5.0
        nonisolated(unsafe) var given = 0, refused = 0, why: Error?
        // After three pieces, four others are refused three times each. Once the network is back, three of them are refused once more, and then everything comes.
        let server = try FlexServer { _ in if given > 2, refused < 15 { refused += 1; return .init(status: 503) }; given += 1; return .init(status: 200, body: piece) }
        let job = PieceDownload([.init(isVideo: true, request: RequestSpec(url: server.url()), parts: (0..<30).map { .init(url: server.url("/\($0).ts"), duration: 1) }, container: "ts", id: "x")], work: folder, connections: 1, proxy: nil, limiters: [RateLimiter(bytesPerSecond: 1 << 30)], patience: patience) // with a limit, every piece is only asked for once
        let task = Task { do { _ = try await job.run {} } catch { why = error } }, end = Date().addingTimeInterval(40)
        func wait(_ done: () -> Bool) async throws { while !done(), why == nil, Date() < end { try await Task.sleep(for: .milliseconds(20)) } }
        try await wait { given > 2 }
        let last = Date()
        try await wait { refused > 11 }
        defer { Reachability.shared.become(true) }
        try await wait { Reachability.shared.become(false); return Date().timeIntervalSince(last) > patience + 0.5 }
        Reachability.shared.become(true)
        try await wait { job.snapshot().received > 1_500_000 }
        XCTAssertNil(why)
        XCTAssertGreaterThan(job.snapshot().received, 1_500_000); XCTAssertEqual(refused, 15)
        task.cancel()
        await task.value
    }

    /// A piece that is gone is refused again and again, and on a slow line that is known long before the others are there. Whoever begins anew because of it throws
    /// away what is on its way, and may never get anywhere.
    func testOnePieceThatIsRefusedDoesNotStopTheOthers() async throws {
        let server = try RawServer(size: 250_000), refusal = Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".utf8), all: Int64 = 5_000 + 10 * 75_000 + 3 * 250_000
        nonisolated(unsafe) var asked = 0, why: Error?
        server.speed = 50_000
        // A small one, ten that take a second or two, so that many are at work at once, and three that take much longer. The one that is gone is in between.
        server.answer = { r in
            let n = Int(r.head.dropFirst(5).prefix { $0.isNumber })!, body = r.body.prefix(n == 0 ? 5_000 : n < 11 ? 75_000 : 250_000)
            if n == 11 { asked += 1; return asked < 3 ? [.wait(0.5), .say(refusal)] : [.say(refusal)] }
            return [.say(Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body)]
        }
        let parts = (0..<15).map { StreamPlan.Part(url: server.url.deletingLastPathComponent().appendingPathComponent("\($0).ts"), duration: 1) }
        let job = PieceDownload([.init(isVideo: true, request: RequestSpec(url: server.url), parts: parts, container: "ts", id: "x")], work: folder, connections: 16, proxy: nil, limiters: [], pause: 0.005, lull: 30)
        let task = Task { do { _ = try await job.run {} } catch { why = error } }, end = Date().addingTimeInterval(60)
        while why == nil, job.snapshot().received < all, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(why); XCTAssertEqual(job.snapshot().received, all); XCTAssertGreaterThan(asked, 8)
        task.cancel()
        await task.value
    }

    private func video(_ server: URL, _ count: Int) -> [StreamPlan.Track] {
        [.init(isVideo: true, request: RequestSpec(url: server), parts: (0..<count).map { .init(url: server.appendingPathComponent("\($0).ts"), duration: 1) }, container: "ts", id: "x")]
    }
    /// Which piece somebody asks for, and a whole one to answer with.
    private func number(_ r: RawServer.Request) -> Int { Int(r.head.dropFirst(5).prefix { $0.isNumber }) ?? -1 }
    private func whole(_ r: RawServer.Request) -> RawServer.Step { .say(Data("HTTP/1.1 200 OK\r\nContent-Length: \(r.size)\r\n\r\n".utf8) + r.body) }

    /// A piece comes as fast as the line can bring it, and can have a few megabytes. Whoever asks for many of them at once makes use of the whole line, and the
    /// others that share the limit have to pay for it.
    func testAVideoKeepsToTheLimit() async throws {
        let limiter = RateLimiter(bytesPerSecond: 1_000_000), piece = Data(repeating: 200, count: 500_000), server = try FlexServer { _ in .init(status: 200, body: piece) }, other = try MiniServer(size: 30_000_000)
        let file = SegmentedDownload(spec: RequestSpec(url: other.url), part: folder.appendingPathComponent("a.part"), state: folder.appendingPathComponent("a.state"), limiters: [limiter])
        file.start()
        while file.snapshot().received < 1_000_000 { try await Task.sleep(for: .milliseconds(20)) }
        let job = PieceDownload(video(server.url("/"), 60), work: folder, connections: 32, proxy: nil, limiters: [limiter]), task = Task { try await job.run {} }, before = file.snapshot().received
        try await Task.sleep(for: .seconds(5))
        XCTAssertLessThan(server.log.count, 12, "that is more than six seconds’ worth")
        XCTAssertGreaterThan(file.snapshot().received - before, 500_000, "the other one stands still")
        task.cancel()
        _ = await task.result
        await withCheckedContinuation { c in file.stop { c.resume() } }
    }

    /// Everything that wires bring is saved on one queue. If one of them has to wait there because of a new limit, the others aren't dead.
    func testALimitInTheMiddleOfAVideo() async throws {
        let server = try RawServer(size: 1_000_000), limiter = RateLimiter()
        server.speed = 400_000
        server.answer = { [self] in [whole($0)] }
        let job = PieceDownload(video(server.url.deletingLastPathComponent(), 13), work: folder, connections: 16, proxy: nil, limiters: [limiter], stall: 1.5), task = Task { try await job.run {} }
        for _ in 0..<500 where server.requests.count < 13 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(server.requests.count(where: \.isOverWire), 8)
        limiter.limit = 2_000_000
        job.limitChanged()
        try await Task.sleep(for: .seconds(6))
        XCTAssertEqual(server.requests.count, 13, "somebody was hung up on")
        task.cancel()
        _ = await task.result
    }

    /// On most lines it takes longer for the first pieces to come than to find out that one of them isn't there.
    func testAMissingPieceBeforeTheOthersAreThere() async throws {
        let piece = Data(repeating: 200, count: 200_000), server = try FlexServer { $0.path == "/3.ts" ? .init(status: 404) : .init(status: 200, body: piece, speed: 200_000) }
        let job = PieceDownload(video(server.url("/"), 10), work: folder, connections: 16, proxy: nil, limiters: [], pause: 0.01), files = try await job.run {}
        XCTAssertEqual(job.lost.0, 1)
        XCTAssertEqual(PartFile.size(of: files), 1_800_000)
        XCTAssertEqual(Set(server.log.map(\.path)).count, 10); XCTAssertEqual(server.log.count { $0.path == "/7.ts" }, 1, "the others were hung up on")
    }

    /// Nobody wants to wait for an hour, and then have nothing, because a server doesn't say anything when it is asked for one piece.
    func testAPieceForWhichThereIsNoAnswer() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for comesBack in [false, true] {
                let server = try RawServer(size: 50_000), folder = folder.appendingPathComponent("\(comesBack)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                nonisolated(unsafe) var last = 0
                // It can also be the network, and that comes back at the very moment in which somebody looks whether it is there.
                server.answer = { [self] r in
                    if number(r) == 9 { last += 1 }
                    return number(r) == 5 && !(comesBack && last > 1) ? [.hangUp] : [whole(r)]
                }
                let job = PieceDownload(video(server.url.deletingLastPathComponent(), 10), work: folder, connections: 16, proxy: nil, limiters: [], patience: 6, pause: 0.02)
                group.addTask {
                    let files = try await job.run {}
                    XCTAssertEqual(job.lost.0, comesBack ? 0 : 1, "\(comesBack)")
                    XCTAssertEqual(PartFile.size(of: files), comesBack ? 500_000 : 450_000, "\(comesBack)")
                    withExtendedLifetime(server) {}
                }
            }
            try await group.waitForAll()
        }
    }

    /// Many films are one file, and every piece is a part of it. If the server says something else for once, that isn't the end. Unless it never gives out parts.
    func testSomethingElseThanAPartOfAFile() async throws {
        let body = Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 7) }), page = FlexServer.Reply(status: 200, body: Data("<html>One moment, please".utf8), type: "text/html"), all = FlexServer.Reply(status: 200, body: body, type: "video/mp2t")
        func track(_ server: FlexServer) -> [StreamPlan.Track] { [.init(isVideo: true, request: RequestSpec(url: server.url()), parts: (0..<20).map { .init(url: server.url(), range: Int64($0) * 100_000..<Int64($0 + 1) * 100_000) }, container: "ts", id: "x")] }
        // With a limit, there are no wires, which would ask once more.
        let server = try FlexServer { $0.number == 6 ? page : $0.number == 9 ? all : FlexServer.file(body, $0) }, limiter = RateLimiter(bytesPerSecond: 1 << 30)
        let files = try await PieceDownload(track(server), work: folder, connections: 4, proxy: nil, limiters: [limiter], pause: 0.02, lull: 30).run {}
        XCTAssertEqual(try Data(contentsOf: files[0]), body); XCTAssertEqual(server.log.count, 22, "only those two are asked for again")
        let other = try FlexServer { _ in all }, work = folder.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        do { _ = try await PieceDownload(track(other), work: work, connections: 4, proxy: nil, limiters: [limiter]).run {}; XCTFail("it has no parts") } catch { if case .unsupported = error as? DownloadError {} else { XCTFail("\(error)") } }
        XCTAssertLessThan(other.log.count, 5)
    }

    /// Of a stream, there is always another piece to ask for. That is no reason to ask for one after the other as fast as the server can say no.
    func testAServerThatSaysNoIsLeftInPeace() async throws {
        for status in [503, 403] {
            var replies: [String: PageServer.Reply] = [:]
            for i in 0..<400 { replies["/\(i).ts"] = i < 10 ? .init(type: "video/mp2t", body: Data(repeating: UInt8(200 + i), count: 3000)) : .init(body: Data("no".utf8), status: status) }
            let server = try PageServer(replies), parts = (0..<400).map { StreamPlan.Part(url: server.base.appendingPathComponent("\($0).ts"), duration: 1) }
            let job = PieceDownload([.init(isVideo: true, request: RequestSpec(url: server.base), parts: parts, container: "ts", id: "\(status)")], work: folder, connections: 16, proxy: nil, limiters: [])
            let task = Task { try await job.run {} }
            try await Task.sleep(for: .seconds(5))
            task.cancel()
            _ = await task.result
            XCTAssertLessThan(server.requests.count, 300, "\(status)") // it was asked a thousand times before
        }
    }
}

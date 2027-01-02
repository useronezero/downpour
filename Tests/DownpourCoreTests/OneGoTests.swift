@testable import DownpourCore
import XCTest

/// Servers that only send a file from the beginning to the end. Whoever hangs up there loses everything, and sometimes nobody knows how much it will be.
final class OneGoTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("onego-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private var part: URL { folder.appendingPathComponent("part") }
    private var state: URL { folder.appendingPathComponent("state") }

    /// One download, and how it ends.
    final class Run: @unchecked Sendable {
        let job: SegmentedDownload
        private let answer = Answer<String>()
        init(_ url: URL, _ part: URL, _ state: URL, user: String? = nil, _ change: (inout EngineOptions) -> Void = { _ in }) {
            var options = EngineOptions(); change(&options)
            job = SegmentedDownload(spec: RequestSpec(url: url, userAgent: "Mozilla/5.0 (Test)", username: user), part: part, state: state, options: options)
            job.onEvent = { [answer] in switch $0 { case .ready: break; case .finished: answer.give(.success("finished")); case .failed(let e): answer.give(.success("\(e)")) } }
            job.start()
        }
        var end: String { get async throws { try await withCheckedThrowingContinuation { answer.wait($0) } } }
        func reach(_ count: Int64) async throws { for _ in 0..<3000 where job.snapshot().received < count { try await Task.sleep(for: .milliseconds(5)) }; XCTAssertGreaterThanOrEqual(job.snapshot().received, count) }
        func stop() async { await withCheckedContinuation { c in job.stop { c.resume() } } }
    }
    private var got: Data? { try? Data(contentsOf: part) }

    /// All of it, with its size or in portions.
    private static func head(_ size: Int?, _ more: String = "") -> Data { Data("HTTP/1.1 200 OK\r\n\(size.map { "Content-Length: \($0)" } ?? "Transfer-Encoding: chunked")\r\n\(more)\r\n".utf8) }
    private static func chunk(_ d: Data) -> Data { Data("\(String(d.count, radix: 16))\r\n".utf8) + d + Data("\r\n".utf8) }
    private static let nothing = RawServer.Step.say(Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8))
    private func files(_ s: RawServer) -> [RawServer.Request] { s.requests.filter { $0.head.hasPrefix("GET /file.zip ") } }

    // MARK: - Waking up

    /// The lid was closed for a few seconds. The connection still stands, and all it takes is to wait for what comes next.
    func testWhatStillComesAfterWakingUp() async throws {
        for hasSize in [true, false] {
            let server = try RawServer(size: 3_000_000), body = server.body
            server.speed = 3_000_000
            server.answer = { r in r.head.hasPrefix("HEAD") ? [Self.nothing] : [.say(Self.head(hasSize ? body.count : nil) + (hasSize ? body : Self.chunk(body) + Data("0\r\n\r\n".utf8)))] }
            let run = Run(server.url, part, state) { $0.connections = 1 }
            for n in 1...3 { try await run.reach(Int64(n) * 600_000); run.job.reconnect() }
            let end = try await run.end
            XCTAssertEqual(end, "finished"); XCTAssertTrue(got == body); XCTAssertEqual(files(server).count, 1, "it has begun again")
        }
    }

    /// It was closed for the whole night, and nobody is there any more. That shows sooner than it otherwise would.
    func testWhatNoLongerComesAfterWakingUp() async throws {
        let server = try RawServer(size: 1_000_000), body = server.body, begun = Date()
        server.answer = { r in [.say(Self.head(body.count, "Accept-Ranges: none\r\n") + (r.number == 1 ? body.prefix(500_000) : body))] }
        let run = Run(server.url, part, state) { $0.connections = 1; $0.stallTimeout = 0.5; $0.longestPause = 600 }
        try await run.reach(500_000)
        run.job.reconnect()
        let end = try await run.end
        XCTAssertEqual(end, "finished"); XCTAssertTrue(got == body); XCTAssertEqual(server.requests.count, 2)
        XCTAssertGreaterThan(Date().timeIntervalSince(begun), 1.4, "it had a moment to go on")
    }

    /// A disk that is full for a moment holds up a write, and meanwhile the Mac wakes up. The bytes of that write belong to what came before.
    func testAWriteThatTakesItsTime() async throws {
        let disk = try SmallDisk(), ask = PartFile.mostRoom; defer { PartFile.mostRoom = ask; disk.giveBack() }
        let server = try RawServer(size: 18_000_000), body = server.body, part = disk.url.appendingPathComponent("late.part"); defer { try? FileManager.default.removeItem(at: part) }
        PartFile.mostRoom = { _ in 1 << 30 }
        try disk.leave(12_000_000)
        server.speed = 40_000_000
        server.answer = { r in r.head.hasPrefix("HEAD") ? [Self.nothing] : [.say(Self.head(nil) + Self.chunk(body) + Data("0\r\n\r\n".utf8))] }
        let run = Run(server.url, part, state)
        var before: Int64 = -1
        for _ in 0..<400 { let now = run.job.snapshot().received; if now > 0, now == before { break }; before = now; try await Task.sleep(for: .milliseconds(600)) }
        run.job.reconnect()
        try await Task.sleep(for: .milliseconds(300))
        disk.makeRoom()
        let end = try await run.end
        XCTAssertEqual(end, "finished"); XCTAssertEqual(try Data(contentsOf: part).count, body.count); XCTAssertTrue(try Data(contentsOf: part) == body)
    }

    // MARK: - Was that all?

    /// Everything has come, and the server is only being asked whether that was all. Whoever stops it in that moment keeps the file.
    func testStoppedWhileTheEndIsInDoubt() async throws {
        // One of them never answers, and the other one always hangs up. That one is asked a second time after a moment.
        for hangsUp in [false, true] {
            let server = try RawServer(size: 500_000), body = server.body, asked = expectation(description: "asked")
            asked.assertForOverFulfill = false // macOS may ask again by itself
            server.answer = { r in if r.head.hasPrefix("HEAD") { asked.fulfill(); return hangsUp ? [Self.nothing, .hangUp] : [] }; return [.say(Self.head(nil) + Self.chunk(body) + Data("0\r\n\r\n".utf8))] + (hangsUp ? [.hangUp] : []) }
            let run = Run(server.url, part, state)
            await fulfillment(of: [asked], timeout: 20)
            if hangsUp { try await Task.sleep(for: .milliseconds(100)) }
            await run.stop()
            if hangsUp { try await Task.sleep(for: .milliseconds(500)) }
            XCTAssertEqual(run.job.snapshot().phase, .finished); XCTAssertNotNil(run.job.snapshot().note); XCTAssertTrue(got == body)
        }
    }

    /// Whoever looks at the list later still sees that nobody could say whether it is whole. About files that are, there is nothing to say.
    @MainActor func testTheRemarkStaysWithTheDownload() async throws {
        let server = try RawServer(size: 300_000), body = server.body, c = DownloadCenter(home: folder.appendingPathComponent("support"))
        c.settings.folder = folder.appendingPathComponent("Downloads").path
        for isSure in [true, false] {
            server.answer = { r in r.head.hasPrefix("HEAD") ? [Self.nothing] : [.say(Self.head(nil, isSure ? "" : "Connection: close\r\n") + Self.chunk(body) + Data("0\r\n\r\n".utf8))] + (isSure ? [] : [.hangUp]) }
            let d = c.add(.init(request: RequestSpec(url: server.url)))
            c.begin(d)
            for _ in 0..<4000 where d.status != .finished || d.record.ready != nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(d.status, .finished); XCTAssertTrue(try Data(contentsOf: d.record.file) == body); XCTAssertEqual(d.record.total, 300_000)
            XCTAssertEqual(d.record.note == nil, isSure, d.record.note ?? "nothing")
        }
    }

    // MARK: - What is noted down

    /// Only its second answer shows that this server can't go on in the middle. Until then, something has been noted down that is of no use.
    func testNoNoteWhereNobodyCanGoOn() async throws {
        let server = try RawServer(size: 4_000_000), body = server.body
        server.speed = 2_000_000
        server.answer = { r in (r.number == 2 ? [.wait(0.8)] : []) + [.say(Self.head(body.count) + body)] }
        let run = Run(server.url, part, state)
        try await run.reach(100_000)
        for _ in 0..<600 where run.job.snapshot().resumable != false { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(run.job.snapshot().resumable, false)
        await run.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.path), "it would be believed")
        server.speed = 0
        let end = try await Run(server.url, part, state).end
        XCTAssertEqual(end, "finished"); XCTAssertTrue(got == body)
    }

    /// With one connection, nobody ever finds out. So it goes on if that works, and begins again if it doesn't. The answer that shows this is the whole file already.
    func testNobodyKnewWhetherItCanGoOn() async throws {
        for canGoOn in [true, false] {
            let server = try RawServer(size: 8_000_000), body = server.body
            server.speed = 6_000_000
            server.answer = { r in [.say(canGoOn && r.range.lowerBound > 0 ? r.part : Self.head(body.count) + body)] }
            let run = Run(server.url, part, state) { $0.connections = 1 }
            try await run.reach(4_500_000); await run.stop()
            XCTAssertTrue(FileManager.default.fileExists(atPath: state.path))
            server.speed = 0
            let n = server.requests.count, second = Run(server.url, part, state) { $0.connections = 1 }, end = try await second.end
            // Where it can go on, the end is asked for as well, to compare.
            XCTAssertEqual(end, "finished"); XCTAssertTrue(got == body); XCTAssertTrue((canGoOn ? 2...4 : 1...1).contains(server.requests.count - n), "\(server.requests.count - n)")
            XCTAssertGreaterThan(server.requests[n].range.lowerBound, 0, "it should have tried to go on")
        }
    }

    /// Versions up to 1.4.0 didn't note down whether a server can go on in the middle. Nobody minds if hardly anything comes again. With more than that, it is for the user to say.
    func testOlderNotes() async throws {
        let server = try RawServer(size: 8_000_000), body = server.body
        server.answer = { r in [.say(Self.head(body.count) + body)] }
        var runs: [(name: String, size: Int, wanted: String, part: URL, state: URL, run: Run)] = []
        for (isProven, size, wanted) in [(nil, 300_000, "finished"), (nil, 6_000_000, "cannotResume"), (true, 300_000, "cannotResume"), (false, 6_000_000, "finished")] as [(Bool?, Int, String)] {
            let name = "\(isProven.map(String.init) ?? "nobody knows"), \(size)", its = ["part", "state"].map { folder.appendingPathComponent("\(name).\($0)") }
            try body.prefix(size).write(to: its[0])
            try Data(#"{"map": {"total": 8000000, "segments": [[0, 8000000, \#(size)]]}, "finalURL": "\#(server.url)"\#(isProven.map { ", \"isProven\": \($0)" } ?? "")}"#.utf8).write(to: its[1])
            runs.append((name, size, wanted, its[0], its[1], Run(server.url, its[0], its[1]) { $0.stallTimeout = 1 }))
        }
        for r in runs {
            let end = try await r.run.end, got = try Data(contentsOf: r.part)
            XCTAssertEqual(end, r.wanted, r.name); XCTAssertEqual(FileManager.default.fileExists(atPath: r.state.path), r.wanted != "finished", r.name)
            if r.wanted == "finished" { XCTAssertTrue(got == body, r.name) } else { XCTAssertEqual(got.count, r.size, r.name) }
        }
        // Another file with the same link is never mixed in, and what is there stays.
        try body.prefix(300_000).write(to: part)
        try Data(#"{"map": {"total": 9000000, "segments": [[0, 9000000, 300000]]}, "finalURL": "\#(server.url)"}"#.utf8).write(to: state)
        let end = try await Run(server.url, part, state).end
        XCTAssertEqual(end, "cannotResume"); XCTAssertEqual(got?.count, 300_000)
    }

    // MARK: - Damage

    /// A filter on the way that damages something now and then does so for as long as it takes. With thousands of requests, that adds up, but it is no reason to throw everything away.
    func testDamageNowAndThen() async throws {
        let server = try RawServer(size: 12_000_000), body = server.body
        server.answer = { r in
            // Sixteen bytes are missing in the middle, and those behind them come sooner.
            guard r.number % 10 == 0, r.range.count > 20_000, r.range.upperBound + 16 < body.count else { return [.say(r.part)] }
            let middle = r.range.lowerBound + r.range.count / 2
            return [.say(r.head() + body[r.range.lowerBound..<middle] + body[middle + 16..<r.range.upperBound + 16])]
        }
        let run = Run(server.url, part, state) { $0.largestRequest = 32 << 10 }, end = try await run.end
        XCTAssertEqual(end, "finished"); XCTAssertTrue(got == body)
        XCTAssertGreaterThan(run.job.repairs, 30, "there was nothing to put up with")
        XCTAssertTrue(server.requests.allSatisfy { $0.head.contains("Range: bytes=") }, "it has given up, and fetched everything in one go")
        // Only what has arrived damaged comes again, and not everything that came before it as well.
        XCTAssertLessThan(server.requests.count, 390 + run.job.repairs * 4, "\(run.job.repairs) repairs")
    }

    /// Nearly everything arrives damaged, so it comes in one go at last, with only its last bytes to compare. They are still there if that breaks off once.
    func testABreakDoesNotMakeDamageLookSound() async throws {
        for isSoundLater in [false, true] {
            let server = try RawServer(size: 3_000_000), body = server.body
            nonisolated(unsafe) var whole = 0
            server.answer = { r in
                let isWhole = !r.head.contains("Range: bytes="), part = body[r.range.lowerBound..<r.range.upperBound], head = isWhole ? Self.head(body.count) : r.head()
                if isWhole { whole += 1 }
                // The first 64 KB come twice, and then the length is used up.
                let bad = part.count > 100_000 && !(isWhole && isSoundLater && whole > 1) ? (part.prefix(65_343) + part).prefix(part.count) : part
                return isWhole && whole == 1 ? [.say(head + bad.prefix(1_000_000)), .hangUp] : [.say(head + bad)]
            }
            let run = Run(server.url, part, state), end = try await run.end
            XCTAssertEqual(end, isSoundLater ? "finished" : "damaged"); if isSoundLater { XCTAssertTrue(got == body) }
            XCTAssertGreaterThan(whole, 1)
        }
    }

    /// The last bytes of the file come all alone, and nobody can say whether they are right. If they are the ones that are wrong, that mustn't cost everything else.
    func testAWrongEnd() async throws {
        for connections in [1, 4, 16] {
            let server = try RawServer(size: 3_000_000), body = server.body, end = body.count - 8192
            nonisolated(unsafe) var times = 0
            server.answer = { r in
                guard r.range == end..<body.count else { return [.say(r.part)] }
                times += 1
                return [.say(r.head() + (times == 1 ? Data(r.body.map { $0 ^ 0x5A }) : r.body))]
            }
            let run = Run(server.url, part, state) { $0.connections = connections }, said = try await run.end
            XCTAssertEqual(said, "finished", "\(connections)"); XCTAssertTrue(got == body); XCTAssertTrue((2...5).contains(times), "\(times)")
            XCTAssertEqual(run.job.repairs, 0, "something else was thrown away for it"); XCTAssertTrue(server.requests.allSatisfy { $0.head.contains("Range: bytes=") }, "everything was")
        }
    }

    /// Somebody puts a new file on the server in the middle of it. There is no ETag to tell, so the parts don't fit, and it comes in one go. But the end is still that of the old one.
    func testAnotherFileHalfWay() async throws {
        let server = try RawServer(size: 6_000_000), old = server.body, new = Data(server.body.reversed())
        nonisolated(unsafe) var after = 0 // how many have asked since somebody has got the end
        server.answer = { r in
            if after > 0 || r.range.lowerBound == old.count - 8192 { after += 1 }
            let isNew = after > 3, body = isNew ? new : old, date = "Last-Modified: \(isNew ? "Tue, 02" : "Mon, 01") Jan 2024 00:00:00 GMT\r\n"
            guard r.head.contains("Range: bytes=") else { return [.say(Self.head(body.count, date) + body)] }
            return [.say(Data("HTTP/1.1 206 Partial Content\r\nContent-Length: \(r.range.count)\r\nContent-Range: bytes \(r.range.lowerBound)-\(r.range.upperBound - 1)/\(body.count)\r\n\(date)\r\n".utf8) + body[r.range.lowerBound..<r.range.upperBound])]
        }
        // In small pieces, as under a speed limit. So the end comes early.
        let run = Run(server.url, part, state) { $0.largestRequest = 200_000 }, said = try await run.end
        XCTAssertEqual(said, "finished"); XCTAssertTrue(got == new, got == old ? "the old one" : "a mixture"); XCTAssertLessThan(server.requests.count { !$0.head.contains("Range: bytes=") }, 4, "it has come again and again")
    }

    /// A web application makes the report anew for everybody who asks, with a number of its own in it. Then the end of it never fits, and yet, nothing is damaged. But it has to be one
    /// of them from the beginning to the end.
    func testMadeAnewForEverybody() async throws {
        // Where the number is, whether each has a date and a tag of its own, and whether everything longer arrives damaged as well.
        for (name, size, places, hasVersions, isDamaged) in [("small", 150_000, [149_860], false, false), ("large", 3_000_000, [2_999_860], false, false), ("all over it", 3_000_000, (0..<30).map { $0 * 100_000 + 50 } + (1...60).map { 3_000_000 - $0 * 120 }, false, false), ("each with a version of its own", 3_000_000, [2_999_860], true, false), ("damaged", 150_000, [149_860], false, true)] {
            let server = try RawServer(size: size), plain = server.body
            func copy(_ n: Int) -> Data { var d = plain; for p in places { d.replaceSubrange(p..<p + 16, with: Data((0..<16).map { UInt8(48 + (n * 7919 + $0 * $0 * n) % 10) })) }; return d }
            server.answer = { r in
                let isPart = r.head.contains("Range: bytes="), its = hasVersions ? "ETag: \"\(r.number)\"\r\nLast-Modified: Mon, 01 Jan 2024 00:\(10 + r.number % 50):00 GMT\r\n" : "", body = copy(r.number)[r.range]
                let sent = isDamaged && body.count > 100_000 ? (body.prefix(65_536) + body).prefix(body.count) : body
                return [.say(Data("HTTP/1.1 \(isPart ? "206 Partial Content" : "200 OK")\r\nContent-Length: \(body.count)\r\n\(isPart ? "Content-Range: bytes \(r.range.lowerBound)-\(r.range.upperBound - 1)/\(size)\r\n" : "")\(its)\r\n".utf8) + sent)]
            }
            let end = try await Run(server.url, part, state) { $0.connections = 4 }.end, asked = server.requests.count
            XCTAssertEqual(end, isDamaged ? "damaged" : "finished", name)
            if !isDamaged { XCTAssertTrue((1...asked).contains { copy($0) == got }, "\(name): parts of several of them"); XCTAssertLessThan(asked, 20, name) }
            try? FileManager.default.removeItem(at: part); try? FileManager.default.removeItem(at: state)
        }
    }

    /// What passes for another copy of the same file, and what doesn't.
    func testWhatIsAnotherCopy() {
        var g = SystemRandomNumberGenerator()
        func noise(_ n: Int) -> [UInt8] { (0..<n).map { _ in UInt8.random(in: 0...255, using: &g) } }
        let plain = noise(8192)
        func copy(_ places: [Int]) -> [UInt8] { var d = plain; for p in places { d.replaceSubrange(p..<p + 32, with: noise(32)) }; return d }
        for places in [[8052], [0], [8160], [100, 4000, 8000], Array(stride(from: 0, to: 8100, by: 100))] { XCTAssertTrue(SegmentedDownload.areCopies(copy(places), copy(places), copy(places)), "\(places)") }
        let (one, other) = (copy([8052]), copy([8052]))
        var wrong = copy([8052]); wrong[300] ^= 1
        XCTAssertFalse(SegmentedDownload.areCopies(wrong, one, other), "a single byte somewhere else")
        XCTAssertFalse(SegmentedDownload.areCopies(Array(plain.dropFirst(64)) + noise(64), one, other), "moved")
        // One of the two is the one that has been damaged, and ours as well, in the same place.
        let damaged = Array(plain.prefix(4000)) + plain.dropFirst(4016) + noise(16)
        XCTAssertFalse(SegmentedDownload.areCopies(Array(plain.prefix(5000)) + noise(3192), plain, damaged))
        XCTAssertFalse(SegmentedDownload.areCopies(noise(8192), noise(8192), noise(8192)), "nothing in common")
        XCTAssertFalse(SegmentedDownload.areCopies(one, other, other), "the two agree, so ours is wrong")
    }

    /// With one connection, nobody has a neighbour, so the end is all there is to compare with. Only where that costs nobody anything.
    func testDamageWithOneConnection() async throws {
        for (name, isDamaged, hasRanges, requests) in [("damaged", true, true, 4...8), ("sound", false, true, 2...4), ("no ranges", false, false, 1...1)] {
            let server = try RawServer(size: 1_000_000), body = server.body
            server.answer = { r in
                guard hasRanges else { return [.say(Self.head(body.count) + body)] }
                // The first 64 KB come twice, and then the length is used up.
                return [.say(r.head() + (isDamaged && r.number == 1 ? (r.body.prefix(65_343) + r.body).prefix(r.body.count) : r.body))]
            }
            let run = Run(server.url, part, state) { $0.connections = 1 }, said = try await run.end
            XCTAssertEqual(said, "finished", name); XCTAssertTrue(got == body, name); XCTAssertTrue(requests.contains(server.requests.count), "\(name): \(server.requests.count) requests")
        }
        // A link that only works once is no worse off for it.
        let server = try RawServer(size: 1_000_000), body = server.body
        server.answer = { r in r.number == 1 ? [.say(r.part)] : [.say(Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".utf8))] }
        let said = try await Run(server.url, part, state) { $0.connections = 1 }.end
        XCTAssertEqual(said, "finished"); XCTAssertTrue(got == body)
    }

    // MARK: - Who is asking

    /// Windows servers offer Kerberos first, which takes more than a name and a password. That mustn't keep anybody from what comes after it.
    func testALoginWhereWindowsAsks() async throws {
        let login = "Basic " + Data("bob:secret".utf8).base64EncodedString()
        for offers in [["Negotiate", "Basic realm=\"files\""], ["Basic realm=\"files\"", "Negotiate"], ["Negotiate, Basic realm=\"files\""], ["Basic realm=\"files\""]] {
            let server = try RawServer(size: 400_000), name = offers.joined(separator: " + ")
            server.answer = { r in r.head.contains("Authorization: " + login) ? [.say(r.part)] : [.say(Data("HTTP/1.1 401 Unauthorized\r\n\(offers.map { "WWW-Authenticate: \($0)\r\n" }.joined())Content-Length: 0\r\n\r\n".utf8))] }
            for (password, wanted) in [("secret", "finished"), ("wrong", "authRequired"), (nil, "authRequired")] as [(String?, String)] {
                let before = server.requests.count
                let job = SegmentedDownload(spec: RequestSpec(url: server.url, username: password == nil ? nil : "bob", password: password), part: part, state: state)
                do { _ = try await job.run(); XCTAssertEqual(wanted, "finished", "\(name), \(password ?? "nobody")"); XCTAssertTrue(got == server.body) } catch { XCTAssertTrue("\(error)".hasPrefix(wanted), "\(name), \(password ?? "nobody"): \(error)") }
                XCTAssertLessThan(server.requests.count - before, 24, "\(name), \(password ?? "nobody")")
            }
            // The same goes for what looks at a page, or into a video.
            let session = URLSession(configuration: .ephemeral, delegate: SessionGuard(RequestSpec(url: server.url, username: "bob", password: "secret")), delegateQueue: nil); defer { session.invalidateAndCancel() }
            let (data, _) = try await session.data(from: server.url); XCTAssertTrue(data == server.body, name)
        }
    }
}

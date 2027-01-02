@testable import DownpourCore
import XCTest

/// What has arrived is worth a lot. A server that says something odd when it is to go on must not cost any of it without need.
final class ResumeTests: XCTestCase {
    private typealias Run = OneGoTests.Run
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }
    private var part: URL { folder.appendingPathComponent("part") }
    private var state: URL { folder.appendingPathComponent("state") }

    private static func say(_ status: String, _ lines: String, _ body: Data = Data()) -> [RawServer.Step] { [.say(Data("HTTP/1.1 \(status)\r\nContent-Length: \(body.count)\r\n\(lines)\r\n".utf8) + body)] }
    private static func version(_ n: Int, hasTag: Bool = true) -> String { "Last-Modified: Mon, 0\(n) Jan 2024 00:00:00 GMT\r\n" + (hasTag ? "ETag: \"\(n)-2dc6c0\"\r\n" : "") }
    private static func answer(_ r: RawServer.Request, _ version: String) -> [RawServer.Step] { say("206 Partial Content", "Content-Range: bytes \(r.range.lowerBound)-\(r.range.upperBound - 1)/\(r.size)\r\n\(version)", r.body) }

    @MainActor private func wait(until done: () -> Bool) async throws { for _ in 0..<12_000 where !done() { try await Task.sleep(for: .milliseconds(5)) } }

    /// Fetches about a third of the file, and is paused then.
    private func begin(_ server: RawServer, connections: Int = 4) async throws -> Int64 {
        server.speed = 500_000 // for each of them, so that there is time to stop it even on a slow Mac
        let run = Run(server.url, part, state) { $0.connections = connections }
        try await run.reach(Int64(server.body.count) / 3); await run.stop()
        server.speed = 0
        let there = SegmentedDownload.received(state)
        XCTAssertGreaterThan(there, 0)
        return there
    }

    /// A link that has expired leads to a page where people can log in, which is a plain file as well. Asking for the middle of that is as wrong as if ours had become shorter. But it
    /// takes a new link, and not a new beginning.
    func testAnExpiredLinkThatLeadsToAPage() async throws {
        let page = Data("<!doctype html><title>Log in</title>".utf8) + Data(repeating: 32, count: 3000)
        // Another file can be shorter as well, and then it is another file. The page can also come in the way that a new version of ours would.
        for (name, kind, now, isCutShort, wanted) in [("a page", "text/html", page, false, "linkExpired(403)"), ("a page that is long enough", "text/html; charset=utf-8", page + Data(repeating: 32, count: 5_000_000), false, "linkExpired(403)"), ("a shorter file", "application/zip", page, false, "fileChanged"), ("nothing any more", "text/html", page, true, "fileChanged")] {
            let server = try RawServer(size: 3_000_000), there = try await { _ = server; return try await self.begin(server) }()
            server.answer = { r in
                if r.head.hasPrefix("GET /file.zip") { return Self.say("302 Found", "Location: /login\r\n") }
                // As nginx does it: the message is a page of its own, whatever the file is.
                guard r.range.lowerBound < now.count else { return Self.say("416 Range Not Satisfiable", "Content-Type: text/html\r\nContent-Range: bytes */\(now.count)\r\n", Data("<h1>416</h1>".utf8)) }
                if isCutShort { return [.hangUp] }
                let range = r.range.lowerBound..<min(now.count, r.head.contains("bytes=0-0") ? 1 : r.range.upperBound)
                return Self.say("206 Partial Content", "Content-Type: \(kind)\r\nContent-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(now.count)\r\n", now.subdata(in: range))
            }
            let end = try await Run(server.url, part, state) { $0.connections = 4 }.end
            XCTAssertEqual(end, wanted, name); XCTAssertEqual(SegmentedDownload.received(state), there, name); XCTAssertLessThan(server.requests.count, 60, name)
            try FileManager.default.removeItem(at: part); try FileManager.default.removeItem(at: state)
        }
    }

    /// Servers have several ways to say that a link has run out. Only where a password would help does anybody have to be asked for one.
    func testALinkThatHasRunOut() async throws {
        let server = try RawServer(size: 3_000_000), there = try await begin(server), mine = [part, state]
        for (name, status, says, user, wanted) in [("forbidden", "403 Forbidden", "", nil, "linkExpired(403)"), ("a token", "401 Unauthorized", "WWW-Authenticate: Bearer\r\n", nil, "linkExpired(401)"), ("no word about how", "401 Unauthorized", "", nil, "linkExpired(401)"), ("a bad request", "400 Bad Request", "", nil, "linkExpired(400)"), ("a password", "401 Unauthorized", "WWW-Authenticate: Basic realm=\"x\"\r\n", nil, "authRequired"), ("one that is no longer there", "401 Unauthorized", "", "bob", "authRequired")] as [(String, String, String, String?, String)] {
            server.answer = { _ in Self.say(status, says) }
            let its = ["part", "state"].map { folder.appendingPathComponent("\(name).\($0)") }
            for (a, b) in zip(mine, its) { try FileManager.default.copyItem(at: a, to: b) }
            let end = try await Run(server.url, its[0], its[1], user: user) { $0.connections = 4 }.end
            XCTAssertTrue(end.hasPrefix(wanted), "\(name): \(end)"); XCTAssertEqual(SegmentedDownload.received(its[1]), there, name)
            // At the very beginning, a new link is no use.
            if wanted.hasPrefix("linkExpired(4"), wanted != "linkExpired(403)" {
                let end = try await Run(server.url, folder.appendingPathComponent("\(name).new"), folder.appendingPathComponent("\(name).new.state")).end
                XCTAssertTrue(end.hasPrefix(status.hasPrefix("401") ? "authRequired" : "http(400)"), "\(name): \(end)")
            }
        }
    }

    /// One of several servers behind a name, or a cache that has to fetch the file first, may send all of it once. Others call an error a success. The next answer is right again,
    /// or the one after that, however long they take.
    func testAllOfItInPlaceOfTheRest() async throws {
        // A new link that leads to something else is another matter. Nobody has to wait to hear that.
        let ways = [("once", false, 1, 0, false, "finished"), ("an error, once", true, 1, 0, false, "finished"), ("twice, and slowly", false, 2, 1, false, "finished"), ("for good", false, 999, 0, false, "cannotResume"), ("another file", true, 999, 0, true, "cannotResume")]
        var runs: [(name: String, wanted: String, server: RawServer, there: Int64, n: Int, part: URL, state: URL, run: Run)] = []
        for (name, isError, times, takes, isNew, wanted) in ways {
            let server = try RawServer(size: 3_000_000), there = try await begin(server), n = server.requests.count, its = ["part", "state"].map { folder.appendingPathComponent("\(name).\($0)") }
            for (from, to) in zip([part, state], its) { try FileManager.default.moveItem(at: from, to: to) }
            server.answer = { r in
                guard r.number <= n + times else { return [.say(r.part)] }
                return [.wait(Double(takes))] + (isError ? Self.say("200 OK", "Content-Type: application/json\r\n", Data("{\"error\":\"busy\"}".utf8)) : Self.say("200 OK", "ETag: \"1\"\r\n", server.body))
            }
            runs.append((name, wanted, server, there, n, its[0], its[1], Run(server.url, its[0], its[1]) { $0.connections = 4; $0.stallTimeout = 1; $0.hasWorked = !isNew }))
        }
        for r in runs {
            let end = try await r.run.end, asked = r.server.requests.count - r.n
            XCTAssertEqual(end, r.wanted, r.name)
            if r.wanted == "finished" { XCTAssertTrue(try Data(contentsOf: r.part) == r.server.body, r.name); XCTAssertFalse(r.server.requests.dropFirst(r.n).contains { $0.range.lowerBound == 0 }, "\(r.name): it has begun again") }
            else { XCTAssertEqual(SegmentedDownload.received(r.state), r.there, r.name); XCTAssertEqual(asked, r.name == "for good" ? 4 : 1, r.name) }
        }
    }

    /// This server names neither a date nor an ETag, so nobody is told that there is another file by now. What was complete before the pause must not stay among the new parts.
    func testAnotherFileAfterAPause() async throws {
        // The first part is complete, the second is half there, and nobody has begun with the third.
        func prepare(_ server: RawServer, _ there: Data) throws {
            try there.prefix(3_000_000).write(to: part)
            try Data(#"{"map": {"total": 6000000, "segments": [[0, 2000000, 2000000], [2000000, 4000000, 3000000], [4000000, 6000000, 4000000]]}, "finalURL": "\#(server.url)", "isProven": true}"#.utf8).write(to: state)
        }
        for connections in [1, 4, 16] {
            let server = try RawServer(size: 6_000_000), old = server.body, new = Data(old.reversed())
            server.answer = { r in r.head.contains("Range: bytes=") ? Self.say("206 Partial Content", "Content-Range: bytes \(r.range.lowerBound)-\(r.range.upperBound - 1)/\(r.size)\r\n", new.subdata(in: r.range)) : Self.say("200 OK", "", new) }
            try prepare(server, old)
            let end = try await Run(server.url, part, state) { $0.connections = connections }.end, got = try Data(contentsOf: part)
            XCTAssertEqual(end, "finished"); XCTAssertTrue(got == new, "\(connections) connections: \(zip(got, old).count { $0 == $1 } / 60_000) % are still the old one")
            try FileManager.default.removeItem(at: part)
        }
        // If it is still the same file, nearly nothing comes twice.
        let server = try RawServer(size: 6_000_000)
        try prepare(server, server.body)
        let end = try await Run(server.url, part, state) { $0.connections = 4 }.end, again = server.requests.map(\.range).filter { $0.upperBound <= 2_010_000 }
        XCTAssertEqual(end, "finished"); XCTAssertTrue(try Data(contentsOf: part) == server.body); XCTAssertLessThan(again.reduce(0) { $0 + $1.count }, 30_000, "what was complete has come again: \(again)")
    }

    /// The same file was put on the server again. Most servers make up an ETag out of its date and size, so that is new as well. Whoever says that it goes on anyway is believed,
    /// as long as the parts fit.
    func testTheSameFileWithAnotherDate() async throws {
        // Link services give out new links all the time, and only dates mean nothing there.
        for (isSame, word, wanted) in [(true, "nothing", "fileChanged"), (true, "dates don’t count", "fileChanged"), (true, "go on anyway", "finished"), (false, "go on anyway", "finished")] {
            let server = try RawServer(size: 3_000_000), old = server.body, new = isSame ? old : Data(old.reversed())
            server.answer = { Self.answer($0, Self.version(1)) }
            let there = try await begin(server)
            server.answer = { r in r.head.contains("Range: bytes=") ? Self.say("206 Partial Content", "Content-Range: bytes \(r.range.lowerBound)-\(r.range.upperBound - 1)/\(r.size)\r\n\(Self.version(2))", new.subdata(in: r.range)) : Self.say("200 OK", Self.version(2), new) }
            let end = try await Run(server.url, part, state) { $0.connections = 4; $0.ignoresDates = word != "nothing"; $0.goesOnAnyway = word == "go on anyway" }.end, name = "the same: \(isSame), \(word)"
            XCTAssertEqual(end, wanted, name)
            // Never a mixture, whatever somebody has said.
            if wanted == "finished" { XCTAssertTrue(try Data(contentsOf: part) == new, name) } else { XCTAssertEqual(SegmentedDownload.received(state), there, name) }
            try? FileManager.default.removeItem(at: part); try? FileManager.default.removeItem(at: state)
        }
    }

    /// There is a button for that.
    @MainActor func testContinueAnyway() async throws {
        let server = try RawServer(size: 3_000_000), c = DownloadCenter(home: folder.appendingPathComponent("support"))
        (server.speed, server.answer) = (200_000, { Self.answer($0, Self.version(1)) })
        c.settings.folder = folder.appendingPathComponent("Downloads").path
        let d = c.add(.init(request: RequestSpec(url: server.url)))
        d.record.connections = 4
        c.begin(d); try await wait { d.received > 1_000_000 }
        c.pause(d); try await wait { d.status == .paused }
        (server.speed, server.answer) = (0, { Self.answer($0, Self.version(2)) })
        c.begin(d); try await wait { d.status != .running }
        XCTAssertEqual(d.record.error, .fileChanged); XCTAssertGreaterThan(d.received, 900_000)
        c.continueAnyway(d); try await wait { d.status != .running && d.record.ready == nil }
        XCTAssertEqual(d.status, .finished, "\(d.record.error as Any)"); XCTAssertTrue(try Data(contentsOf: d.record.file) == server.body)
    }

    /// The link has expired, and the new one leads to another server. That one has its own idea of how old the file is. So its size counts, and what is in it.
    @MainActor func testANewLinkToAnotherServer() async throws {
        for (name, isSame, before) in [("another server", true, nil), ("a file that is just as large", false, nil), ("no longer over FTP", true, "20240101000000")] as [(String, Bool, String?)] {
            let old = try RawServer(size: 3_000_000), new = try RawServer(size: 3_000_000), body = isSame ? old.body : Data(old.body.reversed()), wrong = try RawServer(size: 2_000_000)
            (old.speed, old.answer) = (200_000, { Self.answer($0, Self.version(1)) })
            new.answer = { r in r.head.contains("Range: bytes=") ? Self.say("206 Partial Content", "Content-Range: bytes \(r.range.lowerBound)-\(r.range.upperBound - 1)/\(r.size)\r\n\(Self.version(2))", body.subdata(in: r.range)) : Self.say("200 OK", Self.version(2), body) }
            let home = folder.appendingPathComponent(name), c = DownloadCenter(home: home), d = c.add(.init(request: RequestSpec(url: old.url)))
            c.settings.folder = home.appendingPathComponent("Downloads").path
            (d.record.folder, d.record.connections) = (URL(fileURLWithPath: c.settings.folder), 4)
            c.begin(d); try await wait { d.received > 1_000_000 }
            c.pause(d); try await wait { d.status == .paused }
            // FTP writes down dates in its own way.
            if let before { SegmentedDownload.edit(home.appendingPathComponent("State/\(d.id.uuidString).json")) { ($0.finalURL, $0.etag, $0.lastModified) = (URL(string: "ftp://127.0.0.1/file.zip")!, nil, before) } }
            else {
                // One that is no good changes nothing. If there is another version behind the old link by now, that still shows.
                c.updateLink(d, to: wrong.url); try await wait { d.status == .failed }
                XCTAssertEqual(d.record.error, .differentFile); XCTAssertEqual(d.record.request.url, old.url)
                old.answer = { Self.answer($0, Self.version(2)) }
                c.begin(d); try await wait { d.status == .failed }
                XCTAssertEqual(d.record.error, .fileChanged, name)
            }
            c.updateLink(d, to: before == nil ? URL(string: "http://localhost:\(new.url.port!)/file.zip")! : new.url)
            try await wait { d.status == .finished && d.record.ready == nil || d.status == .failed }
            XCTAssertEqual(d.status, .finished, "\(name): \(d.record.error as Any)")
            if d.status == .finished { XCTAssertTrue(try Data(contentsOf: d.record.file) == body, name) }
            if isSame { XCTAssertFalse(new.requests.contains { $0.range.lowerBound == 0 }, "\(name): it has begun again") }
        }
    }

    /// The server sends all of it, without a word about whether it could also begin in the middle, and there is no way to find out. Then nobody may be told that it can be paused.
    @MainActor func testNobodyKnowsWhetherItCouldGoOn() async throws {
        for (name, says, toOthers, connections, wanted) in [("one at a time", "", "503 Service Unavailable", 4, false), ("only one connection", "", nil, 1, false), ("it promises that", "Accept-Ranges: bytes\r\n", "503 Service Unavailable", 4, nil), ("it can", "", nil, 4, true)] as [(String, String, String?, Int, Bool?)] {
            let server = try RawServer(size: 3_000_000)
            server.speed = 1_000_000
            // It takes a moment to say so, and until then, nobody has to be worried.
            server.answer = { r in r.number == 1 ? Self.say("200 OK", says, server.body) : toOthers.map { Self.say($0, "") } ?? [.wait(0.6), .say(r.part)] }
            let run = Run(server.url, part, state) { $0.connections = connections; $0.stallTimeout = 50 }
            var seen: [Bool?] = [], s = run.job.snapshot()
            for _ in 0..<4000 where s.received < 1_000_000 || wanted != nil && s.resumable != wanted {
                try await Task.sleep(for: .milliseconds(5)); s = run.job.snapshot()
                if s.received > 0, seen.last != s.resumable { seen.append(s.resumable) }
            }
            XCTAssertEqual(s.resumable, wanted, "\(name): \(seen)")
            if wanted != false { XCTAssertFalse(seen.contains(false), "\(name): \(seen)") }
            await run.stop()
            try? FileManager.default.removeItem(at: part); try? FileManager.default.removeItem(at: state)
        }
        // So whoever pauses everything doesn't lose it, and whoever quits hears about it.
        let server = try RawServer(size: 3_000_000), c = DownloadCenter(home: folder.appendingPathComponent("support"))
        (server.speed, server.answer) = (1_000_000, { r in r.number == 1 ? Self.say("200 OK", "", server.body) : Self.say("503 Service Unavailable", "") })
        c.settings.folder = folder.appendingPathComponent("Downloads").path
        let d = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(d); try await wait { d.received > 1_100_000 }
        XCTAssertEqual(c.atStake.map(\.id), [d.id]); c.pauseAll(); XCTAssertEqual(d.status, .running)
        try await wait { d.status == .finished && d.record.ready == nil }
        XCTAssertTrue(try Data(contentsOf: d.record.file) == server.body)
    }

    /// The Mac has started again, and the router hasn't yet. Whoever has got something from this link before waits for it, even if nothing of that is left. With one that has never
    /// worked, somebody is waiting to hear that.
    @MainActor func testNobodyIsThereYet() async throws {
        let server = try RawServer(size: 2_000_000), c = DownloadCenter(home: folder.appendingPathComponent("support"))
        server.speed = 500_000
        server.answer = { r in Self.say("200 OK", "Accept-Ranges: none\r\n", server.body) }
        c.settings.folder = folder.appendingPathComponent("Downloads").path
        let d = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(d); try await wait { d.received > 100_000 }
        c.pause(d); try await wait { d.status == .paused }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("support/State/\(d.id.uuidString).json").path), "there is something to go on with, so this shows nothing")
        server.isAway = true
        c.begin(d)
        let end = try await Run(URL(string: "http://127.0.0.1:9/file.zip")!, part, state).end
        XCTAssertTrue(end.hasPrefix("network"), end)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(d.status, .running, "it has given up")
        c.pause(d); try await wait { d.status == .paused }
    }

    /// In a hotel, somebody else answers in place of every server until one has signed in there, and nobody trusts their certificate. A queue that gives up everything at once because of
    /// that would be through in a second. But it still has to come to an end if nobody ever gets through.
    @MainActor func testAQueueWhereSomebodyElseAnswers() async throws {
        let key = folder.appendingPathComponent("key.pem").path, cert = folder.appendingPathComponent("cert.pem").path, port = Int.random(in: 20_000..<40_000)
        func openssl(_ what: String...) throws -> Process {
            let p = Process()
            (p.executableURL, p.arguments, p.standardInput, p.standardOutput, p.standardError) = (URL(fileURLWithPath: "/usr/bin/openssl"), what, Pipe(), FileHandle.nullDevice, FileHandle.nullDevice)
            try p.run()
            return p
        }
        try openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert, "-subj", "/CN=login.hotel.example", "-days", "2").waitUntilExit()
        let hotel = try openssl("s_server", "-accept", "\(port)", "-key", key, "-cert", cert, "-quiet"); defer { hotel.terminate() }
        let c = DownloadCenter(home: folder.appendingPathComponent("support"))
        c.settings.folder = folder.appendingPathComponent("Downloads").path
        (c.settings.queues[0].retries, c.retryDelay, c.longestCut) = (2, 0.2, 1)
        let list = (1...3).map { c.add(.init(request: RequestSpec(url: URL(string: "https://localhost:\(port)/\($0).zip")!))) }
        c.enqueue(list); c.startQueue()
        try await wait { list.allSatisfy { $0.status == .failed } }
        for d in list { if case .insecure? = d.record.error {} else { XCTFail("\(d.record.error as Any)") }; XCTAssertGreaterThanOrEqual(d.record.tries, 2, "it has given up at once") }
    }

    /// That happens in the middle of a download. Nobody gets the old one any more, so somebody has to ask the user, and not the server for an hour.
    func testAnotherDateHalfWay() async throws {
        let server = try RawServer(size: 6_000_000)
        server.speed = 4_000_000
        // Those that are under way when it happens still bring a part of the old one.
        server.answer = { r in r.number <= 6 ? [.say(Self.answer(r, Self.version(1)).reduce(Data()) { if case .say(let d) = $1 { $0 + d } else { $0 } }.prefix(400_000)), .hangUp] : Self.answer(r, Self.version(2)) }
        let run = Run(server.url, part, state) { $0.connections = 4; $0.stallTimeout = 1; $0.patience = 60 }, end = try await run.end
        XCTAssertEqual(end, "fileChanged"); XCTAssertGreaterThan(SegmentedDownload.received(state), 500_000)
        // Several servers share the name, and each has its own copy. One of them always has ours, and that is enough.
        let many = try RawServer(size: 6_000_000)
        many.answer = { r in Self.answer(r, Self.version(r.number % 3 + 1)) }
        let other = folder.appendingPathComponent("other"), said = try await Run(many.url, other, folder.appendingPathComponent("other.state")) { $0.stallTimeout = 1 }.end
        XCTAssertEqual(said, "finished"); XCTAssertEqual(try Data(contentsOf: other), many.body)
    }
}

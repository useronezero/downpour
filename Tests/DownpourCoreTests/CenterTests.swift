import Network
import XCTest
@testable import DownpourCore

/// Just enough of a web server to test the library: ranges, a speed per connection, and a kill switch.
final class MiniServer: @unchecked Sendable {
    let body: Data
    var speed = 0
    var status = 200
    private let listener: NWListener
    private let queue = DispatchQueue(label: "server")
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/file.zip")! }

    init(size: Int) throws {
        var g = Generator(seed: 42)
        body = Data((0..<size / 8).flatMap { _ in withUnsafeBytes(of: g.next()) { Array($0) } })
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in c.start(queue: self!.queue); self?.read(c, Data()) }
        listener.start(queue: queue)
        ready.wait()
    }
    deinit { listener.cancel() }

    private func read(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, end, _ in
            guard let self, let data else { return c.cancel() }
            let all = soFar + data
            guard let stop = all.range(of: Data("\r\n\r\n".utf8)) else { return end ? c.cancel() : self.read(c, all) }
            let head = String(decoding: all[..<stop.lowerBound], as: UTF8.self)
            var a = 0, b = self.body.count - 1
            if let r = head.range(of: #"bytes=\d+-\d*"#, options: .regularExpression) {
                let p = head[r].dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                a = Int(p[0])!; b = Int(p[1]) ?? b
            }
            if self.status != 200 {
                c.send(content: Data("HTTP/1.1 \(self.status) X\r\nContent-Length: 0\r\n\r\n".utf8), completion: .contentProcessed { _ in self.read(c, Data()) })
                return
            }
            let header = "HTTP/1.1 206 OK\r\nContent-Length: \(b - a + 1)\r\nContent-Range: bytes \(a)-\(b)/\(self.body.count)\r\nETag: \"1\"\r\n\r\n"
            c.send(content: Data(header.utf8), completion: .contentProcessed { _ in self.send(c, a, b + 1) })
        }
    }

    private func send(_ c: NWConnection, _ from: Int, _ to: Int) {
        guard from < to else { return read(c, Data()) }
        let n = min(to - from, speed > 0 ? max(1024, speed / 50) : 1 << 20)
        c.send(content: body.subdata(in: from..<from + n), completion: .contentProcessed { [weak self] e in
            guard e == nil, let self else { return c.cancel() }
            if self.speed > 0 { self.queue.asyncAfter(deadline: .now() + 0.02) { self.send(c, from + n, to) } } else { self.send(c, from + n, to) }
        })
    }
}

@MainActor
final class CenterTests: XCTestCase {
    private var home: URL!

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("center-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    private func center() -> DownloadCenter {
        let c = DownloadCenter(home: home.appendingPathComponent("support"))
        c.settings.folder = home.appendingPathComponent("Downloads").path
        return c
    }
    private func wait(_ seconds: Double = 15, _ what: String = "condition", until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testDownloadIsSortedMarkedAndCleanedUp() async throws {
        let server = try MiniServer(size: 3_000_000)
        let c = center()
        var finished = 0
        c.onFinished = { _ in finished += 1 }
        let d = c.add(.init(request: RequestSpec(url: server.url, headers: ["X-Secret": "1"], cookies: [.init(name: "s", value: "v", domain: "127.0.0.1")]), page: URL(string: "https://site.example/page")))
        c.begin(d)
        try await wait { finished == 1 }
        let file = home.appendingPathComponent("Downloads/Compressed/file.zip")
        XCTAssertEqual(try Data(contentsOf: file), server.body)
        XCTAssertEqual(d.record.category, "compressed")
        XCTAssertTrue(d.record.request.cookies.isEmpty && d.record.request.headers.isEmpty, "secrets were kept")
        let q = try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        XCTAssertEqual(q?[kLSQuarantineAgentNameKey as String] as? String, "Downpour")
        XCTAssertGreaterThan(getxattr(file.path, "com.apple.metadata:kMDItemWhereFroms", nil, 0, 0, 0), 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), ["file.zip"], "leftovers")

        // The same file again gets a new name rather than replacing the first.
        let again = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(again)
        try await wait { finished == 2 }
        XCTAssertEqual(again.record.name, "file (1).zip")
    }

    func testPauseQuitAndResume() async throws {
        let server = try MiniServer(size: 6_000_000)
        server.speed = 400_000
        var c = center()
        let id = c.add(.init(request: RequestSpec(url: server.url))).id
        c.begin(c[id]!)
        try await wait { c[id]!.received > 1_000_000 }
        c.pause(c[id]!)
        try await wait { c[id]!.live.phase == .stopped }
        let kept = c[id]!.record.received
        XCTAssertGreaterThan(kept, 1_000_000)
        c.begin(c[id]!)
        try await wait { c[id]!.live.phase == .downloading && c[id]!.received > kept }

        // Quit while it is running. The next launch must pick it up without being asked.
        let quit = expectation(description: "quit")
        c.shutDown { quit.fulfill() }
        await fulfillment(of: [quit], timeout: 5)
        server.speed = 0
        c = DownloadCenter(home: home.appendingPathComponent("support"))
        try await wait { c[id]?.status == .finished && FileManager.default.fileExists(atPath: c[id]!.record.file.path) }
        XCTAssertEqual(try Data(contentsOf: c[id]!.record.file), server.body)
    }

    func testProvisionalDownloads() async throws {
        let server = try MiniServer(size: 2_000_000)
        let c = center()
        // Finishes while the question is still on screen, then goes to a folder and name chosen afterwards.
        let d = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        c.begin(d)
        XCTAssertTrue(c.visible.isEmpty)
        try await wait { d.status == .finished }
        let chosen = home.appendingPathComponent("Elsewhere")
        c.confirm(d, name: "renamed.zip", folder: chosen, later: false)
        try await wait { FileManager.default.fileExists(atPath: chosen.appendingPathComponent("renamed.zip").path) }
        XCTAssertEqual(c.visible.count, 1)

        // Cancelled: nothing may be left behind.
        let no = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        c.begin(no)
        try await wait { no.received > 0 || no.status == .finished }
        c.remove([no], deleteFiles: false)
        try await wait { !FileManager.default.fileExists(atPath: no.record.part.path) }
        XCTAssertEqual(c.downloads.count, 1)
    }

    func testSameNameFinishingTogether() async throws {
        let server = try MiniServer(size: 300_000)
        let c = center()
        var done = 0
        c.onFinished = { _ in done += 1 }
        for round in 1...4 {
            let list = (0..<10).map { _ in c.add(.init(request: RequestSpec(url: server.url))) }
            list.forEach(c.begin)
            try await wait { done == round * 10 }
        }
        XCTAssertTrue(c.downloads.allSatisfy { $0.status == .finished })
        XCTAssertEqual(Set(c.downloads.map(\.record.name)).count, 40)
        for d in c.downloads { XCTAssertEqual(try Data(contentsOf: d.record.file), server.body) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent("Downloads/Compressed/file.zip").path), "the first should keep its plain name")
    }

    func testQueueRunsAFewAtATime() async throws {
        let server = try MiniServer(size: 1_000_000)
        server.speed = 100_000
        let c = center()
        c.settings.queues[0].maxActive = 2
        var done = false
        c.onQueueDone = { _ in done = true }
        let list = (0..<5).map { _ in c.add(.init(request: RequestSpec(url: server.url))) }
        c.enqueue(list)
        XCTAssertEqual(c.active.count, 0, "adding to the queue must not start it")
        c.startQueue()
        var most = 0
        try await wait(30) { most = max(most, c.active.count); return done }
        XCTAssertEqual(most, 2)
        try await wait { list.allSatisfy { FileManager.default.fileExists(atPath: $0.record.file.path) } }
        XCTAssertEqual(Set(list.map(\.record.name)).count, 5)
    }

    func testFreshLinkContinuesAnExpiredDownload() async throws {
        let old = try MiniServer(size: 6_000_000), new = try MiniServer(size: 6_000_000)
        old.speed = 300_000
        let c = center()
        let d = c.add(.init(request: RequestSpec(url: old.url)))
        c.begin(d)
        try await wait { d.received > 1_500_000 }
        c.pause(d)
        try await wait { d.live.phase == .stopped }
        old.status = 403
        c.begin(d)
        try await wait { d.status == .failed }
        XCTAssertEqual(d.record.error, .linkExpired(403))
        XCTAssertGreaterThan(d.record.received, 1_500_000)

        c.awaitLink(for: d)
        XCTAssertNil(c.claimFreshLink(.init(request: RequestSpec(url: new.url), size: 123)), "a different file must not be used")
        XCTAssertTrue(c.claimFreshLink(.init(request: RequestSpec(url: new.url), size: 6_000_000)) === d)
        try await wait { d.status == .finished && FileManager.default.fileExists(atPath: d.record.file.path) }
        XCTAssertEqual(try Data(contentsOf: d.record.file), new.body)
    }

    func testUpdatingTheLinkByHand() async throws {
        let old = try MiniServer(size: 6_000_000), wrong = try MiniServer(size: 2_000_000), new = try MiniServer(size: 6_000_000)
        old.speed = 300_000
        let c = center()
        let d = c.add(.init(request: RequestSpec(url: old.url, headers: ["Authorization": "old", "X-Keep": "1"])))
        c.begin(d)
        try await wait { d.received > 1_500_000 }

        // Pasted while it is still running, and it is the wrong file.
        c.updateLink(d, to: wrong.url)
        try await wait { d.status == .failed }
        XCTAssertEqual(d.record.error, .differentFile)
        XCTAssertEqual(d.record.request.url, old.url, "must go back to the link that worked")
        let kept = d.record.received
        XCTAssertGreaterThan(kept, 1_500_000, "progress was lost")

        c.updateLink(d, to: new.url)
        try await wait { d.status == .finished && FileManager.default.fileExists(atPath: d.record.file.path) }
        XCTAssertEqual(try Data(contentsOf: d.record.file), new.body)
        XCTAssertNil(d.record.previousRequest)
    }

    func testUpdatingToADeadLinkKeepsEverything() async throws {
        let old = try MiniServer(size: 6_000_000), dead = try MiniServer(size: 6_000_000)
        old.speed = 300_000
        dead.status = 404
        let c = center()
        let d = c.add(.init(request: RequestSpec(url: old.url)))
        c.begin(d)
        try await wait { d.received > 1_000_000 }
        c.updateLink(d, to: dead.url)
        try await wait { d.status == .failed }
        XCTAssertGreaterThan(d.record.received, 1_000_000)
        old.speed = 0
        c.begin(d) // the old link still works
        try await wait { d.status == .finished && FileManager.default.fileExists(atPath: d.record.file.path) }
        XCTAssertEqual(try Data(contentsOf: d.record.file), old.body)
    }

    func testWakingFromSleepReconnects() async throws {
        let server = try MiniServer(size: 6_000_000)
        server.speed = 250_000
        let c = center()
        let d = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(d)
        for _ in 0..<4 {
            let before = d.received
            try await wait { d.received > before + 300_000 }
            c.reconnectAll()
        }
        server.speed = 0
        try await wait { d.status == .finished && FileManager.default.fileExists(atPath: d.record.file.path) }
        XCTAssertEqual(try Data(contentsOf: d.record.file), server.body)
    }

    func testPauseAllAndResumeAll() async throws {
        let server = try MiniServer(size: 3_000_000)
        server.speed = 60_000
        let c = center()
        c.settings.queues[0].maxActive = 1
        let mine = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(mine)
        let queued = (0..<2).map { _ in c.add(.init(request: RequestSpec(url: server.url))) }
        c.enqueue(queued)
        c.startQueue()
        try await wait { c.active.count == 2 }
        c.pauseAll()
        try await wait { c.active.isEmpty && queued.allSatisfy { $0.status == .queued } }
        c.resumeAll()
        XCTAssertTrue(c.isRunning(queue: Queue.main))
        try await wait { c.active.count == 2 }
        // Parked for later: must stay parked.
        c.stopQueue(); c.pause(mine)
        try await wait { c.active.isEmpty }
        c.resumeAll()
        XCTAssertFalse(c.isRunning(queue: Queue.main))
        XCTAssertEqual(c.active.map(\.id), [mine.id])
    }

    func testTwoQueuesWithTheirOwnRules() async throws {
        let server = try MiniServer(size: 400_000)
        server.speed = 200_000
        let c = center()
        c.settings.queues.append(Queue(id: "night", name: "Night"))
        c.settings.queues[0].maxActive = 1
        c.settings.queues[1].maxActive = 3
        var done: [String] = [], opened: [URL] = []
        c.onQueueDone = { done.append($0.id) }
        c.onOpen = { opened.append($0) }
        c.settings.queues[1].after = .open
        c.settings.queues[1].opens = "/tmp/afterwards.txt"
        let day = (0..<2).map { _ in c.add(.init(request: RequestSpec(url: server.url))) }, night = (0..<3).map { _ in c.add(.init(request: RequestSpec(url: server.url))) }
        c.enqueue(day)
        c.enqueue(night, to: "night")
        c.startQueue("night")
        try await wait { night.allSatisfy(\.isRunning) }
        XCTAssertTrue(day.allSatisfy { $0.status == .queued }, "the other queue wasn't started")
        c.startQueue()
        XCTAssertEqual(day.filter(\.isRunning).count, 1)
        try await wait(20) { Set(done) == ["main", "night"] }
        XCTAssertEqual(opened.map(\.path), ["/tmp/afterwards.txt"])

        // Deleting a queue must not lose what is in it.
        let late = c.add(.init(request: RequestSpec(url: server.url)))
        c.enqueue([late], to: "night")
        c.settings.queues.removeLast()
        XCTAssertEqual(late.record.queue, Queue.main)
        XCTAssertEqual(c.waiting(in: Queue.main).map(\.id), [late.id])
    }

    func testQueueTriesAgainLater() async throws {
        let good = try MiniServer(size: 300_000)
        let c = center()
        c.retryDelay = 0.3
        c.settings.queues[0].maxActive = 1
        c.settings.queues[0].retries = 2
        var failures = 0, done = false
        c.onFailed = { _, _ in failures += 1 }
        c.onQueueDone = { _ in done = true }
        // Nothing listens there, which the engine finds out in a few seconds.
        let first = c.add(.init(request: RequestSpec(url: URL(string: "http://127.0.0.1:9/file.zip")!))), second = c.add(.init(request: RequestSpec(url: good.url)))
        c.enqueue([first, second])
        c.startQueue()
        try await wait(30) { first.record.tries == 1 }
        XCTAssertEqual(first.status, .queued)
        XCTAssertEqual(c.downloads.map(\.id), [second.id, first.id], "a failed one goes to the back")
        XCTAssertEqual(failures, 0, "no need to bother anyone yet")
        first.record.request.url = good.url
        try await wait(30) { done }
        XCTAssertEqual(first.status, .finished)
        XCTAssertEqual(second.status, .finished)
    }

    func testDataLimitStopsAndContinues() async throws {
        let server = try MiniServer(size: 6_000_000)
        server.speed = 100_000
        let c = center()
        c.settings.quota.isOn = true
        c.settings.quota.bytes = 2_000_000
        let mine = c.add(.init(request: RequestSpec(url: server.url))), queued = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(mine)
        c.enqueue([queued])
        c.startQueue()
        try await wait(30) { c.dataLimitUntil != nil }
        try await wait { c.active.isEmpty }
        XCTAssertTrue(mine.status == .paused && mine.record.waitsForData)
        XCTAssertTrue(queued.status == .queued)
        XCTAssertGreaterThanOrEqual(c.dataUsed, 2_000_000)
        XCTAssertLessThan(c.dataUsed, 5_000_000, "stopped far too late")
        c.begin(mine)
        XCTAssertFalse(mine.isRunning, "the limit can't be got around by pressing play")

        // It survives a restart, so quitting is no way round it either.
        c.save()
        let again = DownloadCenter(home: home.appendingPathComponent("support"))
        XCTAssertNotNil(again.dataLimitUntil)
        XCTAssertTrue(again[mine.id]!.record.waitsForData || again[mine.id]!.status == .paused)

        server.speed = 0
        c.settings.quota.bytes = 1_000_000_000
        XCTAssertNil(c.dataLimitUntil)
        try await wait(30) { mine.status == .finished && queued.status == .finished }
    }

    func testKeepingFilesUpToDate() async throws {
        let site = try PageServer(["/list.txt": .init(type: "text/plain", body: Data(repeating: 65, count: 5000), headers: ["Last-Modified": "Mon, 01 Jan 2024 00:00:00 GMT"])])
        let newer = try PageServer(["/list.txt": .init(type: "text/plain", body: Data(repeating: 66, count: 7000), headers: ["Last-Modified": "Tue, 02 Jan 2024 00:00:00 GMT"])])
        let c = center()
        c.settings.queues[0].keepsUpToDate = true
        let d = c.add(.init(request: RequestSpec(url: site.base.appendingPathComponent("list.txt"), headers: ["X-Token": "1"])))
        c.enqueue([d])
        c.startQueue()
        try await wait { d.status == .finished && FileManager.default.fileExists(atPath: d.record.file.path) && !c.isRunning(queue: Queue.main) }
        XCTAssertEqual(d.record.request.headers, ["X-Token": "1"], "still needed for the next look")
        let asked = site.requests.count
        c.startQueue()
        try await wait { !c.isRunning(queue: Queue.main) }
        XCTAssertEqual(site.requests.count, asked + 1, "nothing has changed, so one question is enough")

        d.record.request.url = newer.base.appendingPathComponent("list.txt")
        c.startQueue()
        try await wait { !c.isRunning(queue: Queue.main) && (try? Data(contentsOf: d.record.file))?.count == 7000 }
        XCTAssertEqual(d.record.name, "list.txt", "the new version takes the old one's place")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: d.record.folder.path), ["list.txt"])
    }

    func testGoodbyeWaitsForEverything() async throws {
        let server = try MiniServer(size: 1_000_000)
        server.speed = 60_000
        let quick = try MiniServer(size: 100_000)
        let c = center()
        var goodbye: WhenDone?
        c.onAllDone = { goodbye = $0 }
        let long = c.add(.init(request: RequestSpec(url: server.url))), short = c.add(.init(request: RequestSpec(url: quick.url)))
        c.begin(long)
        c.begin(short)
        c.setAfter(.sleep, for: short)
        try await wait { short.status == .finished }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(goodbye, "something is still downloading")
        server.speed = 0
        try await wait { goodbye == .sleep }
        XCTAssertEqual(long.status, .finished)
    }

    func testReplacingAndFindingTwins() async throws {
        let server = try MiniServer(size: 50_000)
        let c = center()
        let first = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(first)
        try await wait { FileManager.default.fileExists(atPath: first.record.file.path) }
        let second = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        XCTAssertTrue(c.twin(of: second) === first)
        XCTAssertNil(c.twin(of: first), "one that is still being asked about doesn't count")
        c.setReplaces(true, for: second)
        c.confirm(second, name: "file.zip", folder: first.record.folder, later: false)
        try await wait { second.status == .finished && !second.record.replaces }
        XCTAssertEqual(second.record.name, "file.zip")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: first.record.folder.path), ["file.zip"])

        let elsewhere = home.appendingPathComponent("Moved")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        c.move(second, to: elsewhere)
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("file.zip").path))
    }

    func testPasswordsAreNotWrittenDown() async throws {
        let c = center()
        let d = c.add(.init(request: RequestSpec(url: URL(string: "ftp://bob:se%20cret@127.0.0.1:9/a.zip")!)))
        XCTAssertEqual(d.record.request.url.absoluteString, "ftp://127.0.0.1:9/a.zip")
        XCTAssertEqual(d.record.request.username, "bob")
        XCTAssertEqual(d.record.request.password, "se cret")
        c.save()
        let text = try String(contentsOf: home.appendingPathComponent("support/downloads.json"), encoding: .utf8)
        XCTAssertFalse(text.contains("cret"), text)

        // After a restart it comes from the keychain again.
        let again = DownloadCenter(home: home.appendingPathComponent("support"))
        again.credentials = { host in host == "127.0.0.1" ? ("bob", "se cret") : nil }
        again.begin(again[d.id]!)
        XCTAssertEqual(again[d.id]!.record.request.password, "se cret")
        again.pause(again[d.id]!)
    }

    func testScriptGetsTheFile() async throws {
        let server = try MiniServer(size: 50_000)
        let c = center(), note = home.appendingPathComponent("note.txt"), script = home.appendingPathComponent("scan me.sh")
        try "#!/bin/sh\necho \"$1\" > \"\(note.path)\"\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        c.settings.script = script.path
        let d = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(d)
        try await wait { (try? String(contentsOf: note, encoding: .utf8)) == d.record.file.path + "\n" }
    }

    func testListsFromOtherVersionsStillOpen() throws {
        let support = home.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        // As version 1.0 wrote it, plus something a later version might add.
        let old = """
        [{"id":"6B1F3B0E-5B5C-4B1D-9C39-1D5A1F6C0001","request":{"url":"https://example.com/a.zip","headers":{},"cookies":[]},"name":"a.zip","folder":"file:///tmp/x/","category":"compressed",
          "status":"paused","received":12,"added":0,"activeSeconds":1,"limit":0,"part":"file:///tmp/x/a.zip.downpour","inQueue":true,"sparkles":true}]
        """
        try old.write(to: support.appendingPathComponent("downloads.json"), atomically: true, encoding: .utf8)
        try #"{"connections":8,"folder":"/tmp/x","maxActive":2,"schedule":{"isOn":true},"queues":[{"id":"other","name":"Other","schedule":{"isOn":true,"stop":null}}]}"#
            .write(to: support.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        let c = DownloadCenter(home: support)
        XCTAssertEqual(c.downloads.map(\.record.name), ["a.zip"])
        XCTAssertEqual(c.downloads[0].record.queue, Queue.main)
        XCTAssertEqual(c.settings.connections, 8)
        XCTAssertEqual(c.settings.queues.map(\.id), ["main", "other"], "the main queue always exists")
        XCTAssertNil(c.settings.queues[1].schedule.stop)
        XCTAssertEqual(c.settings.queues[0].schedule.stop, 7 * 60)
    }

    /// Needs a second disk: DOWNPOUR_TEST_VOLUME=/Volumes/Something
    func testAnotherDiskAndAFullOne() async throws {
        guard let path = ProcessInfo.processInfo.environment["DOWNPOUR_TEST_VOLUME"] else { throw XCTSkip("no second disk") }
        let volume = URL(fileURLWithPath: path), server = try MiniServer(size: 4_000_000), huge = try MiniServer(size: 80_000_000)
        server.speed = 400_000
        let c = center()
        let d = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        c.begin(d)
        try await wait { d.received > 100_000 }
        c.confirm(d, name: "moved.zip", folder: volume, later: false)
        try await wait { FileManager.default.fileExists(atPath: volume.appendingPathComponent("moved.zip").path) }
        XCTAssertEqual(try Data(contentsOf: volume.appendingPathComponent("moved.zip")), server.body)

        c.settings.sortByCategory = false
        c.settings.folder = path
        let big = c.add(.init(request: RequestSpec(url: huge.url)))
        c.begin(big)
        try await wait { big.status == .failed }
        XCTAssertEqual(big.record.error, .diskFull(needed: 80_000_000))
    }
}

import IOKit.pwr_mgt
import Network
import XCTest
@testable import DownpourCore

/// Just enough of a web server to test the library: ranges, a speed per connection, and a kill switch.
final class MiniServer: @unchecked Sendable {
    let body: Data
    var speed = 0
    var status = 200
    /// From here on, it says nothing more.
    var silentFrom = Int.max
    /// What has to be in the address, and how many have asked without it.
    var needs = "", strangers = 0
    /// How many it turns down before it knows what they want, how many have asked for all of it, and how many at all.
    var early = 0, greedy = 0, asked = 0
    /// It only sends the file from the beginning. And what it calls it.
    var sendsAll = false, fileName: String?
    private let listener: NWListener
    private let queue = DispatchQueue(label: "server")
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/file.zip")! }

    init(size: Int) throws {
        var g = Generator(seed: 42)
        body = Data((0..<size / 8).flatMap { _ in withUnsafeBytes(of: g.next()) { Array($0) } })
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return c.cancel() } // somebody still dials when the test is over
            c.start(queue: queue); read(c, Data())
        }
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
                a = Int(p[0])!; b = min(b, Int(p[1]) ?? b)
            }
            self.asked += 1
            let isStranger = !self.needs.isEmpty && !head.contains(self.needs)
            if isStranger { self.strangers += 1 }
            if !head.contains("bytes=") { self.greedy += 1 }
            let isEarly = self.early > 0
            if isEarly { self.early -= 1 }
            if self.status != 200 || isStranger || isEarly {
                c.send(content: Data("HTTP/1.1 \(isStranger ? 403 : isEarly ? 400 : self.status) X\r\nContent-Length: 0\r\n\r\n".utf8), completion: .contentProcessed { _ in self.read(c, Data()) })
                return
            }
            if self.sendsAll { (a, b) = (0, self.body.count - 1) }
            let kind = self.sendsAll ? "200 OK\r\nAccept-Ranges: none" : "206 OK\r\nContent-Range: bytes \(a)-\(b)/\(self.body.count)", name = self.fileName.map { "\r\nContent-Disposition: attachment; filename=\"\($0)\"" } ?? ""
            let header = "HTTP/1.1 \(kind)\r\nContent-Length: \(b - a + 1)\(name)\r\nETag: \"1\"\r\n\r\n"
            c.send(content: Data(header.utf8), completion: .contentProcessed { _ in self.send(c, a, b + 1) })
        }
    }

    private func send(_ c: NWConnection, _ from: Int, _ to: Int) {
        guard from < silentFrom else { return }
        guard from < to else { return read(c, Data()) }
        let n = min(to - from, speed > 0 ? max(1024, speed / 50) : 1 << 20)
        c.send(content: body.subdata(in: from..<from + n), completion: .contentProcessed { [weak self] e in
            guard e == nil, let self else { return c.cancel() }
            if self.speed > 0 { self.queue.asyncAfter(deadline: .now() + 0.02) { self.send(c, from + n, to) } } else { self.send(c, from + n, to) }
        })
    }
}

/// A small second disk to fill up: DOWNPOUR_TEST_VOLUME=/Volumes/Something. Tests run side by side, so it goes to one at a time.
final class SmallDisk {
    let url: URL
    private let turn: Int32
    private var ballast: URL { url.appendingPathComponent("ballast") }

    init() throws {
        guard let path = ProcessInfo.processInfo.environment["DOWNPOUR_TEST_VOLUME"] else { throw XCTSkip("no second disk") }
        url = URL(fileURLWithPath: path)
        turn = open(path + "/.turn", O_RDWR | O_CREAT, 0o600)
        flock(turn, LOCK_EX)
    }
    /// Fills the disk until there is only this much room.
    func leave(_ room: Int) throws {
        try? FileManager.default.removeItem(at: ballast)
        let free = try XCTUnwrap(URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity)
        try Data(count: max(0, free - room)).write(to: ballast)
    }
    func makeRoom() { try? FileManager.default.removeItem(at: ballast) }
    func giveBack() { makeRoom(); close(turn) }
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
        // Nobody wants the leftovers of a test in their Trash.
        let bin = bin
        try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        c.trash = { try FileManager.default.moveItem(at: $0, to: bin.appendingPathComponent(UUID().uuidString + "-" + $0.lastPathComponent)) }
        return c
    }
    private var bin: URL { home.appendingPathComponent("Trash") }
    private var thrownAway: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: bin.path)) ?? []).map { String($0.dropFirst(37)) } }
    private func wait(_ seconds: Double = 60, _ what: String = "condition", until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Somebody clicks on “Pause” in the very moment in which the last byte arrives.
    func testPausedInTheMomentInWhichItIsDone() async throws {
        let server = try MiniServer(size: 300_000), c = center()
        for goesOn in [false, true] {
            let d = c.add(.init(request: RequestSpec(url: server.url)))
            c.begin(d)
            while let job = d.job, job.snapshot().phase != .finished { usleep(500) } // this is the main thread, so nobody can have heard of it
            c.pause(d)
            if goesOn { c.begin(d) }
            try await wait(10, "the end") { d.status == .finished && d.record.ready == nil }
            XCTAssertEqual(try Data(contentsOf: d.record.file), server.body)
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

    /// Quitting right after a pause must not cost what came last. Not even if a note is only just being written.
    func testAPauseIsOverWhenItIsNotedDown() async throws {
        let server = try MiniServer(size: 4_000_000)
        server.silentFrom = 2_000_000
        var options = EngineOptions(), late: [String] = []
        options.connections = 1
        func note(_ n: Int) -> URL { home.appendingPathComponent("\(n).state") }
        let jobs = (0..<40).map { SegmentedDownload(spec: RequestSpec(url: server.url), part: home.appendingPathComponent("\($0).part"), state: note($0), options: options) }
        jobs.forEach { $0.start() }
        // They all start to write at about the same time.
        try await wait { (0..<40).contains { FileManager.default.fileExists(atPath: note($0).path) } }
        await withTaskGroup(of: String?.self) { group in
            for (n, job) in jobs.enumerated() {
                let note = note(n)
                group.addTask { await withCheckedContinuation { done in job.stop { let (noted, had) = (SegmentedDownload.received(note), job.snapshot().received); done.resume(returning: noted == had ? nil : "\(noted) of \(had)") } } }
            }
            for await l in group { if let l { late.append(l) } }
        }
        XCTAssertEqual(late, [])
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

    /// Somebody tidies up their folders, and something in there isn't finished yet.
    func testTheUnfinishedFileIsSomewhereElse() async throws {
        let server = try MiniServer(size: 6_000_000), fm = FileManager.default, archive = home.appendingPathComponent("Archive"), support = home.appendingPathComponent("support")
        server.speed = 100_000
        var c = center()
        c.settings.connections = 4
        let id = c.add(.init(request: RequestSpec(url: server.url))).id, folder = c[id]!.record.folder, part = c[id]!.record.part.lastPathComponent
        c.begin(c[id]!)
        try await wait { c[id]!.received > 1_000_000 }
        c.pause(c[id]!)
        try await wait { c[id]!.live.phase == .stopped }
        func saysSo() async throws {
            try await wait(15, "a word about it") { c[id]?.status == .failed }
            let error = c[id]?.record.error
            XCTAssertTrue(error?.needsRestart == true && error?.message.contains("“\(part)” isn’t in “Compressed”") == true, error?.message ?? "-")
            XCTAssertGreaterThan(c[id]?.received ?? 0, 1_000_000)
            XCTAssertFalse(fm.fileExists(atPath: folder.path), "a new one is in the way of whoever wants to put it back")
        }
        try fm.moveItem(at: folder, to: archive)
        c.begin(c[id]!)
        try await saysSo()
        try fm.moveItem(at: archive, to: folder)
        let had = c[id]!.received
        c.begin(c[id]!)
        try await wait { c[id]!.live.phase == .downloading && c[id]!.received > had }
        // This time, the app is closed when it happens.
        await quit(c)
        try fm.moveItem(at: folder, to: archive)
        c = DownloadCenter(home: support)
        try await saysSo()
        try fm.moveItem(at: archive, to: folder)
        server.speed = 0
        c.begin(c[id]!)
        try await wait { c[id]?.status == .finished && c[id]?.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: c[id]!.record.file), server.body)

        // Somebody has thrown it away. It is the same with FTP, and before anybody is asked for anything.
        var map = SegmentMap(total: 1000)
        _ = map.claim(by: 1, minSplit: 1) { _ in nil }; _ = map.reserve(0, count: 500, for: 1); map.commit(for: 1)
        func begun(_ url: String, in folder: URL? = nil) throws -> Download {
            let d = c.add(.init(request: RequestSpec(url: URL(string: url)!), folder: folder))
            try JSONEncoder().encode(SegmentedDownload.SavedState(map: map, etag: nil, lastModified: nil, finalURL: d.record.request.url)).write(to: support.appendingPathComponent("State/" + note(d)))
            c.begin(d)
            return d
        }
        let old = try begun("ftp://127.0.0.1:9/old.zip")
        XCTAssertTrue(old.status == .failed && old.record.error?.needsRestart == true)
        c.startOver(old)
        XCTAssertTrue(old.isRunning)
        c.pause(old)
        // With a disk that isn't connected, something else is wrong.
        c.diskPatience = 1
        let disk = UUID().uuidString, far = try begun("ftp://127.0.0.1:9/far.zip", in: URL(fileURLWithPath: "/Volumes/\(disk)/Films"))
        try await wait(15, "the disk") { far.status == .failed }
        XCTAssertEqual(far.missingDisk, disk)
        guard case .cannotWrite = far.record.error else { return XCTFail("\(String(describing: far.record.error))") }
    }

    /// Some servers have a page for browsers, or nothing, and the file for programs. Whoever goes on later says the same as before, also when the app has quit.
    func testTheNameThatGotTheFileIsKept() async throws {
        let server = try MiniServer(size: 6_000_000)
        (server.needs, server.speed) = ("User-Agent: " + RequestSpec.ownName, 400_000)
        var c = center()
        let id = c.add(.init(request: RequestSpec(url: server.url))).id
        c.begin(c[id]!)
        try await wait { c[id]!.received > 1_000_000 }
        XCTAssertEqual(server.strangers, 1); XCTAssertEqual(c[id]!.record.request.userAgent, RequestSpec.ownName)
        let quit = expectation(description: "quit")
        c.shutDown { quit.fulfill() }
        await fulfillment(of: [quit], timeout: 5)
        server.speed = 0
        c = DownloadCenter(home: home.appendingPathComponent("support"))
        try await wait { c[id]?.status == .finished && FileManager.default.fileExists(atPath: c[id]!.record.file.path) }
        XCTAssertEqual(try Data(contentsOf: c[id]!.record.file), server.body); XCTAssertEqual(server.strangers, 1, "asked as a browser again")

        // A new link may lead to a server that only gives it to browsers.
        let other = try MiniServer(size: 6_000_000)
        other.needs = "User-Agent: Mozilla"
        let moved = c.add(.init(request: RequestSpec(url: other.url, userAgent: "Downpour/1.3")))
        c.begin(moved)
        try await wait { moved.status == .finished && moved.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: moved.record.file), other.body); XCTAssertEqual(other.strangers, 1); XCTAssertNil(moved.record.request.userAgent)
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

    /// Whoever gives a file a better name must not lose its type by that.
    func testANewNameKeepsTheType() async throws {
        let server = try MiniServer(size: 300_000), c = center(), downloads = home.appendingPathComponent("Downloads")
        func arrives(_ d: Download) async throws { try await wait { d.status == .finished && d.record.ready == nil } }
        let d = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        c.begin(d)
        try await wait { d.status == .finished }
        XCTAssertEqual(c.name(of: d, typed: "Lisbon with Eva"), "Lisbon with Eva.zip")
        c.confirm(d, name: "Lisbon with Eva", folder: d.record.folder, later: false)
        try await arrives(d)
        XCTAssertEqual(d.record.file.path, downloads.appendingPathComponent("Compressed/Lisbon with Eva.zip").path)
        XCTAssertEqual(d.record.category, "compressed")

        // The link says nothing, and the click comes before the server has said it.
        server.fileName = "export.tar.gz"
        let silent = URL(string: "download?id=5", relativeTo: server.url)!.absoluteURL
        for (typed, folder, expected) in [("Tax form 12.2025", nil, "Compressed/Tax form 12.2025.tar.gz"), ("notes.txt", nil, "Documents/notes.txt"), ("Mine", home.appendingPathComponent("Elsewhere"), "../Elsewhere/Mine.tar.gz")] as [(String, URL?, String)] {
            let d = c.add(.init(request: RequestSpec(url: silent)), provisional: true)
            c.begin(d)
            XCTAssertEqual(d.record.name, "download")
            c.confirm(d, name: typed, folder: folder ?? c.settings.folder(for: c.settings.category(for: typed)), later: false)
            try await arrives(d)
            XCTAssertEqual(d.record.file.path, downloads.appendingPathComponent(expected).standardizedFileURL.path)
        }
        // The other way round: the link knows more than the server.
        server.fileName = "blob"
        let known = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        c.begin(known)
        c.confirm(known, name: "Holidays", folder: known.record.folder, later: false)
        try await arrives(known)
        XCTAssertEqual(known.record.name, "Holidays.zip")
        // What a dot means in the name of a folder is not for Downpour to say.
        let magnet = c.add(.init(request: RequestSpec(url: URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Sounds.of.the.marsh")!)), provisional: true)
        XCTAssertEqual(c.name(of: magnet, typed: "Marsh"), "Marsh"); XCTAssertEqual(c.name(of: magnet, typed: "AC/DC Live 12/2026"), "AC-DC Live 12-2026"); XCTAssertEqual(c.name(of: magnet, typed: "Trip\\Rome"), "Trip-Rome")
        // A video keeps its type, too, or the sound of one would end up as a film.
        let list = URL(string: "https://site.example/list.m3u8")!, film = c.add(.init(request: RequestSpec(url: list), name: "Lecture.m4a", source: .hls(playlist: list, audio: nil)), provisional: true)
        XCTAssertEqual(c.name(of: film, typed: "Lecture 12.2025"), "Lecture 12.2025.m4a")
    }

    /// It was typed for tonight, before the server had said what kind of file it is. Until then, the app may be updated, and every update is a restart.
    func testANewNameKeepsTheTypeAfterARestart() async throws {
        let server = try MiniServer(size: 300_000), c = center(), folder = c.settings.folder(for: .other); server.fileName = "photos-2026.zip"
        let d = c.add(.init(request: RequestSpec(url: URL(string: "download?id=12", relativeTo: server.url)!.absoluteURL)), provisional: true)
        c.confirm(d, name: "Lisbon with Eva", folder: folder, later: true)
        XCTAssertEqual(d.record.name, "Lisbon with Eva")
        c.save()
        let quit = expectation(description: "quit"); c.shutDown { quit.fulfill() }; await fulfillment(of: [quit], timeout: 5)
        let again = DownloadCenter(home: home.appendingPathComponent("support")), e = try XCTUnwrap(again.downloads.first)
        again.startQueue()
        try await wait { e.status == .finished && e.record.ready == nil }
        XCTAssertEqual(e.record.file.path, folder.appendingPathComponent("Compressed/Lisbon with Eva.zip").path); XCTAssertNil(e.typed)
        // Whoever renames it after that has the last word.
        let f = again.add(.init(request: RequestSpec(url: URL(string: "download?id=13", relativeTo: server.url)!.absoluteURL)), provisional: true)
        again.confirm(f, name: "Lisbon", folder: folder, later: true); again.rename(f, to: "Porto"); again.startQueue()
        try await wait { f.status == .finished && f.record.ready == nil }
        XCTAssertEqual(f.record.name, "Porto")
    }

    /// A link that somebody has pasted leads to a file, but only for those who are signed in there. The browser is.
    func testARefusedLinkGoesOnFromTheBrowser() async throws {
        let server = try MiniServer(size: 300_000), c = center()
        server.needs = "session=1"
        let link = URL(string: "download?id=5", relativeTo: server.url)!.absoluteURL, d = c.add(.init(request: RequestSpec(url: link)), provisional: true)
        c.begin(d)
        try await wait { d.status == .failed }
        XCTAssertEqual(d.record.error, .http(403))
        c.awaitLink(for: d)
        let offer = DownloadCenter.Offer(request: RequestSpec(url: link, cookies: [.init(name: "session", value: "1", domain: "127.0.0.1")]), name: "Holidays.zip", size: 300_000)
        XCTAssertTrue(c.claimFreshLink(offer) === d)
        try await wait { d.status == .finished }
        XCTAssertEqual(d.record.name, "Holidays.zip")
        XCTAssertEqual(d.record.folder.lastPathComponent, "Compressed")
    }

    /// A video that is fetched while the user is still being asked is in no list yet. If the app crashes then, nobody would ever find it.
    func testLeftoversOfACrash() async throws {
        let support = home.appendingPathComponent("support"), list = URL(string: "https://site.example/list.m3u8")!, offer = DownloadCenter.Offer(request: RequestSpec(url: list), name: "Film.mp4", source: .hls(playlist: list, audio: nil))
        var c = center()
        let mine = c.add(offer).record.part, asked = c.add(offer, provisional: true).record.part
        func isThere(_ folder: URL) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("picture.part").path) }
        for folder in [mine, asked] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); try Data(count: 1000).write(to: folder.appendingPathComponent("picture.part")) }
        c.save()
        c = DownloadCenter(home: support)
        try await wait { !isThere(asked) }
        XCTAssertTrue(isThere(mine))

        // Without a list, there is no telling what is still wanted.
        try Data("nonsense".utf8).write(to: support.appendingPathComponent("downloads.json"))
        for _ in 0..<2 { c = DownloadCenter(home: support); try await Task.sleep(for: .milliseconds(300)); c.save() }
        XCTAssertTrue(c.downloads.isEmpty && isThere(mine))
    }

    /// Somebody has started the app as another user once, and the files that it made then are closed to this one.
    func testAListThatCannotBeReadIsKept() async throws {
        let support = home.appendingPathComponent("support"), file = support.appendingPathComponent("downloads.json"), fm = FileManager.default
        var c = center()
        let d = c.add(.init(request: RequestSpec(url: URL(string: "https://site.example/a.zip")!)))
        c.save()
        try Data("{}".utf8).write(to: support.appendingPathComponent("State/" + note(d)))
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        c = DownloadCenter(home: support)
        try await Task.sleep(for: .milliseconds(300))
        c.save()
        let old = support.appendingPathComponent("downloads-unreadable.json")
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: old.path)
        XCTAssertEqual(try JSONDecoder().decode([Record].self, from: Data(contentsOf: old)).map(\.id), [d.id])
        XCTAssertEqual(notes, [note(d)], "it may still be wanted")
    }

    /// A server that doesn't say how large a file is can break off, and nobody would know. Then the old version is only in the Trash.
    func testAVersionThatMayNotBeAllOfIt() async throws {
        let server = try RawServer(size: 900_000), c = center(), d = c.add(.init(request: RequestSpec(url: server.url)))
        c.settings.queues[0].keepsUpToDate = true
        func update() async throws { c.startQueue(); try await wait { !c.isRunning(queue: Queue.main) && d.record.ready == nil && !d.isRunning } }
        c.enqueue([d])
        try await update()
        XCTAssertEqual(try Data(contentsOf: d.record.file), server.body)
        let begun = Data("HTTP/1.1 200 OK\r\nETag: \"2\"\r\nConnection: close\r\n\r\n".utf8) + server.body.prefix(600_000)
        server.answer = { _ in [.say(begun), .hangUp] }
        try await update()
        XCTAssertEqual(d.status, .finished, d.record.error?.message ?? ""); XCTAssertEqual(try Data(contentsOf: d.record.file).count, 600_000); XCTAssertNotNil(d.record.note)
        XCTAssertEqual(thrownAway, ["file.zip"])
    }

    /// Some scripts call everything a page, and versions up to 1.4.0 haven't noted down that this one does.
    func testAListThatItsServerCallsAPage() async throws {
        func site(_ text: String) throws -> PageServer { try PageServer(["/list.txt": .init(body: Data(text.utf8))]) }
        let old = try site("one\n"), newer = try site("one\ntwo\n"), closed = try site("<html>Please sign in</html>"), c = center()
        let d = c.add(.init(request: RequestSpec(url: old.base.appendingPathComponent("list.txt"))))
        c.settings.queues[0].keepsUpToDate = true
        func look(at server: PageServer) async throws {
            d.record.request.url = server.base.appendingPathComponent("list.txt")
            c.startQueue()
            try await wait { !c.isRunning(queue: Queue.main) && d.record.ready == nil && !d.isRunning }
        }
        c.enqueue([d])
        try await look(at: old)
        d.record.version?.type = nil
        try await look(at: newer)
        XCTAssertEqual(try String(contentsOf: d.record.file, encoding: .utf8), "one\ntwo\n"); XCTAssertNil(d.record.note)
        // But not for a real one.
        d.record.version?.type = nil
        try await look(at: closed)
        XCTAssertEqual(try String(contentsOf: d.record.file, encoding: .utf8), "one\ntwo\n"); XCTAssertEqual(thrownAway, [])
    }

    /// Somebody tidies up in Finder while large files are still arriving.
    func testTidyingUpWhileItArrives() async throws {
        let server = try MiniServer(size: 6_000_000), fm = FileManager.default, c = center()
        server.speed = 100_000
        c.settings.connections = 4
        func place(_ path: String) -> URL { home.appendingPathComponent(path) }
        func begin(_ folder: String) -> Download { let d = c.add(.init(request: RequestSpec(url: server.url), folder: place(folder))); c.begin(d); return d }
        func isOver(_ d: Download) -> Bool { if d.status == .failed { return true }; return d.status == .finished && d.record.ready == nil }
        let renamed = begin("Films"), sorted = begin("Inbox"), chosen = begin("Temporary"), thrown = begin("Rubbish"), deleted = begin("Old"), part = thrown.record.part
        c.move(chosen, to: place("Archive"))
        try await wait { [renamed, sorted, chosen, thrown, deleted].allSatisfy { self.noted($0) > 300_000 } }
        for folder in [".Trash", "Sorted"] { try fm.createDirectory(at: place(folder), withIntermediateDirectories: false) }
        try fm.moveItem(at: place("Films"), to: place("Movies")); try fm.moveItem(at: place("Temporary"), to: place("Later"))
        try fm.moveItem(at: part, to: place(".Trash/" + part.lastPathComponent)); try fm.removeItem(at: deleted.record.part)

        // Nobody has to wait for the end to learn that it was in vain.
        try await wait(12, "a word about those that are gone") { [thrown, deleted].allSatisfy { $0.status == .failed } }
        XCTAssertTrue(thrown.record.error?.message.contains("“\(part.lastPathComponent)” isn’t in “Rubbish” any more") == true, thrown.record.error?.message ?? "-")
        XCTAssertTrue(deleted.record.error?.message.contains("was deleted") == true, deleted.record.error?.message ?? "-")
        XCTAssertGreaterThan(thrown.received, 300_000); XCTAssertEqual(deleted.received, 0); XCTAssertEqual(noted(deleted), 0)
        // The others go on, and the list knows where. That is good for a pause as well, and after a restart.
        try await wait(12, "the list to know") { renamed.record.folder.lastPathComponent == "Movies" && chosen.record.part.path.contains("/Later/") }
        XCTAssertTrue(renamed.record.part.path.contains("/Movies/")); XCTAssertTrue(renamed.isRunning); XCTAssertTrue(chosen.isRunning)
        XCTAssertEqual(chosen.record.folder.lastPathComponent, "Archive", "that is where it was to go")
        c.pause(renamed)
        try await wait { renamed.live.phase == .stopped }
        c.begin(renamed)
        // And one in the last moment.
        try fm.moveItem(at: sorted.record.part, to: place("Sorted/" + sorted.record.part.lastPathComponent))
        server.speed = 0
        try await wait(30, "the end") { [renamed, sorted, chosen].allSatisfy(isOver) }
        for (d, folder) in [(renamed, "Movies"), (sorted, "Sorted"), (chosen, "Archive")] {
            XCTAssertEqual(d.record.file.deletingLastPathComponent().lastPathComponent, folder, d.record.error?.message ?? "")
            XCTAssertEqual(try? Data(contentsOf: place(folder + "/" + d.record.name)), server.body, folder)
        }
        XCTAssertFalse(["Films", "Temporary"].contains { fm.fileExists(atPath: place($0).path) }, "the old folder is back")

        // What was thrown away by mistake goes on once it is back. What is gone begins again.
        try fm.moveItem(at: place(".Trash/" + part.lastPathComponent), to: part)
        XCTAssertGreaterThan(noted(thrown), 300_000)
        for d in [thrown, deleted] { c.begin(d) }
        try await wait { [thrown, deleted].allSatisfy(isOver) }
        for d in [thrown, deleted] { XCTAssertEqual(try Data(contentsOf: d.record.file), server.body) }
    }

    /// What has arrived of each file is noted down in a place of its own, with the address, which can have a secret in it.
    private var notes: Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("support/State").path)) ?? []) }
    private func note(_ d: Download) -> String { d.id.uuidString + ".json" }
    private func noted(_ d: Download) -> Int64 { SegmentedDownload.received(home.appendingPathComponent("support/State/" + note(d))) }
    private func quit(_ c: DownloadCenter, isAlone: Bool = false) async {
        let quit = expectation(description: "quit")
        c.shutDown(isAlone: isAlone) { quit.fulfill() }
        await fulfillment(of: [quit], timeout: 30)
    }

    private nonisolated static func isMarked(_ file: URL) -> Bool { getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0 }

    /// macOS checks programs from the internet before it opens them, if they are marked. So nobody may find one under its name that isn't yet.
    func testMarkedBeforeItIsInItsPlace() async throws {
        let c = center(), fm = FileManager.default, disk = try? SmallDisk(), names = (0..<500).map { "\($0).command" }
        defer { disk?.giveBack() }
        for place in [home.appendingPathComponent("Downloads"), disk?.url].compactMap({ $0 }) {
            let d = c.add(.init(request: RequestSpec(url: URL(string: "https://site.example/")!), name: "Tools", source: .zip(entries: []), folder: place)), all = d.record.part.appendingPathComponent("Tools"), target = d.record.file
            try fm.createDirectory(at: all, withIntermediateDirectories: true)
            for n in names { try Data("#!/bin/sh".utf8).write(to: all.appendingPathComponent(n)) }
            // Somebody looks there all the time, and tries to open everything at once.
            let look = Task.detached { () -> [String]? in
                let end = Date().addingTimeInterval(30)
                while !FileManager.default.fileExists(atPath: target.path) { if Date() > end { return nil }; usleep(200) }
                return names.filter { !Self.isMarked(target.appendingPathComponent($0)) }
            }
            (d.record.ready, d.record.status) = (all, .failed)
            c.begin(d)
            let open = await look.value
            XCTAssertEqual(open?.count, 0, "on \(place.path)")
            try await wait { !c.isBusy }
            XCTAssertEqual(d.record.file, target); XCTAssertTrue(Self.isMarked(target)); XCTAssertTrue(Self.isMarked(target.appendingPathComponent("7.command")))
            try fm.removeItem(at: target)
        }
    }

    /// The list is only saved every now and then. What has finished since then is there all the same when the app starts again after a crash.
    func testWhatHadJustFinishedBeforeACrash() async throws {
        let server = try MiniServer(size: 3_000_000), fm = FileManager.default, support = home.appendingPathComponent("support"), crashed = home.appendingPathComponent("crashed"), films = home.appendingPathComponent("Films")
        server.speed = 500_000
        let c = center()
        func list(_ change: (inout Record) -> Void) throws {
            let file = crashed.appendingPathComponent("downloads.json")
            var all = try JSONDecoder().decode([Record].self, from: Data(contentsOf: file))
            for i in all.indices { change(&all[i]) }
            try JSONEncoder().encode(all).write(to: file)
        }
        func isIn(_ folder: URL) -> Set<String> { Set((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []) }
        /// What the app finds when it starts again.
        func start() async throws -> Download {
            let again = DownloadCenter(home: crashed)
            func isOver(_ d: Download) -> Bool { d.status == .failed || d.status == .finished && d.record.ready == nil }
            try await wait(20, "the end") { again.downloads.allSatisfy(isOver) && !again.isBusy }
            try await Task.sleep(for: .milliseconds(200))
            await quit(again)
            return again.downloads[0]
        }

        // The app ends right after the file has been put in its place, and the list is from before that.
        let d = c.add(.init(request: RequestSpec(url: server.url), folder: films))
        c.begin(d)
        try await wait { d.received > 1_000_000 }
        c.save()
        c.onFinished = { _ in try? fm.copyItem(at: support, to: crashed) }
        server.speed = 0
        try await wait { fm.fileExists(atPath: crashed.path) }
        let asked = server.asked
        try list { $0.status = .running; $0.ready = nil }
        // Older versions only marked it after that, and then it was too late. But what somebody has agreed to open stays as it is.
        XCTAssertEqual(removexattr(d.record.file.path, "com.apple.quarantine", 0), 0)
        let first = try await start()
        try await wait(20, "the mark") { Self.isMarked(d.record.file) }
        XCTAssertEqual(first.status, .finished); XCTAssertEqual(first.record.file, d.record.file); XCTAssertEqual(first.received, 3_000_000); XCTAssertEqual(first.record.savedAs, d.record.savedAs)
        XCTAssertEqual(isIn(films), ["file.zip"]); XCTAssertEqual(server.asked, asked, "it was fetched again")
        XCTAssertEqual(isIn(crashed.appendingPathComponent("State")), [], "that is in the list now")

        // Or the list says that it is complete, and not where it is.
        try fm.removeItem(at: crashed); try fm.copyItem(at: support, to: crashed)
        try list { $0.status = .finished; $0.ready = d.record.part; $0.savedAs = nil }
        try Data("{\"from\": \"\(d.record.part.absoluteString)\", \"to\": \"\(d.record.file.absoluteString)\"}".utf8).write(to: crashed.appendingPathComponent("State/" + note(d)))
        let second = try await start()
        XCTAssertEqual(second.status, .finished, second.record.error?.message ?? ""); XCTAssertEqual(second.record.file, d.record.file); XCTAssertEqual(isIn(films), ["file.zip"])
        // An older version has taken that for a failure.
        try list { $0.status = .failed; $0.ready = d.record.part; $0.error = .cannotWrite("it isn’t there") }
        let healed = DownloadCenter(home: crashed)
        // It has to have begun before it can end. Otherwise it would only begin then, and save its own list in here while the next one is at work.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(setxattr(d.record.file.path, "com.apple.quarantine", "00c1;0;Downpour;", 16, 0, 0), 0)
        healed.begin(healed.downloads[0])
        try await wait(20, "the end") { healed.downloads[0].status == .failed || healed.downloads[0].status == .finished && healed.downloads[0].record.ready == nil }
        XCTAssertEqual(healed.downloads[0].status, .finished, healed.downloads[0].record.error?.message ?? ""); XCTAssertEqual(isIn(films), ["file.zip"])
        await quit(healed)

        // It is complete, and was still to be put in its place.
        try fm.moveItem(at: d.record.file, to: d.record.part)
        try list { $0.status = .running; $0.ready = nil; $0.error = nil; $0.received = 1_000_000 }
        try Data("{\"from\": \"\(d.record.part.absoluteString)\", \"to\": \"\(d.record.file.absoluteString)\"}".utf8).write(to: crashed.appendingPathComponent("State/" + note(d)))
        let third = try await start()
        XCTAssertEqual(third.status, .finished, third.record.error?.message ?? ""); XCTAssertEqual(isIn(films), ["file.zip"]); XCTAssertEqual(server.asked, asked, "it was fetched again")

        // All that its queue was busy with has arrived. The next one still has its turn.
        try list { ($0.status, $0.ready, $0.inQueue) = (.running, nil, true) }
        var next = try JSONDecoder().decode([Record].self, from: Data(contentsOf: crashed.appendingPathComponent("downloads.json")))
        next.append(next[0])
        (next[1].id, next[1].name, next[1].part, next[1].status) = (UUID(), "next.zip", films.appendingPathComponent("next.zip.downpour"), .queued)
        try JSONEncoder().encode(next).write(to: crashed.appendingPathComponent("downloads.json"))
        try? fm.removeItem(at: crashed.appendingPathComponent("queues.json"))
        try Data("{\"from\": \"\(d.record.part.absoluteString)\", \"to\": \"\(d.record.file.absoluteString)\"}".utf8).write(to: crashed.appendingPathComponent("State/" + note(d)))
        _ = try await start()
        XCTAssertEqual(isIn(films), ["file.zip", "next.zip"])
        try fm.removeItem(at: films.appendingPathComponent("next.zip"))
        try JSONEncoder().encode([next[0]]).write(to: crashed.appendingPathComponent("downloads.json"))
        try list { $0.status = .finished }

        // Somebody wanted it on another disk, and half of it is there already. It can't be told from the outside what that is.
        let there = home.appendingPathComponent("Disk"), half = there.appendingPathComponent(".\(d.id.uuidString).moving"), foreign = there.appendingPathComponent(".\(UUID().uuidString).moving")
        try fm.createDirectory(at: there, withIntermediateDirectories: false)
        for f in [half, foreign] { try Data(count: 1000).write(to: f) }
        try Data("{\"from\": \"\(d.record.file.absoluteString)\", \"to\": \"\(there.appendingPathComponent("file.zip").absoluteString)\"}".utf8).write(to: crashed.appendingPathComponent("State/" + note(d)))
        let fourth = try await start()
        XCTAssertEqual(fourth.record.file, d.record.file, "it has never left"); XCTAssertEqual(isIn(films), ["file.zip"])
        try await wait { !fm.fileExists(atPath: half.path) }
        XCTAssertEqual(isIn(there), [foreign.lastPathComponent], "nobody knows whose that is")
    }

    /// The window was still asking when the app crashed. What had been chosen there until then, nobody has agreed to.
    func testWhatWasOnlyChosenIsNoAnswer() async throws {
        let server = try MiniServer(size: 200_000), c = center(), d = c.add(.init(request: RequestSpec(url: server.url)), provisional: true), mine = Data("mine".utf8)
        try FileManager.default.createDirectory(at: d.record.folder, withIntermediateDirectories: true)
        try mine.write(to: d.record.file)
        c.begin(d)
        try await wait { d.status == .finished }
        d.record.replaces = d.record.file
        c.save()
        let again = DownloadCenter(home: home.appendingPathComponent("support"))
        again.trash = c.trash
        try await wait { again.downloads[0].status == .finished && again.downloads[0].record.ready == nil && !again.isBusy }
        XCTAssertEqual(try Data(contentsOf: d.record.file), mine); XCTAssertEqual(thrownAway, [])
        XCTAssertEqual(try Data(contentsOf: again.downloads[0].record.file), server.body)
    }

    /// It was complete, but its disk has gone before it could be put in its folder. In another folder, it begins again.
    func testAnotherFolderForWhatHasGoneWithItsDisk() async throws {
        let server = try MiniServer(size: 200_000), c = center(), d = c.add(.init(request: RequestSpec(url: server.url))), disk = URL(fileURLWithPath: "/Volumes/\(UUID().uuidString)/Films"), films = home.appendingPathComponent("Films")
        (d.record.folder, d.record.part, d.record.ready) = (disk, disk.appendingPathComponent("file.zip.downpour"), disk.appendingPathComponent("file.zip.downpour"))
        (d.record.status, d.record.received, d.record.total, d.record.error) = (.failed, 200_000, 200_000, .cannotWrite("It isn’t there."))
        c.begin(d, in: films)
        try await wait(20, "the end") { d.status == .failed || d.status == .finished && d.record.ready == nil }
        XCTAssertEqual(d.status, .finished, d.record.error?.message ?? ""); XCTAssertEqual(try? Data(contentsOf: films.appendingPathComponent("file.zip")), server.body)
    }

    /// Without an answer, it is a no. Then nothing of it stays behind, and after a crash it is at least in the list.
    func testNothingIsLeftOfWhatNobodyHasAnswered() async throws {
        let server = try MiniServer(size: 6_000_000), quick = try MiniServer(size: 200_000)
        server.speed = 100_000
        var c = center()
        c.settings.connections = 2
        func add(_ s: MiniServer, _ name: String, provisional: Bool = true) -> Download { let d = c.add(.init(request: RequestSpec(url: s.url), name: name), provisional: provisional); c.begin(d); return d }
        let mine = add(server, "mine.zip", provisional: false), asked = add(server, "asked.zip"), here = add(quick, "here.zip")
        try await wait { [mine, asked].allSatisfy { self.noted($0) > 300_000 } && here.status == .finished }
        c.pause(mine)
        // As the disk is when the app crashes now, or the Mac has no power any more.
        try await wait { mine.live.phase == .stopped && (try? String(contentsOf: self.home.appendingPathComponent("support/downloads.json"), encoding: .utf8))?.contains("asked.zip") == true }
        let crashed = home.appendingPathComponent("crashed"), stray = UUID().uuidString + ".json"
        try FileManager.default.copyItem(at: home.appendingPathComponent("support"), to: crashed)
        try Data("{}".utf8).write(to: home.appendingPathComponent("support/State/" + stray))

        await quit(c)
        let folder = mine.record.folder
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["mine.zip.downpour"]); XCTAssertEqual(notes, [note(mine), stray])
        c = DownloadCenter(home: home.appendingPathComponent("support"))
        XCTAssertEqual(c.downloads.map(\.id), [mine.id])
        try await wait { self.notes == [self.note(mine)] } // what older versions have left
        await quit(c)
        XCTAssertEqual(notes, [note(mine)], "the one that is only paused can't go on without it")

        // After a crash, both files are still there.
        for name in ["asked.zip.downpour", "here.zip.downpour"] { try server.body.prefix(name.hasPrefix("here") ? 200_000 : 6_000_000).write(to: folder.appendingPathComponent(name)) }
        try? FileManager.default.removeItem(at: home.appendingPathComponent("support"))
        try FileManager.default.moveItem(at: crashed, to: home.appendingPathComponent("support"))
        c = DownloadCenter(home: home.appendingPathComponent("support"))
        XCTAssertEqual(c.visible.map(\.record.name), ["mine.zip", "asked.zip", "here.zip"])
        try await wait { c[here.id]?.status == .finished && c[here.id]?.record.ready == nil }
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)), ["mine.zip.downpour", "asked.zip.downpour", "here.zip"])
        XCTAssertEqual(c[asked.id]?.status, .paused, "nobody has said that it should go on")
        XCTAssertGreaterThan(noted(asked), 300_000)
        server.speed = 0
        c.begin(c[asked.id]!)
        try await wait { c[asked.id]?.status == .finished && c[asked.id]?.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("asked.zip")), server.body)
    }

    /// Somebody has asked for the Mac to be shut down when everything is done, and has gone while a window still asked where to save something. The browser has given up its own copy of that.
    func testNothingIsLostWhenTheMacShutsDownByItself() async throws {
        let quick = try MiniServer(size: 200_000), slow = try MiniServer(size: 6_000_000)
        slow.speed = 100_000
        var c = center(), goodbye: WhenDone?
        c.settings.connections = 4
        c.onAllDone = { goodbye = $0 }
        func add(_ s: MiniServer, _ name: String, provisional: Bool = true) -> Download { c.add(.init(request: RequestSpec(url: s.url), name: name), provisional: provisional) }
        let here = add(quick, "here.zip"), twin = add(quick, "twin.zip"), dying = add(slow, "dying.zip"), never = add(quick, "never.zip"), last = add(quick, "last.zip", provisional: false), folder = last.record.folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: folder.appendingPathComponent("twin.zip"))
        c.setReplaces(folder.appendingPathComponent("twin.zip"), for: twin) // chosen in the window, but never confirmed
        [here, twin, dying].forEach(c.begin)
        try await wait { here.status == .finished && twin.status == .finished && dying.received > 1_000_000 }
        c.pause(dying)
        try await wait { dying.live.phase == .stopped }
        slow.status = 403
        c.begin(dying)
        try await wait { dying.status == .failed }
        c.setAfter(.shutDown, for: last)
        c.begin(last)
        try await wait { goodbye == .shutDown }
        await quit(c, isAlone: true)

        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)), ["last.zip", "here.zip", "twin.zip", "twin (1).zip", "dying.zip.downpour"])
        for d in [here, twin] { XCTAssertEqual(try Data(contentsOf: d.record.file), quick.body) }
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("twin.zip"), encoding: .utf8), "mine"); XCTAssertEqual(thrownAway, [])
        c = DownloadCenter(home: home.appendingPathComponent("support"))
        XCTAssertEqual(Set(c.visible.map(\.id)), [here.id, twin.id, dying.id, last.id]); XCTAssertNil(c[never.id])
        XCTAssertNotNil(c[here.id]?.record.note, "nobody knows why it is there"); XCTAssertNil(c[last.id]?.record.note)
        // The other one goes on once there is a link for it.
        (slow.status, slow.speed) = (200, 0)
        c.begin(c[dying.id]!)
        try await wait { c[dying.id]?.status == .finished && c[dying.id]?.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: c[dying.id]!.record.file), slow.body)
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
        try await wait(120) { most = max(most, c.active.count); return done }
        XCTAssertEqual(most, 2)
        // The last one may still be on its way to its folder. Only then does it have its name.
        try await wait { list.allSatisfy { $0.record.ready == nil } }
        XCTAssertEqual(Set(list.map(\.record.name)).count, 5)
        for d in list { XCTAssertEqual(try Data(contentsOf: d.record.file), server.body) }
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

    /// Some servers only send a file from the beginning. To pause that would mean to lose it.
    func testPauseAllSparesWhatCannotGoOn() async throws {
        let fragile = try MiniServer(size: 4_000_000), steady = try MiniServer(size: 4_000_000), c = center()
        fragile.sendsAll = true
        fragile.speed = 2_000_000; steady.speed = 200_000
        let one = c.add(.init(request: RequestSpec(url: fragile.url))), other = c.add(.init(request: RequestSpec(url: steady.url)))
        c.begin(one); c.begin(other)
        XCTAssertFalse(one.isAllOrNothing, "nobody knows yet")
        try await wait { one.isAllOrNothing && other.received > 0 && other.resumable == true }
        XCTAssertTrue(c.atStake.isEmpty, "hardly anything has come")
        c.pauseAll()
        XCTAssertEqual([one.status, other.status], [.running, .paused])
        try await wait { c.atStake.map(\.id) == [one.id] }
        try await wait { one.status == .finished && one.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: one.record.file), fragile.body)
        XCTAssertTrue(c.atStake.isEmpty)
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
        c.settings.quota.hours = 6
        var power = PowerSource(isPluggedIn: false, charge: 80), goodbye: WhenDone?, ends = 0
        c.power = { power }
        c.onAllDone = { goodbye = $0 }
        c.onNothingLeft = { ends += 1 }
        let mine = c.add(.init(request: RequestSpec(url: server.url))), queued = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(mine)
        // This one is done long before the limit, and what comes after it has to wait for the others.
        let quick = try MiniServer(size: 100_000), first = c.add(.init(request: RequestSpec(url: quick.url)))
        c.setAfter(.shutDown, for: first)
        c.begin(first)
        c.enqueue([queued])
        c.startQueue()
        try await wait(30) { c.dataLimitUntil != nil }
        try await wait { c.active.isEmpty }
        XCTAssertEqual(first.status, .finished)
        // Waiting for hours isn't worth a battery, but it goes on by itself.
        try await wait(5) { c.wakefulness == .asUsual && !isHeldAwake }
        power.isPluggedIn = true
        try await wait(5) { c.wakefulness == .untilDone && isHeldAwake }
        c.settings.quota.hours = 24
        try await wait(5) { c.wakefulness == .asUsual }
        XCTAssertTrue(goodbye == nil && ends == 0)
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
        try await wait(5) { goodbye == .shutDown }
        XCTAssertEqual(ends, 0)
    }

    /// Shutting down in between would mean that what goes on by itself later doesn't.
    func testShuttingDownWaitsForWhatGoesOnByItself() async throws {
        let server = try MiniServer(size: 3_000_000), quick = try MiniServer(size: 100_000)
        server.speed = 100_000
        let c = center()
        var isPluggedIn = true, goodbye: WhenDone?
        c.power = { PowerSource(isPluggedIn: isPluggedIn, charge: 80) }
        c.onAllDone = { goodbye = $0 }
        // The data limit stops the second one, which isn't in a queue.
        c.settings.quota.isOn = true
        c.settings.quota.bytes = 1_000_000
        c.settings.quota.hours = 6
        let first = c.add(.init(request: RequestSpec(url: quick.url))), long = c.add(.init(request: RequestSpec(url: server.url)))
        c.setAfter(.shutDown, for: first)
        c.begin(long)
        c.begin(first)
        try await wait { c.dataLimitUntil != nil && c.active.isEmpty && first.status == .finished }
        try await wait(5) { c.wakefulness == .untilDone }
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertNil(goodbye, "one is waiting for the data limit")
        // On battery, the Mac may fall asleep before that.
        isPluggedIn = false
        try await wait(5) { c.wakefulness == .asUsual }
        XCTAssertNil(goodbye)
        isPluggedIn = true
        server.speed = 0
        c.liftDataLimit()
        try await wait(20) { goodbye == .shutDown }
        XCTAssertEqual(long.status, .finished)

        // Something is waiting for a queue that starts in an hour, and the Mac stays awake for that.
        goodbye = nil
        c.settings.quota.isOn = false
        let soon = Calendar.current.dateComponents([.hour, .minute], from: Date().addingTimeInterval(3600))
        c.settings.queues[0].schedule.stop = nil
        c.settings.queues[0].schedule.start = soon.hour! * 60 + soon.minute!
        c.settings.queues[0].schedule.isOn = true
        let later = c.add(.init(request: RequestSpec(url: server.url))), last = c.add(.init(request: RequestSpec(url: quick.url)))
        c.enqueue([later])
        c.setAfter(.shutDown, for: last)
        c.begin(last)
        try await wait { last.status == .finished }
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertNil(goodbye, "a queue starts in an hour")
        XCTAssertEqual(c.wakefulness, .untilDone)
        // On battery it doesn't, so there is nothing to wait for.
        isPluggedIn = false
        try await wait(5) { goodbye == .shutDown }
    }

    func testKeepingFilesUpToDate() async throws {
        let site = try PageServer(["/list.txt": .init(type: "text/plain", body: Data(repeating: 65, count: 5000), headers: ["Last-Modified": "Mon, 01 Jan 2024 00:00:00 GMT"])])
        let newer = try PageServer(["/list.txt": .init(type: "text/plain", body: Data(repeating: 66, count: 7000), headers: ["Last-Modified": "Tue, 02 Jan 2024 00:00:00 GMT"])])
        let c = center()
        c.settings.queues[0].keepsUpToDate = true
        let d = c.add(.init(request: RequestSpec(url: site.base.appendingPathComponent("list.txt"), headers: ["X-Token": "1"])))
        c.enqueue([d])
        c.startQueue()
        // The file is there a moment before the download knows it.
        try await wait { d.status == .finished && d.record.ready == nil && !c.isRunning(queue: Queue.main) }
        XCTAssertEqual(d.record.request.headers, ["X-Token": "1"], "still needed for the next look")
        let asked = site.requests.count
        c.startQueue()
        try await wait { !c.isRunning(queue: Queue.main) }
        XCTAssertEqual(site.requests.count, asked + 1, "nothing has changed, so one question is enough")

        d.record.request.url = newer.base.appendingPathComponent("list.txt")
        c.startQueue()
        try await wait { !c.isRunning(queue: Queue.main) && d.record.ready == nil && (try? Data(contentsOf: d.record.file))?.count == 7000 }
        XCTAssertEqual(d.record.name, "list.txt", "the new version takes the old one's place")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: d.record.folder.path), ["list.txt"])
        XCTAssertEqual(thrownAway, [], "the old version isn't missed")

        // Unless someone has written in it.
        try Data("my notes".utf8).write(to: d.record.file)
        d.record.request.url = site.base.appendingPathComponent("list.txt")
        try await wait { d.record.ready == nil }
        c.startQueue()
        try await wait { !c.isRunning(queue: Queue.main) && d.record.ready == nil && (try? Data(contentsOf: d.record.file))?.count == 5000 }
        XCTAssertEqual(thrownAway, ["list.txt"])
    }

    /// The login has run out, or a hotel wants to be paid for its Wi-Fi. Many servers send such a page as if it were the file.
    func testAWebPageIsNoNewerVersion() async throws {
        func archive(_ size: Int) -> Data { Data("PK\u{3}\u{4}".utf8) + Data(repeating: 1, count: size) }
        let signIn = PageServer.Reply(body: Data("<html>Please sign in</html>".utf8)), named = ["Content-Disposition": "attachment; filename=\"Report 2026.zip\""], paths = ["/data.zip", "/get.php?id=5", "/story.html", "/odd.7z"]
        // The last one is from a server that calls everything a page.
        func site(_ size: Int) throws -> PageServer { try PageServer([paths[0]: .init(type: "application/zip", body: archive(size)), paths[1]: .init(type: "application/zip", body: archive(size), headers: named), paths[2]: .init(body: Data("<html>\(size)</html>".utf8)), paths[3]: .init(body: archive(size))]) }
        let old = try site(50_000), newer = try site(160_000), closed = try PageServer([paths[0]: signIn, paths[1]: .init(body: Data(), headers: ["Location": "/login"], status: 302), "/login": signIn, paths[2]: signIn])
        let c = center()
        c.settings.queues[0].keepsUpToDate = true
        func address(_ path: String, at server: PageServer) -> URL { URL(string: path, relativeTo: server.base)!.absoluteURL }
        let list = paths.map { c.add(.init(request: RequestSpec(url: address($0, at: old)))) }
        func look(at server: PageServer) async throws {
            for (d, path) in zip(list, paths) { d.record.request.url = address(path, at: server) }
            c.startQueue()
            try await wait { !c.isRunning(queue: Queue.main) && list.allSatisfy { $0.record.ready == nil } }
            XCTAssertEqual(list.map(\.status), [.finished, .finished, .finished, .finished])
            XCTAssertEqual(list.map(\.record.name), ["data.zip", "Report 2026.zip", "story.html", "odd.7z"])
        }
        c.enqueue(list)
        try await look(at: old)
        try await look(at: closed)
        for d in list.prefix(2) { XCTAssertEqual(try Data(contentsOf: d.record.file).count, 50_004); XCTAssertNotNil(d.record.note, "nobody knows that it isn't kept up to date any more") }
        XCTAssertEqual(try Data(contentsOf: list[2].record.file), signIn.body, "a page is a newer version of a page"); XCTAssertNil(list[2].record.note)
        XCTAssertEqual(thrownAway, [])
        // Once the server has the file again, it goes on.
        try await look(at: newer)
        for d in [list[0], list[1], list[3]] { XCTAssertEqual(try Data(contentsOf: d.record.file).count, 160_004); XCTAssertNil(d.record.note) }
        XCTAssertEqual(thrownAway, [])
    }

    /// The server can say something else when it is asked for the file, and not everything that isn't the file is a page.
    func testAFewWordsDoNotReplaceAFile() async throws {
        let archive = Data("PK\u{3}\u{4}".utf8) + Data(repeating: 1, count: 50_000), url = "/data.zip"
        let old = try PageServer([url: .init(type: "application/zip", body: archive)]), newer = try PageServer([url: .init(type: "application/zip", body: archive + archive)]), small = try PageServer([url: .init(type: "application/zip", body: archive.prefix(900))])
        let page = try PageServer([url: .init(body: Data("<html>Please sign in</html>".utf8))]), words = try PageServer([url: .init(type: "application/json", body: Data("{\"error\":\"expired\"}".utf8))])
        let c = center(), d = c.add(.init(request: RequestSpec(url: old.base.appendingPathComponent("data.zip"), headers: ["X-Token": "1"])))
        c.settings.queues[0].keepsUpToDate = true
        c.enqueue([d])
        c.startQueue()
        try await wait { d.status == .finished && d.record.ready == nil && !c.isRunning(queue: Queue.main) }
        for other in [page, words] {
            // It knows of a newer version, and waits for its turn.
            c.settings.queues[0].maxActive = 0
            d.record.request.url = newer.base.appendingPathComponent("data.zip")
            c.startQueue()
            try await wait { d.status == .queued }
            d.record.request.url = other.base.appendingPathComponent("data.zip")
            c.settings.queues[0].maxActive = 1
            try await wait { !c.isRunning(queue: Queue.main) && d.record.ready == nil && !d.isRunning }
            XCTAssertEqual(d.status, .failed)
            XCTAssertEqual(try Data(contentsOf: d.record.file), archive); XCTAssertEqual(thrownAway, [])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: d.record.folder.path), ["data.zip"])
            XCTAssertEqual(d.record.request.headers, ["X-Token": "1"], "there is no other way to try it again")
            // Try again, with the server as it should be.
            d.record.request.url = old.base.appendingPathComponent("data.zip")
            c.enqueue([d])
            c.startQueue()
            try await wait { d.status == .finished && d.record.ready == nil && !c.isRunning(queue: Queue.main) }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: d.record.folder.path), ["data.zip"]); XCTAssertEqual(thrownAway, [])
        }
        // Much less than before may be all right. But if it isn't, the old one is in the Trash.
        d.record.request.url = small.base.appendingPathComponent("data.zip")
        c.startQueue()
        try await wait { !c.isRunning(queue: Queue.main) && d.record.ready == nil && d.status == .finished }
        XCTAssertEqual(try Data(contentsOf: d.record.file).count, 900)
        XCTAssertEqual(thrownAway, ["data.zip"])
    }

    /// Whoever downloads many links at once wouldn't see before they need the files that all of them are the same page.
    func testAWebPageIsNotTheFile() async throws {
        let page = PageServer.Reply(body: Data("<!doctype html><html><body>Please sign in".utf8)), words = PageServer.Reply(body: Data("No such file".utf8)), archive = Data("PK\u{3}\u{4}".utf8) + Data(repeating: 1, count: 9000)
        let site = try PageServer(["/part1.zip": page, "/big.7z.002": page, "/long.dmg": .init(body: Data("<title>Please sign in</title>".utf8) + Data(repeating: 65, count: 20_000)), "/gone.rar": words, "/nothing.pdf": .init(body: Data()), "/get?id=8": page, "/moved.mkv": .init(body: Data(), headers: ["Location": "/login"], status: 302), "/login": page,
                                   "/odd.7z": .init(body: archive), "/list.txt": words, "/notes.md": words, "/table": .init(body: Data("<html><table>".utf8), headers: ["Content-Disposition": "attachment; filename=\"table.xls\""]), "/story.html": page, "/get.php?id=7": page, "/wiki/Node.js": page])
        let good = try PageServer(["/part1.zip": .init(type: "application/zip", body: archive), "/moved.mkv": .init(type: "video/x-matroska", body: archive)])
        func url(_ path: String, at server: PageServer) -> URL { URL(string: path, relativeTo: server.base)!.absoluteURL }
        func offer(_ path: String, _ name: String? = nil) -> DownloadCenter.Offer { .init(request: RequestSpec(url: url(path, at: site), cookies: [.init(name: "s", value: "v", domain: "127.0.0.1")]), name: name) }
        let c = center()
        var ended: ([String], [String])?
        c.onBatchDone = { arrived, failed, _ in ended = (arrived.map(\.record.name), failed.map(\.record.name)) }
        let bad = c.add([offer("/part1.zip"), offer("/big.7z.002"), offer("/long.dmg"), offer("/gone.rar"), offer("/nothing.pdf"), offer("/get?id=8", "part8.zip"), offer("/moved.mkv")])
        // Some servers call everything a page, and some have pages for those who want them.
        let fine = c.add([offer("/odd.7z"), offer("/list.txt"), offer("/notes.md"), offer("/table"), offer("/story.html"), offer("/get.php?id=7"), offer("/wiki/Node.js")])
        c.download(bad + fine)
        try await wait { ended != nil }
        XCTAssertEqual(ended?.0, ["odd.7z", "list.txt", "notes.md", "table.xls", "story.html", "get.html", "Node.js"])
        XCTAssertEqual(ended?.1, ["part1.zip", "big.7z.002", "long.dmg", "gone.rar", "nothing.pdf", "part8.zip", "moved.mkv"])
        for d in bad { XCTAssertFalse(FileManager.default.fileExists(atPath: d.record.file.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: d.record.part.path)); XCTAssertEqual(d.record.request.cookies.count, 1, "needed for another try"); XCTAssertEqual(d.received, 0); XCTAssertNil(d.total) }
        // Once they are signed in, they try again.
        for d in [bad[0], bad[6]] { d.record.request.url = url(d.record.request.url.path, at: good); c.begin(d) }
        try await wait { [bad[0], bad[6]].allSatisfy { $0.status == .finished && $0.record.ready == nil } }
        for (d, place) in [(bad[0], "Compressed/part1.zip"), (bad[6], "Video/moved.mkv")] { XCTAssertEqual(d.record.file.path, home.appendingPathComponent("Downloads/" + place).path); XCTAssertEqual(try Data(contentsOf: d.record.file), archive) }

        // The window of a new download says that this is a page. Whoever wants it all the same gets it, now and later.
        let wanted = c.add(offer("/part1.zip"), provisional: true)
        c.begin(wanted)
        try await wait { wanted.status == .finished }
        c.confirm(wanted, name: "page.zip", folder: wanted.record.folder, later: false)
        try await wait { wanted.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: wanted.record.file), page.body)
        c.save()
        let again = DownloadCenter(home: home.appendingPathComponent("support")), same = try XCTUnwrap(again[wanted.id])
        again.startOver(same)
        try await wait { same.status == .finished && same.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: same.record.file), page.body)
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

    /// Whether macOS knows that this process doesn't want the Mac to fall asleep.
    private var isHeldAwake: Bool {
        var list: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&list) == kIOReturnSuccess, let apps = list?.takeRetainedValue() as? [Int: [[String: Any]]] else { return false }
        return apps[Int(getpid())]?.contains { $0[kIOPMAssertionTypeKey] as? String == kIOPMAssertPreventUserIdleSystemSleep && ["Downloading", "Waiting to download"].contains($0[kIOPMAssertionNameKey] as? String) } ?? false
    }

    /// What macOS says about who wants it to stay awake.
    func testWhoeverIsNotAPersonDoesNotKeepTheMacAwake() {
        func isWanted(_ process: String, _ name: String, _ type: String = "PreventUserIdleSystemSleep", level: Int = 255, but me: Int = 1) -> Bool { Wakefulness.isWanted(by: [647: [["Process Name": process, "AssertName": name, "AssertType": type, "AssertLevel": level, "AssertPID": 647]]], but: me) }
        XCTAssertFalse(isWanted("bluetoothd", "com.apple.BTStack"), "it says so for as long as a mouse is connected")
        XCTAssertFalse(isWanted("powerd", "Powerd - Prevent sleep while display is on"))
        XCTAssertTrue(isWanted("coreaudiod", "com.apple.audio.BuiltInSpeakerDevice.context.preventuseridlesleep"), "music")
        XCTAssertTrue(isWanted("zoom.us", "zoom meeting", "NoDisplaySleepAssertion"))
        XCTAssertTrue(isWanted("caffeinate", "caffeinate command-line tool"))
        XCTAssertFalse(isWanted("caffeinate", "caffeinate command-line tool", level: 0), "it has let go of it")
        XCTAssertFalse(isWanted("Downpour", "Downloading", but: 647))
        XCTAssertTrue(Wakefulness.isWanted(by: [647: [["Process Name": "bluetoothd", "AssertType": "PreventUserIdleSystemSleep"]], 88: [["Process Name": "IINA", "AssertType": "PreventUserIdleDisplaySleep"]]], but: 1), "one of several is enough")
    }

    func testTheMacStaysAwakeUntilEverythingIsDone() async throws {
        let server = try MiniServer(size: 5_000_000)
        server.speed = 20_000
        let c = center()
        var power = PowerSource(isPluggedIn: true, charge: 80)
        c.power = { power }
        XCTAssertFalse(isHeldAwake)
        let d = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(d)
        XCTAssertEqual(c.wakefulness, .untilDone)
        try await wait(5, "the Mac to be kept awake") { isHeldAwake }

        // On and off while it is running.
        c.settings.staysAwake = false
        XCTAssertEqual(c.wakefulness, .asUsual)
        try await wait(5, "the Mac to be let go") { !isHeldAwake }
        c.settings.staysAwake = true
        c.settings.staysAwakeClosed = true
        XCTAssertEqual(c.wakefulness, .evenClosed)
        try await wait(5) { isHeldAwake }

        // Unplugged, the lid does what it always does. The last bit of the battery is for the user.
        power.isPluggedIn = false
        try await wait(5) { c.wakefulness == .untilDone }
        power.charge = 10
        try await wait(5) { c.wakefulness == .asUsual }
        try await wait(5) { !isHeldAwake }
        XCTAssertTrue(d.isRunning, "that is no reason to stop downloading")
        power.isPluggedIn = true
        try await wait(5) { c.wakefulness == .evenClosed }
        power.isHot = true
        try await wait(5) { c.wakefulness == .untilDone }

        c.pause(d)
        try await wait(5) { c.wakefulness == .asUsual && !isHeldAwake }
        c.begin(d)
        try await wait(5) { isHeldAwake }
        server.speed = 0
        try await wait { d.status == .finished }
        try await wait(5) { c.wakefulness == .asUsual && !isHeldAwake }
    }

    func testTheMacStaysAwakeBetweenTriesAndForASchedule() async throws {
        let server = try MiniServer(size: 200_000)
        let c = center()
        var power = PowerSource(isPluggedIn: false, charge: 80), ends = 0
        c.power = { power }
        c.onNothingLeft = { ends += 1 }
        c.retryDelay = 3
        // Nothing listens there.
        let d = c.add(.init(request: RequestSpec(url: URL(string: "http://127.0.0.1:9/file.zip")!)))
        c.enqueue([d])
        c.startQueue()
        try await wait(30, "the first try to fail") { d.record.tries == 1 }
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(d.status, .queued)
        XCTAssertEqual(c.wakefulness, .untilDone, "it is about to try again")
        d.record.request.url = server.url
        try await wait(30) { ends == 1 }
        try await wait(5) { c.wakefulness == .asUsual }

        // Something is waiting for a queue that starts in an hour. There is no point in sleeping before that.
        let later = c.add(.init(request: RequestSpec(url: server.url)))
        let soon = Calendar.current.dateComponents([.hour, .minute], from: Date().addingTimeInterval(3600))
        c.settings.queues[0].schedule.stop = nil
        c.settings.queues[0].schedule.start = soon.hour! * 60 + soon.minute!
        c.settings.queues[0].schedule.isOn = true
        c.enqueue([later])
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(c.wakefulness, .asUsual, "not on battery")
        power.isPluggedIn = true
        try await wait(5) { c.wakefulness == .untilDone }
        let now = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(now)
        try await wait { now.status == .finished }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(ends, 1, "there is still something to do")
        c.remove([later], deleteFiles: false)
        try await wait(5) { ends == 2 }
        try await wait(5) { c.wakefulness == .asUsual }
    }

    /// macOS begins to fall asleep in the very second in which nobody objects any more, and then a queue at night never starts.
    func testNoMomentWithoutAnybodyAwake() async throws {
        let server = try MiniServer(size: 400_000)
        server.speed = 20_000
        let c = center()
        c.power = { PowerSource(isPluggedIn: true, charge: 80) }
        // It is four seconds before a full minute, and that is when the queue starts.
        let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.up) * 60), shift = start.timeIntervalSinceNow - 4
        c.clock = { Date().addingTimeInterval(shift) }
        let time = Calendar.current.dateComponents([.hour, .minute], from: start)
        c.settings.queues[0].schedule.start = time.hour! * 60 + time.minute!
        // At the same time, the last run is over. This one counts.
        c.settings.queues[0].schedule.stop = c.settings.queues[0].schedule.start
        c.settings.queues[0].schedule.isOn = true
        c.settings.queues[0].after = .shutDown
        var goodbye: WhenDone?
        // As the app does it.
        c.onAllDone = { goodbye = $0; c.isLeaving = true }
        let d = c.add(.init(request: RequestSpec(url: server.url)))
        c.enqueue([d])
        try await wait(5) { c.wakefulness == .untilDone && isHeldAwake }
        let end = Date().addingTimeInterval(40)
        while goodbye == nil, Date() < end {
            XCTAssertTrue(isHeldAwake && c.wakefulness == .untilDone, "\(d.status), \(start.timeIntervalSince(c.clock())) s before the start")
            try await Task.sleep(for: .milliseconds(3))
        }
        XCTAssertEqual(goodbye, .shutDown)
        XCTAssertEqual(d.status, .finished)
        for _ in 0..<100 { XCTAssertTrue(isHeldAwake); try await Task.sleep(for: .milliseconds(5)) }
        // Even if it could have fallen asleep before.
        c.settings.staysAwake = false
        XCTAssertEqual(c.wakefulness, .untilDone)
        c.isLeaving = false
        XCTAssertEqual(c.wakefulness, .asUsual)
        try await wait(5) { !isHeldAwake }
    }

    func testTheEndIsOnlyTheEnd() async throws {
        let server = try MiniServer(size: 1_000_000), quick = try MiniServer(size: 100_000)
        server.speed = 40_000
        let c = center()
        var ends = 0, goodbyes: [WhenDone] = []
        c.onNothingLeft = { ends += 1 }
        c.onAllDone = { goodbyes.append($0) }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(ends, 0, "nothing has been downloaded")

        // One of two is ready. Then the user stops the other one, which isn't the end of it.
        let long = c.add(.init(request: RequestSpec(url: server.url))), short = c.add(.init(request: RequestSpec(url: quick.url)))
        c.begin(long)
        c.begin(short)
        try await wait { short.status == .finished }
        try await Task.sleep(for: .milliseconds(600))
        c.pause(long)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(ends, 0)
        server.speed = 0
        c.begin(long)
        try await wait { long.status == .finished }
        try await wait(5) { ends == 1 }

        // What the user has asked for comes first. If something new has begun in the meantime, it waits for that.
        let last = c.add(.init(request: RequestSpec(url: quick.url)))
        c.setAfter(.shutDown, for: last)
        c.begin(last)
        try await wait { goodbyes == [.shutDown] }
        server.speed = 200_000
        let another = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(another)
        c.postpone(.shutDown)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(goodbyes, [.shutDown])
        server.speed = 0
        try await wait { goodbyes == [.shutDown, .shutDown] }
        XCTAssertEqual(another.status, .finished)
        XCTAssertEqual(ends, 1)

        // One that nobody has agreed to doesn't count. One that can't be had does: there is nothing left to do.
        let asked = c.add(.init(request: RequestSpec(url: quick.url)), provisional: true)
        c.begin(asked)
        try await wait { asked.status == .finished }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(ends, 1)

        // The last one is done while the user is being asked about another, and says no.
        server.speed = 40_000
        let question = c.add(.init(request: RequestSpec(url: server.url)), provisional: true), final = c.add(.init(request: RequestSpec(url: quick.url)))
        c.begin(question)
        c.begin(final)
        try await wait { final.status == .finished }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(ends, 1)
        c.remove([question], deleteFiles: false)
        try await wait(5) { ends == 2 }

        // The queue is stopped while the only one left is waiting for another try.
        c.retryDelay = 30
        let good = c.add(.init(request: RequestSpec(url: quick.url))), bad = c.add(.init(request: RequestSpec(url: URL(string: "http://127.0.0.1:9/file.zip")!)))
        c.enqueue([good, bad])
        c.startQueue()
        try await wait(30) { good.status == .finished && bad.record.tries == 1 }
        c.stopQueue()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(ends, 2)
        quick.status = 404
        let gone = c.add(.init(request: RequestSpec(url: quick.url)))
        c.begin(gone)
        try await wait { gone.status == .failed }
        try await wait(5) { ends == 3 }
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
        c.setReplaces(first.record.file, for: second)
        c.confirm(second, name: "file.zip", folder: first.record.folder, later: false)
        try await wait { second.status == .finished && second.record.replaces == nil }
        XCTAssertEqual(second.record.name, "file.zip")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: first.record.folder.path), ["file.zip"])
        XCTAssertEqual(thrownAway, ["file.zip"])

        let elsewhere = home.appendingPathComponent("Moved")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        c.move(second, to: elsewhere)
        try await wait { FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("file.zip").path) && second.record.folder == elsewhere }
    }

    /// Names are used again, and then the older of two downloads leads to the file of the newer one.
    func testOnlyTheirOwnFilesGoToTheTrash() async throws {
        let server = try MiniServer(size: 50_000), other = try MiniServer(size: 70_000), c = center(), fm = FileManager.default, elsewhere = home.appendingPathComponent("Elsewhere")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        func get(_ s: MiniServer, replacing old: Download? = nil) async throws -> Download {
            let d = c.add(.init(request: RequestSpec(url: s.url)), provisional: true)
            c.setReplaces(old?.record.file, for: d)
            c.confirm(d, name: "file.zip", folder: d.record.folder, later: false)
            try await wait { d.status == .finished && d.record.ready == nil }
            XCTAssertEqual(d.record.name, "file.zip")
            return d
        }
        func isThere(_ d: Download) -> Bool { fm.fileExists(atPath: d.record.file.path) }
        // The first one was put elsewhere by hand. The second is of the same size.
        let first = try await get(server)
        try fm.moveItem(at: first.record.file, to: elsewhere.appendingPathComponent("first.zip"))
        let second = try await get(server), left = throwAway([first], c)
        XCTAssertTrue(isThere(second)); XCTAssertEqual(c.downloads.map(\.id), [second.id])
        XCTAssertTrue(left.map(\.download.id) == [first.id] && left[0].why == nil, "\(left)")
        // The next one takes its place. Somebody has gone on working with that.
        let third = try await get(other, replacing: second)
        XCTAssertEqual(thrownAway, ["file.zip"])
        try Data("mine".utf8).write(to: third.record.file)
        c.remove([second], deleteFiles: true)
        XCTAssertTrue(isThere(third))
        XCTAssertEqual(throwAway([third], c).map(\.download.id), [third.id], "nobody has said that there is more in it now")
        XCTAssertEqual(try String(contentsOf: third.record.file, encoding: .utf8), "mine"); XCTAssertTrue(c.downloads.isEmpty)
        try fm.removeItem(at: third.record.file)
        XCTAssertEqual(thrownAway, ["file.zip"])

        // Both at once: then there is nothing to keep it for.
        let fourth = try await get(server), fifth = try await get(other, replacing: fourth)
        XCTAssertTrue(throwAway([fourth, fifth], c).isEmpty); XCTAssertTrue(!isThere(fifth) && c.downloads.isEmpty)
        XCTAssertEqual(thrownAway.count, 3)
        // One that is being brought up to date still has its old version there.
        let sixth = try await get(server)
        try fm.removeItem(at: sixth.record.file)
        let seventh = try await get(other)
        (seventh.record.replaces, seventh.record.status) = (seventh.record.file, .queued)
        c.remove([sixth], deleteFiles: true)
        XCTAssertTrue(isThere(seventh))
        seventh.record.status = .finished
        // “Move to…” goes by the same rule, and then it is where it has been put.
        c.move(seventh, to: elsewhere)
        try await wait { seventh.record.folder == elsewhere && self.isSettled(c) }
        XCTAssertTrue(throwAway([seventh], c).isEmpty); XCTAssertFalse(isThere(seventh))
        // Nobody has noted down what it was like: version 1.0 didn't, and the date of a folder says nothing.
        for savesNothing in [true, false] {
            let d = try await get(server)
            if savesNothing { d.record.savedAs = nil } else {
                try fm.removeItem(at: d.record.file)
                try fm.createDirectory(at: d.record.file, withIntermediateDirectories: true)
            }
            XCTAssertTrue(throwAway([d], c).isEmpty); XCTAssertFalse(isThere(d))
        }
    }
    private func isSettled(_ c: DownloadCenter) -> Bool { !c.isBusy }
    /// Removes them with their files, and says which files are still there.
    private func throwAway(_ list: [Download], _ c: DownloadCenter) -> [(download: Download, why: String?)] { var still: [(download: Download, why: String?)] = []; c.remove(list, deleteFiles: true) { still = $0 }; return still }

    /// Network drives have no Trash, and some folders are locked.
    func testWhatCannotBeThrownAwayStaysInTheList() async throws {
        let server = try MiniServer(size: 50_000), c = center(), fm = FileManager.default
        let list = ["a.zip", "b.zip", "gone.zip", "far.zip"].map { c.add(.init(request: RequestSpec(url: server.url), name: $0)) }, unfinished = c.add(.init(request: RequestSpec(url: server.url)))
        c.download(list)
        try await wait { list.allSatisfy { $0.status == .finished && $0.record.ready == nil } }
        c.trash = { throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "“\($0.lastPathComponent)” can’t be moved."]) }
        try fm.removeItem(at: list[2].record.file)
        try fm.removeItem(at: list[3].record.file)
        list[3].record.folder = URL(fileURLWithPath: "/Volumes/\(UUID().uuidString)/Films") // on a disk that isn't connected
        let left = throwAway(list + [unfinished], c)
        XCTAssertEqual(left.map(\.download.record.name), ["a.zip", "b.zip", "far.zip"]); XCTAssertEqual(left.prefix(2).map(\.why), ["“a.zip” can’t be moved.", "“b.zip” can’t be moved."]); XCTAssertNotNil(left.last?.why)
        XCTAssertEqual(c.downloads.map(\.record.name), ["a.zip", "b.zip", "far.zip"]); XCTAssertTrue(list.prefix(2).allSatisfy { fm.fileExists(atPath: $0.record.file.path) })
        c.remove(c.downloads, deleteFiles: false); XCTAssertTrue(c.downloads.isEmpty)
    }

    /// Nobody would notice that a file isn't on the stick that they are about to unplug.
    func testWhatCannotBeMovedIsTold() async throws {
        let server = try MiniServer(size: 50_000), c = center(), fm = FileManager.default, locked = home.appendingPathComponent("Locked"), elsewhere = home.appendingPathComponent("Elsewhere")
        try fm.createDirectory(at: locked, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555]); try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let list = ["a.zip", "b.zip", "c.zip"].map { c.add(.init(request: RequestSpec(url: server.url), name: $0)) }, folder = list[0].record.folder
        c.download(list)
        try await wait { list.allSatisfy { $0.status == .finished && $0.record.ready == nil } }
        var told: [[String]] = [], failures = 0
        c.onUnmoved = { told.append($0.map(\.download.record.name)); XCTAssertEqual($0.contains { $0.why == nil }, told.count == 2) }
        c.onFailed = { _, _ in failures += 1 }
        list.forEach { c.move($0, to: locked) }
        try await wait(10) { !told.isEmpty }
        XCTAssertEqual(told.map(Set.init), [["a.zip", "b.zip", "c.zip"]], "one message for all of them")
        XCTAssertTrue(list.allSatisfy { $0.status == .finished && $0.record.error == nil && $0.record.folder == folder && fm.fileExists(atPath: $0.record.file.path) } && failures == 0)
        // Another download has the place of this one.
        try fm.removeItem(at: list[0].record.file)
        let newer = c.add(.init(request: RequestSpec(url: server.url), name: "a.zip"))
        c.begin(newer)
        try await wait { newer.status == .finished && newer.record.ready == nil }
        for d in list { c.move(d, to: elsewhere) }
        try await wait(10) { told.count == 2 && !c.isBusy }
        XCTAssertEqual(told.last, ["a.zip"]); XCTAssertTrue(fm.fileExists(atPath: newer.record.file.path)); XCTAssertEqual(list[0].record.folder, folder)
        XCTAssertEqual(try Set(fm.contentsOfDirectory(atPath: elsewhere.path)), ["b.zip", "c.zip"])
        // On a disk that isn't connected, it is still there, as far as anybody knows.
        newer.record.folder = URL(fileURLWithPath: "/Volumes/\(UUID().uuidString)/Films")
        c.move(newer, to: elsewhere)
        try await wait(10) { told.count == 3 }
    }

    /// Taking something to another disk can take minutes, and until then there is only one of it.
    func testRemovedOnTheWayToItsFolder() async throws {
        let c = center(), fm = FileManager.default, gate = DispatchSemaphore(value: 0), bin = bin, streams = home.appendingPathComponent("support/Streams"), folder = home.appendingPathComponent("Downloads")
        var told = 0
        c.onFinished = { _ in told += 1 }
        // What is in its place goes to the Trash first, and that takes as long as this test wants.
        c.trash = { file in gate.wait(); try FileManager.default.moveItem(at: file, to: bin.appendingPathComponent(UUID().uuidString + "-" + file.lastPathComponent)) }
        func send() throws -> Download {
            let d = c.add(.init(request: RequestSpec(url: URL(string: "https://site.example/")!), name: "Site", source: .zip(entries: []))), all = d.record.part.appendingPathComponent("Site")
            try fm.createDirectory(at: all, withIntermediateDirectories: true); try fm.createDirectory(at: d.record.file, withIntermediateDirectories: true)
            for n in 1...3 { try Data(count: n).write(to: all.appendingPathComponent("\(n).html")) }
            (d.record.ready, d.record.replaces, d.record.status) = (all, d.record.file, .failed)
            c.begin(d)
            XCTAssertTrue(d.status == .finished && c.isBusy)
            return d
        }
        func inside(_ folder: URL) -> Set<String> { Set((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []) }
        func arrives(_ signals: Int = 1) async throws { for _ in 0..<signals { gate.signal() }; try await wait(15) { !c.isBusy } }
        let files: Set = ["1.html", "2.html", "3.html"]
        // It clears up when it begins to work, and that is once this test lets it.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }

        c.remove([try send()], deleteFiles: false)
        try await arrives()
        XCTAssertEqual(inside(folder.appendingPathComponent("Site")), files); XCTAssertTrue(c.downloads.isEmpty && inside(streams).isEmpty); XCTAssertEqual(told, 0)
        // With its files. They can be fetched back.
        XCTAssertTrue(throwAway([try send()], c).isEmpty)
        try await arrives(2)
        XCTAssertEqual(inside(folder), []); XCTAssertTrue(c.downloads.isEmpty && inside(streams).isEmpty)
        XCTAssertTrue(try fm.contentsOfDirectory(at: bin, includingPropertiesForKeys: nil).contains { inside($0) == files })

        // It can't be put there after all, and is in no other place.
        let d = try send()
        c.remove([d], deleteFiles: false)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        try await arrives()
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertTrue(c.downloads.map(\.id) == [d.id] && d.status == .failed, "\(c.downloads.map(\.status))")
        c.begin(d)
        try await arrives()
        XCTAssertEqual(inside(folder.appendingPathComponent("Site")), files); XCTAssertEqual(told, 1)
        c.remove([d], deleteFiles: false)
        // Nobody wants this one.
        let before = thrownAway.count
        c.remove([try send()], deleteFiles: true)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        try await arrives(2)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertTrue(c.downloads.isEmpty && inside(streams).isEmpty); XCTAssertEqual(thrownAway.count, before + 1)
    }

    func testReplacingOnlyWhatWasAgreed() async throws {
        // The address suggests "get", but the server has another name in mind, which the user has a file with.
        let site = try PageServer(["/get": .init(type: "application/pdf", body: Data(repeating: 1, count: 9000), headers: ["Content-Disposition": "attachment; filename=\"taxes.pdf\""])])
        let c = center(), folder = URL(fileURLWithPath: c.settings.folder)
        c.settings.sortByCategory = false
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["get", "taxes.pdf"] { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        let d = c.add(.init(request: RequestSpec(url: site.base.appendingPathComponent("get"))), provisional: true)
        c.setReplaces(folder.appendingPathComponent("get"), for: d)
        c.begin(d)
        try await wait { d.status == .finished }
        c.confirm(d, name: d.record.name, folder: folder, later: false)
        try await wait { d.record.ready == nil }
        XCTAssertEqual(d.record.name, "taxes (1).pdf")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("taxes.pdf"), encoding: .utf8), "taxes.pdf")
        XCTAssertEqual(thrownAway, [])
    }

    func testAFileThatCannotBeMovedYetIsKept() async throws {
        let server = try MiniServer(size: 400_000)
        let c = center(), blocked = home.appendingPathComponent("Blocked")
        try Data().write(to: blocked) // a file where the folder should be
        let d = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        c.begin(d)
        try await wait { d.status == .finished }
        d.record.folder = blocked
        c.confirm(d, name: "file.zip", folder: blocked, later: false)
        try await wait { d.status == .failed }
        guard case .cannotWrite = d.record.error else { return XCTFail("\(String(describing: d.record.error))") }
        server.status = 500 // fetching it again must not be necessary

        // It even survives a restart.
        c.save()
        try FileManager.default.removeItem(at: blocked)
        let again = DownloadCenter(home: home.appendingPathComponent("support"))
        let e = try XCTUnwrap(again[d.id]), folder = e.record.part.deletingLastPathComponent(), archive = home.appendingPathComponent("Archive")
        // Nor because somebody has renamed the folder that it is in.
        try FileManager.default.moveItem(at: folder, to: archive)
        again.begin(e)
        try await wait(10) { e.status == .failed }
        XCTAssertEqual(e.record.error?.needsRestart, true, "\(String(describing: e.record.error))")
        try FileManager.default.moveItem(at: archive, to: folder)
        again.begin(e)
        try await wait { e.status == .finished && e.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: blocked.appendingPathComponent("file.zip")), server.body)
    }

    /// Its disk is gone for good, or macOS doesn't let Downpour into the folder any more. Then it has to be able to go on in another one.
    func testAFolderThatIsLostForGood() async throws {
        let server = try MiniServer(size: 2_000_000), c = center(), other = home.appendingPathComponent("Other")
        var folders = 0
        defer { for n in 0...folders { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.appendingPathComponent("Locked \(n)").path) } }
        func lock(_ isLocked: Bool, _ d: Download) throws {
            if FileManager.default.fileExists(atPath: d.record.part.path) { try FileManager.default.setAttributes([.posixPermissions: isLocked ? 0o444 : 0o644], ofItemAtPath: d.record.part.path) }
            try FileManager.default.setAttributes([.posixPermissions: isLocked ? 0o555 : 0o755], ofItemAtPath: d.record.part.deletingLastPathComponent().path)
        }
        /// One that can't go on where it is, with something there or nothing.
        func stuck(_ hasSome: Bool) async throws -> Download {
            folders += 1
            let folder = home.appendingPathComponent("Locked \(folders)"), d = c.add(.init(request: RequestSpec(url: server.url), folder: folder))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if hasSome {
                server.speed = 200_000
                c.begin(d)
                try await wait(60, "some of it") { d.received > 300_000 }
                c.pause(d)
                try await wait(60, "the pause") { d.live.phase == .stopped }
                server.speed = 0
            }
            try lock(true, d)
            c.begin(d)
            try await wait(60, "the failure") { d.status == .failed }
            guard case .cannotWrite = d.record.error else { XCTFail("\(String(describing: d.record.error))"); return d }
            XCTAssertEqual(d.record.received > 0, hasSome)
            return d
        }
        func arrives(_ d: Download, _ what: String) async throws {
            try await wait(60, what) { d.status == .failed || d.status == .finished && d.record.ready == nil }
            XCTAssertNil(d.record.error, what)
            XCTAssertEqual(d.record.folder.path, other.path, what)
            XCTAssertEqual(try? Data(contentsOf: d.record.file), server.body, what)
        }
        // “Move to…”, and “Try again”. Or “Resume” for one that waits since before its disk was gone.
        let new = try await stuck(false), waiting = c.add(.init(request: RequestSpec(url: server.url), folder: URL(fileURLWithPath: "/Volumes/\(UUID())/Films")))
        for d in [new, waiting] { c.move(d, to: other); c.begin(d) }
        try await arrives(new, "moved with nothing there"); try await arrives(waiting, "moved before it began")
        // What can't go on begins again anyway. So it does that in the new folder, and leaves nothing in the old one.
        let whole = c.add(.init(request: RequestSpec(url: server.url), folder: home.appendingPathComponent("Old")))
        server.sendsAll = true; server.speed = 200_000
        c.begin(whole)
        try await wait(60, "some of it") { whole.received > 100_000 }
        c.pause(whole)
        try await wait(60, "the pause") { whole.live.phase == .stopped }
        server.sendsAll = false; server.speed = 0
        c.move(whole, to: other); c.begin(whole)
        try await arrives(whole, "one that can't go on")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("Old").path), [])
        // “Choose another folder…” in its window.
        for hasSome in [false, true] {
            let d = try await stuck(hasSome)
            c.begin(d, in: other)
            try await arrives(d, "another folder, \(hasSome)")
        }
        // Nothing is thrown away without a word. The disk may come back, and what is there goes on.
        let back = try await stuck(true), had = back.record.received
        c.move(back, to: other)
        XCTAssertEqual(back.record.received, had)
        try lock(false, back)
        c.begin(back)
        try await wait(60, "it to go on") { back.live.phase == .downloading || back.status != .running }
        XCTAssertGreaterThanOrEqual(back.received, had / 2, "began again")
        try await arrives(back, "moved, and the folder is back")
        // But whoever starts over wants to have it where it is meant to be, and so does whoever chooses that folder once more.
        for startsOver in [true, false] {
            let d = try await stuck(true)
            c.move(d, to: other)
            if startsOver { c.startOver(d) } else { c.begin(d, in: other) }
            try await arrives(d, "moved, and starting over: \(startsOver)")
        }
    }

    /// All of it is here, but it couldn't be put where it was meant to be. Another folder will do, and nothing has to be fetched again.
    func testAnotherFolderForWhatIsComplete() async throws {
        let server = try MiniServer(size: 400_000), c = center(), blocked = home.appendingPathComponent("Blocked"), other = home.appendingPathComponent("Other")
        try Data().write(to: blocked)
        let d = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        c.begin(d)
        try await wait { d.status == .finished }
        c.confirm(d, name: "file.zip", folder: blocked, later: false)
        try await wait { d.status == .failed }
        XCTAssertNotNil(d.record.ready)
        server.status = 500
        c.begin(d, in: other)
        try await wait { d.status == .failed || d.status == .finished && d.record.ready == nil }
        XCTAssertNil(d.record.error)
        XCTAssertEqual(try? Data(contentsOf: other.appendingPathComponent("file.zip")), server.body)
    }

    /// As on a disk that isn't there. The unfinished file has to go along, or it would fail there again.
    func testAnotherFolderIfNothingCanBeSavedInTheFirst() async throws {
        let server = try MiniServer(size: 400_000), c = center(), locked = home.appendingPathComponent("Locked"), other = home.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        let d = c.add(.init(request: RequestSpec(url: server.url), folder: locked.appendingPathComponent("Inside")), provisional: true)
        c.begin(d)
        try await wait { d.status == .failed }
        guard case .cannotWrite = d.record.error else { return XCTFail("\(String(describing: d.record.error))") }
        c.confirm(d, name: "file.zip", folder: other, later: false)
        try await wait { d.status == .finished && d.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("file.zip")), server.body)
    }

    /// The browser has given up its own copy, and the link may work only once. So nothing is thrown away because somebody takes a while to choose a folder on another disk.
    func testAnotherDiskIsChosenLate() async throws {
        let server = try MiniServer(size: 6_000_000), fragile = try MiniServer(size: 6_000_000), c = center(), other = URL(fileURLWithPath: "/dev"), elsewhere = home.appendingPathComponent("Elsewhere") // nothing is written on the other disk
        (server.speed, fragile.speed, fragile.sendsAll) = (100_000, 60_000, true)
        c.settings.connections = 4
        func ask(_ s: MiniServer, until isSoFar: @escaping (Download) -> Bool) async throws -> Download { let d = c.add(.init(request: RequestSpec(url: s.url)), provisional: true); c.begin(d); try await wait { isSoFar(d) }; return d }
        let late = try await ask(server) { $0.received > 1_000_000 }, part = late.record.part
        c.confirm(late, name: "late.zip", folder: other, later: true)
        try await wait { late.status == .queued && late.live.phase == .stopped }
        XCTAssertTrue(late.record.part == part && late.record.folder == other && FileManager.default.fileExists(atPath: part.path)); XCTAssertGreaterThan(late.received, 1_000_000)
        // This one would begin again wherever it is.
        let whole = try await ask(fragile) { $0.resumable == false && $0.received > 0 }, job = whole.job
        c.confirm(whole, name: "whole.zip", folder: other, later: false)
        XCTAssertTrue(whole.isRunning && whole.job === job && whole.record.folder == other)
        c.remove([whole], deleteFiles: false)
        // Of this one, there is hardly anything, and a copy of all of it would take longer.
        c.settings.connections = 1
        let early = try await ask(server) { $0.received > 0 }
        XCTAssertLessThan(early.received, 600_000)
        c.confirm(early, name: "early.zip", folder: other, later: true)
        try await wait { early.status == .queued && early.live.phase == .stopped }
        XCTAssertEqual(early.record.part.path, "/dev/early.zip.downpour"); XCTAssertEqual(early.received, 0)

        // Nor is it much of a very large one, and there may only be room for that over there.
        for (received, stays) in [(Int64(600_000_000), false), (7_000_000_000, true)] {
            let large = c.add(.init(request: RequestSpec(url: server.url)), provisional: true), part = large.record.part
            (large.record.received, large.record.total) = (received, 60_000_000_000)
            c.confirm(large, name: "large.zip", folder: other, later: true)
            try await wait { large.status == .queued }
            XCTAssertEqual(large.record.part.path, stays ? part.path : "/dev/large.zip.downpour"); XCTAssertEqual(large.received, stays ? received : 0)
            c.remove([large], deleteFiles: false)
        }

        c.move(late, to: elsewhere)
        server.speed = 0
        c.startNow(late)
        try await wait { late.status == .finished && late.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: elsewhere.appendingPathComponent("late.zip")), server.body)
    }

    func testNamesThatDifferOnlyInCase() async throws {
        let site = try PageServer(["/a/Readme.txt": .init(type: "text/plain", body: Data(repeating: 65, count: 70_000)), "/b/README.txt": .init(type: "text/plain", body: Data(repeating: 66, count: 90_000))])
        let c = center()
        let a = c.add(.init(request: RequestSpec(url: site.base.appendingPathComponent("a/Readme.txt")))), b = c.add(.init(request: RequestSpec(url: site.base.appendingPathComponent("b/README.txt"))))
        XCTAssertNotEqual(a.record.part.path.lowercased(), b.record.part.path.lowercased())
        c.enqueue([a, b])
        c.startQueue()
        try await wait { a.record.ready == nil && a.status == .finished && b.record.ready == nil && b.status == .finished }
        XCTAssertEqual(try Data(contentsOf: a.record.file).count, 70_000)
        XCTAssertEqual(try Data(contentsOf: b.record.file).count, 90_000)
    }

    func testStoppingAndStartingInQuickSuccession() async throws {
        let server = try MiniServer(size: 5_000_000)
        server.speed = 200_000
        let c = center()
        let d = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(d)
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(60))
            c.pause(d); c.begin(d)
            XCTAssertTrue(d.isRunning)
        }
        c.pause(d); c.begin(d); c.pause(d)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(d.status, .paused, "the last wish counts")
        server.speed = 0
        c.begin(d)
        try await wait { d.status == .finished && d.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: d.record.file), server.body)
    }

    func testLastWordsWhileSomethingIsStopping() async throws {
        let server = try MiniServer(size: 5_000_000)
        server.speed = 60_000
        let c = center(), folder = URL(fileURLWithPath: c.settings.folder).appendingPathComponent("Compressed")
        let d = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(d)
        try await wait { d.received > 100_000 }
        c.pause(d); c.begin(d); c.pauseAll()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(d.isRunning, "“Pause all” means all")

        c.begin(d)
        try await wait { d.live.phase == .downloading }
        c.startOver(d)
        c.remove([d], deleteFiles: false)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(c.downloads.isEmpty)
        XCTAssertFalse(d.isRunning, "still downloading, where nobody can see it")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testAddingThousands() async throws {
        let c = center(), began = Date()
        let list = c.add((0..<4000).map { .init(request: RequestSpec(url: URL(string: "https://example.com/\($0)/file-\($0 % 2000).zip")!)) })
        XCTAssertLessThan(Date().timeIntervalSince(began), 6)
        XCTAssertEqual(Set(list.map(\.record.part.path)).count, 4000)
        XCTAssertEqual(c.downloads.count, 4000)
    }

    /// A gallery can have thousands of pictures that are all called the same.
    func testAddingTheSameNameManyTimes() async throws {
        // What this thread has worked, and not how long it took: others use the Mac too.
        func work(_ address: (Int) -> String) -> (time: UInt64, parts: Set<String>) {
            let c = center(), offers = (0..<1000).map { DownloadCenter.Offer(request: RequestSpec(url: URL(string: address($0))!)) }
            let began = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), list = c.add(offers)
            return (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - began, Set(list.map { $0.record.part.path.lowercased() }))
        }
        let different = work { "https://example.com/\($0).jpg" }, same = work { "https://example.com/\($0)/original.jpg" }
        XCTAssertLessThan(same.time, 10 * different.time)
        XCTAssertEqual(different.parts.count, 1000); XCTAssertEqual(same.parts.count, 1000)
    }

    func testManyAtOnceGetTheSamePlacesAsOneByOne() async throws {
        let c = center(), names = ["a.jpg", "a.jpg (2)", "A.JPG", "a.jpg", "b.tar.gz", "a.jpg", "a.jpg (2)", "b.tar.gz", "A.JPG"]
        for atOnce in [false, true] {
            let folder = home.appendingPathComponent(atOnce ? "At once" : "One by one")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("a.jpg (3).downpour"))
            let offers = names.enumerated().map { DownloadCenter.Offer(request: RequestSpec(url: URL(string: "https://example.com/\($0.offset)")!), name: $0.element, folder: folder) }
            let list = atOnce ? c.add(offers) : offers.map { c.add($0) }
            XCTAssertEqual(list.map(\.record.part.lastPathComponent), ["a.jpg", "a.jpg (2)", "A.JPG (1)", "a.jpg (4)", "b.tar.gz", "a.jpg (5)", "a.jpg (2) (1)", "b.tar.gz (1)", "A.JPG (6)"].map { $0 + ".downpour" })
            XCTAssertEqual(Set(list.map { $0.record.part.deletingLastPathComponent().path }), [folder.path])
        }
    }

    func testASecondCopyKeepsItsHandsOff() async throws {
        let server = try MiniServer(size: 3_000_000)
        server.speed = 60_000
        let c = center(), d = c.add(.init(request: RequestSpec(url: server.url)))
        c.begin(d)
        try await wait { d.received > 200_000 }
        c.save()
        let second = DownloadCenter(home: home.appendingPathComponent("support"), startsWorking: false)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(second.downloads.count, 1)
        XCTAssertNil(second.downloads[0].job)
        let quit = expectation(description: "quit")
        second.shutDown { quit.fulfill() }
        await fulfillment(of: [quit], timeout: 3)
        let list = try String(contentsOf: home.appendingPathComponent("support/downloads.json"), encoding: .utf8)
        XCTAssertTrue(list.contains("\"status\":\"running\""), "the next start would no longer continue it")
        c.pause(d)
    }

    func testAQueueThatCannotSaveAnything() async throws {
        let server = try MiniServer(size: 1000)
        let c = center(), blocked = home.appendingPathComponent("Blocked")
        try Data().write(to: blocked)
        var done = 0, failures = 0
        c.onQueueDone = { _ in done += 1 }
        c.onFailed = { _, _ in failures += 1 }
        let list = (0..<300).map { _ in c.add(.init(request: RequestSpec(url: server.url), folder: blocked)) }
        c.enqueue(list)
        let began = Date()
        c.startQueue()
        try await wait { done > 0 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(failures, 300)
        XCTAssertEqual(done, 1)
        XCTAssertLessThan(Date().timeIntervalSince(began), 8)
    }

    func testAnEmptyQueueShutsNothingDown() async throws {
        let c = center()
        c.settings.queues[0].after = .shutDown
        var goodbye: WhenDone?, done = false
        c.onAllDone = { goodbye = $0 }
        c.onQueueDone = { _ in done = true }
        c.startQueue()
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(done)
        XCTAssertNil(goodbye)
    }

    func testALoginForWhoeverIsReallyAsking() async throws {
        // 127.0.0.1 sends us on to localhost, which wants a password.
        let vault = try PageServer(["/a.zip": .init(type: "application/zip", body: Data(repeating: 3, count: 5000))], login: "bob:secret")
        let there = vault.base.absoluteString.replacingOccurrences(of: "127.0.0.1", with: "localhost")
        let front = try PageServer(["/go": .init(body: Data(), headers: ["Location": there + "/a.zip"], status: 302)])
        let c = center()
        c.credentials = { $0.host == "127.0.0.1" ? ("alice", "for the first one only") : nil }
        let d = c.add(.init(request: RequestSpec(url: front.base.appendingPathComponent("go"))))
        c.begin(d)
        try await wait { d.status == .failed }
        XCTAssertEqual(d.record.error, .authRequired(there))
        XCTAssertTrue(vault.logins.isEmpty, "sent a password to the wrong server: \(vault.logins)")

        c.signIn(d, user: "bob", password: "secret", at: Site(URL(string: there)))
        try await wait { d.status == .finished && d.record.ready == nil }
        XCTAssertFalse(front.logins.contains { $0.contains("bob") }, "and that one is none of the first server's business")

        // Even a saved login isn't used on an address that only a redirect has led to. Whoever sent us there
        // could have picked one that does something.
        c.credentials = { $0.host == "localhost" ? ("bob", "secret") : nil }
        let known = vault.logins.count, again = c.add(.init(request: RequestSpec(url: front.base.appendingPathComponent("go"))))
        c.begin(again)
        try await wait { again.status == .failed }
        XCTAssertEqual(vault.logins.count, known)
        // For the server in the link itself, it is.
        let direct = c.add(.init(request: RequestSpec(url: URL(string: there + "/a.zip")!)))
        c.begin(direct)
        try await wait { direct.status == .finished }
    }

    func testTwoServersThatBothWantALogin() async throws {
        let vault = try PageServer(["/a.zip": .init(type: "application/zip", body: Data(repeating: 3, count: 5000))], login: "bob:secret")
        let there = vault.base.absoluteString.replacingOccurrences(of: "127.0.0.1", with: "localhost")
        let front = try PageServer(["/go": .init(body: Data(), headers: ["Location": there + "/a.zip"], status: 302)], login: "alice:first")
        let c = center(), d = c.add(.init(request: RequestSpec(url: front.base.appendingPathComponent("go"))))
        c.begin(d)
        try await wait { d.status == .failed }
        XCTAssertEqual(d.record.error, .authRequired(front.base.absoluteString))
        c.signIn(d, user: "alice", password: "first", at: Site(front.base))
        try await wait { d.status == .failed }
        XCTAssertEqual(d.record.error, .authRequired(there))
        c.signIn(d, user: "bob", password: "secret", at: Site(URL(string: there)))
        try await wait { d.status == .finished }
        XCTAssertTrue(front.logins.allSatisfy { $0 == "alice:first" } && vault.logins.allSatisfy { $0 == "bob:secret" })
        XCTAssertLessThan(front.requests.count + vault.requests.count, 30)
    }

    func testANewLinkOnAnotherServerGetsNoTokens() async throws {
        let c = center(), old = URL(string: "https://alice:pw@old.example/f.zip")!
        let d = c.add(.init(request: RequestSpec(url: old, headers: ["X-Auth-Token": "t", "Accept-Language": "de"]), page: URL(string: "https://old.example/page?id=3")))
        c.updateLink(d, to: URL(string: "http://127.0.0.1:9/f.zip")!)
        XCTAssertEqual(d.record.request.headers, ["Accept-Language": "de"])
        XCTAssertNil(d.record.request.login)
        XCTAssertNil(d.record.request.referrer)
        c.pause(d)
        try await wait { d.live.phase == .stopped || d.status == .failed || d.status == .paused }
        c.updateLink(d, to: URL(string: "http://carol:new@127.0.0.1:10/f.zip")!)
        try await wait { d.record.request.login?.user == "carol" }
        XCTAssertEqual(d.record.request.url.absoluteString, "http://127.0.0.1:10/f.zip")
        c.pause(d)
    }

    func testPasswordsAreNotWrittenDown() async throws {
        let c = center()
        let d = c.add(.init(request: RequestSpec(url: URL(string: "ftp://bob:se%20cret@127.0.0.1:9/a.zip")!)))
        XCTAssertEqual(d.record.request.url.absoluteString, "ftp://127.0.0.1:9/a.zip")
        XCTAssertEqual(d.record.request.login?.user, "bob")
        XCTAssertEqual(d.record.request.login?.password, "se cret")
        c.save()
        let text = try String(contentsOf: home.appendingPathComponent("support/downloads.json"), encoding: .utf8)
        XCTAssertFalse(text.contains("cret"), text)

        // After a restart it comes from the keychain again.
        let again = DownloadCenter(home: home.appendingPathComponent("support"))
        again.credentials = { $0 == Site(URL(string: "ftp://127.0.0.1:9")) ? ("bob", "se cret") : nil }
        again.begin(again[d.id]!)
        XCTAssertEqual(again[d.id]!.record.request.login?.password, "se cret")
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
          "status":"paused","received":12,"added":0,"activeSeconds":1,"limit":0,"part":"file:///tmp/x/a.zip.downpour","inQueue":true,"version":{"etag":"1","size":12},"sparkles":true}]
        """
        try old.write(to: support.appendingPathComponent("downloads.json"), atomically: true, encoding: .utf8)
        try #"{"connections":8,"folder":"/tmp/x","maxActive":2,"schedule":{"isOn":true},"queues":[{"id":"other","name":"Other","schedule":{"isOn":true,"stop":null}}]}"#
            .write(to: support.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        let c = DownloadCenter(home: support)
        XCTAssertEqual(c.downloads.map(\.record.name), ["a.zip"])
        XCTAssertEqual(c.downloads[0].record.queue, Queue.main)
        XCTAssertEqual(c.downloads[0].record.version, FileVersion(etag: "1", size: 12), "nothing could be kept up to date any more")
        XCTAssertEqual(c.settings.connections, 8)
        XCTAssertEqual(c.settings.queues.map(\.id), ["main", "other"], "the main queue always exists")
        XCTAssertNil(c.settings.queues[1].schedule.stop)
        XCTAssertEqual(c.settings.queues[0].schedule.stop, 7 * 60)
    }

    /// A file that doesn't fit goes to another disk, or to the same one as soon as there is room.
    func testAFileThatDoesNotFit() async throws {
        let disk = try SmallDisk()
        defer { disk.giveBack() }
        let server = try MiniServer(size: 8_000_000), c = center(), full = disk.url.appendingPathComponent("New folder"), elsewhere = home.appendingPathComponent("Elsewhere")
        try disk.leave(3_000_000)
        func fails(_ isProvisional: Bool) async throws -> Download {
            let d = c.add(.init(request: RequestSpec(url: server.url), folder: full), provisional: isProvisional)
            XCTAssertNil(d.lacksRoom)
            c.begin(d)
            try await wait { d.status == .failed }
            XCTAssertEqual(d.lacksRoom, 8_000_000)
            XCTAssertEqual(d.total, 8_000_000, "nobody else knows how large it is")
            return d
        }
        func arrives(_ d: Download, _ name: String, in folder: URL) async throws {
            try await wait { d.status == .finished && d.record.ready == nil }
            XCTAssertEqual(d.record.file.path, folder.appendingPathComponent(name).path)
            XCTAssertEqual(try Data(contentsOf: d.record.file), server.body)
        }
        let room = try XCTUnwrap(DownloadCenter.room(in: full.appendingPathComponent("not/there/yet"))), plenty = try XCTUnwrap(DownloadCenter.room(in: elsewhere))
        XCTAssertTrue((1..<8_000_000).contains(room.now), "\(room)")
        XCTAssertTrue(plenty.now > 8_000_000 && plenty.most >= plenty.now, "\(plenty)")

        let asked = try await fails(true)
        c.confirm(asked, name: "asked.zip", folder: elsewhere, later: false)
        try await arrives(asked, "asked.zip", in: elsewhere)
        // In the window of a download that nobody has been asked about.
        let failed = try await fails(false)
        c.begin(failed, in: elsewhere)
        try await arrives(failed, "file.zip", in: elsewhere)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: full.path), [], "something was left on the full disk")
        // Somebody has emptied the Trash.
        let patient = try await fails(true)
        disk.makeRoom()
        c.confirm(patient, name: "patient.zip", folder: full, later: false)
        try await arrives(patient, "patient.zip", in: full)
        try FileManager.default.removeItem(at: full)
    }

    /// macOS keeps what is new in memory for a while. If somebody pulls out the disk right after that, it still has to be all there.
    func testWhatHasArrivedIsReallyOnTheDisk() throws {
        let disk = try SmallDisk(), fm = FileManager.default, copy = home.appendingPathComponent("copy.dmg"), place = home.appendingPathComponent("copy")
        defer { disk.giveBack() }
        @discardableResult func run(_ tool: String, _ arguments: String...) throws -> Data {
            let p = Process(), out = Pipe()
            (p.executableURL, p.arguments, p.standardOutput, p.standardError) = (URL(fileURLWithPath: tool), arguments, out, FileHandle.nullDevice)
            try p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return data
        }
        // The file that this disk is in has only got what the disk was really given.
        let images = (try PropertyListSerialization.propertyList(from: run("/usr/bin/hdiutil", "info", "-plist"), format: nil) as? [String: Any])?["images"] as? [[String: Any]] ?? []
        var image: String?
        for i in images { for part in i["system-entities"] as? [[String: Any]] ?? [] {
            if let mounted = part["mount-point"] as? String, URL(fileURLWithPath: mounted).resolvingSymlinksInPath() == disk.url.resolvingSymlinksInPath() { image = i["image-path"] as? String }
        } }
        guard let image else { throw XCTSkip("a real disk") }

        let work = home.appendingPathComponent("work"), film = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) }), page = Data("<html>".utf8) + film.prefix(4000)
        try fm.createDirectory(at: work.appendingPathComponent("Site"), withIntermediateDirectories: true)
        try film.write(to: work.appendingPathComponent("film.mp4")); try film.write(to: disk.url.appendingPathComponent("plain.bin.downpour"))
        for i in 0..<300 { try page.write(to: work.appendingPathComponent("Site/\(i).html")) }
        defer { for n in ["Film.mp4", "Site", "plain.bin", "plain.bin.downpour"] { try? fm.removeItem(at: disk.url.appendingPathComponent(n)) } }
        let start = Date()
        func move(_ file: URL, _ name: String) throws { try DownloadCenter.moveSafely(file, to: disk.url.appendingPathComponent(name), id: UUID()) { Provenance.mark($0, source: URL(string: "https://site.example/")!, page: nil) } }
        try move(work.appendingPathComponent("film.mp4"), "Film.mp4")
        try move(work.appendingPathComponent("Site"), "Site")
        try move(disk.url.appendingPathComponent("plain.bin.downpour"), "plain.bin")
        let took = Date().timeIntervalSince(start)
        try run("/bin/cp", "-c", image, copy.path)
        print("LOOK moving took \(took) s")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: work.path), [], "it was here as well for as long as that took, and isn’t now")

        try fm.createDirectory(at: place, withIntermediateDirectories: false)
        try run("/usr/bin/hdiutil", "attach", "-quiet", copy.path, "-nobrowse", "-shadow", home.appendingPathComponent("shadow").path, "-mountpoint", place.path)
        defer { _ = try? run("/usr/bin/hdiutil", "detach", "-quiet", "-force", place.path) }
        XCTAssertEqual(try? Data(contentsOf: place.appendingPathComponent("Film.mp4")), film); XCTAssertEqual(try? Data(contentsOf: place.appendingPathComponent("plain.bin")), film)
        XCTAssertEqual((0..<300).filter { (try? Data(contentsOf: place.appendingPathComponent("Site/\($0).html"))) == page }.count, 300)
        for n in ["Film.mp4", "plain.bin", "Site", "Site/7.html"] { XCTAssertTrue(Self.isMarked(place.appendingPathComponent(n)), n) }
    }

    func testAnotherDiskAndAFullOne() async throws {
        let disk = try SmallDisk()
        defer { disk.giveBack() }
        let volume = disk.url, path = volume.path, server = try MiniServer(size: 4_000_000), huge = try MiniServer(size: 80_000_000)
        server.speed = 400_000
        let c = center()
        let d = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        c.begin(d)
        try await wait { d.received > 100_000 }
        c.confirm(d, name: "moved.zip", folder: volume, later: false)
        try await wait { FileManager.default.fileExists(atPath: volume.appendingPathComponent("moved.zip").path) }
        XCTAssertEqual(try Data(contentsOf: volume.appendingPathComponent("moved.zip")), server.body)

        // Most of it was here before the user chose the other disk. Then it goes on where it is, and is copied in the end.
        let late = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        c.begin(late)
        try await wait { late.received > 1_000_000 }
        let had = late.received
        c.confirm(late, name: "late.zip", folder: volume, later: false)
        XCTAssertGreaterThanOrEqual(late.received, had)
        try await wait { late.status == .finished && late.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: volume.appendingPathComponent("late.zip")), server.body)
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.record.part.path))

        // It was complete before the user chose the other disk.
        server.speed = 0
        let quick = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        c.begin(quick)
        try await wait { quick.status == .finished }
        c.confirm(quick, name: "quick.zip", folder: volume, later: false)
        try await wait { quick.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: volume.appendingPathComponent("quick.zip")), server.body)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: path).contains { $0.hasSuffix(".moving") })
        // Two at the same moment, with long names that only differ at the end.
        let title = "Introduction to Quantum Mechanics for Complete Beginners, Lecture ", other = try MiniServer(size: 6_000_000)
        let pair = [(server, "01.mp4"), (other, "02.mp4")].map { s, n in c.add(.init(request: RequestSpec(url: s.url), name: title + n), provisional: true) }
        pair.forEach(c.begin)
        try await wait { pair.allSatisfy { $0.status == .finished } }
        for (d, n) in zip(pair, ["01.mp4", "02.mp4"]) { c.confirm(d, name: title + n, folder: volume, later: false) }
        try await wait { pair.allSatisfy { $0.record.ready == nil } }
        XCTAssertEqual(try Data(contentsOf: pair[0].record.file).count, server.body.count)
        XCTAssertEqual(try Data(contentsOf: pair[1].record.file).count, other.body.count)
        for d in pair { try FileManager.default.removeItem(at: d.record.file) }
        for n in ["moved.zip", "late.zip", "quick.zip"] { try FileManager.default.removeItem(at: volume.appendingPathComponent(n)) }

        c.settings.sortByCategory = false
        c.settings.folder = path
        let big = c.add(.init(request: RequestSpec(url: huge.url)))
        c.begin(big)
        try await wait { big.status == .failed }
        XCTAssertEqual(big.record.error, .diskFull(needed: 80_000_000))
    }
}

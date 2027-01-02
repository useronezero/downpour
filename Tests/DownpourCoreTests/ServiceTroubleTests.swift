import Network
import XCTest
@testable import DownpourCore

/// A web server that does what a test says, and remembers what it was asked.
final class FlexServer: @unchecked Sendable {
    struct Question { var path: String; var headers: [String: String]; var from: Int; var to: Int?; var number: Int; var isHead = false }
    /// - Parameter saysSize: if it doesn't, all of it has come when the server hangs up.
    struct Reply { var status = 206; var headers: [String: String] = [:]; var body = Data(); var speed = 0; var type = "application/octet-stream"; var saysSize = true }
    private let listener: NWListener, queue = DispatchQueue(label: "flex"), lock = NSLock()
    private var _log: [Question] = [], _active = 0, _peak = 0
    private let answer: (Question) -> Reply
    var log: [Question] { lock.withLock { _log } }
    var peak: Int { get { lock.withLock { _peak } } set { lock.withLock { _peak = newValue } } }
    var active: Int { lock.withLock { _active } }
    func url(_ path: String = "/f.bin") -> URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)\(path)")! }

    init(_ answer: @escaping (Question) -> Reply) throws {
        self.answer = answer
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in c.start(queue: self!.queue); self?.read(c, Data()) }
        listener.start(queue: queue)
        ready.wait()
    }
    deinit { listener.cancel() }
    /// All of a file, in the parts that are asked for.
    static func file(_ body: Data, _ q: Question, speed: Int = 0) -> Reply {
        let a = min(q.from, body.count), b = min(q.to.map { $0 + 1 } ?? body.count, body.count)
        return Reply(status: 206, headers: ["Content-Range": "bytes \(a)-\(b - 1)/\(body.count)", "ETag": "\"1\""], body: body.subdata(in: a..<b), speed: speed)
    }
    private func read(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, end, _ in
            guard let self, let data else { return c.cancel() }
            let all = soFar + data
            guard let stop = all.range(of: Data("\r\n\r\n".utf8)) else { return end ? c.cancel() : self.read(c, all) }
            let lines = String(decoding: all[..<stop.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let headers = Dictionary(lines.dropFirst().compactMap { l in l.firstIndex(of: ":").map { (l[..<$0].lowercased(), l[l.index(after: $0)...].trimmingCharacters(in: .whitespaces)) } }) { a, _ in a }
            var q = Question(path: lines[0].components(separatedBy: " ")[1], headers: headers, from: 0, to: nil, number: 0, isHead: lines[0].hasPrefix("HEAD"))
            if let r = headers["range"]?.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false) { q.from = Int(r[0])!; q.to = Int(r[1]) }
            self.lock.withLock { q.number = self._log.count; self._log.append(q); self._active += 1; self._peak = max(self._peak, self._active) }
            let r = self.answer(q)
            let head = "HTTP/1.1 \(r.status) X\r\nContent-Type: \(r.type)\r\n\(r.saysSize ? "Content-Length: \(r.body.count)" : "Connection: close")\r\n" + r.headers.map { "\($0): \($1)\r\n" }.joined() + "\r\n"
            c.send(content: Data(head.utf8), completion: .contentProcessed { _ in self.send(c, r, 0) })
        }
    }
    private func send(_ c: NWConnection, _ r: Reply, _ from: Int) {
        guard from < r.body.count else { lock.withLock { _active -= 1 }; return r.saysSize ? read(c, Data()) : c.send(content: nil, contentContext: .finalMessage, completion: .idempotent) }
        let n = min(r.body.count - from, r.speed > 0 ? max(1024, r.speed / 50) : 1 << 20)
        c.send(content: r.body.subdata(in: from..<from + n), completion: .contentProcessed { [weak self] e in
            guard let self else { return c.cancel() }
            guard e == nil else { self.lock.withLock { self._active -= 1 }; return c.cancel() }
            if r.speed > 0 { self.queue.asyncAfter(deadline: .now() + 0.02) { self.send(c, r, from + n) } } else { self.send(c, r, from + n) }
        })
    }
}

/// Says what a test wants in JSON. Nil for "there is no such thing".
final class JSONServer: @unchecked Sendable {
    private let listener: NWListener, queue = DispatchQueue(label: "json"), answer: (String, [String: String]) -> Any?, lock = NSLock()
    private var _asked: [String] = []
    var asked: [String] { lock.withLock { _asked } }
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }
    init(_ answer: @escaping (String, [String: String]) -> Any?) throws {
        self.answer = answer
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in c.start(queue: self!.queue); self?.read(c, Data()) }
        listener.start(queue: queue)
        ready.wait()
    }
    deinit { listener.cancel() }
    private func read(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, end, _ in
            guard let self, let data else { return c.cancel() }
            let all = soFar + data
            guard let gap = all.range(of: Data("\r\n\r\n".utf8)) else { return end ? c.cancel() : self.read(c, all) }
            let head = String(decoding: all[..<gap.lowerBound], as: UTF8.self), body = all[gap.upperBound...]
            let length = head.range(of: #"(?i)content-length: *\d+"#, options: .regularExpression).flatMap { Int(head[$0].split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            guard body.count >= length else { return self.read(c, all) }
            let path = head.split(separator: " ")[1].split(separator: "?")[0]
            let form = URLComponents(string: "?" + String(decoding: body, as: UTF8.self))?.queryItems?.reduce(into: [String: String]()) { $0[$1.name] = $1.value } ?? [:]
            self.lock.withLock { self._asked.append(String(path)) }
            let said = self.answer(String(path), form), text = said.map { try! JSONSerialization.data(withJSONObject: $0) } ?? Data("{\"error\":\"hoster_unsupported\",\"error_code\":16}".utf8)
            c.send(content: Data("HTTP/1.1 \(said == nil ? 503 : 200) X\r\nContent-Type: application/json\r\nContent-Length: \(text.count)\r\n\r\n".utf8) + text, completion: .contentProcessed { _ in self.read(c, Data()) })
        }
    }
}

/// A link service that does as it is told.
private final class Played: LinkService, @unchecked Sendable {
    let id: ServiceID
    private let lock = NSLock()
    private var _calls: [String] = []
    var toHosts: ((Int) throws -> Void) = { _ in }
    var toLink: ((Int) throws -> ServiceAnswer) = { _ in throw ServiceProblem(.unsupported) }
    var toTorrent: ((Int) throws -> ServiceAnswer) = { _ in throw ServiceProblem(.gone) }
    var toAddress: ((RemoteFile, Int) throws -> DirectAddress) = { _, _ in throw ServiceProblem(.gone) }
    var known = [ServiceHost(name: "hoster", domains: ["hoster.test"], patterns: ["hoster\\.test/file/[a-zA-Z0-9]+"])]
    init(_ id: ServiceID) { self.id = id }
    var calls: [String] { lock.withLock { _calls } }
    private func note(_ s: String) -> Int { lock.withLock { let kind = s.split(separator: " ")[0]; _calls.append(s); return _calls.filter { $0.hasPrefix(kind) }.count - 1 } }
    func account() async throws -> ServiceAccount { ServiceAccount(name: "kim", isPremium: true, until: nil) }
    func hosts() async throws -> [ServiceHost] { try toHosts(note("hosts")); return known }
    func open(_ link: URL, password: String?) async throws -> ServiceAnswer { try toLink(note("open \(link.absoluteString) \(password ?? "-")")) }
    func look(atLink ticket: String) async throws -> ServiceAnswer { try toLink(note("open again \(ticket)")) }
    func add(_ torrent: TorrentSource) async throws -> String { if case .file(let d, _) = torrent { _ = note("add file \(d.count)") } else { _ = note("add magnet") }; return "t1" }
    func look(atTorrent ticket: String) async throws -> ServiceAnswer { try toTorrent(note("look \(ticket)")) }
    func remove(_ ticket: String) async throws { _ = note("remove \(ticket)") }
    func choose(_ files: [String], of ticket: String) async throws { _ = note("choose \(files.joined(separator: ","))") }
    func address(of file: RemoteFile) async throws -> DirectAddress { try toAddress(file, note("address \(file.id)")) }
}

@MainActor
final class ServiceTroubleTests: XCTestCase {
    private var home: URL!
    private var service: Played!
    /// TorBox, which is asked after the first one. And how long all pauses are.
    private var other: Played?, tempo = 1.0
    private let link = URL(string: "https://www.hoster.test/file/abc123")!, magnet = URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain")!

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("trouble-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        service = Played(.realDebrid)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }
    private var support: URL { home.appendingPathComponent("support") }
    private func center(_ change: (inout Settings) -> Void = { _ in }) async throws -> DownloadCenter {
        let service = service!, other = other, desk = ServiceDesk(home: support) { id, _, _ in id == .torBox ? other ?? service : service }
        desk.tempo = tempo
        let c = DownloadCenter(home: support, desk: desk)
        c.settings.folder = home.appendingPathComponent("Downloads").path
        c.settings.sortByCategory = false
        change(&c.settings)
        c.settings.services = [ServiceChoice(.realDebrid, isOn: true)] + (other == nil ? [] : [ServiceChoice(.torBox, isOn: true)])
        c.serviceKey = { _ in "key" }
        try await until { c.desk.services(for: self.link).count == c.desk.inUse.count }
        return c
    }
    /// One of the real ones, at a server that says what a test wants.
    private func center(_ id: ServiceID, at api: JSONServer) -> DownloadCenter {
        let desk = ServiceDesk(home: support) { _ in api.url }
        desk.tempo = 0.05
        let c = DownloadCenter(home: support, desk: desk)
        c.settings.folder = home.appendingPathComponent("Downloads").path
        c.settings.sortByCategory = false
        c.settings.services = [ServiceChoice(id, isOn: true)]
        c.serviceKey = { _ in "key" }
        return c
    }
    /// A torrent that a service has been busy with for a while.
    /// - Parameter files: those that the user wants.
    private func torrent(_ note: String, files: [String]? = nil, in c: DownloadCenter) throws -> Download {
        let d = c.add(.init(request: RequestSpec(url: magnet)))
        if case .service(var order) = d.record.source { order.files = files; d.record.source = .service(order: order) }
        try FileManager.default.createDirectory(at: d.record.part, withIntermediateDirectories: true)
        try Data(note.utf8).write(to: d.record.part.appendingPathComponent("service.json"))
        return d
    }
    private func inside(_ d: Download) -> [String] { ((try? FileManager.default.subpathsOfDirectory(atPath: d.record.file.path)) ?? []).filter { ($0 as NSString).pathExtension != "" }.sorted() }
    private func until(_ seconds: Double = 40, _ test: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !test() { if Date() > end { XCTFail("timed out", file: file, line: line); throw CancellationError() }; try await Task.sleep(for: .milliseconds(20)) }
    }
    private func isOver(_ d: Download) -> Bool { d.status == .failed || d.status == .finished && d.record.ready == nil }
    private static func noise(_ size: Int, _ seed: UInt64) -> Data { var g = Generator(seed: seed); return Data((0..<(size + 7) / 8).flatMap { _ in withUnsafeBytes(of: g.next()) { Array($0) } }.prefix(size)) }
    private func file(_ name: String) -> URL { home.appendingPathComponent("Downloads/" + name) }
    private var list: String { (try? String(contentsOf: support.appendingPathComponent("downloads.json"), encoding: .utf8)) ?? "" }

    // MARK: Services

    func testATorrentFileCanBeStartedOver() async throws {
        let body = Self.noise(200_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, c = try await center()
        service.toTorrent = { _ in .ready(ticket: "t1", [RemoteFile(id: "1", path: "One.bin", size: 200_000, ticket: "t1")]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let d = c.add(.init(request: RequestSpec(url: URL(string: "https://tracker.test/one.torrent")!), torrent: Data("d4:infod4:name3:Oneee".utf8))); c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished)
        c.startOver(d) // "Download again"
        try await until { self.isOver(d) && d.record.received > 0 || d.status == .failed }
        XCTAssertEqual(d.status, .finished, "download again: \(String(describing: d.record.error))")
    }

    func testATorrentFileThatIsUnderWayCanBeStartedOver() async throws {
        let body = Self.noise(3_000_000, 1), server = try FlexServer { FlexServer.file(body, $0, speed: 200_000) }, c = try await center()
        service.toTorrent = { _ in .ready(ticket: "t1", [RemoteFile(id: "1", path: "One.bin", size: 3_000_000, ticket: "t1")]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let d = c.add(.init(request: RequestSpec(url: URL(string: "https://tracker.test/one.torrent")!), torrent: Data("d4:infod4:name3:Oneee".utf8))); c.begin(d)
        try await until { d.live.received > 300_000 }
        c.startOver(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "start over: \(String(describing: d.record.error))")
    }

    func testTwoFilesWithTheSameName() async throws {
        let bodies = [Self.noise(1_500_000, 1), Self.noise(1_500_000, 2), Self.noise(1_500_000, 3)], server = try FlexServer { q in FlexServer.file(bodies[Int(q.path.dropFirst())!], q, speed: 400_000) }, c = try await center()
        // Two seasons, each with a file that is called the same. The service gives only the names and not the folders, as Real-Debrid does when it has packed something.
        service.toLink = { _ in .ready(ticket: "", (0..<3).map { RemoteFile(id: "\($0)", path: $0 < 2 ? "English.srt" : "Rain.mkv", size: 1_500_000) }) }
        service.toAddress = { f, _ in DirectAddress(url: server.url("/" + f.id), connections: 4) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))")
        for _ in 0..<4 where d.status == .failed { c.begin(d); try await until { self.isOver(d) } } // as a user would
        let there = (try? FileManager.default.contentsOfDirectory(atPath: d.record.file.path).sorted()) ?? []
        XCTAssertEqual(there, ["English (2).srt", "English.srt", "Rain.mkv"])
        for (name, n) in [("English.srt", 0), ("English (2).srt", 1), ("Rain.mkv", 2)] { XCTAssertTrue((try? Data(contentsOf: d.record.file.appendingPathComponent(name))) == bodies[n], "\(name) has something else in it") }
    }

    func testALoginInALinkIsNobodysBusiness() async throws {
        let body = Self.noise(100_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, c = try await center()
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 100_000)]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let d = c.add(.init(request: RequestSpec(url: URL(string: "https://kim:geheim@www.hoster.test/file/abc123")!)))
        c.save()
        XCTAssertFalse(list.contains("geheim"), "the password is in downloads.json: \(list)")
        c.begin(d); try await until { self.isOver(d) }
        XCTAssertFalse(service.calls.contains { $0.contains("geheim") }, "the service has got the password: \(service.calls)")
    }

    func testThePageDoesNotReachTheServiceOnTheOrdinaryWay() async throws {
        let body = Self.noise(6_000_000, 1), started = Date()
        // Hands out the file for a while, and then no more.
        let server = try FlexServer { q in Date().timeIntervalSince(started) > 2.5 ? .init(status: 403) : FlexServer.file(body, q, speed: 100_000) }, c = try await center()
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "abc123", size: 6_000_000)]) } // called like the end of the link
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let d = c.add(.init(request: RequestSpec(url: link, referrer: "http://forum.example/thread/42", userAgent: "The user's browser", headers: ["Accept-Language": "de"], cookies: [BrowserCookie(name: "a", value: "b", domain: "hoster.test")]))); c.begin(d)
        try await until { d.live.received > 500_000 }
        try await Task.sleep(for: .seconds(2)); d.job?.reconnect()
        func told() -> [FlexServer.Question] { server.log.filter { $0.headers["referer"] != nil || $0.headers["user-agent"] == "The user's browser" || $0.headers["cookie"] != nil } }
        let end = Date().addingTimeInterval(90)
        while !isOver(d), told().isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(100)) }
        let told = told()
        XCTAssertEqual(told.count, 0, "the service's server was told: \(told.first.map { "\($0.headers)" } ?? "")")
        c.remove([d], deleteFiles: false)
    }

    func testAnAddressThatIsRefusedWith401IsAskedForAgain() async throws {
        let body = Self.noise(400_000, 1), old = try FlexServer { _ in .init(status: 401) }, new = try FlexServer { FlexServer.file(body, $0) }, c = try await center()
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 400_000)]) }
        service.toAddress = { _, n in DirectAddress(url: n == 0 ? old.url() : new.url()) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error)), asked \(service.calls)")
    }

    /// Where the service has another address, nobody asks the old one again under another name.
    func testAnAddressThatIsRefusedIsAskedOnce() async throws {
        let body = Self.noise(400_000, 1), old = try FlexServer { _ in .init(status: 403) }, new = try FlexServer { FlexServer.file(body, $0) }, c = try await center()
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 400_000)]) }
        service.toAddress = { _, n in DirectAddress(url: n == 0 ? old.url() : new.url()) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error)), asked \(service.calls)"); XCTAssertEqual(old.log.map { $0.headers["user-agent"] }, [RequestSpec.defaultUserAgent])
    }

    /// Real-Debrid can hand out an address while it is still busy with the file. Then there is nothing behind it.
    func testNothingIsNotTheFile() async throws {
        let body = Self.noise(400_000, 1), server = try FlexServer { q in q.number == 0 ? .init(status: 200) : FlexServer.file(body, q) }, c = try await center()
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 400_000)]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url(), size: 400_000) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))")
        XCTAssertEqual(try Data(contentsOf: file("A.bin")).count, 400_000)
        // One that is empty is complete.
        let nothing = try FlexServer { _ in .init(status: 200) }
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "2", path: "Empty.txt", size: nil)]) }
        service.toAddress = { _, _ in DirectAddress(url: nothing.url()) }
        let e = c.add(.init(request: RequestSpec(url: URL(string: "https://www.hoster.test/file/empty")!))); c.begin(e)
        try await until { self.isOver(e) }
        XCTAssertEqual(e.status, .finished, "\(String(describing: e.record.error))")
    }

    /// An address is good for three hours at TorBox. A large file takes longer than that, and a Mac that has been asleep comes too late as well.
    func testATorBoxAddressThatHasExpiredIsAskedForAgain() async throws {
        let body = Self.noise(4_000_000, 1), c = try await center()
        var isOver = false
        let old = try FlexServer { q in isOver ? .init(status: 400) : FlexServer.file(body, q, speed: 100_000) }, new = try FlexServer { FlexServer.file(body, $0) }
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 4_000_000)]) }
        service.toAddress = { _, n in DirectAddress(url: n == 0 ? old.url() : new.url(), connections: 4) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { d.live.received > 500_000 }
        isOver = true
        c.reconnectAll()
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error)), asked \(service.calls)")
        XCTAssertTrue((try? Data(contentsOf: file("A.bin"))) == body)
    }

    /// Two services send their lists at the same moment. After a restart, both have to be known.
    func testBothListsAreWrittenDown() async throws {
        let one = service!, two = Played(.torBox), link = link
        for n in 0..<100 {
            let folder = home.appendingPathComponent("\(n)"), desk = ServiceDesk(home: folder) { id, _, _ in id == .torBox ? two : one }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            desk.use([(.realDebrid, { "key" }), (.torBox, { "key" })], proxy: nil)
            try await until { desk.services(for: link).count == 2 }
            try await until(5) { ServiceDesk(home: folder).tablesKnown == [.realDebrid, .torBox] }
        }
    }

    /// The network wasn't there when the list was wanted. Nobody would know which links are for this service.
    func testAListThatDidNotComeIsAskedForAgain() async throws {
        let service = service!, link = link
        service.toHosts = { n in if n < 3 { throw ServiceProblem(n == 1 ? .later : .network) } }
        let desk = ServiceDesk(home: support) { _, _, _ in service }
        desk.firstPause = 0.1
        desk.use([(.realDebrid, { "key" })], proxy: nil)
        try await until(10) { !desk.services(for: link).isEmpty }
        XCTAssertEqual(service.calls, Array(repeating: "hosts", count: 4))
        // With a wrong key, it wouldn't help. Without one, nobody is asked for it again and again.
        let wrong = Played(.realDebrid)
        wrong.toHosts = { _ in throw ServiceProblem(.key) }
        var questions = 0
        for (played, key) in [(wrong, "key"), (wrong, "")] {
            let desk = ServiceDesk(home: nil) { _, _, _ in played }
            desk.firstPause = 0.1
            desk.use([(.realDebrid, { DispatchQueue.main.async { questions += 1 }; return key })], proxy: nil)
            try await Task.sleep(for: .seconds(1))
        }
        XCTAssertEqual(wrong.calls, ["hosts"])
        XCTAssertEqual(questions, 2)
    }

    func testAHostThatWorksAgainIsNoticed() async throws {
        // A list from a minute, half an hour and three days ago, when one of the hosts was out of order. Services look at that every few minutes.
        for (age, isKnown) in [(60.0, false), (1800, true), (3 * 86_400, true)] {
            let support = support.appendingPathComponent("\(Int(age))")
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let old = "{\"real-debrid\":{\"read\":\(Date().addingTimeInterval(-age).timeIntervalSinceReferenceDate),\"hosts\":[{\"name\":\"hoster\",\"domains\":[\"hoster.test\"],\"patterns\":[],\"isUp\":false}]}}"
            try Data(old.utf8).write(to: support.appendingPathComponent("file-hosts.json"))
            let service = service!, c = DownloadCenter(home: support, desk: ServiceDesk(home: support) { _, _, _ in service })
            c.settings.services = [ServiceChoice(.realDebrid, isOn: true)]
            c.serviceKey = { _ in "key" }
            try await Task.sleep(for: .seconds(1))
            let d = c.add(.init(request: RequestSpec(url: link)))
            XCTAssertEqual(d.record.source != nil, isKnown, "after \(age) seconds, and the service was asked \(service.calls.count) times")
        }
    }

    func testThePasswordOfAFileIsForgottenWhenItIsThere() async throws {
        let body = Self.noise(100_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, c = try await center()
        service.toLink = { n in if n == 0 { throw ServiceProblem(.password) }; return .ready(ticket: "password=geheim", [RemoteFile(id: "1", path: "A.bin", size: 100_000, ticket: "password=geheim")]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { d.record.error == .passwordRequired }
        c.unlock(d, password: "geheim")
        try await until { d.status == .finished && d.record.ready == nil }
        c.save()
        XCTAssertFalse(list.contains("geheim"), "the password is still in downloads.json")
    }

    /// Debrid-Link counts torrents and links separately, and Real-Debrid's fair use is about links.
    func testEnoughTorrentsForTodayLeaveLinksAlone() async throws {
        let body = Self.noise(100_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, c = try await center(), magnet = URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain")!
        service.toTorrent = { _ in throw ServiceProblem(.limit) }
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 100_000)]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        func fetch(_ url: URL) async throws -> Download { let d = c.add(.init(request: RequestSpec(url: url))); c.begin(d); try await until { self.isOver(d) }; return d }
        let torrent = try await fetch(magnet), asked = service.calls.count, another = try await fetch(magnet)
        for d in [torrent, another] { XCTAssertEqual(d.record.error, .service("Your Real-Debrid account has reached its limit for now.")) }
        XCTAssertEqual(service.calls.count, asked, "asked again in vain")
        let d = try await fetch(link)
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))")
    }

    func testProgressAfterTheSecondPause() async throws {
        let body = Self.noise(8_000_000, 1), server = try FlexServer { FlexServer.file(body, $0, speed: 100_000) }, c = try await center { $0.quota.isOn = true }
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 8_000_000)]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        var shown: [Int64] = [], truth: [Int64] = [], used: [Int64] = []
        for target in [1_500_000, 3_500_000, 5_500_000] as [Int64] {
            try await until { d.live.received > target }
            let seen = d.received
            c.pause(d); try await until { !c.downloads.isEmpty && d.live.phase == .stopped }
            try await Task.sleep(for: .milliseconds(300))
            let states = try FileManager.default.contentsOfDirectory(at: d.record.part, includingPropertiesForKeys: nil).filter { $0.pathExtension == "state" }
            truth.append(states.map(SegmentedDownload.received).reduce(0, +)); shown.append(d.received); used.append(c.dataUsed)
            XCTAssertGreaterThanOrEqual(d.received, seen, "paused, and now it shows less than before")
            c.begin(d)
        }
        XCTAssertLessThan(used.last!, truth.last! + 500_000, "counted more for the data limit than has arrived")
        c.remove([d], deleteFiles: false)
    }

    func testNoMoreConnectionsThanTheServiceAllows() async throws {
        let body = Self.noise(8_000_000, 1), server = try FlexServer { FlexServer.file(body, $0, speed: 100_000) }, c = try await center()
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 8_000_000)]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url(), connections: 3) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { d.live.received > 200_000 }
        c.setConnections(16, for: d); try await until { d.live.received > 900_000 }
        XCTAssertLessThanOrEqual(server.peak, 4) // one hangs up while the next one dials
        c.remove([d], deleteFiles: false)
    }

    func testATorrentIsAddedOnlyOnce() async throws {
        let body = Self.noise(200_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, c = try await center(), magnet = URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain")!
        service.toTorrent = { _ in .working(ticket: "t1", .init(stage: .fetching, share: 0.4, pause: 0.1)) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let d = c.add(.init(request: RequestSpec(url: magnet))); c.begin(d)
        try await until { d.live.fraction == 0.4 }
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
        // The Mac is started again, and the network isn't there yet when the service is first asked.
        let seen = service.calls.filter { $0.hasPrefix("look") }.count
        service.toTorrent = { n in if n == seen { throw ServiceProblem(.network) }; return .ready(ticket: "t1", [RemoteFile(id: "1", path: "One.bin", size: 200_000, ticket: "t1")]) }
        let again = try await center(), e = try XCTUnwrap(again.downloads.first)
        try await until { self.isOver(e) }
        XCTAssertEqual(e.status, .finished)
        XCTAssertEqual(service.calls.filter { $0 == "add magnet" }.count, 1, "in the user's list at the service it is there twice now: \(service.calls)")
    }

    // MARK: Names

    /// The server doesn't say how large the file is, so nobody knows whether that was all. Unless the service has said it.
    func testAServerThatDoesNotSayHowMuchThereIs() async throws {
        let body = Self.noise(200_000, 1), server = try FlexServer { q in q.isHead ? .init(status: 404) : .init(status: 200, body: body, saysSize: false) }, doubt = "The server didn’t say how large this file is, so Downpour can’t tell whether it’s complete."
        service.known = [ServiceHost(name: "hoster", domains: ["127.0.0.1"], patterns: ["127\\.0\\.0\\.1.*/file/[a-z0-9]+"]), ServiceHost(name: "other", domains: ["hoster.test"], patterns: ["hoster\\.test/file/[a-zA-Z0-9]+"])]
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let c = try await center()
        for (size, note) in [(200_000, nil), (nil, doubt), (0, "Real-Debrid can’t fetch this. It was downloaded the ordinary way. " + doubt)] as [(Int64?, String?)] {
            service.toLink = { _ in if size == 0 { throw ServiceProblem(.unsupported) }; return .ready(ticket: "", [RemoteFile(id: "1", path: "One.bin", size: size)]) }
            let d = c.add(.init(request: RequestSpec(url: size == 0 ? server.url("/file/abc123") : link))); c.begin(d)
            try await until { self.isOver(d) }
            XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))"); XCTAssertTrue((try? Data(contentsOf: d.record.file)) == body); XCTAssertEqual(d.record.note, note)
        }
    }

    /// The address of a file host says nothing about the file, and the service may need a while. Whoever types a name in the meantime doesn't lose the type by that, and it goes where such files go.
    func testANewNameKeepsTheTypeOfAFileFromAService() async throws {
        let body = Self.noise(60_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, c = try await center { $0.sortByCategory = true }, downloads = home.appendingPathComponent("Downloads")
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        func ask(_ files: [String], isReady: @escaping () -> Bool) -> Download {
            service.toLink = { _ in isReady() ? .ready(ticket: "", files.enumerated().map { RemoteFile(id: "\($0)", path: $1, size: 60_000) }) : .working(ticket: "w", .init(stage: .fetching, pause: 0.1)) }
            let d = c.add(.init(request: RequestSpec(url: link)), provisional: true); c.begin(d); return d
        }
        func place(_ d: Download) async throws -> String { try await until { self.isOver(d) }; XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))"); return String(d.record.file.path.dropFirst(downloads.path.count + 1)) }
        tempo = 0.1; c.desk.tempo = 0.1
        // Typed after the service has answered, and before that.
        let known = ask(["Rain.zip"]) { true }
        try await until { known.contents.count == 1 && known.record.name == "Rain.zip" }
        XCTAssertEqual(c.name(of: known, typed: "Lisbon with Eva"), "Lisbon with Eva.zip")
        c.confirm(known, name: "Lisbon with Eva", folder: known.record.folder, later: false)
        let first = try await place(known); XCTAssertEqual(first, "Compressed/Lisbon with Eva.zip")
        for (typed, files, expected) in [("Tax form 12.2025", ["export.tar.gz"], "Compressed/Tax form 12.2025.tar.gz"), ("notes.txt", ["Rain.zip"], "Documents/notes.txt"), ("Sounds 12.2025", ["a.mp3", "b.mp3"], "Sounds 12.2025")] {
            var isReady = false
            let d = ask(files) { isReady }
            try await until { d.live.phase == .processing("Real-Debrid is fetching it") }
            c.confirm(d, name: typed, folder: c.settings.folder(for: c.settings.category(for: typed)), later: false)
            isReady = true
            let there = try await place(d); XCTAssertEqual(there, expected)
        }
        // A torrent with a single file is no folder either, whether that file is here already or nobody has looked yet.
        service.toTorrent = { _ in .ready(ticket: "t1", [RemoteFile(id: "1", path: "Rain/Rain.zip", size: 60_000, ticket: "t1")]) }
        for (typed, isHere) in [("Marsh", false), ("Heath 12.2025", true)] {
            let d = c.add(.init(request: RequestSpec(url: magnet)), provisional: true)
            if isHere { c.begin(d); try await until { d.status == .finished } }
            c.confirm(d, name: typed, folder: c.settings.folder(for: c.settings.category(for: c.name(of: d, typed: typed))), later: false)
            let there = try await place(d); XCTAssertEqual(there, "Compressed/\(typed).zip")
        }
    }

    /// No service can fetch it, but the host lets everybody have it. Then it is the host that says what it is.
    func testTheTypeOfAFileThatComesTheOrdinaryWay() async throws {
        let body = Self.noise(60_000, 1), host = try FlexServer { q in var r = FlexServer.file(body, q); r.headers["Content-Disposition"] = "attachment; filename=\"Rain.zip\""; return r }
        service.known = [ServiceHost(name: "hoster", domains: ["127.0.0.1"], patterns: ["127\\.0\\.0\\.1.*/file/[a-z0-9]+"]), ServiceHost(name: "other", domains: ["hoster.test"], patterns: ["hoster\\.test/file/[a-zA-Z0-9]+"])]
        let c = try await center { $0.sortByCategory = true }
        for (typed, expected) in [(nil, "Rain.zip"), ("Lisbon with Eva", "Lisbon with Eva.zip")] as [(String?, String)] {
            let d = c.add(.init(request: RequestSpec(url: host.url("/file/abc123"))), provisional: true)
            XCTAssertNotNil(d.record.source, "not for a service")
            c.confirm(d, name: typed ?? d.record.name, folder: d.record.folder, later: false)
            try await until { self.isOver(d) }
            XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))"); XCTAssertEqual(d.record.file.path, home.appendingPathComponent("Downloads/Compressed/" + expected).path)
            XCTAssertEqual(d.record.note, "Real-Debrid can’t fetch this. It was downloaded the ordinary way.")
        }
    }

    // MARK: When something goes wrong on the way

    /// A service has many servers for its files. One of them doesn't answer, and the next address leads to another.
    func testAServerThatNobodyCanReach() async throws {
        let body = Self.noise(400_000, 1), server = try FlexServer { FlexServer.file(body, $0) }
        tempo = 0.1
        let c = try await center()
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 400_000)]) }
        service.toAddress = { _, n in DirectAddress(url: n == 0 ? URL(string: "http://127.0.0.1:9/f.bin")! : server.url()) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error)), asked \(service.calls)")
    }

    /// The Mac has just been started and has no network yet, or a service has a bad moment. Nobody else begins with the torrent from nothing because of that.
    func testABadMomentIsNoReasonToBeginSomewhereElse() async throws {
        let body = Self.noise(200_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, second = Played(.torBox)
        (other, tempo) = (second, 0.05)
        let c = try await center(), ready = ServiceAnswer.ready(ticket: "t1", [RemoteFile(id: "1", path: "One.bin", size: 200_000, ticket: "t1")])
        func others() -> [String] { second.calls.filter { $0 != "hosts" } }
        service.toTorrent = { _ in .working(ticket: "t1", .init(stage: .fetching, share: 0.9, pause: 0.1)) }
        second.toTorrent = { _ in .working(ticket: "t2", .init(stage: .fetching, share: 0, pause: 0.1)) }
        let d = c.add(.init(request: RequestSpec(url: magnet))); c.begin(d)
        try await until { d.live.fraction == 0.9 }
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
        let seen = service.calls.filter { $0.hasPrefix("look") }.count
        service.toTorrent = { n in if n < seen + 2 { throw ServiceProblem(n == seen ? .network : .later) }; return ready }
        // It has the files, but can't say where they are for a moment.
        service.toAddress = { _, n in if n == 0 { throw ServiceProblem(.tooMany) }; return DirectAddress(url: server.url()) }
        let again = try await center(), e = try XCTUnwrap(again.downloads.first)
        try await until { self.isOver(e) }
        XCTAssertEqual(e.status, .finished, "\(String(describing: e.record.error))")
        XCTAssertEqual(others(), [], "TorBox has begun from nothing")
        XCTAssertEqual(service.calls.filter { $0 == "add magnet" }.count, 1, "\(service.calls)")
    }

    /// After a few minutes it is more than a bad moment, and then the next one is asked as well. At once if the first won't be able to for longer than that.
    func testSomebodyElseTakesOver() async throws {
        let body = Self.noise(200_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, second = Played(.torBox), ready = ServiceAnswer.ready(ticket: "t1", [RemoteFile(id: "1", path: "One.bin", size: 200_000, ticket: "t1")])
        (other, tempo) = (second, 0.005)
        for s in [service!, second] { s.toAddress = { _, _ in DirectAddress(url: server.url()) } }
        second.toTorrent = { _ in ready }
        func looks() -> Int { service.calls.filter { $0.hasPrefix("look") }.count }
        for (problem, isAtOnce) in [(ServiceProblem(.later), false), (ServiceProblem(.limit), true), (ServiceProblem(.tooFast, pause: 3600), true)] {
            let c = try await center(), before = looks(), had = second.calls.filter { $0 == "add magnet" }.count
            service.toTorrent = { _ in throw problem }
            let d = try torrent(#"{"service":"real-debrid","ticket":"t1","files":[]}"#, in: c); c.begin(d)
            try await until { self.isOver(d) }
            XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))")
            XCTAssertEqual(second.calls.filter { $0 == "add magnet" }.count, had + 1)
            if isAtOnce { XCTAssertEqual(looks(), before + 1, "\(problem)") } else { XCTAssertGreaterThan(looks(), before + 1, "\(problem)") }
            await withCheckedContinuation { done in c.shutDown { done.resume() } }
        }
        // The next one can't do it at all. Then the first one goes on with what it has, as soon as it can.
        let c = try await center(), before = looks()
        var isRefused = false
        service.toTorrent = { n in if n < before + 6 { throw ServiceProblem(.network) }; return ready }
        second.toTorrent = { _ in isRefused = true; throw ServiceProblem(.blocked) }
        let d = try torrent(#"{"service":"real-debrid","ticket":"t1","files":[]}"#, in: c); c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))")
        XCTAssertTrue(isRefused); XCTAssertFalse(service.calls.contains("add magnet"), "it had that one already")
    }

    /// In a queue, the others don't wait for half an hour until a service can be reached again. It gets another turn later, and then it goes on.
    func testAQueueDoesNotWaitForAService() async throws {
        let body = Self.noise(200_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, second = Played(.torBox)
        (other, tempo) = (second, 0.01)
        let c = try await center { $0.queues[0].maxActive = 1 }; c.retryDelay = 0.3
        var isAway = true
        service.toLink = { _ in if isAway { throw ServiceProblem(.network) }; return .ready(ticket: "", [RemoteFile(id: "1", path: "One.bin", size: 200_000)]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let d = c.add(.init(request: RequestSpec(url: link))), then = c.add(.init(request: RequestSpec(url: server.url("/Two.bin"))))
        c.enqueue([d, then]); c.startQueue()
        try await until { self.isOver(then) }
        XCTAssertEqual(then.status, .finished); XCTAssertNotEqual(d.status, .failed, "\(String(describing: d.record.error))")
        isAway = false
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))")
        // None of its servers can be reached. Before its turn is over, the next service is asked as well.
        service.toAddress = { _, _ in DirectAddress(url: URL(string: "http://127.0.0.1:1/f.bin")!) }
        second.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "Three.bin", size: 200_000)]) }
        second.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let e = c.add(.init(request: RequestSpec(url: URL(string: "https://www.hoster.test/file/xyz789")!))); c.enqueue([e]); c.startQueue()
        try await until { self.isOver(e) }
        XCTAssertEqual(e.status, .finished, "\(String(describing: e.record.error))"); XCTAssertTrue((try? Data(contentsOf: e.record.file)) == body); XCTAssertTrue(second.calls.contains { $0.hasPrefix("address") })
    }

    /// Hours without any network say nothing about a service. When it is back, the first question can still go wrong.
    func testWithoutANetworkNobodyIsToBlame() async throws {
        let body = Self.noise(200_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, second = Played(.torBox)
        (other, tempo) = (second, 0.005); defer { Reachability.shared.become(true) }
        let c = try await center()
        var isBack = false, before = 0
        service.toTorrent = { n in if !isBack { before = n }; if !isBack || n == before + 1 { throw ServiceProblem(.network) }; return .ready(ticket: "t1", [RemoteFile(id: "1", path: "One.bin", size: 200_000, ticket: "t1")]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        second.toTorrent = { _ in .working(ticket: "t2", .init(stage: .fetching, share: 0, pause: 0.1)) }
        // What macOS says about the real network can still come in between.
        Reachability.shared.become(false)
        let d = try torrent(#"{"service":"real-debrid","ticket":"t1","files":[]}"#, in: c); c.begin(d)
        let end = Date().addingTimeInterval(2.5) // twice as long as anybody waits for a service here
        while Date() < end || d.live.phase != .offline { Reachability.shared.become(false); try await Task.sleep(for: .milliseconds(20)) }
        isBack = true
        try await until { Reachability.shared.become(true); return self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))"); XCTAssertEqual(second.calls.filter { $0 != "hosts" }, [])
    }

    /// It may take a while until the service has another address. What is here doesn't look as if it were gone.
    func testWhatHasArrivedStaysInSight() async throws {
        let body = Self.noise(4_000_000, 1)
        var isOver = false, trouble: ServiceProblem.Kind? = .later
        let old = try FlexServer { q in isOver ? .init(status: 403) : FlexServer.file(body, q, speed: 100_000) }, new = try FlexServer { FlexServer.file(body, $0) }
        tempo = 0.1
        let c = try await center()
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 4_000_000)]) }
        service.toAddress = { _, n in if n == 0 { return DirectAddress(url: old.url()) }; if let trouble { throw ServiceProblem(trouble) }; return DirectAddress(url: new.url()) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { d.live.received > 500_000 }
        isOver = true; c.reconnectAll()
        try await until { self.service.calls.filter { $0.hasPrefix("address") }.count > 1 && d.live.phase == .retrying }
        XCTAssertGreaterThan(d.live.received, 500_000)
        trouble = .tooMany
        try await until { d.live.phase == .processing("Real-Debrid is already working on as much as your account allows. Trying again soon.") }
        XCTAssertGreaterThan(d.live.received, 500_000); XCTAssertEqual(d.live.total, 4_000_000); XCTAssertFalse(d.live.isElsewhere)
        trouble = nil
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))"); XCTAssertTrue((try? Data(contentsOf: file("A.bin"))) == body)
    }

    /// Two that can't be reached when a link is new. The user wants the first one to be asked first, also after that.
    func testTheFirstServiceStaysTheFirst() async throws {
        let body = Self.noise(200_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, second = Played(.torBox)
        (other, tempo) = (second, 0.02)
        let c = try await center()
        for s in [service!, second] {
            s.toLink = { n in if n == 0 { throw ServiceProblem(.network) }; return .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 200_000)]) }
            s.toAddress = { _, _ in DirectAddress(url: server.url()) }
        }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))")
        XCTAssertEqual([service!, second].map { $0.calls.filter { $0.hasPrefix("open") }.count }, [2, 1])
    }

    /// Premiumize has put the file into the user's cloud, and there it still is after a break. To ask for the link again would mean to fetch all of it once more.
    func testWhatIsInTheCloudIsFetchedOnlyOnce() async throws {
        let body = Self.noise(6_000_000, 1)
        var speed = 50_000, isBusy = false, isThere = true, isListed = true
        let server = try FlexServer { FlexServer.file(body, $0, speed: speed) }
        let api = try JSONServer { path, _ in
            switch path {
            case "/services/list": return ["status": "success", "queue": ["hoster.test"]]
            case "/transfer/create": (isThere, isListed) = (true, true); return ["status": "success", "id": "t1", "name": "video.mkv"]
            case "/transfer/list": return ["status": "success", "transfers": isListed ? [["id": "t1", "name": "video.mkv", "status": "finished", "file_id": "i1"]] : []]
            case "/item/details":
                if isBusy { isBusy = false; return nil }
                return isThere ? ["status": "success", "id": "i1", "name": "video.mkv", "size": body.count, "link": server.url("/video.mkv").absoluteString] : ["status": "error", "message": "No such file.", "code": "not_found"]
            default: return ["status": "error", "message": "Not here.", "code": "service_unsupported"]
            }
        }
        let c = center(.premiumize, at: api)
        try await until { !c.desk.services(for: self.link).isEmpty }
        func created() -> Int { api.asked.filter { $0 == "/transfer/create" }.count }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        func rest() async throws { c.pause(d); try await until { d.live.phase == .stopped } }
        try await until { d.live.received > 300_000 }
        try await rest()
        // It doesn't answer at once, which says nothing about the file. And it is no longer in the list, because the user has cleared that up.
        (isBusy, isListed) = (true, false)
        c.begin(d)
        try await until { d.live.phase == .downloading && d.live.received > 600_000 || self.isOver(d) }
        XCTAssertEqual(created(), 1, "fetched again: \(api.asked)")
        XCTAssertFalse(isBusy, "wasn’t even asked")
        // This time, they have thrown away the file as well.
        try await rest()
        (isThere, speed) = (false, 0)
        c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))"); XCTAssertEqual(created(), 2)
        XCTAssertTrue((try? Data(contentsOf: file("video.mkv"))) == body)
    }

    /// A service lists what is in a folder without a password, and only says so when it is to hand out a file.
    func testAFolderWhoseFilesHaveAPassword() async throws {
        let body = Self.noise(100_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, c = try await center()
        service.toLink = { _ in .ready(ticket: "", ["a", "b"].map { RemoteFile(id: $0, path: "Rain/\($0).bin", size: 100_000) }) }
        var isOpen = false
        service.toAddress = { _, _ in if !isOpen { throw ServiceProblem(.password) }; return DirectAddress(url: server.url()) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.record.error, .passwordRequired, "nobody asks for it")
        isOpen = true
        c.unlock(d, password: "sesame")
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))"); XCTAssertEqual(inside(d), ["a.bin", "b.bin"])
        XCTAssertEqual(service.calls.last { $0.hasPrefix("open") }, "open \(link.absoluteString) sesame")
    }

    /// A service isn't allowed to give out one file of a torrent, or has lost it. The others have nothing to do with that.
    func testOneFileThatAServiceRefuses() async throws {
        let body = Self.noise(200_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, all = (1...6).map { RemoteFile(id: "\($0)", path: "Rain/\($0).bin", size: 200_000, ticket: "t1") }
        tempo = 0.002
        let c = try await center()
        service.toTorrent = { _ in .ready(ticket: "t1", all) }
        func looks() -> Int { service.calls.filter { $0.hasPrefix("look") }.count }
        for (refused, kind, error, note) in [(["2"], .blocked, nil, "One file is missing. Real-Debrid isn’t allowed to fetch it."), (["1", "4"], .gone, nil, "2 files are missing. Real-Debrid didn’t have them."),
                                             (all.map(\.id), .blocked, .service("Real-Debrid isn’t allowed to fetch this."), nil), (["1"], .later, .service("Real-Debrid couldn’t do it right now."), nil)] as [([String], ServiceProblem.Kind, DownloadError?, String?)] {
            service.toAddress = { f, _ in if refused.contains(f.id) { throw ServiceProblem(kind) }; return DirectAddress(url: server.url("/" + f.id)) }
            let d = c.add(.init(request: RequestSpec(url: magnet))), before = looks(); c.begin(d)
            try await until { self.isOver(d) }
            XCTAssertEqual(d.status, error == nil ? .finished : .failed, "\(refused)"); XCTAssertEqual(d.record.error, error); XCTAssertEqual(d.record.note, note)
            let there = error == nil ? inside(d) : ((try? FileManager.default.contentsOfDirectory(atPath: d.record.part.appendingPathComponent("files").path)) ?? []).sorted()
            XCTAssertEqual(there, all.filter { !refused.contains($0.id) }.map { $0.id + ".bin" }, "\(refused)")
            if kind == .gone { XCTAssertEqual(looks(), before + 2, "it may only have been taken out of the list there") }
        }
    }

    /// The same, but somebody else has it. Or it only isn't in the list at the service any more, and then that gets it anew.
    func testOneFileThatComesFromSomewhereElse() async throws {
        let body = Self.noise(200_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, all = (1...4).map { RemoteFile(id: "\($0)", path: "Rain/\($0).bin", size: 200_000, ticket: "t1") }, second = Played(.torBox)
        (other, tempo) = (second, 0.002)
        let c = try await center()
        for s in [service!, second] { s.toTorrent = { _ in .ready(ticket: "t1", all) } }
        service.toAddress = { f, _ in if f.id == "2" { throw ServiceProblem(.blocked) }; return DirectAddress(url: server.url("/" + f.id)) }
        second.toAddress = { f, _ in DirectAddress(url: server.url("/" + f.id)) }
        let d = c.add(.init(request: RequestSpec(url: magnet))); c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))"); XCTAssertEqual(inside(d).count, 4); XCTAssertNil(d.record.note)
        XCTAssertEqual(second.calls.filter { $0.hasPrefix("address") }, ["address 2"])
        // That one can't be reached, or would have to fetch all of it first. Nobody waits for hours for the sake of one file.
        for isBusy in [false, true] {
            second.toTorrent = { _ in if isBusy { return .working(ticket: "t2", .init(stage: .fetching, share: 0.01, pause: 0.1)) }; throw ServiceProblem(.network) }
            let d = c.add(.init(request: RequestSpec(url: magnet))); c.begin(d)
            try await until { self.isOver(d) }
            XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))"); XCTAssertEqual(inside(d).count, 3); XCTAssertEqual(d.record.note, "One file is missing. Real-Debrid isn’t allowed to fetch it.")
            XCTAssertEqual(second.calls.contains("remove t2"), isBusy, "it doesn't stay in the list there")
        }

        let old = service.calls.count
        func isNew() -> Bool { service.calls.dropFirst(old).contains("add magnet") }
        var hasLooked = false
        service.toTorrent = { _ in defer { hasLooked = true }; if hasLooked, !isNew() { throw ServiceProblem(.gone) }; return .ready(ticket: "t1", all) }
        service.toAddress = { f, _ in if f.id != "1", !isNew() { throw ServiceProblem(.gone) }; return DirectAddress(url: server.url("/" + f.id)) }
        let e = try torrent(#"{"service":"real-debrid","ticket":"t0","files":[]}"#, in: c), asked = second.calls.count; c.begin(e)
        try await until { self.isOver(e) }
        XCTAssertEqual(e.status, .finished, "\(String(describing: e.record.error))"); XCTAssertEqual(inside(e).count, 4); XCTAssertNil(e.record.note); XCTAssertEqual(second.calls.count, asked)
    }

    /// The first service can't tell which files were chosen, because they have other names there. Perhaps the next one can.
    func testTheNextServiceIsAskedForTheChosenFiles() async throws {
        let body = Self.noise(200_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, second = Played(.torBox)
        (other, tempo) = (second, 0.02)
        let c = try await center()
        for s in [service!, second] { s.toAddress = { _, _ in DirectAddress(url: server.url()) } }
        service.toTorrent = { _ in .ready(ticket: "t1", [RemoteFile(id: "1", path: "a.bin", size: 200_000, ticket: "t1")]) }
        for (names, note, error) in [(["One", "Two", "Three"], nil, nil), (["Two", "Three"], "One file is missing. TorBox didn’t have it.", nil), (["Three"], nil, .service("Real-Debrid doesn’t have the files that you’ve chosen."))] as [([String], String?, DownloadError?)] {
            second.toTorrent = { _ in .ready(ticket: "t1", names.map { RemoteFile(id: $0, path: "Rain/\($0).bin", size: 200_000, ticket: "t1") }) }
            let d = c.add(.init(request: RequestSpec(url: magnet)))
            if case .service(var order) = d.record.source { order.files = ["Rain/One.bin", "Rain/Two.bin"]; d.record.source = .service(order: order) }
            c.begin(d)
            try await until { self.isOver(d) }
            XCTAssertEqual(d.status, error == nil ? .finished : .failed, "\(names)"); XCTAssertEqual(d.record.error, error); XCTAssertEqual(d.record.note, note)
        }
    }

    /// Whoever has the address of a file at a service can fetch it, so none of them is written down.
    func testAddressesAreNotWrittenDown() async throws {
        let body = Self.noise(400_000, 1), server = try FlexServer { FlexServer.file(body, $0, speed: 50_000) }, c = try await center()
        let all = (1...3).map { RemoteFile(id: "\($0)", path: "Rain/\($0).bin", size: 400_000, address: DirectAddress(url: server.url("/secret/\($0)"))) }
        service.toTorrent = { _ in .ready(ticket: "t1", Array(all.prefix(2)), of: all) }
        let d = c.add(.init(request: RequestSpec(url: magnet))); c.begin(d)
        try await until { d.live.received > 0 }
        let note = try String(contentsOf: d.record.part.appendingPathComponent("service.json"), encoding: .utf8)
        XCTAssertTrue(note.contains("3.bin"), note); XCTAssertFalse(note.contains("secret"), note)
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
    }

    /// The service calls a torrent finished, but has fewer links than files. What there is arrives, and the user hears about the rest.
    func testFilesThatAServiceDoesNotHave() async throws {
        let body = Self.noise(50_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, before = Int(Date().timeIntervalSince1970) - 100
        let all = ["1.mkv", "2.mkv", "Extras/3.mkv", "Extras/4.mkv"]
        var links: [String] = []
        let realDebrid = try JSONServer { path, form in
            switch path {
            case "/torrents/info/T1": return ["id": "T1", "filename": "Rain", "original_filename": "Rain", "status": "downloaded", "files": all.enumerated().map { ["id": $0 + 1, "path": "/" + $1, "bytes": body.count, "selected": 1] as [String: Any] }, "links": links.map { "https://real-debrid.com/d/" + $0 }] as [String: Any]
            case "/unrestrict/link": let name = form["link"]!.split(separator: "/").last!; return ["filename": name, "filesize": body.count, "chunks": 4, "download": server.url("/\(name)").absoluteString] as [String: Any]
            default: return nil
            }
        }
        let c = center(.realDebrid, at: realDebrid)
        for (there, note) in [(["1.mkv", "3.mkv"], "2 files are missing. Real-Debrid didn’t have them."), (["1.mkv", "2.mkv", "4.mkv"], "One file is missing. Real-Debrid didn’t have it."),
                              // Here it has packed some of them, so nothing is missing.
                              (["1.mkv", "Rain.rar"], nil), (["1.mkv", "2.mkv", "3.mkv", "4.mkv"], nil)] as [([String], String?)] {
            links = there
            let d = try torrent(#"{"service":"real-debrid","ticket":"torrent=T1&short=\#(before)","files":[]}"#, in: c); c.begin(d)
            try await until { self.isOver(d) }
            XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))")
            XCTAssertEqual(inside(d).map { ($0 as NSString).lastPathComponent }.sorted(), there.sorted()); XCTAssertEqual(d.record.note, note)
        }
    }

    /// AllDebrid says which ones it doesn't have. Nobody misses one that they didn't want.
    func testFilesThatAllDebridDoesNotHave() async throws {
        let body = Self.noise(50_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, before = Int(Date().timeIntervalSince1970) - 100
        let tree = [["n": "1.mkv", "s": body.count, "l": "https://alldebrid.com/f/1.mkv"], ["n": "2.mkv", "s": body.count, "l": "https://alldebrid.com/f/2.mkv"], ["n": "3.mkv", "s": body.count]] as [[String: Any]]
        let api = try JSONServer { path, form in
            switch path {
            case "/v4.1/magnet/status": return ["status": "success", "data": ["magnets": ["id": 1, "filename": "Rain", "size": 5, "statusCode": 4]]]
            case "/v4/magnet/files": return ["status": "success", "data": ["magnets": [["id": "1", "files": tree]]]]
            case "/v4/link/unlock": let name = form["link"]!.split(separator: "/").last!; return ["status": "success", "data": ["link": server.url("/\(name)").absoluteString, "filename": name, "filesize": body.count] as [String: Any]]
            default: return nil
            }
        }
        let c = center(.allDebrid, at: api)
        for (wanted, there, note) in [(nil, ["1.mkv", "2.mkv"], "One file is missing. AllDebrid didn’t have it."), (["Rain/2.mkv", "Rain/3.mkv"], [], "One file is missing. AllDebrid didn’t have it."), (["Rain/1.mkv", "Rain/2.mkv"], ["1.mkv", "2.mkv"], nil)] as [([String]?, [String], String?)] {
            let d = try torrent(#"{"service":"alldebrid","ticket":"torrent=1&short=\#(before)","files":[]}"#, files: wanted, in: c); c.begin(d)
            try await until { self.isOver(d) }
            XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))")
            // One that is alone needs no folder.
            XCTAssertEqual(inside(d), there); XCTAssertEqual(d.record.note, note)
        }
    }

    // MARK: Staying awake

    /// Nobody is there to say which files they want. The service has nothing more to do until then, and neither has the Mac.
    func testAnUnansweredQuestionDoesNotKeepTheMacAwake() async throws {
        let body = Self.noise(1_000_000, 1), server = try FlexServer { FlexServer.file(body, $0, speed: 100_000) }, c = try await center()
        let files = ["a", "b"].map { RemoteFile(id: $0, path: "Rain/\($0).bin", size: 1_000_000, ticket: "t1") }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        c.power = { PowerSource(isPluggedIn: true) }
        var ends = 0, goodbye: WhenDone?
        c.onNothingLeft = { ends += 1 }
        c.onAllDone = { goodbye = $0 }
        // Real-Debrid asks before it begins. The others have all of them, and it is Downpour that asks.
        for asksFirst in [true, false] {
            var isReady = !asksFirst
            service.toTorrent = { _ in isReady ? .ready(ticket: "t1", files) : .choice(ticket: "t1", files) }
            let d = c.add(.init(request: RequestSpec(url: URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain")!)), provisional: true); c.begin(d)
            XCTAssertEqual(c.wakefulness, .untilDone, "it still has to find out what there is")
            try await until { d.live.phase == .processing("Waiting for your choice") }
            try await until(5) { c.wakefulness == .asUsual }
            // What is downloaded in the meantime is the last thing to do.
            let last = c.add(.init(request: RequestSpec(url: server.url("/last.bin")))); c.begin(last)
            try await until(20) { ends == 1 }
            c.setAfter(.shutDown, for: last); c.startOver(last)
            try await until(20) { goodbye == .shutDown }
            // With an answer, it is a download like any other.
            isReady = true
            c.confirm(d, name: "Rain", folder: home.appendingPathComponent("Downloads"), later: false)
            try await until(5) { c.wakefulness == .untilDone }
            while !isOver(d) { XCTAssertTrue(c.wakefulness == .untilDone, "\(d.live.phase)"); try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(d.status, .finished, "\(String(describing: d.record.error))")
            try await until(5) { ends == 2 }
            (ends, goodbye) = (0, nil)
        }
    }

    /// The service goes on looking for somebody who has the torrent, if need be for ever. The Mac doesn't wait that long.
    func testATorrentThatNobodyHasIsNotWaitedForForEver() async throws {
        let body = Self.noise(300_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, c = try await center { $0.queues[0].maxActive = 1; $0.queues[0].after = .shutDown }
        c.power = { PowerSource(isPluggedIn: true) }
        c.patience = 7
        var goodbye: WhenDone?, isThere = false
        c.onAllDone = { goodbye = $0 }
        // For ten seconds, it gets a little further each time. That is no reason to leave.
        service.toTorrent = { n in isThere ? .ready(ticket: "t1", [RemoteFile(id: "1", path: "One.bin", size: 300_000, ticket: "t1")]) : .working(ticket: "t1", .init(stage: .stalled, share: Double(min(n, 5)) / 10, pause: 0.1)) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let d = c.add(.init(request: RequestSpec(url: URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain")!))), next = c.add(.init(request: RequestSpec(url: server.url("/next.bin"))))
        c.enqueue([d, next]); c.startQueue()
        try await until { d.live.fraction == 0.5 }
        XCTAssertEqual(next.status, .queued)
        XCTAssertEqual(c.wakefulness, .untilDone)
        XCTAssertNil(goodbye)
        // Then nothing happens any more. The next one has its turn, and that is the end.
        try await until { goodbye == .shutDown }
        XCTAssertEqual(next.status, .finished)
        XCTAssertTrue(d.isRunning, "it goes on asking")
        try await until(5) { c.wakefulness == .asUsual }
        // Somebody has it after all.
        isThere = true
        try await until { self.isOver(d) }
        XCTAssertEqual(d.status, .finished)
    }

    /// Nobody has it, and after a while the service says so. Adding it once more would only mean waiting for that a second time.
    func testADeadTorrentIsAddedOnlyOnce() async throws {
        let c = try await center()
        service.toTorrent = { n in if n % 3 == 2 { throw ServiceProblem(.gone) }; return .working(ticket: "t1", .init(stage: .stalled, pause: 0.1)) }
        let d = c.add(.init(request: RequestSpec(url: URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain")!))); c.begin(d)
        try await until { self.isOver(d) }
        XCTAssertEqual(service.calls.filter { $0 == "add magnet" }.count, 1, "\(service.calls)")
        c.begin(d) // the user wants to try it again
        try await until { self.service.calls.filter { $0 == "add magnet" }.count == 2 }
        c.remove([d], deleteFiles: false)
    }

    /// The service wants to be left alone for a while. If the Mac sleeps through that, the while is over.
    func testABreakIsOverAfterANight() async throws {
        let body = Self.noise(100_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, c = try await center()
        service.toLink = { n in if n == 0 { throw ServiceProblem(.tooFast, pause: 15) }; return .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 100_000)]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let d = c.add(.init(request: RequestSpec(url: link))); c.begin(d)
        try await until { if case .processing(let s) = d.live.phase { s.contains("wants a break") } else { false } }
        // For this process, being stopped is what sleeping is for a Mac.
        let night = Process()
        night.executableURL = URL(fileURLWithPath: "/bin/sh")
        night.arguments = ["-c", "kill -STOP \(getpid()); sleep 15; kill -CONT \(getpid())"]
        try night.run()
        let evening = ContinuousClock.now
        while ContinuousClock.now - evening < .seconds(10) { try await Task.sleep(for: .milliseconds(100)) }
        try await until(5) { self.isOver(d) }
        XCTAssertEqual(d.status, .finished)
    }

    /// The service may well go on, but nobody here knows about that.
    func testItSaysThatThereIsNoNetwork() async throws {
        let c = try await center(); defer { Reachability.shared.become(true) }
        service.toTorrent = { _ in .working(ticket: "t1", .init(stage: .fetching, share: 0.4, pause: 0.1)) }
        let d = c.add(.init(request: RequestSpec(url: URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain")!))); c.begin(d)
        try await until { d.live.phase == .processing("Real-Debrid is fetching it") }
        // What macOS says about the real network can still come in between.
        try await until { Reachability.shared.become(false); return d.live.phase == .offline }
        Reachability.shared.become(true)
        try await until { d.live.phase == .processing("Real-Debrid is fetching it") }
        c.remove([d], deleteFiles: false)
    }

    /// The user is still being asked about a torrent when the app quits. That is as good as a no.
    func testQuittingWithoutAnAnswerLeavesNothingAtTheService() async throws {
        let c = try await center()
        service.toTorrent = { _ in .choice(ticket: "t1", ["a", "b"].map { RemoteFile(id: $0, path: "Rain/\($0).bin", size: 10) }) }
        let asked = c.add(.init(request: RequestSpec(url: URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain")!)), provisional: true); c.begin(asked)
        try await until { asked.contents.count == 2 }
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
        XCTAssertEqual(service.calls.last, "remove t1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: asked.record.part.path))
    }

    /// A folder at a file host with sixty files in it, as Real-Debrid lists it: links that say nothing about the names, such as those of 1fichier.
    func testALargeFolderAtAFileHost() async throws {
        let count = 46, bodies = (0..<count).map { Self.noise(60_000 + $0 * 1000, UInt64($0 + 1)) }
        let files = try FlexServer { q in FlexServer.file(bodies[Int(q.path.dropFirst(3))!], q, speed: 200_000) }
        let api = try JSONServer { path, form in
            switch path {
            case "/hosts/domains": return ["hoster.test"]
            case "/hosts/regex": return ["/hoster\\.test\\/\\?[a-z0-9]+/"]
            case "/hosts/regexFolder": return ["/hoster\\.test\\/dir\\/[a-z0-9]+/"]
            case "/hosts/status": return ["hoster.test": ["name": "Hoster", "status": "up"]]
            case "/unrestrict/folder": return (0..<count).map { "https://hoster.test/?f\($0)" }
            case "/unrestrict/check": return ["filename": "Rain \(form["link"]!.split(separator: "f").last!).mkv", "filesize": 1000]
            case "/unrestrict/link":
                guard let n = form["link"]?.components(separatedBy: "?f").last.flatMap({ Int($0) }) else { return nil }
                return ["filename": "Rain \(n).mkv", "filesize": bodies[n].count, "chunks": 4, "download": files.url("/d/\(n)").absoluteString]
            default: return nil
            }
        }
        let c = DownloadCenter(home: support, desk: ServiceDesk(home: support) { _ in api.url })
        c.settings.folder = home.appendingPathComponent("Downloads").path; c.settings.sortByCategory = false
        c.settings.services = [ServiceChoice(.realDebrid, isOn: true)]; c.serviceKey = { _ in "key" }
        let folder = URL(string: "https://hoster.test/dir/abc")!
        try await until { !c.desk.services(for: folder).isEmpty }
        let d = c.add(.init(request: RequestSpec(url: folder))); c.begin(d)
        var tries = 0
        while tries < 6 { try await until(120) { self.isOver(d) }; if d.status == .finished { break }; tries += 1; c.begin(d) }
        let there = ((try? FileManager.default.contentsOfDirectory(atPath: d.record.file.path)) ?? []).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var right = 0, wrong = 0
        for name in there { let data = try Data(contentsOf: d.record.file.appendingPathComponent(name)); if bodies.contains(data) { right += 1 } else { wrong += 1 } }
        XCTAssertEqual(tries, 0); XCTAssertEqual(Set(there), Set((0..<count).map { "Rain \($0).mkv" }))
        for n in 0..<count { XCTAssertTrue((try? Data(contentsOf: d.record.file.appendingPathComponent("Rain \(n).mkv"))) == bodies[n], "Rain \(n).mkv") }
    }

    /// Four of the five services never ask. The card must not say that the service is busy while it is the user's turn.
    func testItSaysThatItIsTheUsersTurn() async throws {
        let c = try await center()
        service.toTorrent = { _ in .ready(ticket: "t1", [RemoteFile(id: "1", path: "Rain/a.bin", size: 10), RemoteFile(id: "2", path: "Rain/b.bin", size: 10)]) }
        let d = c.add(.init(request: RequestSpec(url: URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain")!)), provisional: true); c.begin(d)
        try await until { d.contents.count == 2 }; try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(d.live.phase, .processing("Waiting for your choice"))
        c.remove([d], deleteFiles: false)
    }

    func testATorrentWithBracketsInItsName() {
        XCTAssertEqual(Links.find(in: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=[Marsh]+Rain+[01-12]").count, 1)
        XCTAssertEqual(Links.find(in: "https://example.test/photo[01-20].jpg").count, 20)
        let begun = Date(); XCTAssertEqual(Links.find(in: String(repeating: "see [0-9000], ", count: 30)).count, 0); XCTAssertLessThan(Date().timeIntervalSince(begun), 0.2)
    }

    // MARK: Disks

    /// The startup disk is nearly full, and the folder for downloads is on another one with plenty of room.
    func testAFileForAnotherDisk() async throws {
        let disk = try SmallDisk(); defer { disk.giveBack() } // takes the place of the startup disk
        try disk.leave(12_000_000)
        let body = Self.noise(30_000_000, 1), server = try FlexServer { FlexServer.file(body, $0) }, service = service!, support = disk.url.appendingPathComponent("support-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let c = DownloadCenter(home: support, desk: ServiceDesk(home: support) { _, _, _ in service })
        c.settings.folder = home.appendingPathComponent("Downloads").path; c.settings.sortByCategory = false
        c.settings.services = [ServiceChoice(.realDebrid, isOn: true)]; c.serviceKey = { _ in "key" }
        try await until { !c.desk.services(for: self.link).isEmpty }
        service.toLink = { _ in .ready(ticket: "", [RemoteFile(id: "1", path: "A.bin", size: 30_000_000)]) }
        service.toAddress = { _, _ in DirectAddress(url: server.url()) }
        let plain = c.add(.init(request: RequestSpec(url: server.url("/plain.bin")))), hosted = c.add(.init(request: RequestSpec(url: link)))
        for d in [plain, hosted] { c.begin(d); try await until { self.isOver(d) } }
        XCTAssertEqual(plain.status, .finished, "\(String(describing: plain.record.error))")
        XCTAssertEqual(hosted.status, .finished, "\(hosted.record.error?.message ?? "")")
    }

    func testSeveralVideoPagesThatWereCopied() async throws {
        let c = try await center(), text = "https://www.youtube.com/watch?v=aaaaaaaaaaa\nhttps://www.youtube.com/watch?v=bbbbbbbbbbb"
        let links = Links.copied(text: text, html: nil, settings: c.settings, desk: c.desk)
        XCTAssertEqual(links.count, 2)
        // What "Download all" does.
        let list = c.add(links.map(\.offer))
        for d in list { XCTAssertNotNil(d.record.source, "would save the web page as “\(d.record.name)”") }
    }
}

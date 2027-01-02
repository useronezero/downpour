import CryptoKit
import Network
import XCTest
@testable import DownpourCore

/// A web server that says what a test has prepared, and remembers what it was asked.
final class PreparedServer: @unchecked Sendable {
    struct Question {
        var method, path, query, body: String
        var headers: [String: String]
        private func values(_ text: String) -> [String: String] { URLComponents(string: "?" + text.replacingOccurrences(of: "+", with: "%20"))?.queryItems?.reduce(into: [:]) { $0[$1.name] = $1.value } ?? [:] }
        var asked: [String: String] { values(query) }
        var form: [String: String] { values(body) }
        var json: NSDictionary? { (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? NSDictionary }
    }
    struct Reply: ExpressibleByStringInterpolation {
        var status = 200, text: String, headers: [String: String] = [:]
        init(stringLiteral text: String) { self.text = text }
        init(_ status: Int, _ text: String = "", _ headers: [String: String] = [:]) { self.status = status; self.text = text; self.headers = headers }
    }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "desk"), lock = NSLock()
    private var replies: [String: [Reply]], log: [Question] = []
    var base: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }
    var questions: [Question] { lock.withLock { log } }

    /// - Parameter replies: for questions such as "GET /user". If there are several, each is given once, and the last one from then on.
    init(_ replies: [String: [Reply]] = [:]) throws {
        self.replies = replies
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in c.start(queue: self!.queue); self?.read(c, Data()) }
        listener.start(queue: queue)
        ready.wait()
    }
    deinit { listener.cancel() }

    func prepare(_ question: String, _ replies: Reply...) { lock.withLock { self.replies[question] = replies } }

    private func read(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, end, _ in
            guard let self, let data else { return c.cancel() }
            let all = soFar + data
            guard let gap = all.range(of: Data("\r\n\r\n".utf8)) else { return end ? c.cancel() : self.read(c, all) }
            let head = String(decoding: all[..<gap.lowerBound], as: UTF8.self).components(separatedBy: "\r\n"), first = head[0].components(separatedBy: " "), body = all[gap.upperBound...]
            let headers = Dictionary(head.dropFirst().compactMap { l in l.firstIndex(of: ":").map { (l[..<$0].lowercased(), l[l.index(after: $0)...].trimmingCharacters(in: .whitespaces)) } }) { a, _ in a }
            guard body.count >= Int(headers["content-length"] ?? "") ?? 0 else { return self.read(c, all) }
            let parts = first[1].split(separator: "?", maxSplits: 1).map(String.init), name = first[0] + " " + parts[0]
            let r = self.lock.withLock { () -> Reply in
                self.log.append(Question(method: first[0], path: parts[0], query: parts.count > 1 ? parts[1] : "", body: String(decoding: body, as: UTF8.self), headers: headers))
                guard let list = self.replies[name], let r = list.first else { return Reply(599, "nobody has prepared \(name)") }
                if list.count > 1 { self.replies[name]?.removeFirst() }
                return r
            }
            let text = Data(r.text.utf8), more = r.headers.map { "\($0): \($1)\r\n" }.joined()
            c.send(content: Data("HTTP/1.1 \(r.status) X\r\nContent-Type: application/json\r\nContent-Length: \(text.count)\r\n\(more)\r\n".utf8) + text, completion: .contentProcessed { _ in self.read(c, Data()) })
        }
    }
}

/// Tests/services/pretend.mjs, which plays all five services, with files that can really be fetched. Says at its beginning what it can do.
/// Needs node. It ends with the last one who has it.
final class PretendServer: @unchecked Sendable {
    private let process = Process()
    let url: URL

    /// - Parameters:
    ///   - slow: how many seconds everything takes that takes a while.
    ///   - life: how many seconds a direct address is good for.
    init(slow: Double = 4, life: Double = 3600) throws {
        let folders = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"], out = Pipe()
        guard let node = folders.map({ $0 + "/node" }).first(where: FileManager.default.isExecutableFile(atPath:)) else { throw XCTSkip("node isn’t installed") }
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = [URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("services/pretend.mjs").path, "--slow", "\(slow)", "--life", "\(life)"]
        process.standardOutput = out
        try process.run()
        guard let first = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).split(separator: "\n").first, let address = URL(string: String(first)) else { throw CocoaError(.executableNotLoadable) }
        url = address
        // Somebody has to take what it goes on to say.
        out.fileHandleForReading.readabilityHandler = { _ = $0.availableData }
    }
    deinit { process.terminate() }

    /// What takes the place of a service's real address.
    func base(_ id: ServiceID) -> URL { url.appendingPathComponent(id.rawValue) }

    private func get(_ path: String, method: String = "GET") async throws -> Loose {
        var r = URLRequest(url: try XCTUnwrap(URL(string: path, relativeTo: url)))
        r.httpMethod = method
        return Loose(json: try await URLSession.shared.data(for: r).0)
    }
    /// From now on, no direct address works any more.
    func expire() async throws { _ = try await get("/expire", method: "POST") }
    /// The SHA-256 of a file that it hands out.
    func sum(of name: String, size: Int) async throws -> String? { try await get("/sha/\(name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")?size=\(size)")["sha256"].text }
    /// Everything that must not happen: keys where they don't belong, and more questions or connections than a service wants.
    func complaints() async throws -> [String] {
        func name(_ e: Loose) -> String { "\(e["service"].text ?? "") \(e["url"].text ?? "") \(e["body"].text ?? "")" }
        let log = try await get("/log").list
        return try await get("/leaks").list.map { "a key in " + name($0) } + log.filter { $0["tooSoon"].isThere }.map { "too soon: " + name($0) } + log.filter { $0["tooMany"].isThere }.map { "too many connections: " + name($0) }
    }
}

/// The five services, as their documentation describes them. None of these talks to a real one.
final class ServiceTests: XCTestCase {
    private typealias Replies = [String: [PreparedServer.Reply]]
    private let link = URL(string: "https://hoster.test/file/abc")!, magnet = TorrentSource.magnet(URL(string: "magnet:?xt=urn:btih:842783E3005495D5D1637F5364B59343C7844707&dn=Rain")!)

    /// Asks no more slowly than it has to in a test.
    private func client(_ id: ServiceID, _ desk: PreparedServer, key: String = "my-key", pace: Double = 0.02) -> any LinkService {
        switch ServiceID.client(id, ServiceLine(id, key: key, base: desk.base)) {
        case var c as RealDebrid: c.pace = 0; return c
        case var c as AllDebrid: c.pace = pace; return c
        case var c as DebridLink: c.pace = pace; return c
        case var c as Premiumize: c.pace = pace; return c
        case let c: return c
        }
    }
    /// They stay open as long as the test.
    private var desks: [PreparedServer] = []
    private func ask(_ id: ServiceID, _ replies: Replies) throws -> (any LinkService, PreparedServer) { desks.append(try PreparedServer(replies)); return (client(id, desks[desks.count - 1]), desks[desks.count - 1]) }

    /// `XCTAssertEqual` can't wait for anything.
    private func expect<T: Equatable>(_ got: T, _ wanted: T, _ why: String = "", line: UInt = #line) { XCTAssertEqual(got, wanted, why, line: line) }
    private func problem(_ name: String = "", line: UInt = #line, _ body: () async throws -> Any) async -> ServiceProblem? {
        do { let got = try await body(); XCTFail("\(name): no problem, but \(got)", line: line) } catch let p as ServiceProblem { return p } catch { XCTFail("\(name): \(error)", line: line) }
        return nil
    }
    private func files(_ answer: ServiceAnswer, line: UInt = #line) -> [RemoteFile] { if case .ready(_, let files, _) = answer { return files } else { XCTFail("not ready: \(answer)", line: line); return [] } }
    private func work(_ answer: ServiceAnswer, line: UInt = #line) -> (ticket: String, ServiceAnswer.Work) { if case .working(let t, let w) = answer { return (t, w) } else { XCTFail("not busy: \(answer)", line: line); return ("", .init(stage: .stalled)) } }
    /// As it comes back from the list of downloads when the app has been started again. Addresses don't last that long.
    private func saved(_ file: RemoteFile) throws -> RemoteFile { var f = try JSONDecoder().decode(RemoteFile.self, from: JSONEncoder().encode(file)); f.address = nil; return f }
    private func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    // MARK: - Accounts

    func testAccounts() async throws {
        let cases: [(ServiceID, String, String, ServiceAccount)] = [
            (.realDebrid, "GET /user", #"{"id":42,"username":"administrator","email":"a@b.c","points":12347428,"avatar":"https:\/\/s.x\/4.png","type":"premium","premium":666666,"expiration":"2032-06-06T04:42:42.000Z"}"#, .init(name: "administrator", isPremium: true, until: date("2032-06-06T04:42:42Z"))),
            (.realDebrid, "GET /user", #"{"id":42,"username":"old","type":"free","premium":0,"expiration":"2020-01-01T00:00:00.000Z"}"#, .init(name: "old", isPremium: false, until: date("2020-01-01T00:00:00Z"))),
            (.torBox, "GET /user/me", #"{"success":true,"error":null,"data":{"premium_expires_at":"2099-01-01T00:00:00Z"}}"#, .init(name: nil, isPremium: true, until: date("2099-01-01T00:00:00Z"))),
            (.realDebrid, "GET /user", #"{"username":null,"premium":"666666","expiration":17}"#, .init(name: nil, isPremium: true, until: Date(timeIntervalSince1970: 17))),
            (.allDebrid, "GET /v4/user", #"{"status":"success","data":{"user":{"username":"MyUsername","isPremium":true,"isTrial":false,"premiumUntil":"1545757200","limitedHostersQuotas":[]}}}"#, .init(name: "MyUsername", isPremium: true, until: Date(timeIntervalSince1970: 1_545_757_200))),
            (.allDebrid, "GET /v4/user", #"{"status":"success","data":{"user":{"username":"free","isPremium":false,"premiumUntil":0}}}"#, .init(name: "free", isPremium: false, until: nil)),
            (.allDebrid, "GET /v4/user", #"{"status":"success","data":{"user":{"email":"x@y.z","isPremium":false,"isTrial":1,"premiumUntil":1545757200}}}"#, .init(name: "x@y.z", isPremium: true, until: Date(timeIntervalSince1970: 1_545_757_200))),
            (.debridLink, "GET /account/infos", #"{"success":true,"value":{"username":"Amy","accountType":2,"premiumLeft":3628800,"serverDetected":false}}"#, .init(name: "Amy", isPremium: true, until: nil)),
            (.debridLink, "GET /account/infos", #"{"success":true,"value":{"username":"Amy","accountType":0,"premiumLeft":0}}"#, .init(name: "Amy", isPremium: false, until: nil)),
            (.torBox, "GET /user/me", #"{"success":true,"error":null,"detail":"","data":{"id":0,"email":"user@example.com","plan":3,"premium_expires_at":"2026-01-01T00:00:00Z"}}"#, .init(name: "user@example.com", isPremium: true, until: date("2026-01-01T00:00:00Z"))),
            (.torBox, "GET /user/me", #"{"success":true,"error":null,"detail":"","data":{"email":"user@example.com","plan":"1","premium_expires_at":"2026-01-01 00:00:00.12345+00:00"}}"#, .init(name: "user@example.com", isPremium: true, until: date("2026-01-01T00:00:00Z"))),
            (.torBox, "GET /user/me", #"{"success":true,"error":null,"detail":"","data":{"email":"user@example.com","plan":0,"premium_expires_at":null}}"#, .init(name: "user@example.com", isPremium: false, until: nil)),
            (.premiumize, "GET /account/info", #"{"status":"success","customer_id":"1234567","premium_until":4099999999,"limit_used":0.42,"booster_points":0}"#, .init(name: "1234567", isPremium: true, until: Date(timeIntervalSince1970: 4_099_999_999))),
            (.premiumize, "GET /account/info", #"{"status":"success","customer_id":1234567,"premium_until":1000000000}"#, .init(name: "1234567", isPremium: false, until: Date(timeIntervalSince1970: 1_000_000_000))),
            (.premiumize, "GET /account/info", #"{"status":"success","customer_id":"1234567","premium_until":null}"#, .init(name: "1234567", isPremium: false, until: nil)),
            (.premiumize, "GET /account/info", #"{"status":"success","customer_id":"1234567","premium_until":false}"#, .init(name: "1234567", isPremium: false, until: nil)),
        ]
        for (id, question, reply, expected) in cases {
            let (c, desk) = try ask(id, [question: [.init(stringLiteral: reply)]]), got = try await c.account()
            XCTAssertEqual(got, expected, "\(id): \(reply)")
            XCTAssertEqual(desk.questions.map { $0.headers["authorization"] }, ["Bearer my-key"], "\(id)")
        }
        // Seconds from now on.
        let (amy, _) = try ask(.debridLink, ["GET /account/infos": [#"{"success":true,"value":{"username":"Amy","accountType":1,"premiumLeft":"3628800"}}"#]]), account = try await amy.account()
        XCTAssertTrue(account.isPremium)
        XCTAssertEqual(try XCTUnwrap(account.until).timeIntervalSinceNow, 3_628_800, accuracy: 30)
    }

    func testKeysThatDontWork() async throws {
        let cases: [(ServiceID, String, PreparedServer.Reply, ServiceProblem)] = [
            (.realDebrid, "GET /user", .init(401, #"{"error":"bad_token","error_code":8}"#), .init(.key)),
            (.realDebrid, "GET /user", .init(401, #"{"error":"bad_token"}"#), .init(.key)),
            // Those who don't pay may ask this too, so it can only be an account that is locked.
            (.realDebrid, "GET /user", .init(403, #"{"error":"permission_denied","error_code":9}"#), .init(.key)),
            (.allDebrid, "GET /v4/user", #"{"status":"error","error":{"code":"AUTH_BAD_APIKEY","message":"The auth apikey is invalid"}}"#, .init(.key, "The auth apikey is invalid")),
            // A new key has to be confirmed first.
            (.allDebrid, "GET /v4/user", #"{"status":"error","error":{"code":"AUTH_BLOCKED","message":"You are logging from a new location, device or app. An <b>email has been sent<\/b> to confirm the new sign in.","token":"t"}}"#, .init(.key, "You are logging from a new location, device or app. An email has been sent to confirm the new sign in.")),
            (.allDebrid, "GET /v4/user", #"{"status":"error","error":{"code":"AUTH_BLOCKED","message":"This apikey is geo-blocked"}}"#, .init(.place, "This apikey is geo-blocked")),
            (.debridLink, "GET /account/infos", .init(401, #"{"success":false,"error":"badToken"}"#), .init(.key)),
            (.debridLink, "GET /account/infos", .init(403, #"{"success":false,"error":"access_denied"}"#), .init(.key)),
            (.debridLink, "GET /account/infos", .init(403, #"{"success":false,"error":"unverifiedEmail"}"#), .init(.key, "Your email address isn’t confirmed there yet.")),
            (.debridLink, "GET /account/infos", #"{"success":true,"value":{"username":"Amy","accountType":1,"premiumLeft":5,"serverDetected":true}}"#, .init(.place)),
            (.torBox, "GET /user/me", .init(401, #"{"success":false,"error":"BAD_TOKEN","detail":"Your token is invalid or has expired.","data":null}"#), .init(.key, "Your token is invalid or has expired.")),
            // This says nothing about the key.
            (.torBox, "GET /user/me", .init(503, #"{"success":false,"error":"AUTH_UNAVAILABLE","detail":"We couldn't verify your token right now.","data":null}"#, ["Retry-After": "7"]), .init(.later, "We couldn't verify your token right now.", pause: 7)),
            (.premiumize, "GET /account/info", #"{"status":"error","message":"Not logged in.","code":"authentication_failed"}"#, .init(.key, "Not logged in.")),
        ]
        for (id, question, reply, expected) in cases {
            let (c, _) = try ask(id, [question: [reply]]), got = await problem("\(id)") { try await c.account() }
            XCTAssertEqual(got, expected, "\(id): \(reply.text)")
        }
        // An answer that says nothing at all doesn't mean that nobody has paid.
        for (id, question, reply) in [(.realDebrid, "GET /user", "{}"), (.allDebrid, "GET /v4/user", #"{"status":"success","data":[]}"#), (.debridLink, "GET /account/infos", #"{"success":true,"value":{}}"#), (.torBox, "GET /user/me", #"{"success":true,"error":null,"data":{}}"#), (.premiumize, "GET /account/info", #"{"status":"success"}"#)] as [(ServiceID, String, String)] {
            let (c, _) = try ask(id, [question: [.init(stringLiteral: reply)]]), got = await problem("\(id)") { try await c.account() }
            XCTAssertEqual(got, .init(.later), "\(id)")
        }
        // The key is fine, but there is nothing it may be used for.
        let (free, _) = try ask(.torBox, ["GET /user/me": [.init(403, #"{"success":false,"error":"PLAN_RESTRICTED_FEATURE","detail":"API feature not available on your plan.","data":null}"#)]]), account = try await free.account()
        XCTAssertFalse(account.isPremium)
    }

    // MARK: - Hosts

    /// How somebody who has the list finds out whether a link belongs to a host: first the domain, then the patterns.
    private func fits(_ h: ServiceHost, _ address: String) throws -> Bool {
        let host = try XCTUnwrap(URL(string: address)?.host?.lowercased())
        guard h.domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return false }
        return try h.patterns.isEmpty || h.patterns.contains { try NSRegularExpression(pattern: $0, options: .caseInsensitive).firstMatch(in: address, range: NSRange(address.startIndex..., in: address)) != nil }
    }

    func testHostsOfRealDebrid() async throws {
        // Copied from what it really answers. The patterns don't say whose they are.
        let end = #"([^( |\"|'|>|<|\\r\\n\\|\\r|\\n|:|$)]+)\/"#, http = #"\/(http|https):\\\/\\\/"#
        let patterns = [
            http + #"(\\w+\\.)?(1fichier\\.com|alterupload\\.com)\\\/\\?"# + end, http + #"[a-z0-9]+\\.(1fichier\\.com|alterupload\\.com)"# + end, http + #"(\\w+\\.)?rapidgator\\.(net|asia)\\\/file\\\/[0-9a-z]{32}\/"#, http + #"(\\w+\\.)?rg\\.to\\\/"# + end,
            http + #"(\\w+\\.)?(clicknupload|clickndownload)\\.[a-z]+\\\/[0-9a-z]{12}\/"#, http + #"(docs|drive)\\.google\\.com\\\/open"# + end, http + #"www[0-9]+.zippyshare\\.com\\\/"# + end, http + #"(\\w+\\.)?voeunblock[0-9]+\\.com\\\/[0-9a-z]{12}\/"#,
            http + #"(\\w+\\.)?[a-z0-9\\-]+\\.[a-z]+\\\/link-"# + end, http + #"(\\w+\\.)?ul\\.to\\\/[0-9a-z]{8}\/"#, http + #"(\\w+\\.)?broken\\.com\\\/[0-9\/"#, http + #"(\\w+\\.)?closed\\.com\\\/[0-9]+\/"#,
        ]
        let folders = [http + #"(\\w+\\.)?1fichier\\.com\\\/dir\\\/"# + end]
        let domains = ["closed.com", "1fichier.com", "alterupload.com", "clicknupload.me", "clicknupload.click", "www.Drive.google.com", "rapidgator.net", "rg.to", "rapidgator.asia", "voeunblock1.com", "youtube.com", "zippyshare.com", "broken.com"]
        let state: (String, String) -> String = { #""\#($0)":{"id":"x","name":"\#($1)","image":"","supported":\#($1 == "Closed" ? 0 : 1),"status":"\#($1 == "RapidGator" ? "down" : $1 == "Closed" ? "unsupported" : "up")","check_time":"","competitors_status":{}}"# }
        let names = [("closed.com", "Closed"), ("1fichier.com", "1Fichier"), ("clicknupload.me", "ClicknUpload"), ("drive.google.com", "Google Drive"), ("rapidgator.net", "RapidGator"), ("voeunblock1.com", "Voe"), ("youtube.com", "Youtube"), ("zippyshare.com", "Zippyshare"), ("broken.com", "Broken")]
        func list(_ l: [String]) -> PreparedServer.Reply { .init(stringLiteral: "[" + l.map { "\"\($0)\"" }.joined(separator: ",\n\t") + "]") }
        let (c, desk) = try ask(.realDebrid, ["GET /hosts/domains": [list(domains)], "GET /hosts/regex": [list(patterns)], "GET /hosts/regexFolder": [list(folders)], "GET /hosts/status": [.init(stringLiteral: "{" + names.map(state).joined(separator: ",") + "}")]])

        let hosts = try await c.hosts(), all = Dictionary(uniqueKeysWithValues: hosts.map { ($0.name, $0) })
        XCTAssertEqual(hosts.map(\.name), ["1Fichier", "ClicknUpload", "Google Drive", "RapidGator", "Voe", "Zippyshare"], "it doesn’t say what links to YouTube look like, one pattern is broken, and one host isn’t supported")
        XCTAssertEqual(all["RapidGator"]?.domains, ["rapidgator.net", "rg.to", "rapidgator.asia"])
        XCTAssertEqual(hosts.map(\.isUp), [true, true, true, false, true, true])
        XCTAssertEqual(all["1Fichier"]?.patterns.count, 3)
        XCTAssertFalse(hosts.flatMap(\.patterns).contains { $0.hasPrefix("/") || $0.hasSuffix("/") || $0.contains("link-") || $0.contains(#"ul\.to"#) })
        for (address, name) in [("https://1fichier.com/?abcdefghij", "1Fichier"), ("https://www.1fichier.com/?ABCDEFGHIJ&af=1", "1Fichier"), ("https://a1b2c3.alterupload.com/x", "1Fichier"), ("https://1fichier.com/dir/AbC", "1Fichier"), ("https://1fichier.com/tarifs.html", nil),
                                ("https://rapidgator.net/file/0123456789abcdef0123456789abcdef/name.rar.html", "RapidGator"), ("https://rg.to/file/0123", "RapidGator"), ("https://rapidgator.net/", nil), ("https://clicknupload.click/0123456789ab", "ClicknUpload"),
                                ("https://drive.google.com/open?id=1", "Google Drive"), ("https://www17.zippyshare.com/v/x/file.html", "Zippyshare"), ("https://voeunblock1.com/0123456789ab", "Voe"), ("https://www.youtube.com/watch?v=1", nil), ("https://example.org/?to=https://1fichier.com/?abcdefghij", nil)] as [(String, String?)] {
            XCTAssertEqual(try hosts.first { try fits($0, address) }?.name, name, address)
        }
        // The three lists are for everybody, so a wrong key can't spoil them.
        XCTAssertEqual(desk.questions.filter { $0.headers["authorization"] != nil }.map(\.path), ["/hosts/status"])

        // Without the last one, nobody knows which domains belong together, and without the folders it is only a bit less.
        desk.prepare("GET /hosts/status", .init(401, #"{"error":"bad_token","error_code":8}"#))
        desk.prepare("GET /hosts/regexFolder", .init(500, "<html>"))
        let plain = try await c.hosts()
        XCTAssertEqual(plain.map(\.name), ["closed.com", "1fichier.com", "alterupload.com", "clicknupload.me", "clicknupload.click", "drive.google.com", "rapidgator.net", "rg.to", "rapidgator.asia", "voeunblock1.com", "zippyshare.com"])
        XCTAssertTrue(try plain.allSatisfy(\.isUp) && fits(plain[6], "https://rapidgator.net/file/0123456789abcdef0123456789abcdef"))
        // An empty list isn't one. Whoever has an older one should keep it.
        desk.prepare("GET /hosts/domains", "[]")
        let empty = await problem { try await c.hosts() }
        XCTAssertEqual(empty?.kind, .later)
        desk.prepare("GET /hosts/domains", .init(429, #"{"error":"too_many_requests","error_code":34}"#))
        let refused = await problem { try await c.hosts() }
        XCTAssertEqual(refused, .init(.tooFast, pause: 60))
    }

    func testHostsOfTheOthers() async throws {
        let (all, _) = try ask(.allDebrid, ["GET /v4/hosts": [##"""
        {"status":"success","data":{"hosts":{
          "rapidgator":{"name":"rapidgator","type":"premium","domains":["rapidgator.net","rg.to","rapidgator.asia"],"regexps":["(rapidgator\\.net|rg\\.to|rapidgator\\.asia)/file/([0-9a-zA-Z]{32})","(rapidgator\\.net/file/[0-9]{7,8})"],"regexp":"(both)","status":false},
          "1fichier":{"name":"1fichier","domains":["1fichier.com"],"regexp":"(1fichier\\.com/\\?[a-zA-Z0-9]{5,30})","status":true},
          "mega":{"name":"mega","domains":["mega.nz","mega.co.nz"],"regexp":["(mega\\.co\\.nz/#![0-9a-zA-Z_]{20,36})","mega\\.nz/file/([a-zA-Z0-9-_/+=]+)\\#([a-zA-Z0-9-_/+~=%]+)"]},
          "example":{"name":"example","domains":["example.com","example.net"],"regexps":["(example\\.com/[0-9a-zA-Z]{4,20})"]}, "odd":{"name":"odd","domains":null}, "worse":null},
         "streams":{"twitch":{"name":"twitch","type":"free","domains":["twitch.tv"],"regexp":"(?P<id>twitch)"}},
         "redirectors":{"a":{"name":"1fichier","domains":["1fichier.com"],"regexps":["(1fichier.com/dir/[a-zA-Z0-9]+)"]},"b":{"name":"generic","domains":["generic.tld"],"regexps":["((example.com|1fichier.com|rapidgator.net)/folders?/[^'\"<>;]+)"]},
           "c":{"name":"meganz","domains":["mega.nz"],"regexps":["(?!.*\\/file)(mega\\.co\\.nz|mega\\.nz)(/folder/[0-9a-zA-Z_\\-]+\\#[0-9a-zA-Z_\\-]+)(/folder/[0-9a-zA-Z_\\-]+)?"]},"d":{"name":"go_to","domains":["go_to.com"],"regexps":["(([a-z0-9\\.[a-z]+)/go_to/[a-zA-Z0-9]+)"]},"e":{"name":"bitly","domains":["bit.ly"],"regexps":["(bit\\.ly/[0-9a-zA-Z]+)"]}}}}
        """##]]), a = try await all.hosts()
        XCTAssertEqual(a.map(\.name), ["1fichier", "mega", "rapidgator"], "“example.com” is only there for the documentation")
        XCTAssertEqual(a.map(\.isUp), [true, true, false], "it doesn’t say so for all")
        for (address, name) in [("https://1fichier.com/?abcdef", "1fichier"), ("https://1fichier.com/dir/AbC", "1fichier"), ("https://mega.nz/file/abc#def", "mega"), ("https://mega.nz/folder/abc#def", "mega"), ("https://rapidgator.net/folder/12/x.html", "rapidgator"), ("https://RG.to/file/0123456789ABCDEF0123456789ABCDEF", "rapidgator"),
                                ("https://notrapidgator.net/file/0123456789abcdef0123456789abcdef", nil), ("https://bit.ly/abc", nil), ("https://1fichier.com/", nil)] as [(String, String?)] {
            XCTAssertEqual(try a.first { try fits($0, address) }?.name, name, address)
        }

        let (dl, desk) = try ask(.debridLink, ["GET /downloader/hosts": [#"""
        {"success":true,"value":[{"name":"1fichier","type":"host","status":1,"isFree":false,"domains":["1fichier.com"],"regexs":["(https?:\\/\\/)?(1fichier|alterupload)\\.([a-z0-9]{2,3})\\/\\?[a-z0-9]{6,22}"]},{"name":"prefiles","type":"host","status":0,"domains":["prefiles.com"],"regexs":["prefiles\\.com\\/[\\w]{12}"]},
          {"name":"minus","status":-1,"domains":"minus.com","regexs":null},{"name":"many","status":"2","domains":["Many.com","www.many.com",""],"regexs":["many\\.com","((("]},{"name":"video","type":"stream","status":1,"domains":["v.com"],"regexs":[]}]}
        """#]]), d = try await dl.hosts()
        XCTAssertEqual(d, [ServiceHost(name: "1fichier", domains: ["1fichier.com"], patterns: [#"(https?:\/\/)?(1fichier|alterupload)\.([a-z0-9]{2,3})\/\?[a-z0-9]{6,22}"#]), ServiceHost(name: "prefiles", domains: ["prefiles.com"], patterns: [#"prefiles\.com\/[\w]{12}"#], isUp: false),
                           ServiceHost(name: "minus", domains: ["minus.com"], isUp: false), ServiceHost(name: "many", domains: ["many.com"], patterns: [#"many\.com"#])])
        XCTAssertTrue(try fits(d[0], "https://1fichier.com/?ABCDEFGHIJ"), "its patterns only have small letters")
        XCTAssertNil(desk.questions[0].headers["authorization"])

        let (tb, _) = try ask(.torBox, ["GET /webdl/hosters": [.init(200, #"""
        {"success":true,"error":null,"detail":"","data":[{"id":1,"name":"Rapidgator","domains":["rapidgator.net","rg.to"],"status":false,"type":"hoster","note":null,"regex":"^https?://(?:[^./]+\\.)*(rapidgator\\.net|rg\\.to)(/|$)"},{"id":2,"name":"YouTube","domains":["youtube.com"],"status":true,"type":"stream","regex":"^https?://youtube"},
          {"id":3,"domains":["www.new.com"],"regex":null}]}
        """#, ["Retry-After": "61"])]]), t = try await tb.hosts()
        XCTAssertEqual(t, [ServiceHost(name: "Rapidgator", domains: ["rapidgator.net", "rg.to"], patterns: [#"^https?://(?:[^./]+\.)*(rapidgator\.net|rg\.to)(/|$)"#], isUp: false), ServiceHost(name: "new.com", domains: ["new.com"])])

        let (pm, _) = try ask(.premiumize, ["GET /services/list": [#"""
        {"status":"success","cache":["service1","onlycache"],"directdl":["service1","rapidgator.net"],"queue":["service1","service2"],"fairusefactor":{"service1":1},"aliases":{"service1":["example1.alt"],"rapidgator.net":["rg.to"]},
         "regexpatterns":{"service1":["^https?://(?:www\\.)?exampleservice1\\.com/.*$","^https?://(?:www\\.)?example1\\.alt/.*$"],"service2":["^https?://(?:www\\.)?(?:exampleservice2\\.com|other-2\\.co\\.uk)/.*$"]}}
        """#]]), p = try await pm.hosts()
        XCTAssertEqual(p.map(\.name), ["rapidgator.net", "service1", "service2"])
        XCTAssertEqual(p.map(\.domains), [["rapidgator.net", "rg.to"], ["example1.alt", "exampleservice1.com"], ["exampleservice2.com", "other-2.co.uk"]], "the names aren’t domains")
        XCTAssertTrue(try fits(p[2], "https://www.exampleservice2.com/file"))
        XCTAssertEqual(p.flatMap(\.patterns), [], "“best-effort”, it says itself")
    }

    // MARK: - Links

    func testLinksThatAreReady() async throws {
        // Real-Debrid: 0 is a size that it doesn't know.
        let (rd, desk) = try ask(.realDebrid, ["POST /unrestrict/link": [#"{"id":"A1","filename":"Größe & Gewicht.mkv","mimeType":"video/x-matroska","filesize":2147483648000,"link":"https://hoster.test/file/abc","host":"hoster.test","chunks":32,"crc":1,"download":"https://20.download.real-debrid.com/d/A1/Gr%C3%B6%C3%9Fe%20%26%20Gewicht.mkv","streamable":1}"#,
                                                                         #"{"filename":"Film","mimeType":"video/mp4","filesize":0,"chunks":0,"download":"https://20.download.real-debrid.com/d/B2/x"}"#]])
        let url = URL(string: "https://20.download.real-debrid.com/d/A1/Gr%C3%B6%C3%9Fe%20%26%20Gewicht.mkv")!, name = "Größe & Gewicht.mkv"
        let first = try await rd.open(link, password: nil)
        XCTAssertEqual(first, .ready(ticket: "", [RemoteFile(id: "https://hoster.test/file/abc", path: name, size: 2_147_483_648_000, address: .init(url: url, name: name, size: 2_147_483_648_000, connections: 32))]))
        let again = try await rd.address(of: saved(files(first)[0]))
        XCTAssertEqual(again, .init(url: URL(string: "https://20.download.real-debrid.com/d/B2/x")!, name: "Film.mp4", size: nil, connections: nil))
        XCTAssertEqual(desk.questions.map(\.form), [["link": "https://hoster.test/file/abc"], ["link": "https://hoster.test/file/abc"]], "and never “remote”, which costs extra")
        XCTAssertEqual(desk.questions[0].headers["content-type"], "application/x-www-form-urlencoded")

        let (ad, adDesk) = try ask(.allDebrid, ["POST /v4/link/unlock": [#"{"status":"success","data":{"link":"http:\/\/ombfyx.debrid.it\/dl\/abcdefgh12\/somefile.txt","host":"example","filename":"somefile.txt","paws":false,"filesize":"699400192","streams":[],"id":"abcdefgh12","hostDomain":"example.com"}}"#,
                                                                         #"{"status":"success","data":{"link":"https://x.alld.io/dl/2/somefile.txt","filename":"somefile.txt","filesize":699400192,"max_chunks":4}}"#]])
        let some = try await ad.open(link, password: nil)
        XCTAssertEqual(some, .ready(ticket: "", [RemoteFile(id: "https://hoster.test/file/abc", path: "somefile.txt", size: 699_400_192, address: .init(url: URL(string: "http://ombfyx.debrid.it/dl/abcdefgh12/somefile.txt")!, name: "somefile.txt", size: 699_400_192, connections: 8))]))
        let next = try await ad.address(of: saved(files(some)[0]))
        XCTAssertEqual(next, .init(url: URL(string: "https://x.alld.io/dl/2/somefile.txt")!, name: "somefile.txt", size: 699_400_192, connections: 4))
        XCTAssertEqual(adDesk.questions.map(\.form), [["link": "https://hoster.test/file/abc"], ["link": "https://hoster.test/file/abc"]])

        let item: (String, Bool) -> String = { #"{"created":1798535366,"id":"\#($0)","name":"Host.file.ext","url":"https://hoster.test/file/abc","downloadUrl":"https://dl6.debrid.link/dl/\#($0)","expired":\#($1),"chunk":8,"host":"hoster","size":125002}"# }
        let (dl, dlDesk) = try ask(.debridLink, ["POST /downloader/add": [#"{"success":true,"value":\#(item("a1", false))}"#, #"{"success":true,"value":\#(item("b2", false))}"#], "GET /downloader/list": [#"{"success":true,"value":[\#(item("a1", false))]}"#, #"{"success":true,"value":[\#(item("a1", true))]}"#, .init(404, #"{"success":false,"error":"badId"}"#)]])
        let one = try await dl.open(link, password: nil), file = files(one)[0]
        XCTAssertEqual([file.id, file.path, "\(file.size ?? 0)"], ["a1", "Host.file.ext", "125002"])
        XCTAssertEqual(file.address, .init(url: URL(string: "https://dl6.debrid.link/dl/a1")!, name: "Host.file.ext", size: 125_002, connections: 8))
        // As long as the address is good, there is no need for a new one, which would count. Then it has expired, and at last it is forgotten.
        for (path, count) in [("a1", 1), ("b2", 2), ("b2", 3)] {
            let a = try await dl.address(of: saved(file))
            XCTAssertEqual(a.url.lastPathComponent, path)
            XCTAssertEqual(dlDesk.questions.filter { $0.path == "/downloader/add" }.count, count)
        }
        XCTAssertEqual(dlDesk.questions[0].json, ["url": "https://hoster.test/file/abc"])
        XCTAssertEqual(dlDesk.questions[0].headers["content-type"], "application/json")
        XCTAssertEqual(dlDesk.questions[1].asked, ["ids": "a1"])

        // Names have the whole path at TorBox, and the short ones only the end of it.
        let (tb, tbDesk) = try ask(.torBox, ["POST /webdl/createwebdownload": [#"""
        {"success":true,"error":null,"detail":"Found cached web download. Using cached download.","data":{"hash":"h","webdownload_id":7,"auth_id":"a","details":{"id":7,"name":"Rain","size":30,"download_state":"cached","progress":1,"download_present":true,"download_finished":true,
          "files":[{"id":0,"md5":null,"name":"Rain/Season 1/Größe.mkv","size":10,"short_name":"Größe.mkv"},{"id":1,"name":null,"size":0,"short_name":"b.txt"}]}}}
        """#], "GET /webdl/requestdl": [.init(200, #"{"success":true,"error":null,"detail":"Web download requested successfully.","data":"https://store-1.wnam.tb-cdn.io/dl/x"}"#, ["Retry-After": "61"])]])
        let there = try await tb.open(link, password: nil)
        XCTAssertEqual(there, .ready(ticket: "web=7", [RemoteFile(id: "0", path: "Rain/Season 1/Größe.mkv", size: 10, ticket: "web=7"), RemoteFile(id: "1", path: "b.txt", size: nil, ticket: "web=7")]))
        XCTAssertEqual(tbDesk.questions.count, 1, "addresses are only for when a download begins")
        let direct = try await tb.address(of: saved(files(there)[0]))
        XCTAssertEqual(direct, .init(url: URL(string: "https://store-1.wnam.tb-cdn.io/dl/x")!, size: 10, connections: 4))
        XCTAssertEqual(tbDesk.questions[1].asked, ["token": "my-key", "web_id": "7", "file_id": "0"])

        let content = #"{"status":"success","location":"https://x","filename":"video1.mkv","filesize":123456789,"content":[{"path":"Folder/video1.mkv","size":123456789,"link":"https://a.energycdn.com/1"},{"path":"/Folder/../video2.mkv","size":"234567890","link":"https://a.energycdn.com/2","stream_link":null}]}"#
        let (pm, pmDesk) = try ask(.premiumize, ["POST /transfer/directdl": [.init(stringLiteral: content), .init(stringLiteral: content.replacingOccurrences(of: ".com/", with: ".com/new")), #"{"status":"success","location":"https://a.energycdn.com/old","filename":"old.mkv","filesize":"12","content":[]}"#]])
        let two = files(try await pm.open(link, password: nil)), later = try await pm.address(of: saved(two[1])), old = files(try await pm.open(link, password: nil))
        XCTAssertEqual(two.map(\.path), ["Folder/video1.mkv", "Folder/video2.mkv"])
        XCTAssertEqual(two.map(\.size), [123_456_789, 234_567_890])
        XCTAssertEqual(two[0].address, .init(url: URL(string: "https://a.energycdn.com/1")!, size: 123_456_789))
        XCTAssertEqual(later.url.absoluteString, "https://a.energycdn.com/new2")
        XCTAssertEqual(pmDesk.questions[1].form, ["src": "https://hoster.test/file/abc"])
        XCTAssertEqual(old.map(\.path), ["old.mkv"])
    }

    func testLinksThatTakeAWhile() async throws {
        let (ad, desk) = try ask(.allDebrid, ["POST /v4/link/unlock": [#"{"status":"success","data":{"filename":"Never Gonna.mp4","filesize":113129149,"delayed":2277564}}"#],
                                              "POST /v4/link/delayed": [#"{"status":"success","data":{"status":1,"time_left":45}}"#, #"{"status":"success","data":{"status":7}}"#, #"{"status":"success","data":{"status":2,"time_left":0,"link":"http:\/\/x.debrid.it\/dl\/1\/file"}}"#]])
        var (ticket, w) = work(try await ad.open(link, password: nil))
        XCTAssertEqual(w, .init(stage: .fetching, name: "Never Gonna.mp4", size: 113_129_149, pause: 0.02))
        for _ in 0..<2 { (ticket, w) = work(try await ad.look(atLink: ticket)); XCTAssertEqual(w.name, "Never Gonna.mp4") }
        let there = try await ad.look(atLink: ticket), file = files(there)[0]
        XCTAssertEqual(file, RemoteFile(id: "https://hoster.test/file/abc", path: "Never Gonna.mp4", size: 113_129_149, address: .init(url: URL(string: "http://x.debrid.it/dl/1/file")!, name: "Never Gonna.mp4", size: 113_129_149, connections: 8)), "the last answer has no name")
        XCTAssertEqual(desk.questions.last?.form, ["id": "2277564"])
        // Later on it may take a while again, and whoever goes on with a download has to wait for that.
        desk.prepare("POST /v4/link/delayed", #"{"status":"success","data":{"status":1}}"#, #"{"status":"success","data":{"status":2,"link":"http://x.debrid.it/dl/2/file"}}"#)
        let again = try await ad.address(of: saved(file))
        XCTAssertEqual(again.url.absoluteString, "http://x.debrid.it/dl/2/file")
        desk.prepare("POST /v4/link/delayed", #"{"status":"success","data":{"status":3}}"#)
        let failed = await problem { try await ad.look(atLink: ticket) }
        XCTAssertEqual(failed?.kind, .hostDown, "that isn’t worth asking again")
        // It has forgotten its own number, so everything begins again.
        desk.prepare("POST /v4/link/delayed", #"{"status":"error","error":{"code":"DELAYED_INVALID_ID","message":"This delayed ID is invalid"}}"#)
        desk.prepare("POST /v4/link/unlock", #"{"status":"success","data":{"filename":"a.mp4","delayed":5}}"#)
        expect(work(try await ad.look(atLink: ticket)).ticket.contains("delayed=5"), true)

        let item: (String, String) -> String = { #"{"id":"\#($0)","name":"\#($0).bin","url":"https://hoster.test/\#($0)","downloadUrl":"https://dl.x/\#($0)","size":5,"isProcessing":\#($1)}"# }
        let (dl, dlDesk) = try ask(.debridLink, ["POST /downloader/add": [#"{"success":true,"value":[\#(item("a", "false")),\#(item("b", "true"))]}"#], "GET /downloader/list": [#"{"success":true,"value":[\#(item("a", "false")),\#(item("b", "1"))]}"#, #"{"success":true,"value":[\#(item("a", "false")),\#(item("b", "false"))]}"#]])
        let busy = work(try await dl.open(link, password: nil)), still = work(try await dl.look(atLink: busy.ticket))
        XCTAssertEqual(busy.1.stage, .finishing)
        expect(files(try await dl.look(atLink: still.ticket)).map(\.path), ["a.bin", "b.bin"])
        XCTAssertEqual(dlDesk.questions.last?.asked, ["ids": "a,b"])
        // It never shows more than a hundred at once.
        let ids = (0..<130).map { "n\($0)" }, page: (ArraySlice<String>) -> PreparedServer.Reply = { .init(stringLiteral: #"{"success":true,"value":["# + $0.map { item($0, "false") }.joined(separator: ",") + "]}") }
        dlDesk.prepare("GET /downloader/list", page(ids[..<100]), page(ids[100...]))
        expect(files(try await dl.look(atLink: ServiceTicket(["ids": ids.joined(separator: ",")]).text)).map(\.id), ids)
        XCTAssertEqual(dlDesk.questions.suffix(2).map { $0.asked["ids"]?.split(separator: ",").count }, [100, 30])

        // TorBox has to fetch everything first.
        let state: (String) -> PreparedServer.Reply = { .init(200, #"{"success":true,"error":null,"detail":"Web download retrieved successfully.","data":{"id":9,"name":"Rain.mkv","size":1000,"files":[],\#($0)}}"#, ["Retry-After": "61"]) }
        let (tb, tbDesk) = try ask(.torBox, ["POST /webdl/createwebdownload": [#"{"success":true,"error":null,"detail":"Hoster download started.","data":{"hash":"h","webdownload_id":9,"auth_id":"a","jdownloader_id":null,"link_list":["x"]}}"#], "GET /webdl/myitem": [
            state(#""download_state":"downloading","progress":0,"download_speed":0,"download_finished":false,"download_present":false"#), state(#""download_state":"downloading","progress":0.42,"download_speed":2500000,"download_finished":false,"download_present":false"#),
            state(#""download_state":"defragmenting","progress":"0.5""#), state(#""download_state":"completed","progress":1,"download_finished":true,"download_present":false"#),
            #"{"success":true,"error":null,"detail":"","data":{"id":9,"download_state":"completed","download_finished":true,"download_present":true,"files":[{"id":0,"name":"Rain.mkv","size":1000,"short_name":"Rain.mkv"}]}}"#]])
        let begun = work(try await tb.open(link, password: "p&=ä"))
        XCTAssertEqual(begun.ticket, "web=9")
        XCTAssertEqual(tbDesk.questions[0].form, ["link": "https://hoster.test/file/abc", "password": "p&=ä", "details": "true"])
        var steps: [ServiceAnswer.Work] = []
        for _ in 0..<4 { steps.append(work(try await tb.look(atLink: begun.ticket)).1) }
        XCTAssertEqual(steps.map(\.stage), [.fetching, .fetching, .fetching, .finishing])
        XCTAssertEqual(steps.map(\.share), [nil, 0.42, 0.5, nil], "many hosts never say how far it is")
        XCTAssertEqual(steps[1], .init(stage: .fetching, share: 0.42, bytesPerSecond: 2_500_000, name: "Rain.mkv", size: 1000, pause: 5))
        expect(files(try await tb.look(atLink: begun.ticket)), [RemoteFile(id: "0", path: "Rain.mkv", size: 1000, ticket: "web=9")])
        XCTAssertEqual(tbDesk.questions.last?.asked, ["id": "9", "bypass_cache": "true"], "otherwise it is old news")

        // A third status between success and error, which its page doesn't mention.
        let (pm, _) = try ask(.premiumize, ["POST /transfer/directdl": [#"{"status":"deferred","delay":7}"#, #"{"status":"deferred","delay":0}"#, #"{"status":"thinking"}"#, #"{"status":"success","content":[{"path":"a.bin","size":5,"link":"https://x.com/a"}]}"#]])
        let waits = work(try await pm.open(link, password: nil)), hurry = work(try await pm.look(atLink: waits.ticket)), odd = work(try await pm.look(atLink: hurry.ticket))
        XCTAssertEqual([waits.1.pause, hurry.1.pause, odd.1.pause], [7, 2, 0.02])
        expect(files(try await pm.look(atLink: odd.ticket)).map(\.path), ["a.bin"])
        let none = await problem { try await ServiceID.client(.realDebrid, ServiceLine(.realDebrid, key: "k", base: desk.base)).look(atLink: "") }
        XCTAssertEqual(none?.kind, .gone)
    }

    /// Whoever asks for the address of a file may have to wait for it, but not for ever, and can change their mind.
    func testWaiting() async throws {
        let (c, desk) = try ask(.allDebrid, ["POST /v4/link/delayed": [#"{"status":"success","data":{"status":1}}"#], "POST /v4/link/unlock": [#"{"status":"success","data":{"filename":"a.mp4","delayed":5}}"#]]), busy = ServiceAnswer.working(ticket: "delayed=5&link=x", .init(stage: .fetching, pause: 0.02))
        let late = await problem { try await c.wait(for: busy, atMost: 0.1) { try await c.look(atLink: $0) } }
        XCTAssertEqual(late, .init(.later))
        XCTAssertLessThan(desk.questions.count, 8)
        let work = Task { try await c.address(of: RemoteFile(id: "https://hoster.test/a", path: "a", size: nil)) }
        try await Task.sleep(for: .milliseconds(150))
        work.cancel()
        do { _ = try await work.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let asked = desk.questions.count
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(desk.questions.count, asked, "nobody asks any more")
    }

    /// Some hosts can only be reached by way of Premiumize's cloud.
    func testOverTheCloud() async throws {
        let transfer: (String) -> PreparedServer.Reply = { .init(stringLiteral: #"{"status":"success","transfers":[{"id":"other","name":"x","status":"error","message":"no"},{"id":"t1","name":"video.mkv",\#($0),"created_at":1700000000}]}"#) }
        let (pm, desk) = try ask(.premiumize, ["POST /transfer/directdl": [#"{"status":"error","message":"Not here.","code":"service_unsupported"}"#], "POST /transfer/create": [#"{"status":"success","id":"t1","name":"video.mkv"}"#],
                                               "GET /transfer/list": [transfer(#""status":"queued","progress":0,"message":"","folder_id":null,"file_id":null"#), transfer(#""status":"running","progress":"0.42","message":"Downloading from server""#), transfer(#""status":"pondering","progress":9"#), transfer(#""status":"finished","progress":1.0,"folder_id":"f","file_id":"i 1""#)],
                                               "GET /item/details": [#"{"status":"success","id":"i 1","name":"video.mkv","size":123456789,"link":"https://x.energycdn.com/1"}"#, #"{"status":"success","id":"i 1","name":"video.mkv","size":123456789,"link":"https://x.energycdn.com/2"}"#]])
        let begun = work(try await pm.open(link, password: nil))
        XCTAssertEqual(begun.1, .init(stage: .queued, name: "video.mkv", pause: 0.02))
        var steps: [ServiceAnswer.Work] = []
        for _ in 0..<3 { steps.append(work(try await pm.look(atLink: begun.ticket)).1) }
        XCTAssertEqual(steps.map(\.stage), [.queued, .fetching, .fetching])
        XCTAssertEqual(steps.map(\.share), [0, 0.42, 1])
        let file = files(try await pm.look(atLink: begun.ticket))[0]
        XCTAssertEqual([file.id, file.path, file.address?.url.absoluteString], ["i 1", "video.mkv", "https://x.energycdn.com/1"])
        let again = try await pm.address(of: saved(file))
        XCTAssertEqual(again.url.absoluteString, "https://x.energycdn.com/2")
        XCTAssertEqual(desk.questions.last?.asked, ["id": "i 1"])
        // Only this way takes a password.
        _ = try await pm.open(link, password: "secret")
        XCTAssertEqual(desk.questions.last?.path, "/transfer/create")
        XCTAssertEqual(desk.questions.last?.form, ["src": "https://hoster.test/file/abc", "password": "secret"])
        desk.prepare("GET /transfer/list", transfer(#""status":"error","message":"Wrong password""#))
        let wrong = await problem { try await pm.look(atLink: begun.ticket) }
        XCTAssertEqual(wrong, .init(.password, "Wrong password"))
        // A host that goes neither way.
        desk.prepare("POST /transfer/create", #"{"status":"error","message":"Not here either.","code":"service_unsupported"}"#)
        let neither = await problem { try await pm.open(link, password: nil) }
        XCTAssertEqual(neither, .init(.unsupported, "Not here."))
    }

    func testPasswords() async throws {
        // Where a password is needed each time, it is kept with the file.
        let good = #"{"filename":"a.bin","download":"https://x.com/a","link":"https://x.com/a"}"#
        for (id, path, reply, wrong) in [(.realDebrid, "/unrestrict/link", good, .init(403, #"{"error":"invalid_password","error_code":13}"#)), (.allDebrid, "/v4/link/unlock", #"{"status":"success","data":\#(good)}"#, #"{"status":"error","error":{"code":"LINK_PASS_PROTECTED","message":"Link is password protected"}}"#)] as [(ServiceID, String, String, PreparedServer.Reply)] {
            let (c, desk) = try ask(id, ["POST " + path: [.init(stringLiteral: reply)]]), file = files(try await c.open(link, password: "ge heim&=ä"))[0]
            _ = try await c.address(of: saved(file))
            XCTAssertEqual(desk.questions.map { $0.form["password"] }, ["ge heim&=ä", "ge heim&=ä"], "\(id)")
            desk.prepare("POST " + path, wrong)
            let p = await problem("\(id)") { try await c.open(link, password: "no") }
            XCTAssertEqual(p?.kind, .password, "\(id)")
        }
        let (dl, desk) = try ask(.debridLink, ["POST /downloader/add": [#"{"success":true,"value":{"id":"a","name":"a","url":"https://hoster.test/file/abc","downloadUrl":"https://x.com/a"}}"#], "GET /downloader/list": [#"{"success":true,"value":[]}"#]]), file = files(try await dl.open(link, password: "geheim"))[0]
        _ = try await dl.address(of: saved(file))
        XCTAssertEqual(desk.questions.last?.json, ["url": "https://hoster.test/file/abc", "password": "geheim"])
        desk.prepare("POST /downloader/add", .init(400, #"{"success":false,"error":"badFilePassword"}"#))
        let wrong = await problem { try await dl.open(link, password: nil) }
        XCTAssertEqual(wrong?.kind, .password)
        // TorBox has no code for it. It only turns out when it has tried.
        for (words, kind) in [("Password required for this file.", .password), ("The file was removed by its owner.", .gone), ("Hoster is having a bad day.", .hostDown)] as [(String, ServiceProblem.Kind)] {
            let (tb, _) = try ask(.torBox, ["GET /webdl/myitem": [.init(stringLiteral: #"{"success":true,"error":null,"detail":"","data":{"id":9,"download_state":"failed (Hoster Download)","error":"\#(words)","files":[]}}"#)]]), late = await problem { try await tb.look(atLink: "web=9") }
            XCTAssertEqual(late, .init(kind, words))
        }
    }

    func testFolders() async throws {
        let (rd, desk) = try ask(.realDebrid, ["POST /unrestrict/link": [.init(503, #"{"error":"hoster_unsupported","error_code":16}"#), #"{"filename":"Rain 2.bin","download":"https://x.com/2"}"#], "POST /unrestrict/folder": [#"["https://hoster.test/file/1","https://hoster.test/file/2","https://hoster.test/file/3/Name.rar"]"#],
                                               "POST /unrestrict/check": [.init(503, #"{"error":"unavailable_file","error_code":24}"#)]])
        let folder = files(try await rd.open(link, password: nil))
        XCTAssertEqual(folder.map(\.id), ["https://hoster.test/file/1", "https://hoster.test/file/2", "https://hoster.test/file/3/Name.rar"])
        XCTAssertEqual(folder.map(\.path), ["1", "2", "Name.rar"], "it couldn’t find out more")
        let second = try await rd.address(of: saved(folder[1]))
        XCTAssertEqual(second.name, "Rain 2.bin")
        desk.prepare("POST /unrestrict/check", #"{"host":"hoster.test","filename":"Rain.bin","filesize":77,"supported":1}"#)
        desk.prepare("POST /unrestrict/link", .init(503, #"{"error":"unavailable_file","error_code":24}"#))
        let known = files(try await rd.open(link, password: nil))
        XCTAssertEqual(known.map(\.path), ["Rain.bin", "Rain.bin", "Rain.bin"])
        XCTAssertEqual(known.map(\.size), [77, 77, 77])
        // A file that is gone isn't a folder.
        desk.prepare("POST /unrestrict/folder", "[]")
        let gone = await problem { try await rd.open(link, password: nil) }
        XCTAssertEqual(gone?.kind, .gone)

        let (ad, adDesk) = try ask(.allDebrid, ["POST /v4/link/unlock": [#"{"status":"error","error":{"code":"LINK_NOT_SUPPORTED","message":"No."}}"#, #"{"status":"error","error":{"code":"LINK_DOWN","message":"No."}}"#, #"{"status":"success","data":{"link":"https://x.com/b","filename":"b"}}"#],
                                                "POST /v4/link/redirector": [#"{"status":"success","data":{"links":["https:\/\/redirect.alldebrid.com\/m-0-f","https:\/\/redirect.alldebrid.com\/m-1-f"]}}"#, #"{"status":"success","data":{"links":["https:\/\/redirect.alldebrid.com\/m-0-g","https:\/\/redirect.alldebrid.com\/m-1-g"]}}"#],
                                                "POST /v4/link/infos": [#"{"status":"success","data":{"infos":[{"link":"x","filename":"a.txt","size":699400192},{"link":"y","error":{"code":"LINK_DOWN","message":"No."}}]}}"#, #"{"status":"success","data":{"infos":[{"link":"y","filename":"new.txt","size":5},{"link":"x","filename":"a.txt","size":699400192}]}}"#]])
        let two = files(try await ad.open(link, password: nil))
        XCTAssertEqual(two.map(\.path), ["a.txt", "File 2"])
        XCTAssertEqual(two.map(\.id), ["https://redirect.alldebrid.com/m-0-f", "https://redirect.alldebrid.com/m-1-f"])
        XCTAssertEqual(adDesk.questions.last?.form, ["link[0]": "https://redirect.alldebrid.com/m-0-f", "link[1]": "https://redirect.alldebrid.com/m-1-f"])
        // Nobody knows how long these links of its own last. The folder has new ones, but not always in the same order.
        let a = try await ad.address(of: saved(two[0]))
        XCTAssertEqual(a.url.absoluteString, "https://x.com/b")
        XCTAssertEqual(adDesk.questions.last?.form["link"], "https://redirect.alldebrid.com/m-1-g")
        adDesk.prepare("POST /v4/link/unlock", #"{"status":"error","error":{"code":"LINK_DOWN","message":"No."}}"#)
        let other = await problem { try await ad.address(of: saved(two[1])) }
        XCTAssertEqual(other?.kind, .gone, "nobody knows which one that was")

        // A video in several qualities is none of its business.
        adDesk.prepare("POST /v4/link/unlock", #"{"status":"success","data":{"link":"","host":"stream","filename":"Never","filesize":0,"id":"1","streams":[{"id":"140","quality":"mp3"},{"id":"137+140","quality":1080}]}}"#)
        adDesk.prepare("POST /v4/link/redirector", #"{"status":"error","error":{"code":"REDIRECTOR_NOT_SUPPORTED","message":"No."}}"#)
        let video = await problem { try await ad.open(link, password: nil) }
        XCTAssertEqual(video?.kind, .unsupported)

        let (dl, _) = try ask(.debridLink, ["POST /downloader/add": [#"{"success":true,"value":[{"id":"a","name":"a.bin","url":"https://hoster.test/1","downloadUrl":"https://x.com/1"},{"id":"b","name":"../b/ü.bin","url":"https://hoster.test/2","downloadUrl":"https://x.com/2"}]}"#]])
        expect(files(try await dl.open(link, password: nil)).map(\.path), ["a.bin", "ü.bin"])
        // One of them can't be had. That is no reason to wait for ever.
        let (half, _) = try ask(.debridLink, ["POST /downloader/add": [#"{"success":true,"value":[{"id":"a","name":"a.bin","url":"https://hoster.test/1","downloadUrl":"https://x.com/1"},{"id":"b","name":"b.bin","url":"https://hoster.test/2","downloadUrl":null}]}"#]])
        expect(files(try await half.open(link, password: nil)).map { $0.address?.url.absoluteString }, ["https://x.com/1", nil])
    }

    // MARK: - Problems

    /// Every code that means something to us, with the status it comes with.
    func testProblems() async throws {
        typealias Kind = ServiceProblem.Kind
        func check(_ id: ServiceID, _ question: String, _ rest: Replies, _ cases: [(Int, String, Kind)], pause: Double, _ reply: (String) -> String) async throws {
            let (c, desk) = try ask(id, rest)
            for (status, code, kind) in cases {
                desk.prepare(question, .init(status, reply(code)))
                let p = await problem("\(id) \(code)") { try await c.open(link, password: nil) }
                XCTAssertEqual(p?.kind, kind, "\(id) \(code)")
                XCTAssertEqual(p?.pause, kind == .tooFast ? pause : nil, "\(id) \(code)")
            }
        }
        try await check(.realDebrid, "POST /unrestrict/link", ["POST /unrestrict/folder": ["[]"]], [
            (503, "-1", .later), (400, "2", .unsupported), (429, "5", .tooFast), (503, "6", .later), (404, "7", .gone), (401, "8", .key), (403, "9", .premium), (403, "10", .key), (403, "14", .key), (403, "15", .key), (503, "16", .unsupported), (503, "17", .hostDown), (503, "18", .hostLimit), (503, "19", .hostDown), (403, "20", .premium),
            (503, "21", .tooMany), (403, "22", .place), (503, "23", .hostLimit), (503, "24", .gone), (503, "25", .later), (429, "34", .tooFast), (451, "35", .blocked), (503, "36", .hostLimit), (400, "4711", .later), (403, "null", .premium), (451, "null", .blocked), (404, "null", .gone), (500, "\"what?\"", .later),
        ], pause: 60) { #"{"error":"some_thing","error_code":\#($0)}"# }
        try await check(.allDebrid, "POST /v4/link/unlock", ["POST /v4/link/redirector": [#"{"status":"error","error":{"code":"REDIRECTOR_NOT_SUPPORTED"}}"#]], [
            (401, "AUTH_BAD_APIKEY", .key), (401, "AUTH_MISSING_APIKEY", .key), (200, "AUTH_USER_BANNED", .key), (200, "MUST_BE_PREMIUM", .premium), (200, "FREE_TRIAL_LIMIT_REACHED", .premium), (200, "LINK_HOST_NOT_SUPPORTED", .unsupported), (200, "LINK_NOT_SUPPORTED", .unsupported), (200, "LINK_HOST_UNAVAILABLE", .hostDown),
            (200, "LINK_DOWN", .gone), (200, "LINK_HOST_LIMIT_REACHED", .hostLimit), (200, "LINK_TOO_MANY_DOWNLOADS", .tooMany), (200, "LINK_TEMPORARY_UNAVAILABLE", .later), (200, "LINK_HOST_FULL", .later), (200, "MAINTENANCE", .later), (200, "GENERIC", .later), (200, "LINK_ERROR", .later), (200, "LINK_PASS_PROTECTED", .password),
            (200, "NO_SERVER", .place), (200, "AUTH_BLOCKED", .place), (200, "404", .unsupported), (200, "BRAND_NEW", .later), (429, "BRAND_NEW", .tooFast), (503, "BRAND_NEW", .tooFast),
        ], pause: 60) { #"{"status":"error","error":{"code":"\#($0)","message":"Some words."}}"# }
        try await check(.debridLink, "POST /downloader/add", [:], [
            (401, "badToken", .key), (403, "unverifiedEmail", .key), (403, "accountLocked", .key), (403, "notFreeHost", .premium), (503, "freeServerOverload", .premium), (400, "hostNotValid", .unsupported), (400, "badFileUrl", .unsupported), (400, "badArguments", .unsupported), (503, "maintenanceHost", .hostDown), (503, "noServerHost", .hostDown),
            (404, "fileNotFound", .gone), (503, "fileNotAvailable", .later), (500, "notDebrid", .later), (500, "internalError", .later), (400, "badFilePassword", .password), (403, "maxLinkHost", .hostLimit), (403, "maxDataHost", .hostLimit), (403, "maxLink", .limit), (403, "maxData", .limit), (429, "floodDetected", .tooFast), (403, "maxTransfer", .tooMany),
            (403, "maxSimultaneousFilesHost", .tooMany), (451, "infringingFile", .blocked), (403, "serverNotAllowed", .place), (400, "brandNew", .later), (429, "brandNew", .tooFast),
        ], pause: 3600) { #"{"success":false,"error":"\#($0)"}"# }
        try await check(.torBox, "POST /webdl/createwebdownload", [:], [
            (401, "NO_AUTH", .key), (401, "BAD_TOKEN", .key), (403, "AUTH_ERROR", .key), (503, "AUTH_UNAVAILABLE", .later), (403, "PLAN_RESTRICTED_FEATURE", .premium), (403, "UPGRADE_REQUIRED", .premium), (400, "DOWNLOAD_TOO_LARGE", .unsupported), (400, "UNSUPPORTED_SITE", .unsupported), (400, "URL_NOT_ALLOWED", .unsupported), (400, "INVALID_OPTION", .unsupported), (400, "INVALID_LINK", .unsupported), (400, "BOZO_TORRENT", .unsupported), (400, "TOO_MUCH_DATA", .unsupported),
            (503, "TEMPORARILY_DISABLED", .hostDown), (503, "LINK_OFFLINE", .gone), (429, "DOWNLOAD_LIMIT_REACHED", .hostLimit), (429, "DAILY_BANDWIDTH_LIMIT_EXCEEDED", .limit), (429, "MONTHLY_LIMIT", .limit), (429, "COOLDOWN_LIMIT", .limit), (429, "ACTIVE_LIMIT", .tooMany), (400, "DIFF_ISSUE", .tooMany), (429, "RATE_LIMIT_EXCEEDED", .tooFast),
            (500, "UNKNOWN_ERROR", .later), (503, "DATABASE_ERROR", .later), (500, "DOWNLOAD_SERVER_ERROR", .later), (503, "NO_SERVERS_AVAILABLE_ERROR", .later), (403, "ITEM_NOT_ALLOWED", .blocked), (418, "BRAND_NEW", .later), (429, "BRAND_NEW", .later),
        ], pause: 60) { #"{"success":false,"error":"\#($0)","detail":"Some words.","data":[{"loc":["x"]}]}"# }
        try await check(.premiumize, "POST /transfer/directdl", ["POST /transfer/create": [#"{"status":"error","message":"No.","code":"service_unsupported"}"#]], [
            (200, "authentication_failed", .key), (200, "permission_denied", .key), (200, "service_unsupported", .unsupported), (200, "invalid_request", .unsupported), (200, "permanent_error", .unsupported), (200, "service_down", .hostDown), (200, "not_found", .gone), (200, "service_limit_reached", .hostLimit), (200, "account_limit_reached", .limit),
            (200, "rate_limit_reached", .tooFast), (200, "link_generation_failed", .later), (200, "transient_error", .later), (200, "semi_permanent_error", .later), (500, "unknown_error", .later), (200, "brand_new", .later),
        ], pause: 60) { #"{"status":"error","message":"Some words.","code":"\#($0)"}"# }
    }

    func testMoreAboutProblems() async throws {
        // Older answers of Premiumize have no code for this. And one of its codes means two things.
        let (pm, desk) = try ask(.premiumize, ["POST /transfer/directdl": [#"{"status":"error","message":"Account not premium."}"#], "POST /cache/check": [#"{"status":"success","response":[false],"filename":[null],"filesize":[0]}"#], "POST /transfer/create": [#"{"status":"error","message":"Limit.","code":"account_limit_reached"}"#], "GET /account/info": [#"{"status":"success","limit_used":0.42}"#, #"{"status":"success","limit_used":1}"#]])
        var kinds = [await problem { try await pm.open(link, password: nil) }?.kind]
        for _ in 0..<2 { kinds.append(await problem { try await pm.add(magnet) }?.kind) }
        XCTAssertEqual(kinds, [.premium, .tooMany, .limit])
        XCTAssertEqual(desk.questions.count, 7)
        // What others have seen it say, without a code or with one that stands for two things. Nobody should have to wait for what won't pass.
        let limit = #","code":"account_limit_reached""#
        for (words, code, kind) in [("Please purchase premium membership or activate free mode.", #","error":"topup_required""#, .premium), ("Not logged in.", "", .key), ("Error: file not found", "", .gone), ("Fair use limit reached!", "", .limit), ("Fair use limit reached!", limit, .limit),
                                    ("You already have a maximum of 25 active downloads in progress!", limit, .tooMany), ("Limit.", limit, .tooMany), ("Something else.", "", .later)] as [(String, String, ServiceProblem.Kind)] {
            let (c, _) = try ask(.premiumize, ["POST /transfer/directdl": [.init(stringLiteral: #"{"status":"error","message":"\#(words)"\#(code)}"#)], "GET /account/info": [#"{"status":"success","limit_used":0.997}"#]]), p = await problem(words) { try await c.open(link, password: nil) }
            XCTAssertEqual(p?.kind, kind, words + code)
        }
        // Some hosts only go the way over the cloud, and a list of links isn't a file.
        let (cloud, way) = try ask(.premiumize, ["POST /transfer/directdl": [#"{"status":"error","message":"content not in cache"}"#], "POST /transfer/create": [#"{"status":"success","id":"t1","name":"a"}"#, #"{"status":"success","type":"container","content":["https://hoster.test/1","https://hoster.test/2"]}"#]])
        expect(work(try await cloud.open(link, password: nil)).1.stage, .queued)
        let list = await problem { try await cloud.open(link, password: nil) }
        XCTAssertEqual([list?.kind.rawValue, "\(way.questions.count)"], ["unsupported", "4"])

        // How long to wait, if they say so.
        for (reply, expected) in [(.init(429, #"{"success":false,"error":"RATE_LIMIT_EXCEEDED","detail":"60 per 1 hour","data":null}"#, ["Retry-After": "1800"]), .init(.tooFast, "60 per 1 hour", pause: 1800)), (.init(429, #"{"success":false,"error":"RATE_LIMIT_EXCEEDED","detail":"60 per 1 hour","data":null}"#), .init(.tooFast, "60 per 1 hour", pause: 600)),
                                  (.init(429, #"{"success":false,"error":"RATE_LIMIT_EXCEEDED","detail":"300 per 1 minute","data":null}"#, ["Retry-After": "0"]), .init(.tooFast, "300 per 1 minute", pause: 2)), (.init(500, #"{"success":false,"error":"DOWNLOAD_SERVER_ERROR","detail":"Please try again in about 10 minutes.","data":null}"#, ["Retry-After": "61"]), .init(.later, "Please try again in about 10 minutes.", pause: 600)),
                                  (.init(429, #"{"success":false,"error":"COOLDOWN_LIMIT","detail":"You have a cooldown.","data":{"cooldown_until":"2026-01-01T00:00:00Z","current_time":"2025-12-31T12:00:00Z"}}"#, ["Retry-After": "61"]), .init(.limit, "You have a cooldown.", pause: 43200))] as [(PreparedServer.Reply, ServiceProblem)] {
            let (tb, _) = try ask(.torBox, ["POST /webdl/createwebdownload": [reply]]), p = await problem { try await tb.open(link, password: nil) }
            XCTAssertEqual(p, expected, reply.text)
        }
        // Whatever isn't an answer at all.
        for id in ServiceID.allCases {
            let desk = try PreparedServer(), c = client(id, desk), question = ["real-debrid": "GET /user", "alldebrid": "GET /v4/user", "debrid-link": "GET /account/infos", "torbox": "GET /user/me", "premiumize": "GET /account/info"][id.rawValue]!
            for (reply, kind) in [(.init(200, "<html>Please log in to use this Wi-Fi.</html>"), .network), (.init(302, "", ["Location": "http://portal.test/"]), .network), (.init(502, "<html>Bad gateway"), .later), (.init(403, "<html>"), .later), (.init(429, "slow down"), .tooFast), (.init(401, ""), .key)] as [(PreparedServer.Reply, ServiceProblem.Kind)] {
                desk.prepare(question, reply)
                let p = await problem("\(id) \(reply)") { try await c.account() }
                XCTAssertEqual(p?.kind, kind, "\(id) \(reply)")
            }
            let nobody = ServiceID.client(id, ServiceLine(id, key: "my-key", base: URL(string: "http://127.0.0.1:9")!)), p = await problem { try await nobody.account() }
            XCTAssertEqual(p, .init(.network), "\(id)")
        }
    }

    /// Where Downpour knows more than the service says, people get to read that.
    func testWhatPeopleRead() {
        for (kind, words, message) in [(.gone, "Real-Debrid has found a virus in this torrent.", "Real-Debrid has found a virus in this torrent."), (.gone, "No such torrent for this user.", "Real-Debrid says that the file isn’t there any more."), (.gone, nil, "Real-Debrid says that the file isn’t there any more."), (.unsupported, "Bad link", "Real-Debrid can’t fetch this.")] as [(ServiceProblem.Kind, String?, String)] {
            XCTAssertEqual(ServiceRefusal(.realDebrid, ServiceProblem(kind, words)).message, message)
        }
    }

    /// What it means for a service if its own servers say no, or nothing at all.
    func testWhoseFaultItIs() {
        for (error, kind) in [(.network("No answer."), .network), (.http(429), .later), (.http(500), .later), (.http(502), .later), (.http(503), .later), (.http(504), .later), (.http(404), .gone), (.http(410), .gone), (.linkExpired(403), .gone), (.cannotResume, .gone)] as [(DownloadError, ServiceProblem.Kind)] { XCTAssertEqual(ServiceDownload.problem(error).kind, kind, "\(error)") }
    }

    // MARK: - Torrents

    private static func bencoded(_ value: Any) -> Data {
        switch value {
        case let n as Int: Data("i\(n)e".utf8)
        case let s as String: Data("\(s.utf8.count):".utf8) + Data(s.utf8)
        case let l as [Any]: l.reduce(Data("l".utf8)) { $0 + bencoded($1) } + Data("e".utf8)
        case let d as [String: Any]: d.sorted { $0.key < $1.key }.reduce(Data("d".utf8)) { $0 + bencoded($1.key) + bencoded($1.value) } + Data("e".utf8)
        default: Data()
        }
    }
    private let info: [String: Any] = ["name": "Wetter in Köln", "piece length": 16384, "pieces": String(repeating: "x", count: 20), "files": [["length": 50000, "path": ["Staffel 1", "Regen.bin"]] as [String: Any], ["length": 1234, "path": ["Grüße.txt"]]]]
    private var torrent: TorrentSource { .file(Self.bencoded(["announce": "http://tracker.test/", "info": info, "url-list": [String]()] as [String: Any]), name: "Köln.torrent") }

    func testWhatATorrentIsKnownBy() throws {
        XCTAssertEqual(magnet.hash, "842783e3005495d5d1637f5364b59343c7844707")
        // As the pretend server works it out, which has its own way of reading such a file.
        XCTAssertEqual(torrent.hash, "d0d0b012b42966a15bc7ae27004235b970e835aa")
        XCTAssertEqual(torrent.magnet?.absoluteString, "magnet:?xt=urn:btih:d0d0b012b42966a15bc7ae27004235b970e835aa&dn=K%C3%B6ln")
        XCTAssertNil(TorrentSource.magnet(URL(string: "magnet:?xt=urn:btmh:1220abc")!).hash)
        guard case .file(let good, _) = torrent else { return XCTFail() }
        for bad in [Data(), Data("d".utf8), Data("<html>".utf8), good.dropLast(60), Data("d4:info".utf8), Data("d4:infoi5".utf8), Data("d99999999999999999999:x".utf8), Data("d4:infol".utf8) + Data(repeating: 108, count: 100_000), Data("i1e".utf8), Data("d-1:xe".utf8)] { XCTAssertNil(TorrentSource.file(bad, name: "x").hash) }
        // Not at the beginning of its memory.
        XCTAssertEqual(TorrentSource.file((Data([1, 2, 3]) + good).dropFirst(3), name: "x").hash, torrent.hash)
    }

    func testTorrentsOfRealDebrid() async throws {
        let info: (String) -> PreparedServer.Reply = { .init(stringLiteral: #"{"id":"T1","filename":"Rain","original_filename":"Rain","hash":"842783e3005495d5d1637f5364b59343c7844707","bytes":30,"original_bytes":60,"host":"real-debrid.com","split":2000,\#($0)}"#) }
        let list = #""files":[{"id":1,"path":"/Season 1/Rain 1.mkv","bytes":10,"selected":1},{"id":2,"path":"/Season 1/../Grüße.txt","bytes":"30","selected":0},{"id":3,"path":"/Rain 3.mkv","bytes":20,"selected":1}]"#
        let (rd, desk) = try ask(.realDebrid, ["POST /torrents/addMagnet": [.init(201, #"{"id":"T1","uri":"https://api.real-debrid.com/rest/1.0/torrents/info/T1"}"#)], "POST /torrents/selectFiles/T1": [.init(204), .init(202)], "GET /torrents/info/T1": [
            #"{"id":"T1","filename":"Magnet","original_filename":"Magnet","hash":"842783e3005495d5d1637f5364b59343c7844707","bytes":0,"original_bytes":0,"progress":0,"status":"magnet_conversion","files":[],"links":[],"seeders":3}"#, .init(stringLiteral: "[" + info(#""progress":0,"status":"waiting_files_selection",\#(list),"links":[]"#).text + "]"), info(#""progress":0,"status":"queued",\#(list),"links":[]"#),
            info(#""progress":42.5,"status":"downloading","speed":12000000,"seeders":7,\#(list),"links":[]"#), info(#""progress":0,"status":"downloading","speed":0,"seeders":0,\#(list),"links":[]"#), info(#""progress":100,"status":"compressing","speed":0,\#(list),"links":[]"#), info(#""progress":3,"status":"uploading","speed":5,\#(list),"links":[]"#),
            info(#""progress":77,"status":"hibernating",\#(list),"links":[]"#), info(#""progress":100,"status":"downloaded",\#(list),"links":["https://real-debrid.com/d/AAAAAAAAAAAAA","https://real-debrid.com/d/BBBBBBBBBBBBB"],"ended":"2026-01-01T00:00:00.000Z""#),
        ], "POST /unrestrict/link": [#"{"filename":"Rain 3.mkv","filesize":20,"download":"https://x.download.real-debrid.com/d/3","chunks":16}"#]])
        let ticket = try await rd.add(magnet), looking = work(try await rd.look(atTorrent: ticket)).1
        XCTAssertEqual(desk.questions[0].form, ["magnet": "magnet:?xt=urn:btih:842783E3005495D5D1637F5364B59343C7844707&dn=Rain"])
        XCTAssertEqual(looking, .init(stage: .looking, pause: 3), "it calls all of them “Magnet” until it knows more")
        guard case .choice(let same, let choice) = try await rd.look(atTorrent: ticket) else { return XCTFail() }
        XCTAssertEqual(choice, [RemoteFile(id: "1", path: "Rain/Season 1/Rain 1.mkv", size: 10, ticket: same), RemoteFile(id: "2", path: "Rain/Season 1/Grüße.txt", size: 30, ticket: same), RemoteFile(id: "3", path: "Rain/Rain 3.mkv", size: 20, ticket: same)])
        try await rd.choose(["1", "3"], of: ticket)
        XCTAssertEqual(desk.questions.last?.form, ["files": "1,3"])
        try await rd.choose([], of: ticket)
        XCTAssertEqual(desk.questions.last?.form, ["files": "all"])
        var steps: [ServiceAnswer.Work] = []
        for _ in 0..<6 { steps.append(work(try await rd.look(atTorrent: ticket)).1) }
        XCTAssertEqual(steps.map(\.stage), [.queued, .fetching, .stalled, .finishing, .finishing, .fetching])
        XCTAssertEqual(steps[1], .init(stage: .fetching, share: 0.425, bytesPerSecond: 12_000_000, name: "Rain", size: 30, pause: 5))
        XCTAssertEqual(steps[4].share, 0.03, "it counts from 0 again when it stores the files")
        let ready = files(try await rd.look(atTorrent: ticket))
        XCTAssertEqual(ready, [RemoteFile(id: "https://real-debrid.com/d/AAAAAAAAAAAAA", path: "Rain/Season 1/Rain 1.mkv", size: 10, ticket: ticket), RemoteFile(id: "https://real-debrid.com/d/BBBBBBBBBBBBB", path: "Rain/Rain 3.mkv", size: 20, ticket: ticket)], "the same paths as before")
        // It is called like its only chosen file then. The folder keeps the name of the torrent.
        desk.prepare("GET /torrents/info/T1", .init(stringLiteral: info(#""status":"downloaded",\#(list.replacingOccurrences(of: #""bytes":20,"selected":1"#, with: #""bytes":20,"selected":0"#)),"links":["https://real-debrid.com/d/A"]"#).text.replacingOccurrences(of: #""filename":"Rain""#, with: #""filename":"Rain 1.mkv""#)))
        let alone = files(try await rd.look(atTorrent: ticket))
        XCTAssertEqual(alone.map(\.path), ["Rain/Season 1/Rain 1.mkv"])
        XCTAssertEqual(alone[0].address?.connections, 16, "it has been opened already, to see what it is")
        // What nobody can play is packed, even if it is a single file. That must not be called like what is in it.
        desk.prepare("POST /unrestrict/link", #"{"filename":"Rain 1.rar","filesize":33,"download":"https://x.download.real-debrid.com/d/5"}"#)
        expect(files(try await rd.look(atTorrent: ticket)).map { "\($0.path) \($0.size ?? 0)" }, ["Rain 1.rar 33"])
        desk.prepare("POST /unrestrict/link", #"{"filename":"Rain 3.mkv","filesize":20,"download":"https://x.download.real-debrid.com/d/3","chunks":16}"#)
        let address = try await rd.address(of: saved(ready[1]))
        XCTAssertEqual(address.connections, 16)
        XCTAssertEqual(desk.questions.last?.form, ["link": "https://real-debrid.com/d/BBBBBBBBBBBBB"])

        // It has packed everything into one, and only the link knows what that is called.
        desk.prepare("GET /torrents/info/T1", info(#""status":"downloaded",\#(list),"links":["https://real-debrid.com/d/CCCCCCCCCCCCC"]"#))
        desk.prepare("POST /unrestrict/link", #"{"filename":"Rain.rar","filesize":33,"download":"https://x.download.real-debrid.com/d/4"}"#, .init(503, #"{"error_code":19}"#))
        expect(files(try await rd.look(atTorrent: ticket)).map { "\($0.path) \($0.size ?? 0)" }, ["Rain.rar 33"])
        // It can't say what this one is, and one link for two files may only be the first of them. That has to do after a minute.
        let few = work(try await rd.look(atTorrent: ticket)), opened = desk.questions.filter { $0.path == "/unrestrict/link" }.count
        XCTAssertEqual(few.1, .init(stage: .finishing, name: "Rain", size: 30, pause: 5))
        expect(work(try await rd.look(atTorrent: few.ticket)).ticket, few.ticket)
        XCTAssertEqual(desk.questions.filter { $0.path == "/unrestrict/link" }.count, opened, "each time counts")
        expect(files(try await rd.look(atTorrent: ticket + "&short=\(Int(Date().timeIntervalSince1970) - 61)")).map(\.path), ["Rain (1)"])
        desk.prepare("GET /torrents/info/T1", info(#""status":"downloaded",\#(list),"links":["https://real-debrid.com/d/A","https://real-debrid.com/d/B"]"#))
        expect(files(try await rd.look(atTorrent: few.ticket)).map(\.path), ["Rain/Season 1/Rain 1.mkv", "Rain/Rain 3.mkv"])
        // Fair use is about hosts, and what comes out of a torrent has none.
        desk.prepare("POST /unrestrict/link", .init(503, #"{"error":"fair_usage_limit","error_code":36}"#))
        let enough = await problem { try await rd.address(of: saved(ready[1])) }
        XCTAssertEqual(enough?.kind, .limit)
        // Failures, and things that aren't.
        for state in ["magnet_error", "error", "dead", "virus"] {
            desk.prepare("GET /torrents/info/T1", info(#""status":"\#(state)""#))
            let p = await problem(state) { try await rd.look(atTorrent: ticket) }
            XCTAssertEqual(p?.kind, .gone, state)
        }
        desk.prepare("GET /torrents/info/T1", .init(404, #"{"error":"unknown_ressource","error_code":7}"#))
        let gone = await problem { try await rd.look(atTorrent: ticket) }
        XCTAssertEqual(gone?.kind, .gone)
        desk.prepare("POST /torrents/selectFiles/T1", .init(404, #"{"error":"parameter_missing","error_code":1}"#))
        let early = await problem { try await rd.choose(["1"], of: ticket) }
        XCTAssertEqual(early, .init(.later, pause: 5))
        desk.prepare("POST /torrents/addMagnet", .init(403, #"{"error":"permission_denied","error_code":9}"#))
        let free = await problem { try await rd.add(magnet) }
        XCTAssertEqual(free?.kind, .premium)
        // The same one is there already.
        desk.prepare("POST /torrents/addMagnet", .init(503, #"{"error":"torrent_already_active","error_code":33}"#))
        desk.prepare("GET /torrents", #"[{"id":"T8","hash":"aa"},{"id":"T9","hash":"842783E3005495D5D1637F5364B59343C7844707"}]"#)
        let found = try await rd.add(magnet)
        XCTAssertEqual(found, "torrent=T9", "it wasn’t Downpour that has added it")

        // A file goes there as it is. If that isn't right, there is another way.
        desk.prepare("PUT /torrents/addTorrent", .init(201, #"{"id":"T2"}"#), .init(400, #"{"error":"torrent_file_invalid","error_code":30}"#), .init(201, #"{"id":"T3"}"#), .init(400, #"{"error":"torrent_file_invalid","error_code":30}"#))
        for expected in ["T2", "T3"] { let t = try await rd.add(torrent); XCTAssertEqual(ServiceTicket(t)["torrent"], expected) }
        let puts = desk.questions.filter { $0.method == "PUT" }
        XCTAssertEqual(puts.map { $0.body.hasPrefix("d8:announce") }, [true, true, false])
        XCTAssertTrue(puts[2].headers["content-type"]?.hasPrefix("multipart/form-data") == true)
        let bad = await problem { try await rd.add(torrent) }
        XCTAssertEqual(bad?.kind, .gone)
    }

    /// Somebody has copied three of them. If they all came at once, Real-Debrid would refuse them.
    func testTorrentsOneAfterTheOther() async throws {
        let (_, desk) = try ask(.realDebrid, ["POST /torrents/addMagnet": [.init(201, #"{"id":"T1"}"#)]])
        var c = RealDebrid(ServiceLine(.realDebrid, key: "my-key", base: desk.base)); c.pace = 0.5
        let rd = c, magnet = magnet, begun = Date()
        var after: [Double] = []
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<3 { group.addTask { _ = try await rd.add(magnet) } }
            while try await group.next() != nil { after.append(Date().timeIntervalSince(begun)) }
        }
        for (n, seconds) in after.enumerated() { XCTAssertEqual(seconds, 0.5 * Double(n), accuracy: 0.4) }
        XCTAssertEqual(desk.questions.count, 3)
    }

    /// Whoever has been paused or removed doesn't want a turn any more. The others don't have to wait for it.
    func testThoseWhoLeaveTheLine() async throws {
        let turns = Turns()
        try await turns.take("a", every: 2)
        let begun = Date(), waiting = (0..<5).map { _ in Task { try await turns.take("a", every: 2) } }
        try await Task.sleep(for: .milliseconds(200))
        waiting.forEach { $0.cancel() }
        for t in waiting { do { try await t.value; XCTFail("had a turn") } catch { XCTAssertTrue(error is CancellationError) } }
        try await turns.take("a", every: 2)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 7, "waited for those who had gone")
        // Everybody else goes in the order in which they have come, and never two at once. On the main actor, they really come one after the other.
        let order = Order(), since = Date()
        let line = (0..<4).map { n in Task { @MainActor in try await turns.take("b", every: 0.4); await order.add(n) } }
        for t in line { try await t.value }
        let (who, when) = await (order.who, order.when)
        XCTAssertEqual(who, [0, 1, 2, 3])
        for (n, at) in when.enumerated() { XCTAssertGreaterThan(at.timeIntervalSince(since), 0.4 * Double(n) - 0.05) }
    }
    private actor Order { var who: [Int] = [], when: [Date] = []; func add(_ n: Int) { who.append(n); when.append(Date()) } }

    func testTorrentsOfAllDebrid() async throws {
        let state: (String) -> PreparedServer.Reply = { .init(stringLiteral: #"{"status":"success","data":{"magnets":{"id":123456,\#($0)}}}"#) }
        let (ad, desk) = try ask(.allDebrid, [
            "POST /v4/magnet/upload": [#"{"status":"success","data":{"magnets":[{"magnet":"x","hash":"8427","name":"Rain","size":875773970,"ready":false,"id":123456}]}}"#, #"{"status":"success","data":{"magnets":[{"magnet":"6be4","error":{"code":"MAGNET_INVALID_URI","message":"Magnet is not valid"}}]}}"#, #"{"status":"success","data":{"magnets":[{"error":{"code":"MAGNET_TOO_MANY_ACTIVE","message":"Already have maximum allowed active magnets (30)"}}]}}"#],
            "POST /v4/magnet/upload/file": [#"{"status":"success","data":{"files":[{"file":"Köln.torrent","name":"Köln","size":5,"hash":"d0","ready":true,"id":"77"}]}}"#],
            "POST /v4.1/magnet/status": [
                state(#""filename":"noname","size":0,"status":"Downloading","statusCode":1,"downloaded":0,"seeders":0,"downloadSpeed":0"#), state(#""filename":"Rain","size":1000,"status":"In Queue","statusCode":0"#), state(#""filename":"Rain","size":1000,"status":"Downloading","statusCode":1,"downloaded":255,"uploaded":0,"seeders":7,"downloadSpeed":18874368"#),
                state(#""filename":"Rain","size":1000,"status":"Downloading","statusCode":"1","downloaded":255,"seeders":0,"downloadSpeed":0"#), state(#""filename":"Rain","size":1000,"status":"Uploading","statusCode":3,"downloaded":1000,"uploaded":500"#), state(#""filename":"Rain","size":1000,"status":"Meditating","statusCode":99"#),
                #"{"status":"success","data":{"magnets":[{"id":5,"statusCode":1},{"id":123456,"filename":"Rain","size":1000,"status":"Ready","statusCode":4,"uploadDate":1657133868,"completionDate":1657133968}]}}"#],
            "POST /v4/magnet/files": [#"""
            {"status":"success","data":{"magnets":[{"id":"123456","files":[{"n":"Subfolder","e":[{"n":"subfile.txt","s":112345,"l":"https://alldebrid.com/f/a"},{"n":"Sub-sub folder","e":[{"n":"tief ü.txt","s":"456","l":"https://alldebrid.com/f/b"}]},{"n":"empty","e":[]}]},{"n":"other.txt","s":0,"l":"https://alldebrid.com/f/c"}]}]}}
            """#],
            "POST /v4/link/unlock": [#"{"status":"success","data":{"link":"https://x.alld.io/b","filename":"tief ü.txt","filesize":456}}"#],
        ])
        let ticket = try await ad.add(magnet)
        XCTAssertEqual(desk.questions[0].form, ["magnets[]": "magnet:?xt=urn:btih:842783E3005495D5D1637F5364B59343C7844707&dn=Rain"])
        var steps: [ServiceAnswer.Work] = []
        for _ in 0..<6 { steps.append(work(try await ad.look(atTorrent: ticket)).1) }
        XCTAssertEqual(steps.map(\.stage), [.looking, .queued, .fetching, .stalled, .finishing, .fetching], "it can stand at nothing for a long time, and that isn’t a failure")
        XCTAssertEqual(steps[2], .init(stage: .fetching, share: 0.255, bytesPerSecond: 18_874_368, name: "Rain", size: 1000, pause: 0.02))
        XCTAssertNil(steps[0].name, "that isn’t what it is called")
        XCTAssertEqual(steps[4].share, 0.5, "another number counts when it stores the files")
        XCTAssertEqual(desk.questions.last?.form, ["id": "123456"])
        let ready = files(try await ad.look(atTorrent: ticket))
        XCTAssertEqual(ready, [RemoteFile(id: "https://alldebrid.com/f/a", path: "Rain/Subfolder/subfile.txt", size: 112_345, ticket: ticket), RemoteFile(id: "https://alldebrid.com/f/b", path: "Rain/Subfolder/Sub-sub folder/tief ü.txt", size: 456, ticket: ticket), RemoteFile(id: "https://alldebrid.com/f/c", path: "Rain/other.txt", size: nil, ticket: ticket)])
        let address = try await ad.address(of: saved(ready[1]))
        XCTAssertEqual(address.url.absoluteString, "https://x.alld.io/b")
        XCTAssertEqual(desk.questions.last?.form, ["link": "https://alldebrid.com/f/b"])

        let bad = await problem { try await ad.add(magnet) }, many = await problem { try await ad.add(magnet) }
        XCTAssertEqual([bad, many], [.init(.gone, "Magnet is not valid"), .init(.tooMany, "Already have maximum allowed active magnets (30)")])
        let file = try await ad.add(torrent)
        XCTAssertEqual(ServiceTicket(file)["torrent"], "77")
        XCTAssertTrue(desk.questions.last?.body.contains("name=\"files[]\"; filename=\"Köln.torrent\"") == true)
        for code in 5...15 {
            desk.prepare("POST /v4.1/magnet/status", state(#""status":"No peer after 30 minutes","statusCode":\#(code)"#))
            let p = await problem { try await ad.look(atTorrent: ticket) }
            XCTAssertEqual(p, .init(.gone, "No peer after 30 minutes"))
        }
        // It doesn't know it, says nothing, or speaks of another one.
        desk.prepare("POST /v4.1/magnet/status", #"{"status":"error","error":{"code":"MAGNET_INVALID_ID","message":"This magnet ID does not exists or is invalid"}}"#, #"{"status":"success","data":{"magnets":[]}}"#, #"{"status":"success","data":{"magnets":[{"id":5,"statusCode":4}]}}"#)
        for _ in 0..<3 { let p = await problem { try await ad.look(atTorrent: ticket) }; XCTAssertEqual(p?.kind, .gone) }
        // It is ready a little earlier than the links to its files. Those that still have none after a minute never get one.
        desk.prepare("POST /v4.1/magnet/status", state(#""filename":"Rain","status":"Ready","statusCode":4,"files":[{"n":"a.txt","s":1,"l":"https://alldebrid.com/f/a"},{"n":"Sub","e":[{"n":"b.txt","s":2,"l":""}]}]"#))
        desk.prepare("POST /v4/magnet/files", #"{"status":"success","data":{"magnets":[{"id":"123456","files":[{"n":"a.txt","s":1,"l":"https://alldebrid.com/f/a"},{"n":"Sub","e":[{"n":"b.txt","s":2}]}]}]}}"#)
        let early = work(try await ad.look(atTorrent: ticket))
        XCTAssertEqual(early.1.stage, .finishing)
        expect(work(try await ad.look(atTorrent: early.ticket)).ticket, early.ticket)
        expect(files(try await ad.look(atTorrent: ticket + "&short=\(Int(Date().timeIntervalSince1970) - 61)")).map(\.path), ["a.txt"])
        // The files can come along at once.
        desk.prepare("POST /v4.1/magnet/status", state(#""filename":"Rain","status":"Ready","files":[{"n":"a.txt","s":1,"l":"https://alldebrid.com/f/a"}]"#))
        expect(files(try await ad.look(atTorrent: ticket)).map(\.path), ["a.txt"])
        let asked = desk.questions.count
        try await ad.choose(["1"], of: ticket)
        XCTAssertEqual(desk.questions.count, asked, "it always fetches everything")
    }

    /// It is finished, and there is nothing to fetch. That can take some minutes, or stay like that for ever.
    func testATorrentThatIsDoneWithoutAnyFiles() async throws {
        let now = Int(Date().timeIntervalSince1970)
        let cases: [(ServiceID, Replies)] = [
            (.realDebrid, ["GET /torrents/info/1": [#"{"id":"1","filename":"Rain","status":"downloaded","files":[{"id":1,"path":"/a.mkv","bytes":5,"selected":1},{"id":2,"path":"/b.mkv","bytes":5,"selected":1}],"links":[]}"#]]),
            (.realDebrid, ["GET /torrents/info/1": [#"{"id":"1","filename":"Rain","status":"downloaded","files":[],"links":[]}"#]]),
            (.allDebrid, ["POST /v4.1/magnet/status": [#"{"status":"success","data":{"magnets":{"id":1,"filename":"Rain","size":5,"statusCode":4,"files":[{"n":"a.mkv","s":5,"l":""}]}}}"#], "POST /v4/magnet/files": [#"{"status":"success","data":{"magnets":[{"id":"1","files":[{"n":"a.mkv","s":5}]}]}}"#]]),
            (.allDebrid, ["POST /v4.1/magnet/status": [#"{"status":"success","data":{"magnets":{"id":1,"filename":"Rain","size":5,"statusCode":4}}}"#], "POST /v4/magnet/files": [#"{"status":"success","data":{"magnets":[{"id":"1","files":[{"n":"Empty","e":[]}]}]}}"#]]),
            (.debridLink, ["GET /seedbox/activity": [#"{"success":true,"value":{"1":{"status":100,"downloadPercent":100,"files":[100]}}}"#], "GET /seedbox/list": [#"{"success":true,"value":[{"id":"1","name":"Rain","status":100,"downloadPercent":100,"files":[{"id":"1-1","name":"a.mkv","size":5,"downloadUrl":"","downloadPercent":100}]}]}"#]]),
            (.torBox, ["GET /torrents/myitem": [#"{"success":true,"error":null,"data":{"id":1,"name":"Rain","download_state":"cached","download_finished":true,"download_present":true,"files":[]}}"#]]),
        ]
        for (id, replies) in cases {
            let (c, _) = try ask(id, replies), early = work(try await c.look(atTorrent: "torrent=1"))
            XCTAssertEqual(early.1.stage, .finishing, "\(id)")
            expect(work(try await c.look(atTorrent: early.ticket)).ticket, early.ticket, "\(id)")
            // For some of the files, a minute is enough. As long as there are none at all, there is no hurry.
            expect(work(try await c.look(atTorrent: "torrent=1&short=\(now - 120)")).1.stage, .finishing, "\(id)")
            let never = await problem("\(id)") { try await c.look(atTorrent: "torrent=1&short=\(now - 400)") }
            XCTAssertEqual(never?.kind, .gone, "\(id)")
            XCTAssertEqual(ServiceRefusal(id, never!).message, "\(id.name) says that it is done, but has no files for you. Trying again adds it once more.")
        }
        // Each link that is added is a sign that there are more to come, so the minute begins again.
        let (rd, desk) = try ask(.realDebrid, [:]), info: (String) -> PreparedServer.Reply = { .init(stringLiteral: #"{"id":"1","filename":"Rain","status":"downloaded","files":[{"id":1,"path":"/a.mkv","bytes":5,"selected":1},{"id":2,"path":"/b.mkv","bytes":5,"selected":1},{"id":3,"path":"/c.mkv","bytes":5,"selected":1}],"links":[\#($0)]}"#) }
        desk.prepare("POST /unrestrict/link", #"{"filename":"a.mkv","download":"https://x.com/a"}"#)
        desk.prepare("GET /torrents/info/1", info(#""https://real-debrid.com/d/A","https://real-debrid.com/d/B""#))
        let more = work(try await rd.look(atTorrent: "torrent=1&short=\(now - 200)&had=1")).ticket
        expect(work(try await rd.look(atTorrent: more)).ticket, more)
        guard case .ready(_, let there, let all) = try await rd.look(atTorrent: "torrent=1&short=\(now - 61)&had=2") else { return XCTFail("still waiting") }
        XCTAssertEqual([there.count, all.count], [2, 3])
        // A file that is there without an address is missing. One that nobody wanted isn't.
        for (share, count) in [(100, 2), (0, 0)] {
            let (dl, _) = try ask(.debridLink, ["GET /seedbox/list": [.init(stringLiteral: #"{"success":true,"value":[{"id":"1","name":"Rain","status":100,"downloadPercent":100,"files":[{"id":"1-1","name":"a.mkv","size":5,"downloadUrl":"https://x.com/a","downloadPercent":100},{"id":"1-2","name":"b.mkv","size":5,"downloadUrl":"","downloadPercent":\#(share)}]}]}"#)]])
            guard case .ready(_, let there, let all) = try await dl.look(atTorrent: "torrent=1") else { return XCTFail("still waiting") }
            XCTAssertEqual([there.count, all.count], [1, count])
        }
    }

    func testTorrentsOfDebridLink() async throws {
        let short: (String) -> PreparedServer.Reply = { .init(stringLiteral: #"{"success":true,"value":{"2115ca":{"wait":false,"size":30,\#($0)}},"pagination":{}}"#) }
        let long: (String, String) -> PreparedServer.Reply = { .init(stringLiteral: #"{"success":true,"value":[{"id":"2115ca","name":"Rain","wait":false,"totalSize":30,\#($0),"files":[{"type":"folder","name":"Season 1","files":[{"type":"file","i":0,"id":"2115ca-1","name":"Größe.mkv","size":10,"downloadUrl":"https://seed20.debrid.link/dl/1","downloadPercent":100}]},{"type":"file","i":1,"id":"2115ca-2","name":"b.txt","size":20,\#($1)}]}]}"#) }
        let (dl, desk) = try ask(.debridLink, [
            "POST /seedbox/add": [#"{"success":true,"value":{"id":"2115ca","name":null,"status":1,"files":[]}}"#, #"{"success":true,"value":{"id":"99","name":"Köln","status":4}}"#, .init(400, #"{"success":false,"error":"notAddTorrent"}"#)],
            "GET /seedbox/activity": [short(#""status":4,"peersConnected":16,"downloadSpeed":5000,"downloadPercent":42.5,"files":[80,20]"#), short(#""status":4,"peersConnected":0,"downloadSpeed":0,"downloadPercent":42.5,"files":[80,20]"#), short(#""status":77,"files":[80,20]"#), short(#""status":1,"files":[]"#), short(#""status":100,"downloadPercent":100,"files":[100,100]"#)],
            "GET /seedbox/list": [#"{"success":true,"value":[{"id":"2115ca","name":null,"status":1,"downloadPercent":0,"files":[]}]}"#, long(#""status":4,"downloadPercent":40,"downloadSpeed":7"#, #""downloadUrl":"","downloadPercent":3"#), long(#""status":100,"downloadPercent":100"#, #""downloadUrl":"https://seed20.debrid.link/dl/2","downloadPercent":100"#)],
        ])
        var ticket = try await dl.add(magnet), w: ServiceAnswer.Work
        XCTAssertEqual(desk.questions[0].json, ["url": "magnet:?xt=urn:btih:842783E3005495D5D1637F5364B59343C7844707&dn=Rain"])
        (ticket, w) = work(try await dl.look(atTorrent: ticket)); XCTAssertEqual(w.stage, .queued)
        (ticket, w) = work(try await dl.look(atTorrent: ticket)); XCTAssertEqual(w, .init(stage: .fetching, share: 0.4, bytesPerSecond: 7, name: "Rain", size: 30, pause: 0.02))
        XCTAssertEqual(desk.questions.map(\.path), ["/seedbox/add", "/seedbox/list", "/seedbox/list"], "until there is a name, the long answer is the only useful one")
        var steps: [ServiceAnswer.Work] = []
        for _ in 0..<4 { (ticket, w) = work(try await dl.look(atTorrent: ticket)); steps.append(w) }
        XCTAssertEqual(steps.map(\.stage), [.fetching, .stalled, .fetching, .queued])
        XCTAssertEqual(steps[0], .init(stage: .fetching, share: 0.425, bytesPerSecond: 5000, name: "Rain", size: 30, pause: 0.02))
        XCTAssertEqual(desk.questions.suffix(4).map(\.path), [String](repeating: "/seedbox/activity", count: 4), "from then on, the short one has to do")
        let ready = files(try await dl.look(atTorrent: ticket))
        XCTAssertEqual(ready.map(\.path), ["Rain/Season 1/Größe.mkv", "Rain/b.txt"])
        XCTAssertEqual(ready[1], RemoteFile(id: "2115ca-2", path: "Rain/b.txt", size: 20, ticket: ready[0].ticket, address: .init(url: URL(string: "https://seed20.debrid.link/dl/2")!, size: 20)))
        XCTAssertEqual(ServiceTicket(ready[1].ticket)["torrent"], "2115ca")
        XCTAssertEqual(desk.questions.last?.asked, ["ids": "2115ca", "structureType": "tree"], "only then are all files there, in their folders")
        let address = try await dl.address(of: saved(ready[1]))
        XCTAssertEqual(address.url.absoluteString, "https://seed20.debrid.link/dl/2")
        // Whatever nobody wanted stays at 0.
        desk.prepare("GET /seedbox/list", long(#""status":100,"downloadPercent":100"#, #""downloadUrl":"","downloadPercent":0"#))
        expect(files(try await dl.look(atTorrent: ticket)).map(\.path), ["Rain/Season 1/Größe.mkv"])
        // If it doesn't know trees any more, a list has to do.
        desk.prepare("GET /seedbox/list", #"{"success":true,"value":[{"id":"2115ca","name":"Rain","status":8,"files":[{"node":"?"}]}]}"#, #"{"success":true,"value":[{"id":"2115ca","name":"Rain","status":8,"files":[{"id":"2115ca-1","name":"a.mkv","downloadUrl":"https://x.com/1","downloadPercent":100}]}]}"#)
        expect(files(try await dl.look(atTorrent: ticket)).map(\.path), ["a.mkv"])

        let file = ServiceTicket(try await dl.add(torrent)), bad = await problem { try await dl.add(magnet) }
        XCTAssertEqual([file["torrent"], file["name"]], ["99", "Köln"])
        XCTAssertTrue(desk.questions.contains { $0.body.contains("name=\"file\"; filename=\"Köln.torrent\"") })
        XCTAssertEqual(bad?.kind, .gone)

        // One that isn't there. That only counts the second time.
        desk.prepare("GET /seedbox/activity", #"{"success":true,"value":[]}"#)
        desk.prepare("GET /seedbox/list", #"{"success":true,"value":[]}"#)
        let missing = work(try await dl.look(atTorrent: ticket)).ticket, gone = await problem { try await dl.look(atTorrent: missing) }
        XCTAssertEqual(gone?.kind, .gone)
        // One that somebody has added with the wish to choose.
        desk.prepare("GET /seedbox/list", .init(stringLiteral: long(#""status":0"#, #""downloadPercent":0"#).text.replacingOccurrences(of: #""wait":false"#, with: #""wait":true"#)))
        desk.prepare("POST /seedbox/2115ca/config", #"{"success":true,"value":[]}"#)
        guard case .choice(_, let choice) = try await dl.look(atTorrent: missing) else { return XCTFail() }
        XCTAssertEqual(choice.map(\.id), ["2115ca-1", "2115ca-2"])
        try await dl.choose(["2115ca-2"], of: ticket)
        XCTAssertEqual(desk.questions.last?.json, ["files-unwanted": ["2115ca-1"]])
    }

    func testTorrentsOfTorBox() async throws {
        let state: (String) -> PreparedServer.Reply = { .init(200, #"{"success":true,"error":null,"detail":"Torrent retrieved successfully.","data":{"id":12,"hash":"842783e3005495d5d1637f5364b59343c7844707","name":"Rain","size":1000,"files":null,\#($0)}}"#, ["Retry-After": "61"]) }
        let done = #"{"id":12,"hash":"842783e3005495d5d1637f5364b59343c7844707","name":"Rain","size":1000,"download_state":"uploading (no peers)","download_finished":true,"download_present":true,"files":[{"id":0,"name":"Rain/Season 1/a.mkv","size":900,"short_name":"a.mkv"},{"id":1,"name":"/Rain/../../b.txt","size":100,"short_name":"b.txt"}]}"#
        let (tb, desk) = try ask(.torBox, [
            "POST /torrents/createtorrent": [#"{"success":true,"error":null,"detail":"Torrent Added Successfully","data":{"hash":"8427","torrent_id":12,"auth_id":"a"}}"#, .init(429, #"{"success":false,"error":"ACTIVE_LIMIT","detail":"You have reached your active download limit of 3.","data":{"active_limit":3}}"#),
                                             #"{"success":true,"detail":"Torrent queued successfully.","data":{"hash":"842783E3005495D5D1637F5364B59343C7844707","name":"Rain","queued_id":5}}"#],
            "GET /torrents/myitem": [.init(stringLiteral: state(#""download_state":"metaDL","progress":0"#).text.replacingOccurrences(of: "\"Rain\"", with: "\"842783e3005495d5d1637f5364b59343c7844707\"")), state(#""download_state":"downloading","progress":0.42,"download_speed":5000"#), state(#""download_state":"stalled (no seeds)","progress":0.42,"download_speed":0"#), state(#""download_state":"paused","progress":0.42"#),
                                     state(#""download_state":"Defragmenting","progress":0.42"#), state(#""download_state":"uploading","progress":1,"download_finished":true,"download_present":false"#), .init(stringLiteral: #"{"success":true,"error":null,"detail":"","data":\#(done)}"#)],
            "GET /torrents/requestdl": [#"{"success":true,"error":null,"detail":"","data":"https://store.tb-cdn.io/b"}"#],
        ])
        let ticket = try await tb.add(magnet)
        XCTAssertEqual(ServiceTicket(ticket)["torrent"], "12")
        for part in ["name=\"magnet\"\r\n\r\nmagnet:?xt=urn:btih:842783E3", "name=\"seed\"\r\n\r\n3\r\n", "name=\"allow_zip\"\r\n\r\nfalse\r\n"] { XCTAssertTrue(desk.questions[0].body.contains(part), part) }
        var steps: [ServiceAnswer.Work] = []
        for _ in 0..<6 { steps.append(work(try await tb.look(atTorrent: ticket)).1) }
        XCTAssertEqual(steps.map(\.stage), [.looking, .fetching, .stalled, .queued, .fetching, .finishing], "“finished” is said before the files are there")
        XCTAssertEqual(steps.prefix(2).map(\.name), [nil, "Rain"], "at first it only knows the checksum")
        XCTAssertEqual(steps[1], .init(stage: .fetching, share: 0.42, bytesPerSecond: 5000, name: "Rain", size: 1000, pause: 10))
        let ready = files(try await tb.look(atTorrent: ticket))
        XCTAssertEqual(ready, [RemoteFile(id: "0", path: "Rain/Season 1/a.mkv", size: 900, ticket: ticket), RemoteFile(id: "1", path: "Rain/b.txt", size: 100, ticket: ticket)])
        let address = try await tb.address(of: saved(ready[0]))
        XCTAssertEqual(address.connections, 4)
        XCTAssertEqual(desk.questions.last?.asked, ["token": "my-key", "torrent_id": "12", "file_id": "0"], "a file can have the number 0")
        for words in ["failed (Aria2 Timeout)", "Incomplete", "expired", "missing", "reported missing", "error", "missingFiles"] {
            desk.prepare("GET /torrents/myitem", state(#""download_state":"\#(words)","error":"No seeds for two days""#))
            let p = await problem(words) { try await tb.look(atTorrent: ticket) }
            XCTAssertEqual(p, .init(.gone, "No seeds for two days"), words)
        }
        // What qBittorrent calls it, which its page refers to for everything else.
        for (word, stage) in [("queuedDL", .queued), ("pausedDL", .queued), ("checkingDL", .looking), ("forcedMetaDL", .looking), ("forcedDL", .fetching), ("stalledDL", .stalled)] as [(String, ServiceAnswer.Work.Stage)] {
            desk.prepare("GET /torrents/myitem", state(#""download_state":"\#(word)","progress":0.42"#))
            expect(work(try await tb.look(atTorrent: ticket)).1.stage, stage, word)
        }
        // What doesn't exist is a success, too.
        desk.prepare("GET /torrents/myitem", .init(404, #"{"success":true,"error":"ITEM_NOT_FOUND","detail":"No torrents found for this user.","data":null}"#))
        let gone = await problem { try await tb.look(atTorrent: ticket) }
        XCTAssertEqual(gone, .init(.gone, "No torrents found for this user."))
        desk.prepare("GET /torrents/requestdl", .init(404, #"{"success":false,"error":"DOWNLOAD_NOT_CACHED","detail":"It has not finished downloading, or it failed, expired or was removed.","data":null}"#))
        let expired = await problem { try await tb.address(of: ready[0]) }
        XCTAssertEqual(expired?.kind, .gone)

        // All places are taken: either it says so, or it puts the torrent into a queue, under another number.
        let nothing = PreparedServer.Reply(404, #"{"success":true,"error":"ITEM_NOT_FOUND","detail":"No queued downloads found.","data":null}"#)
        for list in ["GET /torrents/mylist", "GET /queued/getqueued"] { desk.prepare(list, nothing) }
        let full = await problem { try await tb.add(magnet) }
        XCTAssertEqual(full, .init(.tooMany, "You have reached your active download limit of 3."))
        let queued = try await tb.add(magnet)
        desk.prepare("GET /torrents/mylist", nothing, .init(stringLiteral: #"{"success":true,"error":null,"detail":"","data":[{"id":11,"hash":"aa"},\#(done)]}"#))
        // By itself, it would leave it there for up to three hours, whether there is a place or not.
        desk.prepare("POST /queued/controlqueued", .init(429, #"{"success":false,"error":"ACTIVE_LIMIT","detail":"You have reached your active download limit of 3.","data":{"active_limit":3,"current_active_downloads":3}}"#), #"{"success":true,"error":null,"detail":"Queued download started successfully.","data":null}"#)
        desk.prepare("GET /queued/getqueued", #"{"success":true,"error":null,"detail":"","data":{"id":5,"hash":"8427","name":"Rain","type":"torrent"}}"#, #"{"success":true,"error":null,"detail":"","data":{"id":5,"hash":"8427","name":"Rain","type":"torrent"}}"#, nothing)
        let still = work(try await tb.look(atTorrent: queued)), waiting = work(try await tb.look(atTorrent: still.ticket))
        XCTAssertEqual([still.1, waiting.1], [.init(stage: .queued, name: "Rain", pause: 60), .init(stage: .queued, name: "Rain", pause: 5)])
        XCTAssertEqual(desk.questions.filter { $0.path == "/queued/controlqueued" }.map(\.json), Array(repeating: ["operation": "start", "queued_id": 5], count: 2))
        XCTAssertEqual(desk.questions.last { $0.method == "GET" }?.asked, ["id": "5", "type": "torrent", "bypass_cache": "true"])
        let between = work(try await tb.look(atTorrent: waiting.ticket)).ticket
        expect(files(try await tb.look(atTorrent: between)).map { ServiceTicket($0.ticket)["torrent"] }, ["12", "12"])
        desk.prepare("GET /torrents/mylist", nothing)
        let lost = await problem { try await tb.look(atTorrent: between) }
        XCTAssertEqual(lost?.kind, .gone)

        // Decypharr has seen this as well, which isn't on its page.
        desk.prepare("POST /torrents/createtorrent", #"{"success":true,"error":null,"detail":"","data":[{"id":13,"hash":"8427"}]}"#)
        let listed = ServiceTicket(try await tb.add(magnet))
        XCTAssertEqual([listed["torrent"], listed["added"] == nil ? "somebody else’s" : "ours"], ["13", "ours"])

        // It refuses what it has already. Then it is in one of its lists.
        desk.prepare("POST /torrents/createtorrent", .init(400, #"{"success":false,"error":"DIFF_ISSUE","detail":"Download already queued.","data":null}"#))
        desk.prepare("GET /queued/getqueued", #"{"success":true,"error":null,"detail":"","data":[{"id":4,"hash":"aa"},{"id":5,"hash":"842783E3005495D5D1637F5364B59343C7844707","name":"Rain"}]}"#)
        let line = ServiceTicket(try await tb.add(magnet))
        XCTAssertEqual([line["queued"], line["torrent"], line["name"]], ["5", nil, "Rain"])
        desk.prepare("POST /torrents/createtorrent", .init(409, #"{"success":false,"error":"DUPLICATE_ITEM","detail":"This item exists already.","data":null}"#))
        desk.prepare("GET /torrents/mylist", .init(stringLiteral: #"{"success":true,"error":null,"detail":"","data":[{"id":11,"hash":"aa"},\#(done)]}"#))
        let twice = ServiceTicket(try await tb.add(magnet))
        XCTAssertEqual([twice["torrent"], twice["added"], line["added"]], ["12", nil, nil], "it wasn’t Downpour that has added it")
    }

    func testTorrentsOfPremiumize() async throws {
        // Somebody else has wanted it before, so there is nothing to wait for.
        let content: (String) -> PreparedServer.Reply = { .init(stringLiteral: #"{"status":"success","content":[{"path":"Rain/Season 1/a.mkv","size":10,"link":"https://x.com/\#($0)a"},{"path":"Rain/ü.txt","size":20,"link":"https://x.com/\#($0)b"}]}"#) }
        let (pm, desk) = try ask(.premiumize, ["POST /cache/check": [#"{"status":"success","response":[true],"filename":["Rain"],"filesize":["12345678901"]}"#], "POST /transfer/directdl": [content("1"), content("2")]])
        let ticket = try await pm.add(torrent), ready = files(try await pm.look(atTorrent: ticket))
        XCTAssertEqual(desk.questions[0].form, ["items[]": "magnet:?xt=urn:btih:d0d0b012b42966a15bc7ae27004235b970e835aa&dn=K%C3%B6ln"])
        XCTAssertEqual(ready.map(\.path), ["Rain/Season 1/a.mkv", "Rain/ü.txt"])
        let b = try await pm.address(of: saved(ready[1]))
        XCTAssertEqual(b.url.absoluteString, "https://x.com/2b")
        // It isn't there any more, so it has to be fetched.
        desk.prepare("POST /transfer/directdl", #"{"status":"error","message":"content not in cache"}"#)
        desk.prepare("POST /transfer/create", #"{"status":"success","id":"t1","name":"Rain"}"#)
        let moved = ServiceTicket(work(try await pm.look(atTorrent: ticket)).ticket)
        XCTAssertEqual([moved["transfer"], moved["name"], moved["added"]], ["t1", "Rain", ServiceTicket(ticket)["added"]], "now there is something to remove")

        desk.prepare("POST /cache/check", #"{"status":"success","response":[false],"filename":[null],"filesize":[0]}"#)
        let fetched = try await pm.add(magnet)
        XCTAssertEqual(desk.questions.last?.form, ["src": "magnet:?xt=urn:btih:842783E3005495D5D1637F5364B59343C7844707&dn=Rain"])
        let transfer: (String) -> PreparedServer.Reply = { .init(stringLiteral: #"{"status":"success","transfers":[{"id":"t1","name":"Rain",\#($0)}]}"#) }
        desk.prepare("GET /transfer/list", #"{"status":"success","transfers":[]}"#, transfer(#""status":"running","progress":0.5"#), transfer(#""status":"seeding","progress":1,"folder_id":"f1","file_id":null"#))
        var now = work(try await pm.look(atTorrent: fetched))
        XCTAssertEqual(now.1.stage, .queued)
        now = work(try await pm.look(atTorrent: now.ticket))
        XCTAssertEqual(now.1, .init(stage: .fetching, share: 0.5, name: "Rain", pause: 0.02))
        let folder: (String, String) -> PreparedServer.Reply = { .init(stringLiteral: #"{"status":"success","name":"\#($0)","parent_id":"p","folder_id":"f1","content":[\#($1)]}"#) }, file = #"{"id":"i1","name":"a.mkv","type":"file","size":10,"link":"https://x.com/a"}"#
        desk.prepare("GET /folder/list", folder("Rain", #"{"id":"f2","name":"Season 1","type":"folder"},{"id":"i2","name":"../ü.txt","type":"file","size":"20","link":"https://x.com/b"}"#), folder("Season 1", file))
        let all = files(try await pm.look(atTorrent: now.ticket))
        XCTAssertEqual(all.map(\.path), ["Rain/Season 1/a.mkv", "Rain/ü.txt"])
        XCTAssertEqual(all.map(\.id), ["i1", "i2"])
        XCTAssertEqual(desk.questions.suffix(2).map(\.asked), [["id": "f1"], ["id": "f2"]])
        // A folder that the user has for many things. Only what is called like the torrent belongs to it.
        desk.prepare("GET /folder/list", folder("My things", #"{"id":"i9","name":"Tax return.pdf","type":"file","link":"https://x.com/t"},{"id":"f2","name":"Rain","type":"folder"}"#), folder("Rain", file))
        expect(files(try await pm.look(atTorrent: now.ticket)).map(\.path), ["a.mkv"])
        desk.prepare("GET /folder/list", #"{"status":"success","name":"root","parent_id":null,"content":[{"id":"i9","name":"Tax return.pdf","type":"file","link":"https://x.com/t"}]}"#)
        let nothing = work(try await pm.look(atTorrent: now.ticket))
        XCTAssertEqual(nothing.1.stage, .finishing)
        // In a cloud somewhere else, nobody can fetch it.
        desk.prepare("GET /transfer/list", transfer(#""status":"finished","progress":1,"folder_id":null,"file_id":null"#))
        let first = work(try await pm.look(atTorrent: now.ticket)), away = await problem { try await pm.look(atTorrent: first.ticket) }
        XCTAssertEqual(away?.kind, .gone)
        XCTAssertNotNil(away?.words)
        for (state, kind) in [("error", .gone), ("timeout", .gone), ("deleted", .gone), ("banned", .blocked)] as [(String, ServiceProblem.Kind)] {
            desk.prepare("GET /transfer/list", transfer(#""status":"\#(state)","message":"Nobody has this torrent.""#))
            let p = await problem(state) { try await pm.look(atTorrent: fetched) }
            XCTAssertEqual(p, .init(kind, "Nobody has this torrent."), state)
        }
        // Its page and other programs don't agree on what the file is called.
        desk.prepare("POST /transfer/create", #"{"status":"error","message":"Missing.","code":"invalid_request"}"#, #"{"status":"success","id":"t7"}"#)
        let other = try await pm.add(torrent)
        XCTAssertEqual(ServiceTicket(other)["transfer"], "t7")
        XCTAssertEqual(desk.questions.suffix(2).map { $0.body.contains("name=\"src\"; filename=\"Köln.torrent\"") }, [true, false])
        XCTAssertTrue(desk.questions.last?.body.contains("name=\"file\"; filename=\"Köln.torrent\"") == true)
    }

    /// A collection can have hundreds of folders, and Premiumize has to be asked about each of them. Whatever is left out would be missing without a word.
    func testALargeTorrentInTheCloud() async throws {
        func folder(_ content: [String]) -> PreparedServer.Reply { .init(stringLiteral: #"{"status":"success","name":"Rain","parent_id":"p","content":[\#(content.joined(separator: ","))]}"#) }
        func inner(_ n: Int) -> String { #"{"id":"f\#(n)","name":"Album \#(n)","type":"folder"}"# }
        func song(_ n: Int) -> String { #"{"id":"i\#(n)","name":"\#(n).mp3","type":"file","size":5,"link":"https://x.com/\#(n)"}"# }
        let (pm, desk) = try ask(.premiumize, ["GET /transfer/list": [#"{"status":"success","transfers":[{"id":"t1","name":"Rain","status":"finished","folder_id":"f"}]}"#], "GET /folder/list": [folder((0..<250).map(inner))] + (0..<250).map { folder([song($0)]) }])
        func look() async throws -> [RemoteFile] { files(try await pm.look(atTorrent: "transfer=t1&name=Rain")) }
        func asked() -> [String?] { desk.questions.filter { $0.path == "/folder/list" }.map { $0.asked["id"] } }
        let all = try await look()
        XCTAssertEqual(all.count, 250); XCTAssertEqual(Set(all.map(\.id)).count, 250)
        XCTAssertEqual(asked().count, 251)
        // One that leads back to where it came from.
        desk.prepare("GET /folder/list", folder([inner(1), song(1)]), folder([#"{"id":"f","name":"Rain","type":"folder"}"#, inner(1), song(2)]))
        let round = try await look()
        XCTAssertEqual(round.map(\.id).sorted(), ["i1", "i2"])
        XCTAssertEqual(asked().dropFirst(251), ["f", "f1"])
        // So many questions can be too many at once. Then it goes on where it was, because from the beginning it would be too many again.
        desk.prepare("GET /folder/list", folder([inner(1), inner(2)]), folder([song(1)]), .init(429, #"{"status":"error","code":"rate_limit_reached","message":"Slow down."}"#, ["Retry-After": "2"]), folder([song(2)]))
        let slow = try await look()
        XCTAssertEqual(slow.map(\.id).sorted(), ["i1", "i2"])
        XCTAssertEqual(asked().dropFirst(253), ["f", "f2", "f1", "f1"])
        // There has to be an end to it. Then none of it is better than a part that looks like all.
        var strict = Premiumize(ServiceLine(.premiumize, key: "my-key", base: desk.base)); strict.most = 20
        desk.prepare("GET /folder/list", folder((0..<30).map(inner) + [song(1)]))
        let many = await problem { try await strict.look(atTorrent: "transfer=t1&name=Rain") }
        XCTAssertEqual(many?.kind, .unsupported)
    }

    /// When the user says no to a torrent, it goes away again. Nothing else ever does, and least of all what the user had there before.
    func testRemovingTorrents() async throws {
        let now = Int(Date().timeIntervalSince1970), long = now - 86400, iso: (Int) -> String = { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double($0))) }
        /// - Parameters:
        ///   - state: what it says about the torrent, when that was added at a certain time.
        ///   - remove: the question that takes it away, and `isRight` whether it is about nothing but this one.
        func check(_ id: ServiceID, add: (String, PreparedServer.Reply), look: String, state: (Int) -> PreparedServer.Reply, gone: PreparedServer.Reply, remove: String, done: PreparedServer.Reply, _ isRight: (PreparedServer.Question) -> Bool, line: UInt = #line) async throws {
            let (c, desk) = try ask(id, [add.0: [add.1], look: [state(now)], remove: [done], "POST /cache/check": [#"{"status":"success","response":[false]}"#]]), ticket = try await c.add(magnet)
            func removals() -> [PreparedServer.Question] { desk.questions.filter { $0.method + " " + $0.path == remove } }
            try await c.remove(ticket)
            XCTAssertEqual(removals().count, 1, "\(id)", line: line)
            XCTAssertTrue(removals().allSatisfy(isRight), "\(id): \(removals())", line: line)
            // The user had the same one there already. Or nobody knows since when it has been there.
            for reply in [state(long), state(0)] { desk.prepare(look, reply); try await c.remove(ticket) }
            // It isn't there any more, or goes away at this very moment.
            desk.prepare(look, gone)
            try await c.remove(ticket)
            XCTAssertEqual(removals().count, 1, "\(id)", line: line)
            // Whatever doesn't say which one it means.
            let asked = desk.questions.count
            for ticket in ["", "added=\(now)", "torrent=", "torrent=1,2&added=\(now)", "torrent=../x&added=\(now)", "transfer=&added=\(now)", "name=Rain"] { try await c.remove(ticket) }
            XCTAssertEqual(desk.questions.count, asked, "\(id)", line: line)
            desk.prepare(look, state(now))
            desk.prepare(remove, .init(500, "<html>"))
            let p = await problem("\(id)") { try await c.remove(ticket) }
            XCTAssertEqual(p?.kind, .later, "\(id)", line: line)
        }
        try await check(.realDebrid, add: ("POST /torrents/addMagnet", .init(201, #"{"id":"T1"}"#)), look: "GET /torrents/info/T1", state: { .init(stringLiteral: #"{"id":"T1","status":"waiting_files_selection","added":"\#($0 == 0 ? "" : iso($0).replacingOccurrences(of: "Z", with: ".000Z"))"}"#) },
                        gone: .init(404, #"{"error":"unknown_ressource","error_code":7}"#), remove: "DELETE /torrents/delete/T1", done: .init(204)) { $0.body.isEmpty && $0.query.isEmpty }
        try await check(.allDebrid, add: ("POST /v4/magnet/upload", #"{"status":"success","data":{"magnets":[{"id":12}]}}"#), look: "POST /v4.1/magnet/status", state: { .init(stringLiteral: #"{"status":"success","data":{"magnets":[{"id":11,"uploadDate":\#(now)},{"id":12,"uploadDate":\#($0)}]}}"#) },
                        gone: #"{"status":"error","error":{"code":"MAGNET_INVALID_ID","message":"This magnet ID does not exists or is invalid"}}"#, remove: "POST /v4/magnet/delete", done: #"{"status":"success","data":{"message":"Magnet was successfully deleted"}}"#) { $0.form == ["id": "12"] }
        try await check(.debridLink, add: ("POST /seedbox/add", #"{"success":true,"value":{"id":"2115ca","name":"Rain"}}"#), look: "GET /seedbox/list", state: { .init(stringLiteral: #"{"success":true,"value":[{"id":"2115ca","created":\#($0),"files":[]}]}"#) },
                        gone: #"{"success":true,"value":[]}"#, remove: "DELETE /seedbox/2115ca/remove", done: #"{"success":true,"value":["2115ca"]}"#) { $0.body.isEmpty && $0.query.isEmpty }
        try await check(.torBox, add: ("POST /torrents/createtorrent", #"{"success":true,"error":null,"detail":"","data":{"torrent_id":12}}"#), look: "GET /torrents/myitem", state: { .init(stringLiteral: #"{"success":true,"error":null,"detail":"","data":{"id":12,"created_at":\#($0 == 0 ? "null" : "\"" + iso($0) + "\"")}}"#) },
                        gone: .init(404, #"{"success":true,"error":"ITEM_NOT_FOUND","detail":"No torrents found.","data":null}"#), remove: "POST /torrents/controltorrent", done: #"{"success":true,"error":null,"detail":"","data":null}"#) { $0.json == ["operation": "delete", "torrent_id": 12] }
        try await check(.premiumize, add: ("POST /transfer/create", #"{"status":"success","id":"a-1_b"}"#), look: "GET /transfer/list", state: { .init(stringLiteral: #"{"status":"success","transfers":[{"id":"x","created_at":\#(now)},{"id":"a-1_b","created_at":\#($0)}]}"#) },
                        gone: #"{"status":"success","transfers":[{"id":"x","created_at":\#(now)}]}"#, remove: "POST /transfer/delete", done: #"{"status":"success"}"#) { $0.form == ["id": "a-1_b"] }

        // TorBox: as long as it is in the queue, and when it has just left that.
        let nothing = PreparedServer.Reply(404, #"{"success":true,"error":"ITEM_NOT_FOUND","detail":"","data":null}"#), done: PreparedServer.Reply = #"{"success":true,"error":null,"detail":"","data":null}"#
        let (tb, desk) = try ask(.torBox, ["GET /queued/getqueued": [.init(stringLiteral: #"{"success":true,"error":null,"detail":"","data":{"id":5,"hash":"ab","created_at":"\#(iso(now))"}}"#), nothing], "GET /torrents/mylist": [.init(stringLiteral: #"{"success":true,"error":null,"detail":"","data":[{"id":7,"hash":"cd","created_at":"\#(iso(now))"},{"id":8,"hash":"AB","created_at":"\#(iso(now))"}]}"#)], "POST /queued/controlqueued": [done], "POST /torrents/controltorrent": [done]])
        for _ in 0..<2 { try await tb.remove("queued=5&hash=ab&added=\(now)") }
        XCTAssertEqual(desk.questions.filter { $0.method == "POST" }.map(\.json), [["operation": "delete", "queued_id": 5], ["operation": "delete", "torrent_id": 8]])
        // Premiumize: one that was there already has left nothing in the cloud.
        let (pm, cloud) = try ask(.premiumize, [:])
        try await pm.remove("src=magnet%3A%3Fxt%3Durn%3Abtih%3A1&added=\(now)")
        XCTAssertTrue(cloud.questions.isEmpty)
    }

    // MARK: - Trust

    /// The key goes to its service and nowhere else, whatever that says.
    func testTheKeyStaysWhereItBelongs() async throws {
        let key = "0a1b2c3d-secret", stranger = try PreparedServer(["GET /elsewhere": ["{}"], "POST /elsewhere": ["{}"]])
        for id in ServiceID.allCases {
            let desk = try PreparedServer(), c = client(id, desk, key: key), away = PreparedServer.Reply(307, "", ["Location": stranger.base.appendingPathComponent("elsewhere").absoluteString])
            let calls: [(String, () async throws -> Any)] = [
                ("GET /user", { try await c.account() }), ("GET /v4/user", { try await c.account() }), ("GET /account/infos", { try await c.account() }), ("GET /user/me", { try await c.account() }), ("GET /account/info", { try await c.account() }),
                ("POST /unrestrict/link", { try await c.open(self.link, password: nil) }), ("POST /v4/link/unlock", { try await c.open(self.link, password: nil) }), ("POST /downloader/add", { try await c.open(self.link, password: nil) }), ("POST /webdl/createwebdownload", { try await c.open(self.link, password: nil) }), ("POST /transfer/directdl", { try await c.open(self.link, password: nil) }),
            ]
            for (question, call) in calls { desk.prepare(question, away); _ = try? await call() }
            // It repeats the key in what it has to say.
            for (question, call) in calls {
                desk.prepare(question, .init(400, #"{"status":"error","success":false,"error":{"code":"X","message":"The key \#(key) is wrong"},"detail":"The key \#(key) is wrong","message":"The key \#(key) is wrong","error_description":"The key \#(key) is wrong"}"#))
                do { _ = try await call() } catch { XCTAssertFalse("\(error)".contains(key), "\(id) \(error)") }
            }
            // And in the address of a file.
            let bad = "https://x.com/f?token=\(key)"
            for (question, _) in calls { desk.prepare(question, .init(stringLiteral: #"{"status":"success","success":true,"error":null,"download":"\#(bad)","filename":"a","data":{"link":"\#(bad)","filename":"a"},"value":{"id":"1","name":"a","downloadUrl":"\#(bad)"},"content":[{"path":"a","link":"\#(bad)"}]}"#)) }
            if case .ready(_, let files, _)? = try? await c.open(link, password: nil) { XCTAssertFalse("\(files)".contains(key), "\(id)") }
            XCTAssertFalse(desk.questions.isEmpty)
            XCTAssertTrue(desk.questions.allSatisfy { q in !q.query.contains(key) && !q.path.contains(key) && !q.body.contains(key) && q.headers.allSatisfy { $0.key == "authorization" || !$0.value.contains(key) } }, "\(id)")
        }
        XCTAssertTrue(stranger.questions.isEmpty, "nobody follows them there")

        // One question has it in its address.
        let file = RemoteFile(id: "0", path: "a", size: 1, ticket: "web=7"), desk = try PreparedServer(["GET /webdl/requestdl": [.init(200, #"{"success":true,"error":null,"data":"https://api.torbox.app/v1/api/webdl/requestdl?token=\#(key)&web_id=7&redirect=true"}"#), .init(500, #"{"success":false,"error":"X","detail":"Failed: /webdl/requestdl?token=\#(key)&web_id=7"}"#), .init(307, "", ["Location": "https://store.tb-cdn.io/dl/1"])]])
        let tb = client(.torBox, desk, key: key)
        for _ in 0..<2 { let p = await problem { try await tb.address(of: file) }; XCTAssertEqual(p, .init(.later)) }
        let direct = try await tb.address(of: file)
        XCTAssertEqual(direct, .init(url: URL(string: "https://store.tb-cdn.io/dl/1")!, size: 1, connections: 4), "a file isn’t for the memory, but where it is can be useful")
        // And the addresses that it gives out have the key in them, because its servers want to see it. But nowhere else, and never where others could read it. (This desk doesn't have https itself.)
        for (raw, isFine) in [("http://nexus-12.wnam.tb-cdn.io/dld/0a1b?token=\(key)", true), ("http://nexus-12.wnam.tb-cdn.io/dld/0a1b?x=%20y&token=\(key)&z=1", true), ("https://nexus-12.wnam.tb-cdn.io/dld/0a1b?token=\(key)", false), ("http://nexus-12.wnam.tb-cdn.io/\(key)/0a1b?token=\(key)", false),
                              ("http://nexus-12.wnam.tb-cdn.io/dld/0a1b?other=\(key)", false), ("ftp://nexus-12.wnam.tb-cdn.io/dld/0a1b?token=\(key)", false)] {
            for reply in [PreparedServer.Reply(stringLiteral: #"{"success":true,"error":null,"data":"\#(raw)"}"#), .init(307, "", ["Location": raw])] {
                desk.prepare("GET /webdl/requestdl", reply)
                let got = try? await tb.address(of: file)
                XCTAssertEqual(got, isFine ? .init(url: URL(string: raw)!, size: 1, connections: 4, isSecret: true) : nil, raw)
            }
        }
        XCTAssertTrue(desk.questions.allSatisfy { $0.headers["authorization"] == nil })
        let closed = ServiceID.client(.torBox, ServiceLine(.torBox, key: key, base: URL(string: "http://127.0.0.1:9")!)), p = await problem { try await closed.address(of: file) }
        XCTAssertFalse("\(String(describing: p))".contains(key))
    }

    func testPaths() {
        for (raw, path) in [("Season 1/Rain.mkv", "Season 1/Rain.mkv"), ("/Grüße aus Köln/ä ö.txt", "Grüße aus Köln/ä ö.txt"), ("../../etc/passwd", "etc/passwd"), ("a//b/./c/../d", "a/b/c/d"), (#"Season 1\Rain.mkv"#, "Season 1/Rain.mkv"), ("..", nil), ("", nil), ("/", nil), (" / . / … ", "…"), ("a/\u{0}b\nc", "a/_b_c"), (".hidden/x", "hidden/x"),
                            ("C:/x", "C_/x")] as [(String, String?)] { XCTAssertEqual(RemoteFile.path(raw), path, raw) }
        XCTAssertNil(RemoteFile.path(nil))
        XCTAssertTrue((RemoteFile.path(String(repeating: "é", count: 4000) + "/x.mkv") ?? "").split(separator: "/").allSatisfy { $0.utf8.count <= 255 })
    }

    func testAddresses() {
        let line = ServiceLine(.torBox, key: "my-key\n")
        XCTAssertEqual(line.key, "my-key", "whoever copies a key often takes an end of line with it")
        for (raw, address) in [("https://x.com/a%20b?c=d%26e", "https://x.com/a%20b?c=d%26e"), ("https://x.com/Größe x.mkv", "https://x.com/Gr%C3%B6%C3%9Fe%20x.mkv"), ("https://x.com/Gr%C3%B6%C3%9Fe x [1].mkv?t=a%2Fb", "https://x.com/Gr%C3%B6%C3%9Fe%20x%20%5B1%5D.mkv?t=a%2Fb"), ("https://x.com/100%.txt", "https://x.com/100%25.txt"),
                               (" http://x.com:81/a ", "http://x.com:81/a"), ("ftp://x.com/a", nil), ("file:///etc/passwd", nil), ("/a", nil), ("https://", nil), ("", nil), ("https://x.com/?t=my-key", nil), ("javascript:alert(1)", nil)] as [(String, String?)] {
            XCTAssertEqual(line.address(Loose(raw).text)?.absoluteString, address, raw)
        }
        XCTAssertNil(line.address(nil))
    }

    /// A file is known by its path, also when another service has to take over. So it has to be the same with all of them.
    func testFoldersOfTorrents() {
        func rooted(_ name: String?, _ paths: String..., isTold: Bool = false) -> [String] { RemoteFile.inFolder(name, paths.map { RemoteFile(id: $0, path: $0, size: nil) }, isTold: isTold).map(\.path) }
        XCTAssertEqual(rooted("Rain", "Season 1/a", "b"), ["Rain/Season 1/a", "Rain/b"])
        XCTAssertEqual(rooted("Rain", "Rain/Season 1/a", "Rain/b"), ["Rain/Season 1/a", "Rain/b"])
        XCTAssertEqual(rooted("Rain", "Season 1/a", "Season 1/b"), ["Rain/Season 1/a", "Rain/Season 1/b"], "that isn’t the torrent’s own")
        XCTAssertEqual(rooted("Another name", "Rain/a", "Rain/b", isTold: true), ["Rain/a", "Rain/b"])
        XCTAssertEqual(rooted("Rain", "a", "b", isTold: true), ["Rain/a", "Rain/b"])
        XCTAssertEqual(rooted("Rain", "Rain/a.mkv"), ["a.mkv"], "one that is alone needs no folder")
        XCTAssertEqual(rooted(nil, "x/a", "b"), ["x/a", "b"])
        XCTAssertEqual(rooted("Rain"), [])
    }

    func testTickets() {
        let ticket = ServiceTicket(["link": "https://a.b/?c=d&e=f#g+h", "password": "ä%26 =&", "none": nil, "empty": ""])
        XCTAssertEqual(ticket.text, "empty=&link=https%3A%2F%2Fa.b%2F%3Fc%3Dd%26e%3Df%23g%2Bh&password=%C3%A4%2526%20%3D%26")
        let same = ServiceTicket(ticket.text)
        XCTAssertEqual([same["link"], same["password"], same["none"], same["empty"]], ["https://a.b/?c=d&e=f#g+h", "ä%26 =&", nil, ""])
        for odd in ["", "&&&", "=", "a", "a=%ZZ", "%=%"] { XCTAssertNil(ServiceTicket(odd)["torrent"]) }
    }

    func testLooseAnswers() {
        let a = Loose(json: Data(#"{"n":12,"t":"12","f":1.5,"big":123456789012345678901234567890,"neg":-5,"yes":true,"no":"false","null":null,"empty":"","list":[1,"2",null],"date":"2026-01-01T01:00:00.5+01:00","day":"2026-01-01","far":1e300,"o":{"p":"q"}}"#.utf8))
        XCTAssertEqual([a["n"].text, a["t"].text, a["f"].text, a["yes"].text, a["empty"].text, a["null"].text, a["nothing"]["deeper"].text], ["12", "12", "1.5", nil, nil, nil, nil])
        XCTAssertEqual([a["n"].whole, a["t"].whole, a["f"].whole, a["big"].whole, a["yes"].whole, a["o"].whole], [12, 12, 1, nil, nil, nil])
        XCTAssertEqual([a["n"].size, a["neg"].size, a["big"].size], [12, nil, nil])
        XCTAssertEqual([a["yes"].flag, a["no"].flag, a["n"].flag, a["o"].flag], [true, false, true, nil])
        XCTAssertEqual(a["list"].list.map(\.text), ["1", "2", nil])
        XCTAssertEqual(["Rain", "842783e3005495d5d1637f5364b59343c7844707", "../x", " "].map { Loose($0).title }, ["Rain", nil, "x", nil], "a checksum isn’t a name")
        XCTAssertEqual(a["o"].list.count, 1)
        XCTAssertEqual(a["null"].list.count, 0)
        XCTAssertEqual([a["date"].date, a["day"].date, a["far"].date, a["neg"].date], [date("2026-01-01T00:00:00Z"), date("2026-01-01T00:00:00Z"), nil, nil])
        XCTAssertEqual([a["n"].share(of: 100), a["neg"].share(of: 100), a["far"].share(of: 1), a["n"].share(of: 0)], [0.12, 0, 1, nil])
        // Half an emoji, and letters from another time. The rest is still good.
        XCTAssertEqual(Loose(json: Data(#"{"a":"Rain \ud83c","b":"\ud83c\udf27 \udf27","c":5}"#.utf8)).fields.mapValues(\.text), ["a": "Rain ?", "b": "🌧 ?", "c": "5"])
        XCTAssertEqual(Loose(json: Data([UInt8](#"{"a":"K"#.utf8) + [0xF6] + [UInt8](#"ln","c":5}"#.utf8))).fields.mapValues(\.text), ["a": "K\u{FFFD}ln", "c": "5"])
        XCTAssertFalse(Loose(json: Data("<html>".utf8)).isThere)
        XCTAssertFalse(Loose(json: Data(String(repeating: "[", count: 100_000).utf8)).isThere)
    }

    /// Takes good answers and spoils them in every place, one after the other. Whatever comes out of that, it mustn't stop the app, lead
    /// out of the folder, or ask again at once.
    func testNothingInAnAnswerCanDoHarm() async throws {
        let strange = ["null", "\"\"", "-1", "0", "1e300", "99999999999999999999999", "-9223372036854775808", "true", "[]", "{}", "[[[[{}]]]]", "\"../../../etc/passwd\"", "\"NaN\"", "\"-9223372036854775809\"", "\"\\u0000\\ud83d\"", #"{"n":{"n":[{"e":{"files":[{"files":{}}]}}]}}"#]
        /// The same with something else in one place, for each place that there is.
        func spoiled(_ json: Any, _ junk: String) -> [String] {
            switch json {
            case let d as [String: Any]:
                let parts = d.keys.sorted().map { k in (k, text(k) + ":" + text(d[k]!)) }
                return [junk] + parts.indices.flatMap { i in spoiled(d[parts[i].0]!, junk).map { bad in "{" + parts.indices.map { $0 == i ? text(parts[i].0) + ":" + bad : parts[$0].1 }.joined(separator: ",") + "}" } }
            case let l as [Any]:
                return [junk] + l.indices.flatMap { i in spoiled(l[i], junk).map { bad in "[" + l.indices.map { $0 == i ? bad : text(l[$0]) }.joined(separator: ",") + "]" } }
            default: return [junk]
            }
        }
        func text(_ json: Any) -> String { (try? JSONSerialization.data(withJSONObject: json, options: .fragmentsAllowed)).map { String(decoding: $0, as: UTF8.self) } ?? "" }

        typealias Call = (any LinkService) async throws -> Any
        let link = link, open: Call = { try await $0.open(link, password: nil) }, look: Call = { try await $0.look(atTorrent: "torrent=1&transfer=1&name=x") }, account: Call = { try await $0.account() }, hosts: Call = { try await $0.hosts() }
        let cases: [(ServiceID, String, String, Replies, Call)] = [
            (.realDebrid, "GET /user", #"{"username":"a","type":"premium","premium":5,"expiration":"2032-06-06T04:42:42.000Z"}"#, [:], account),
            (.realDebrid, "POST /unrestrict/link", #"{"filename":"a","mimeType":"video/mp4","filesize":5,"chunks":16,"download":"https://x.com/a"}"#, ["POST /unrestrict/folder": ["[]"]], open),
            (.realDebrid, "GET /torrents/info/1", #"[{"id":"1","filename":"a","bytes":5,"original_bytes":6,"progress":5.5,"status":"downloaded","speed":5,"seeders":5,"files":[{"id":1,"path":"/a/b","bytes":5,"selected":1}],"links":["https://real-debrid.com/d/A"]}]"#, ["POST /unrestrict/link": [#"{"filename":"a","download":"https://x.com/a"}"#]], look),
            (.realDebrid, "GET /torrents/info/1", #"{"id":"1","status":"waiting_files_selection","files":[{"id":1,"path":"/a/b","bytes":5,"selected":1}]}"#, [:], look),
            (.realDebrid, "GET /hosts/status", #"{"a.com":{"name":"A","status":"up"}}"#, ["GET /hosts/domains": [#"["a.com","b.com"]"#], "GET /hosts/regex": [#"["/(http|https):\\/\\/(\\w+\\.)?a\\.com\\/x/","/b\\.com/"]"#], "GET /hosts/regexFolder": ["[]"]], hosts),
            (.allDebrid, "GET /v4/user", #"{"status":"success","data":{"user":{"username":"a","isPremium":true,"premiumUntil":"1545757200"}}}"#, [:], account),
            (.allDebrid, "GET /v4/hosts", #"{"status":"success","data":{"hosts":{"a":{"name":"a","domains":["a.com"],"regexps":["a\\.com"],"regexp":"a","status":true}},"redirectors":{"b":{"regexps":["(a.com/dir/x)"]}}}}"#, [:], hosts),
            (.allDebrid, "POST /v4/link/unlock", #"{"status":"success","data":{"link":"https://x.com/a","filename":"a","filesize":5,"streams":[],"max_chunks":5}}"#, ["POST /v4/link/redirector": [#"{"status":"error"}"#]], open),
            (.allDebrid, "POST /v4/link/unlock", #"{"status":"success","data":{"filename":"a","filesize":5,"delayed":5}}"#, ["POST /v4/link/redirector": [#"{"status":"error"}"#]], open),
            (.allDebrid, "POST /v4.1/magnet/status", #"{"status":"success","data":{"magnets":{"id":1,"filename":"a","size":5,"status":"Downloading","statusCode":1,"downloaded":5,"seeders":5,"downloadSpeed":5}}}"#, ["POST /v4/magnet/files": [#"{"status":"success","data":{"magnets":[]}}"#]], look),
            (.allDebrid, "POST /v4/magnet/files", #"{"status":"success","data":{"magnets":[{"id":"1","files":[{"n":"a","e":[{"n":"b","s":5,"l":"https://alldebrid.com/f/a"}]}]}]}}"#, ["POST /v4.1/magnet/status": [#"{"status":"success","data":{"magnets":{"id":1,"statusCode":4}}}"#]], look),
            (.debridLink, "GET /account/infos", #"{"success":true,"value":{"username":"a","accountType":1,"premiumLeft":5,"serverDetected":false}}"#, [:], account),
            (.debridLink, "GET /downloader/hosts", #"{"success":true,"value":[{"name":"a","type":"host","status":1,"domains":["a.com"],"regexs":["a\\.com"]}]}"#, [:], hosts),
            (.debridLink, "POST /downloader/add", #"{"success":true,"value":[{"id":"a","name":"a","url":"https://a.com/a","downloadUrl":"https://x.com/a","chunk":5,"size":5,"isProcessing":false}]}"#, [:], open),
            (.debridLink, "GET /seedbox/activity", #"{"success":true,"value":{"1":{"status":4,"wait":false,"size":5,"files":[5,5],"downloadPercent":5,"downloadSpeed":5,"peersConnected":5}}}"#, ["GET /seedbox/list": [#"{"success":true,"value":[]}"#]], look),
            (.debridLink, "GET /seedbox/list", #"{"success":true,"value":[{"id":"1","name":"a","status":100,"wait":false,"totalSize":5,"downloadPercent":100,"files":[{"name":"a","files":[{"id":"1-1","name":"b","size":5,"downloadUrl":"https://x.com/a","downloadPercent":100}]}]}]}"#, ["GET /seedbox/activity": [#"{"success":true,"value":[]}"#]], look),
            (.torBox, "GET /user/me", #"{"success":true,"error":null,"detail":"a","data":{"email":"a","plan":1,"premium_expires_at":"2026-01-01T00:00:00Z"}}"#, [:], account),
            (.torBox, "GET /webdl/hosters", #"{"success":true,"error":null,"data":[{"name":"a","domains":["a.com"],"status":true,"type":"hoster","regex":"a\\.com"}]}"#, [:], hosts),
            (.torBox, "POST /webdl/createwebdownload", #"{"success":true,"error":null,"data":{"hash":"a","webdownload_id":5,"details":{"name":"a","size":5,"download_state":"downloading","progress":0.5,"download_speed":5}}}"#, [:], open),
            (.torBox, "GET /torrents/myitem", #"{"success":true,"error":null,"data":{"id":1,"name":"a","size":5,"download_state":"cached","progress":1,"download_present":true,"download_finished":true,"error":"a","files":[{"id":0,"name":"a/b","size":5,"short_name":"b"}]}}"#, [:], look),
            (.torBox, "GET /webdl/requestdl", #"{"success":true,"error":null,"data":"https://x.com/a"}"#, [:], { try await $0.address(of: RemoteFile(id: "0", path: "a", size: 5, ticket: "web=5")) }),
            (.premiumize, "GET /account/info", #"{"status":"success","customer_id":"1","premium_until":1799999999}"#, [:], account),
            (.premiumize, "GET /services/list", #"{"status":"success","directdl":["a"],"queue":["a"],"aliases":{"a":["a.com"]},"regexpatterns":{"a":["^https?://a\\.com/"]}}"#, [:], hosts),
            (.premiumize, "POST /transfer/directdl", #"{"status":"success","content":[{"path":"a/b","size":5,"link":"https://x.com/a"}]}"#, ["POST /transfer/create": [#"{"status":"error"}"#]], open),
            (.premiumize, "POST /transfer/directdl", #"{"status":"deferred","delay":5}"#, ["POST /transfer/create": [#"{"status":"error"}"#]], open),
            (.premiumize, "GET /transfer/list", #"{"status":"success","transfers":[{"id":"1","name":"a","status":"seeding","progress":0.5,"message":"a","folder_id":"b","file_id":null}]}"#, ["GET /folder/list": [#"{"status":"success","name":"a","content":[]}"#]], look),
            (.premiumize, "GET /folder/list", #"{"status":"success","name":"a","parent_id":"b","content":[{"id":"c","name":"d","type":"file","size":5,"link":"https://x.com/a"}]}"#, ["GET /transfer/list": [#"{"status":"success","transfers":[{"id":"1","name":"a","status":"seeding","folder_id":"b"}]}"#]], look),
        ]
        var count = 0, fine = 0
        for (id, question, good, rest, call) in cases {
            let desk = try PreparedServer(rest), c = client(id, desk, pace: 2), json = try JSONSerialization.jsonObject(with: Data(good.utf8))
            desk.prepare(question, .init(stringLiteral: good))
            _ = try await call(c) // As it should be, it works.
            for junk in strange {
                for reply in spoiled(json, junk) {
                    desk.prepare(question, .init(stringLiteral: reply))
                    count += 1
                    do {
                        let got = try await call(c)
                        fine += 1
                        var files: [RemoteFile] = []
                        switch got as? ServiceAnswer {
                        case .ready(_, let list, _), .choice(_, let list): files = list
                        case .working(_, let work):
                            XCTAssertTrue((2...3600).contains(work.pause), reply)
                            XCTAssertTrue(work.share.map { (0...1).contains($0) } ?? true, reply)
                            XCTAssertTrue((work.size ?? 1) > 0 && (work.bytesPerSecond ?? 0) >= 0, reply)
                        case nil: break
                        }
                        for f in files {
                            XCTAssertFalse(f.path.hasPrefix("/") || f.path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == ".." || $0 == "." }, "\(f.path) from \(reply)")
                            XCTAssertTrue((f.size ?? 1) > 0 && !f.id.isEmpty && (f.address?.connections ?? 1) > 0, reply)
                            XCTAssertTrue(["http", "https", nil].contains(f.address?.url.scheme), reply)
                        }
                        if let hosts = got as? [ServiceHost] { XCTAssertTrue(hosts.allSatisfy { !$0.domains.isEmpty && !$0.name.isEmpty }, reply) }
                    } catch let p as ServiceProblem { XCTAssertTrue((p.pause ?? 2) >= 2, reply) }
                }
            }
        }
        XCTAssertGreaterThan(count, 3000)
        XCTAssertGreaterThan(fine, count / 3, "most of them are still good for something")
    }

    // MARK: - All of it together

    /// Each with a key that no other service knows.
    private func client(_ id: ServiceID, at server: PretendServer) -> any LinkService {
        switch ServiceID.client(id, ServiceLine(id, key: "good-key-\(id.rawValue)", base: server.base(id))) {
        case var c as RealDebrid: c.pace = 0; return c
        case var c as AllDebrid: c.pace = 2; return c
        case var c as DebridLink: c.pace = 2; return c
        case var c as Premiumize: c.pace = 2; return c
        case let c: return c
        }
    }

    /// Asks until it is there, and takes `wanted` if there is a choice.
    private func finish(_ first: ServiceAnswer, _ wanted: [String]? = nil, _ c: any LinkService, _ again: (String) async throws -> ServiceAnswer) async throws -> [RemoteFile] {
        var answer = first
        for _ in 0..<40 {
            switch answer {
            case .ready(_, let files, _): return files
            case .choice(let ticket, let files): try await c.choose(files.filter { wanted?.contains($0.path) ?? true }.map(\.id), of: ticket); answer = try await again(ticket)
            case .working(let ticket, let work): try await Task.sleep(for: .seconds(min(work.pause, 2))); answer = try await again(ticket)
            }
        }
        throw ServiceProblem(.later, "It takes for ever.")
    }
    private func magnet(_ name: String) -> TorrentSource {
        let hash = String(format: "%040x", name.utf8.reduce(7) { ($0 &* 31 &+ Int($1)) & 0xFFFF_FFFF })
        return .magnet(URL(string: "magnet:?xt=urn:btih:\(hash)&dn=" + name.replacingOccurrences(of: " ", with: "%20"))!)
    }
    private func take(_ torrent: TorrentSource, _ c: any LinkService, _ wanted: [String]? = nil) async throws -> [RemoteFile] {
        let ticket = try await c.add(torrent)
        return try await finish(c.look(atTorrent: ticket), wanted, c) { try await c.look(atTorrent: $0) }
    }
    private func open(_ path: String, _ c: any LinkService, _ password: String? = nil) async throws -> [RemoteFile] { try await finish(c.open(URL(string: "https://" + path)!, password: password), nil, c) { try await c.look(atLink: $0) } }
    /// Fetches it, and compares every byte with what the server meant to send.
    private func fetch(_ a: DirectAddress?, from server: PretendServer) async throws -> Data {
        let url = try XCTUnwrap(a).url
        var (data, response) = try await URLSession.shared.data(from: url)
        // In the first moment, the servers of TorBox don't know of it.
        for _ in 0..<10 where (response as? HTTPURLResponse)?.statusCode == 400 { try await Task.sleep(for: .milliseconds(200)); (data, response) = try await URLSession.shared.data(from: url) }
        let sum = try await server.sum(of: url.lastPathComponent, size: data.count)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(sum, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), url.lastPathComponent)
        return data
    }

    /// Everything that a service can do, side by side, because most of it is waiting.
    private func things(toTryWith c: any LinkService, at server: PretendServer) -> [() async throws -> Void] {
        let id = c.id, all = ["Season 1/Rain 1.bin", "Season 1/Rain 2.bin", "Grüße aus Köln 20KB.txt"]
        func end(_ f: RemoteFile) -> String { (f.path as NSString).lastPathComponent }
        var things: [() async throws -> Void] = []
        things.append { [self] in
            let account = try await c.account(), hosts = try await c.hosts()
            XCTAssertTrue(account.isPremium, "\(id)")
            XCTAssertEqual(hosts.filter { !$0.isUp }.count, id == .premiumize ? 0 : 1, "\(id)")
            for (address, isKnown) in [("https://hoster-mirror.test/folder/x", true), ("https://hoster.test/file/x", true), ("https://other-hoster.test/file/x", [.realDebrid, .torBox].contains(id)), ("https://videos.test/file/x", false), ("https://nowhere.test/link-x", false)] { XCTAssertEqual(try hosts.contains { try fits($0, address) }, isKnown, "\(id) \(address)") }
        }
        // Links: at once, after a while, by way of the cloud, with a password, and a whole folder.
        for (path, password) in [("hoster.test/file/Rain%2040KB.bin", nil), ("hoster.test/slow/Rain%2040KB.bin", nil), ("queue-hoster.test/file/Rain%2040KB.bin", nil), ("hoster.test/secret/Rain%2040KB.bin", "sesame")] as [(String, String?)] {
            things.append { [self] in
                let files = try await open(path, c, password), data = try await fetch(c.address(of: saved(files[0])), from: server)
                XCTAssertEqual(files.map { "\($0.path) \($0.size ?? 0) \(data.count)" }, ["Rain 40KB.bin 40000 40000"], "\(id) \(path)")
            }
        }
        things.append { [self] in
            let files = try await open("hoster.test/folder/Weather", c), text = try await fetch(c.address(of: saved(XCTUnwrap(files.last))), from: server)
            XCTAssertEqual(files.map(end), all.map { ($0 as NSString).lastPathComponent }, "\(id)")
            XCTAssertEqual(text.count, 20000, "\(id)")
        }
        // Torrents. Where it is possible, only two of the files.
        for name in ["Rain", "Rain odd", "Rain cached", "Rain nested"] + (id == .torBox ? ["Rain queued"] : []) + ([.realDebrid, .allDebrid].contains(id) ? ["Rain late"] : []) {
            things.append { [self] in
                let wanted = [all[0], all[2]].map { name + "/" + $0 }, files = try await take(magnet(name), c, wanted)
                XCTAssertEqual(files.map(\.path).sorted(), (id == .realDebrid ? wanted : all.map { name + "/" + $0 }).sorted(), "\(id) \(name)")
                let text = try await fetch(c.address(of: saved(XCTUnwrap(files.first { $0.path.hasSuffix("txt") }))), from: server)
                XCTAssertEqual(text.count, 20000, "\(id) \(name)")
            }
        }
        things.append { [self] in
            let packed = try await take(magnet("Rain rar"), c), single = try await take(magnet("Rain single"), c), both = try await take(magnet("Rain single rar"), c)
            XCTAssertEqual(packed.map(end).contains("Rain rar.rar"), id == .realDebrid, "\(id)")
            XCTAssertEqual(single.map(end), ["Rain single.bin"], "\(id)")
            XCTAssertEqual(both.map(end), [id == .realDebrid ? "Rain single rar.rar" : "Rain single rar.bin"], "\(id)")
        }
        // The user says no to one, and the others stay.
        things.append { [self] in
            let ours = try await c.add(torrent), files = try await finish(c.look(atTorrent: ours), nil, c) { try await c.look(atTorrent: $0) }, unwanted = try await c.add(magnet("Rain unwanted"))
            XCTAssertEqual(Set(files.map { "\(end($0)) \($0.size ?? 0)" }), ["Regen.bin 50000", "Grüße.txt 1234"], "\(id)")
            try await c.remove(unwanted)
            let gone = await problem("\(id)") { try await finish(c.look(atTorrent: unwanted), nil, c) { try await c.look(atTorrent: $0) } }
            XCTAssertEqual(gone?.kind, .gone, "\(id)")
            guard case .ready = try await c.look(atTorrent: ours) else { return XCTFail("\(id) has lost another one") }
        }
        // What can go wrong. Debrid-Link never says that a torrent has failed, and Premiumize has no word for passwords.
        things.append { [self] in
            for (path, kind) in [("hoster.test/gone/x", .gone), ("nowhere.test/file/x", .unsupported), ("down-hoster.test/file/x", .hostDown), ("hoster.test/error/hostLimit", .hostLimit), ("hoster.test/error/tooFast", .tooFast), ("hoster.test/error/unknown", .later), ("hoster.test/secret/x", .password)] as [(String, ServiceProblem.Kind)] where id != .premiumize || kind != .password {
                let p = await problem("\(id) \(path)") { try await open(path, c) }
                XCTAssertEqual(p?.kind, kind, "\(id) \(path)")
            }
            if id == .realDebrid { let p = await problem("fair use") { try await open("hoster.test/error/limit", c) }; XCTAssertEqual(p?.kind, .hostLimit) }
            guard id != .debridLink else {
                let full = await problem("full") { try await c.add(magnet("Rain full")) }, many = try await open("hoster.test/folder/130%20files%20slow", c)
                XCTAssertEqual(full?.kind, .limit)
                XCTAssertEqual(Set(many.map(\.path)).count, 130)
                return
            }
            for name in ["Rain dead", "Rain dead error"] {
                let p = await problem("\(id)") { try await take(magnet(name), c) }
                XCTAssertEqual(p?.kind, .gone, "\(id) \(name)")
            }
        }
        return things
    }

    func testAgainstThePretendServer() async throws {
        let server = try PretendServer()
        await withTaskGroup(of: Void.self) { group in
            for id in ServiceID.allCases { for thing in things(toTryWith: client(id, at: server), at: server) { group.addTask { do { try await thing() } catch { XCTFail("\(id): \(error)") } } } }
        }
        // An address that has expired is no reason to give up.
        for id in ServiceID.allCases {
            let c = client(id, at: server), file = try await open("hoster.test/file/Rain%2040KB.bin", c)[0], old = try await c.address(of: file)
            try await server.expire()
            let status = (try await URLSession.shared.data(from: old.url).1 as? HTTPURLResponse)?.statusCode ?? 0, new = try await fetch(c.address(of: saved(file)), from: server)
            XCTAssertGreaterThanOrEqual(status, 400, "\(id)")
            XCTAssertEqual(new.count, 40000, "\(id)")
        }
        let complaints = try await server.complaints()
        XCTAssertEqual(complaints, [])
    }
}

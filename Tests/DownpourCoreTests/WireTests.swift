import Network
import XCTest
@testable import DownpourCore

/// Connections that the engine makes by itself, and the way back to URLSession for everything that isn't meant for them.
final class WireTests: XCTestCase {
    // MARK: - Reading an answer

    private static let good = "HTTP/1.1 206 Partial Content\r\nServer: nginx\r\ncontent-type: application/zip\r\nContent-Length: 10\r\nContent-Range: bytes 5-14/100\r\nETag: \"a:b\"\r\nX-Empty:\r\nSet-Cookie: a=1; Path=/\r\nSet-Cookie: b=2; Expires=Wed, 09 Jun 2100 10:18:14 GMT\r\n\r\n"

    private func read(_ bytes: Data, piece: Int) throws -> (AnswerHead, Data)? {
        var reader = AnswerHead.Reader(), at = 0
        while at < bytes.count {
            let n = min(piece, bytes.count - at)
            // Data that doesn't begin at zero, as it can come from anywhere.
            if let (head, rest) = try reader.read(bytes[(bytes.startIndex + at)..<(bytes.startIndex + at + n)]) { return (head, rest + bytes[(bytes.startIndex + at + n)...]) }
            at += n
        }
        return nil
    }

    func testAnAnswerCanBeCutUpAnywhere() throws {
        let body = Data((0..<10).map { UInt8($0) }) + Data("\r\n\r\nHTTP/1.1 200".utf8), all = Data(Self.good.utf8) + body
        let whole = try XCTUnwrap(read(all, piece: all.count))
        XCTAssertEqual(whole.0.status, 206)
        XCTAssertEqual(whole.0.fields.count, 9 - 1)
        XCTAssertEqual(whole.0.values("CONTENT-TYPE"), ["application/zip"])
        XCTAssertEqual(whole.0.values("etag"), ["\"a:b\""])
        XCTAssertEqual(whole.0.values("x-empty"), [""])
        XCTAssertEqual(whole.0.values("Set-Cookie").count, 2)
        XCTAssertEqual(try whole.0.length(of: 5..<15), 10)
        XCTAssertTrue(whole.0.staysOpen)
        XCTAssertEqual(whole.1, body)
        for cut in 0...all.count {
            var reader = AnswerHead.Reader()
            let first = try reader.read(all.prefix(cut)), second = try first ?? reader.read(all.dropFirst(cut)), rest = first == nil ? second!.1 : first!.1 + all.dropFirst(cut)
            XCTAssertEqual(second?.0, whole.0, "cut at \(cut)")
            XCTAssertEqual(rest, body, "cut at \(cut)")
        }
        for piece in 1...7 {
            let (head, rest) = try XCTUnwrap(read(all, piece: piece))
            XCTAssertEqual(head, whole.0, "in pieces of \(piece)")
            XCTAssertEqual(rest, body, "in pieces of \(piece)")
        }
        for cut in 0..<Self.good.utf8.count { XCTAssertNil(try read(all.prefix(cut), piece: 1), "nobody knows yet what it says") }
    }

    /// What servers say that mean harm, have a bad day, or are from another century.
    func testOddAnswersAreLeftToURLSession() {
        func with(_ line: String) -> String { Self.good.replacingOccurrences(of: "Server: nginx\r\n", with: line + "\r\n") }
        let odd: [(String, String)] = [
            ("lines that end differently", Self.good.replacingOccurrences(of: "\r\n", with: "\n")), ("one that does", with("Server: nginx\nX: y")), ("half an end", with("Server: a\rb")), ("a zero", with("Server: a\0b")), ("a bell", with("Server: \u{7}")),
            ("a line that goes on", with("Server: a\r\n b")), ("one that begins with a tab", with("\tServer: a")), ("a space before the colon", with("Content-Length : 5")), ("no name", with(": 5")), ("no colon", with("Server")), ("a name with a space", with("My Server: x")), ("a name with a slash", with("a/b: x")),
            ("an older version", Self.good.replacingOccurrences(of: "HTTP/1.1", with: "HTTP/1.0")), ("a newer one", Self.good.replacingOccurrences(of: "HTTP/1.1", with: "HTTP/2")), ("small letters", Self.good.replacingOccurrences(of: "HTTP/1.1", with: "http/1.1")), ("music", "ICY 200 OK\r\n\r\n"), ("mail", "220 mail.example.com ESMTP\r\n"), ("a page", "<html>"), ("an empty line first", "\r\n" + Self.good), ("encryption", "\u{16}\u{3}\u{1}"),
            ("a status of four digits", "HTTP/1.1 2060 OK\r\n\r\n"), ("of two", "HTTP/1.1 20 OK\r\n\r\n"), ("of letters", "HTTP/1.1 2O6 OK\r\n\r\n"), ("a negative one", "HTTP/1.1 -06 OK\r\n\r\n"), ("none", "HTTP/1.1 \r\n\r\n"), ("two spaces", "HTTP/1.1  206 OK\r\n\r\n"), ("zero", "HTTP/1.1 000 OK\r\n\r\n"),
            ("a word in between", "HTTP/1.1 100 Continue\r\n\r\n" + Self.good), ("early hints", "HTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\n" + Self.good), ("another protocol", "HTTP/1.1 101 Switching Protocols\r\n\r\n"),
            ("too many lines", with((0..<300).map { "X-\($0): 1" }.joined(separator: "\r\n"))), ("a line without end", with("X: " + String(repeating: "a", count: 70_000))), ("no end at all", String(repeating: "HTTP/1.1 206 ", count: 1) + String(repeating: "a", count: 70_000)),
        ]
        for (name, text) in odd {
            for piece in [1, 3, 1 << 20] where piece > 1 || text.utf8.count < 5000 {
                XCTAssertThrowsError(try read(Data(text.utf8), piece: piece), "\(name), in pieces of \(piece)") { XCTAssertTrue($0 is Wire.Odd, name) }
            }
        }
    }

    /// Only what was asked for, whole and as it is. Whoever believes anything else writes the wrong bytes, or waits for ever.
    func testSizesThatLie() throws {
        func length(_ lines: String..., status: Int = 206, of asked: Range<Int64> = 5..<15) throws -> Int64 {
            try XCTUnwrap(read(Data("HTTP/1.1 \(status) X\r\n\(lines.map { $0 + "\r\n" }.joined())\r\n".utf8), piece: 1 << 20)).0.length(of: asked)
        }
        let size = "Content-Length: 10", range = "Content-Range: bytes 5-14/100"
        XCTAssertEqual(try length(size, range), 10)
        XCTAssertEqual(try length(size, "content-range: BYTES 5-14/*"), 10, "a server that keeps the size to itself")
        XCTAssertEqual(try length("Content-Length: 4", "Content-Range: bytes 5-8/100"), 4, "less than asked for is allowed")
        XCTAssertEqual(try length(size, range, "Content-Encoding: identity", "Transfer-Encoding-Hint: chunked"), 10)
        XCTAssertEqual(try length("Content-Length: 1", "Content-Range: bytes 0-0/1", of: 0..<1), 1)
        for (name, lines) in [
            ("no length", [range]), ("no range", [size]), ("two lengths", [size, "Content-Length: 11", range]), ("the same twice", [size, size, range]), ("two in one", ["Content-Length: 10, 10", range]), ("two ranges", [size, range, "Content-Range: bytes 5-14/200"]),
            ("a sign", ["Content-Length: +10", range]), ("a negative one", ["Content-Length: -10", range]), ("hexadecimal", ["Content-Length: 0xA", range]), ("a space", ["Content-Length: 1 0", range]), ("a fraction", ["Content-Length: 10.0", range]), ("nothing", ["Content-Length:", range]), ("more than there are", ["Content-Length: 99999999999999999999", range]), ("Arabic digits", ["Content-Length: \u{661}\u{660}", range]),
            ("too long", ["Content-Length: 11", range]), ("too short", ["Content-Length: 9", range]), ("empty", ["Content-Length: 0", "Content-Range: bytes 5-4/100"]),
            ("another beginning", [size, "Content-Range: bytes 0-9/100"]), ("one byte later", [size, "Content-Range: bytes 6-15/100"]), ("more than asked for", ["Content-Length: 11", "Content-Range: bytes 5-15/100"]), ("beyond the end of the file", [size, "Content-Range: bytes 5-14/14"]), ("backwards", [size, "Content-Range: bytes 14-5/100"]), ("negative", [size, "Content-Range: bytes -5-14/100"]), ("two at once", [size, "Content-Range: bytes 5-14/100, bytes 5-14/100"]), ("half of it", [size, "Content-Range: bytes 5-/100"]), ("no size", [size, "Content-Range: bytes 5-14"]), ("a strange size", [size, "Content-Range: bytes 5-14/**"]),
            ("other units", [size, "Content-Range: lines 5-14/100"]), ("no range at all", [size, "Content-Range: bytes */100"]), ("nonsense", [size, "Content-Range: x"]),
            ("in portions", [size, range, "Transfer-Encoding: chunked"]), ("only in portions", [range, "transfer-encoding: Chunked"]), ("packed", [size, range, "Content-Encoding: gzip"]), ("packed twice", [size, range, "Content-Encoding: identity, br"]), ("several parts", [size, "Content-Type: multipart/byteranges; boundary=x"]),
        ] { XCTAssertThrowsError(try length_(lines), name) { XCTAssertTrue($0 is Wire.Odd, name) } }
        func length_(_ lines: [String]) throws -> Int64 { try XCTUnwrap(read(Data("HTTP/1.1 206 X\r\n\(lines.map { $0 + "\r\n" }.joined())\r\n".utf8), piece: 1 << 20)).0.length(of: 5..<15) }
    }

    /// A few random bytes changed. It doesn't matter what comes of it, as long as whatever is accepted is exactly what was asked for.
    func testDamagedHeads() throws {
        var g = Generator(seed: 7), accepted = 0
        let head = Array(Self.good.utf8)
        for _ in 0..<20_000 {
            var bad = head
            for _ in 0..<Int.random(in: 1...3, using: &g) { bad[Int.random(in: 0..<bad.count, using: &g)] = [UInt8.random(in: 0...255, using: &g), 10, 13, 58, 32, 48, 57].randomElement(using: &g)! }
            guard let (h, _) = try? read(Data(bad), piece: bad.count), h.status == 206, let n = try? h.length(of: 5..<15) else { continue }
            accepted += 1
            XCTAssertTrue((1...10).contains(n))
            XCTAssertEqual(ContentRange(h.values("Content-Range")[0])?.start, 5)
            XCTAssertEqual(ContentRange(h.values("Content-Range")[0])?.end, 4 + n)
        }
        XCTAssertGreaterThan(accepted, 2000)
    }

    func testWhetherAConnectionStays() throws {
        for (line, stays) in [("X: y", true), ("Connection: keep-alive", true), ("Connection: close", false), ("connection: Close", false), ("Connection: Upgrade, close", false), ("Connection: closed", true), ("Connection: keep-alive\r\nConnection: close", false)] {
            XCTAssertEqual(try XCTUnwrap(read(Data("HTTP/1.1 206 X\r\n\(line)\r\n\r\n".utf8), piece: 100)).0.staysOpen, stays, line)
        }
    }

    // MARK: - A wire by itself

    /// Writes down what it hears.
    private final class Listener: WireUser, @unchecked Sendable {
        private let lock = NSLock(), over = DispatchSemaphore(value: 0)
        private var _data = Data(), _errors: [Error?] = [], _statuses: [Int] = [], _times: [Date] = []
        var data: Data { lock.withLock { _data } }
        var ends: [Error?] { lock.withLock { _errors } }
        var statuses: [Int] { lock.withLock { _statuses } }
        /// When something came.
        var times: [Date] { lock.withLock { _times } }
        /// How much it takes before it wants to stop.
        var most = Int.max
        var isWelcome = true
        func fetch(_ f: Wire.Fetch, answered http: HTTPURLResponse, goOn: @escaping (Bool) -> Void) { lock.withLock { _statuses.append(http.statusCode) }; DispatchQueue.global().async { goOn(self.isWelcome) } }
        func fetch(_ f: Wire.Fetch, received data: Data) { let n = lock.withLock { _data += data; _times.append(Date()); return _data.count }; if n >= most { f.cancel() } }
        func fetch(_ f: Wire.Fetch, ended error: Error?) { lock.withLock { _errors.append(error) }; over.signal() }
        /// Waits for the end of a fetch. What it was is in `ends`.
        func wait(_ seconds: Double = 20, line: UInt = #line) { XCTAssertEqual(over.wait(timeout: .now() + seconds), .success, "it never ended", line: line) }
        func forget() { lock.withLock { _data = Data(); _statuses = []; _errors = []; _times = [] } }
    }

    private func request(_ url: URL, _ range: Range<Int64>) -> URLRequest { RequestSpec(url: url).urlRequest(range: "bytes=\(range.lowerBound)-\(range.upperBound - 1)") }

    private func fetch(_ wire: Wire, _ l: Listener, _ server: RawServer, _ range: Range<Int64>, line: UInt = #line) throws -> Wire.Fetch {
        l.forget()
        let f = try XCTUnwrap(wire.fetch(request(server.url, range), range), line: line)
        f.resume()
        l.wait(line: line)
        return f
    }

    func testSeveralRequestsOverOneConnection() throws {
        let server = try RawServer(size: 3_000_000), l = Listener(), wire = Wire(for: l, cookies: nil)
        for range in [0..<1_000_000, 1_000_000..<1_000_001, 2_999_999..<3_000_000, 500..<2_500_000] as [Range<Int64>] {
            let f = try fetch(wire, l, server, range)
            XCTAssertNil(l.ends[0]); XCTAssertEqual(l.ends.count, 1); XCTAssertTrue(f.leavesOpen)
            XCTAssertEqual(l.data, server.body[Int(range.lowerBound)..<Int(range.upperBound)])
        }
        XCTAssertEqual(server.guests, 1)
        // Closing it really closes it, and nobody hears of it any more.
        wire.close()
        server.waitUntilGone(1)
        XCTAssertEqual(l.ends.count, 1)
    }

    /// Servers get tired of waiting. That shows when the next request goes out, or before.
    func testAServerThatHasHungUpIsDialledAgain() throws {
        for (name, delay) in [("noticed before", 0.3), ("at the same time", 0.0)] {
            let server = try RawServer(size: 100_000), l = Listener(), wire = Wire(for: l, cookies: nil)
            server.answer = { r in [.say(r.part), .wait(delay == 0 ? 0.002 : 0), .hangUp] }
            for n in 1...10 {
                _ = try fetch(wire, l, server, 0..<50_000)
                XCTAssertNil(l.ends[0], "\(name): \(n)"); XCTAssertEqual(l.data, server.body.prefix(50_000), "\(name): \(n)")
                if delay > 0 { usleep(useconds_t(delay * 1e6)) }
            }
            XCTAssertGreaterThanOrEqual(server.guests, delay > 0 ? 10 : 2, name)
            wire.close()
        }
        // It says so. Then nobody even tries.
        let server = try RawServer(size: 100_000), l = Listener(), wire = Wire(for: l, cookies: nil)
        server.answer = { r in [.say(r.part(more: "Connection: close\r\n"))] }
        for _ in 1...3 { let f = try fetch(wire, l, server, 0..<50_000); XCTAssertNil(l.ends[0]); XCTAssertFalse(f.leavesOpen) }
        XCTAssertEqual(server.guests, 3)
        server.waitUntilGone(3)
    }

    /// What has come is handed over, no more than that, and then there is an error.
    func testAnswersThatBreakOff() throws {
        for size in [0, 1, 1000, 70_000, 399_999] {
            let server = try RawServer(size: 1_000_000), l = Listener(), wire = Wire(for: l, cookies: nil)
            server.answer = { r in [.say(r.head() + r.body.prefix(size)), .hangUp] }
            let f = try fetch(wire, l, server, 100..<400_100)
            XCTAssertEqual(l.ends.count, 1); XCTAssertEqual(l.ends[0] as? DownloadError, Wire.lost, "\(size)"); XCTAssertFalse(f.leavesOpen)
            XCTAssertEqual(l.data, server.body[100..<100 + size], "\(size)")
        }
        // It hangs up without a word, or in the middle of one.
        for words in ["", "HTTP/1.1 206 Part", "HTTP/1.1 206 X\r\nContent-Length: 10\r\n"] {
            let server = try RawServer(size: 1000), l = Listener(), wire = Wire(for: l, cookies: nil)
            server.answer = { _ in [.say(Data(words.utf8)), .hangUp] }
            _ = try fetch(wire, l, server, 0..<10)
            XCTAssertEqual(l.ends[0] as? DownloadError, Wire.lost, words); XCTAssertEqual(l.statuses, []); XCTAssertEqual(l.data, Data())
        }
    }

    /// What comes after the end belongs to nobody, and the next answer could begin with anything.
    func testMoreThanPromised() throws {
        let server = try RawServer(size: 100_000), l = Listener(), wire = Wire(for: l, cookies: nil)
        server.answer = { r in [.say(r.part + Data("HTTP/1.1 206 X\r\nContent-Length: 5\r\nContent-Range: bytes 0-4/100000\r\n\r\nwrong".utf8))] }
        for _ in 1...3 { _ = try fetch(wire, l, server, 0..<5); XCTAssertNil(l.ends[0]); XCTAssertEqual(l.data, server.body.prefix(5)); usleep(20_000) }
        XCTAssertEqual(server.guests, 3)
    }

    func testStoppingInTheMiddle() throws {
        let server = try RawServer(size: 50_000_000), l = Listener(), wire = Wire(for: l, cookies: nil)
        l.most = 200_000
        let f = try fetch(wire, l, server, 0..<50_000_000)
        XCTAssertEqual((l.ends[0] as? URLError)?.code, .cancelled); XCTAssertEqual(l.ends.count, 1); XCTAssertFalse(f.leavesOpen)
        XCTAssertEqual(l.data, server.body.prefix(l.data.count)); XCTAssertLessThan(l.data.count, 5_000_000)
        server.waitUntilGone(1)
        // Before there is an answer, before there is a connection, and after it is over.
        server.answer = { _ in [] }
        l.forget()
        let g = try XCTUnwrap(wire.fetch(request(server.url, 0..<10), 0..<10))
        g.resume(); usleep(100_000); g.cancel(); g.cancel(); l.wait()
        XCTAssertEqual((l.ends[0] as? URLError)?.code, .cancelled); XCTAssertEqual(l.ends.count, 1)
        server.waitUntilGone(2)
        l.forget()
        let h = try XCTUnwrap(wire.fetch(request(server.url, 0..<10), 0..<10))
        h.resume(); h.cancel(); l.wait(); usleep(50_000); h.cancel(); usleep(50_000)
        XCTAssertEqual(l.ends.count, 1)
        // And the wire is as good as new.
        server.answer = { [.say($0.part)] }; l.most = .max
        _ = try fetch(wire, l, server, 7..<20)
        XCTAssertEqual(l.data, server.body[7..<20])
        // An answer nobody wants.
        l.isWelcome = false
        _ = try fetch(wire, l, server, 7..<20)
        XCTAssertEqual(l.statuses, [206]); XCTAssertEqual(l.data, Data()); XCTAssertEqual((l.ends[0] as? URLError)?.code, .cancelled)
    }

    /// While ranges are being shared out, a connection may get one after the other before it has asked for any of them.
    func testChangingOnesMindIsCheap() throws {
        let server = try RawServer(size: 1000), l = Listener(), wire = Wire(for: l, cookies: nil)
        for n in 0..<500 {
            let f = try XCTUnwrap(wire.fetch(request(server.url, 0..<10), 0..<10))
            f.resume()
            if n % 3 == 0 { usleep(20) }
            f.cancel(); l.wait()
        }
        // On a busy Mac, one or the other has its answer before anybody can change their mind.
        XCTAssertEqual(l.ends.count, 500); XCTAssertEqual(l.data, Data(repeatElement(server.body[0..<10], count: l.ends.filter { $0 == nil }.count).joined()))
        _ = try fetch(wire, l, server, 5..<10)
        XCTAssertEqual(l.data, server.body[5..<10])
        XCTAssertLessThan(server.guests, 300, "within this Mac, a connection sometimes stands before anybody can change their mind")
    }

    func testOtherAnswersAreOnlyReported() throws {
        for status in [200, 204, 301, 302, 304, 307, 401, 403, 404, 407, 416, 429, 500, 503] {
            let server = try RawServer(size: 100), l = Listener(), wire = Wire(for: l, cookies: nil)
            server.answer = { _ in [.say(Data("HTTP/1.1 \(status) X\r\nLocation: /elsewhere\r\nWWW-Authenticate: Basic realm=x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nsorry\r\n0\r\n\r\n".utf8))] }
            _ = try fetch(wire, l, server, 0..<10)
            XCTAssertEqual(l.statuses, [status]); XCTAssertEqual(l.data, Data()); XCTAssertEqual((l.ends[0] as? URLError)?.code, .cancelled)
            XCTAssertEqual(server.requests.count, 1, "nobody follows a redirect here")
        }
    }

    func testNobodyThere() throws {
        let l = Listener(), wire = Wire(for: l, cookies: nil)
        for (url, why) in [("http://127.0.0.1:9/a", "Could not connect to the server."), ("http://nowhere.invalid/a", "A server with the specified hostname could not be found.")] {
            l.forget()
            try XCTUnwrap(wire.fetch(request(URL(string: url)!, 0..<10), 0..<10)).resume(); l.wait()
            XCTAssertEqual(l.ends[0] as? DownloadError, .network(why))
        }
    }

    /// Whatever comes is handed over soon, however little it is. Otherwise a slow server would look like one that has died.
    func testASuddenlySlowServer() throws {
        let server = try RawServer(size: 40_000_000), l = Listener(), wire = Wire(for: l, cookies: nil)
        server.answer = { r in [.say(r.head() + r.body.prefix(20_000_000))] + (0..<30).flatMap { [.wait(0.1), .say(r.body.dropFirst(20_000_000 + $0 * 100).prefix(100))] } + [.hangUp] }
        try XCTUnwrap(wire.fetch(request(server.url, 0..<40_000_000), 0..<40_000_000)).resume()
        l.wait(30)
        XCTAssertEqual(l.data.count, 20_003_000)
        XCTAssertEqual(l.ends[0] as? DownloadError, Wire.lost)
        let slow = l.times.suffix(20)
        XCTAssertLessThan(zip(slow, slow.dropFirst()).map { $1.timeIntervalSince($0) }.max()!, 0.6)
    }

    /// What macOS says about the network. Nobody can pull out a cable here, so this only pretends that it does.
    func testTheNetworkComesAndGoes() throws {
        let server = try RawServer(size: 1_000_000), l = Listener(), wire = Wire(for: l, cookies: nil)
        server.answer = { r in [.say(r.head() + r.body.prefix(1000)), .wait(4), .say(r.body.dropFirst(1000))] }
        func begin() throws -> Wire.Fetch { l.forget(); let f = try XCTUnwrap(wire.fetch(request(server.url, 0..<500_000), 0..<500_000)); f.resume(); usleep(300_000); return f }
        // It is back before anybody gives up.
        var f = try begin()
        wire.queue.sync { wire.wayChanged(isThere: false) }; usleep(1_000_000); wire.queue.sync { wire.wayChanged(isThere: true) }
        l.wait()
        XCTAssertNil(l.ends[0]); XCTAssertTrue(f.leavesOpen); XCTAssertEqual(l.data, server.body.prefix(500_000)); XCTAssertEqual(server.guests, 1)
        // It isn't. What has come by then stays.
        f = try begin()
        let begun = Date()
        wire.queue.sync { wire.wayChanged(isThere: false) }
        l.wait()
        XCTAssertEqual(Date().timeIntervalSince(begun), 3, accuracy: 0.5); XCTAssertEqual(l.ends[0] as? DownloadError, Wire.lost); XCTAssertEqual(l.data, server.body.prefix(1000)); XCTAssertEqual(l.ends.count, 1)
        server.waitUntilGone(1)
        // Nothing is under way, so the next one takes another line.
        server.answer = { [.say($0.part)] }
        _ = try fetch(wire, l, server, 0..<10); XCTAssertEqual(server.guests, 2)
        wire.queue.sync { wire.wayChanged(isThere: false) }; server.waitUntilGone(2)
        _ = try fetch(wire, l, server, 0..<10); XCTAssertEqual(server.guests, 3); XCTAssertNil(l.ends[0])
        // A better way: what is under way finishes, and the line is left alone after that.
        server.answer = { r in [.say(r.head() + r.body.prefix(1000)), .wait(0.6), .say(r.body.dropFirst(1000))] }
        f = try begin()
        wire.queue.sync { wire.otherWayChanged(isBetter: true) }
        l.wait()
        XCTAssertNil(l.ends[0]); XCTAssertFalse(f.leavesOpen); XCTAssertEqual(l.data, server.body.prefix(500_000)); XCTAssertEqual(server.guests, 3)
        _ = try fetch(wire, l, server, 0..<10); XCTAssertEqual(server.guests, 4)
        wire.queue.sync { wire.otherWayChanged(isBetter: true) }; server.waitUntilGone(4)
    }

    /// There has to be a round before anything is so full that the server has to stop, whatever the speed is.
    func testPausesBetweenRounds() {
        /// Whether it settles, and where. `per` is how fast the fastest connection is, `all` how fast they are together.
        func settle(per: Double, all: Double, from start: Double = Pump.shortest) -> Double {
            var pause = start
            for _ in 0..<200 { pause = Pump.next(pause, fullest: per * pause / Double(4 << 20), rate: all) }
            for _ in 0..<20 { let next = Pump.next(pause, fullest: per * pause / Double(4 << 20), rate: all); XCTAssertEqual(next, pause, accuracy: pause * 0.2); pause = next }
            return pause
        }
        XCTAssertEqual(settle(per: 0, all: 0), Pump.longestIfSlow)
        XCTAssertEqual(settle(per: 50_000, all: 800_000), Pump.longestIfSlow)
        XCTAssertEqual(settle(per: 4e6, all: 60e6), Pump.longest)
        for start in [Pump.shortest, Pump.longest, Pump.longestIfSlow] {
            for per in [20e6, 50e6, 110e6, 130e6] { XCTAssertLessThan(per * settle(per: per, all: per, from: start) / Double(4 << 20), 0.36, "at \(per)") }
        }
        XCTAssertEqual(settle(per: 5e9, all: 5e9), Pump.shortest)
        XCTAssertLessThan(Pump.next(0.05, fullest: 0.9, rate: 1e8), 0.02, "at once if it is needed")
        XCTAssertLessThan(Pump.next(0.01, fullest: 0.01, rate: 1e8), 0.012, "but longer ones only little by little")
    }

    // MARK: - What macOS says

    func testWhereAServerIs() throws {
        let both = SocketAddress.all(of: "localhost", 8080)
        XCTAssertEqual(Set(both.map(\.family)), [AF_INET, AF_INET6]); XCTAssertNotEqual(both[0].family, both[1].family, "both kinds take turns")
        XCTAssertEqual(SocketAddress.all(of: "nowhere.invalid", 80), []); XCTAssertEqual(SocketAddress.all(of: "a b", 80), [])
        let mine = SocketAddress.ofThisMac
        for a in both { let me = mine.first { $0.address.isSamePlace(as: a) }; XCTAssertEqual(me?.way, "lo0"); XCTAssertNotEqual(me?.address, a, "the port is another one") }
        XCTAssertFalse(both[0].isSamePlace(as: both[1]))
        XCTAssertNil(mine.first { $0.address.isSamePlace(as: SocketAddress.all(of: "192.0.2.1", 80)[0]) })
    }

    /// Where a server was a moment ago, nobody answers any more, or takes for ever to.
    func testAServerThatHasMoved() throws {
        let server = try RawServer(size: 1000), port = server.port
        // Nobody lives at the second one, and nobody says so.
        let nobody = SocketAddress.all(of: "127.0.0.1", 9)[0], silent = SocketAddress.all(of: "127.0.0.2", port)[0]
        for (name, old, longest) in [("refused", nobody, 1.0), ("silent", silent, 2.0)] {
            let pump = Pump(), l = Listener(), wire = Wire(for: l, cookies: nil, pump: pump), begun = Date()
            pump.queue.sync { pump.known[Plug.Server(name: "127.0.0.1", port: port, isSecure: false)] = old }
            _ = try fetch(wire, l, server, 5..<10)
            XCTAssertNil(l.ends[0], name); XCTAssertEqual(l.data, server.body[5..<10], name); XCTAssertLessThan(Date().timeIntervalSince(begun), longest, name)
            pump.queue.sync { XCTAssertNotEqual(pump.known.values.first, old, name) }
            wire.close()
        }
    }

    /// Whoever answers for a name can send somebody to any number of places where nobody is.
    func testANameThatLeadsNowhere() throws {
        func open() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
        let server = try RawServer(size: 1000), nobody = (1...40).flatMap { SocketAddress.all(of: "127.0.1.\($0)", 80) }
        let l = Listener(), wire = Wire(for: l, cookies: nil, pump: Pump { $0 == "files.example" ? nobody : SocketAddress.all(of: $0, $1) }), before = open()
        let f = try XCTUnwrap(wire.fetch(request(URL(string: "http://files.example/a")!, 0..<10), 0..<10))
        f.resume(); usleep(4_000_000)
        XCTAssertGreaterThan(open() - before, 3, "others have their turn"); XCTAssertLessThanOrEqual(open() - before, 9, "but not all of them")
        // Somebody else may want to go there, but nobody waits for that for ever.
        f.cancel(); l.wait(); usleep(4_000_000)
        XCTAssertLessThanOrEqual(open() - before, 1)
        _ = try fetch(wire, l, server, 5..<10)
        XCTAssertNil(l.ends[0]); XCTAssertEqual(l.data, server.body[5..<10])
    }

    /// The certificate has to be one that macOS trusts, for this very name, and still good.
    func testCertificates() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("seal-\(UUID())"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
        func certificate(_ days: Int) throws -> SecCertificate {
            let p = Process(), pem = folder.appendingPathComponent("\(days).pem"), conf = folder.appendingPathComponent("conf")
            try "[req]\ndistinguished_name=n\nx509_extensions=x\nprompt=no\n[n]\nCN=files.example\n[x]\nsubjectAltName=DNS:files.example\nextendedKeyUsage=serverAuth\nbasicConstraints=critical,CA:TRUE\n".write(to: conf, atomically: true, encoding: .utf8)
            p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl"); p.standardError = FileHandle.nullDevice
            p.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-keyout", folder.appendingPathComponent("key").path, "-out", pem.path, "-days", "\(days)", "-config", conf.path]
            try p.run(); p.waitUntilExit()
            let text = try String(contentsOf: pem, encoding: .utf8).components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
            return try XCTUnwrap(SecCertificateCreateWithData(nil, try XCTUnwrap(Data(base64Encoded: text)) as CFData))
        }
        func judge(_ c: SecCertificate, _ name: String, isKnown: Bool = true, _ pump: Pump = Pump()) throws -> Bool {
            // Each connection asks about an object of its own. If several ask about the very same one, macOS starts over in the middle of the first
            // answer, and says no.
            let three = (0..<3).map { _ in
                var trust: SecTrust?
                XCTAssertEqual(SecTrustCreateWithCertificates(c, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
                if isKnown { SecTrustSetAnchorCertificates(trust!, [c] as CFArray) }
                return trust!
            }
            let done = expectation(description: name); done.expectedFulfillmentCount = 3
            nonisolated(unsafe) var said: [Bool] = []
            pump.queue.sync { for trust in three { pump.judge(trust, of: name) { said.append($0); done.fulfill() } } }
            wait(for: [done], timeout: 20)
            XCTAssertEqual(Set(said).count, 1)
            return said[0]
        }
        let good = try certificate(90), long = try certificate(4000), pump = Pump()
        XCTAssertTrue(try judge(good, "files.example", pump)); XCTAssertTrue(try judge(good, "files.example", pump), "remembered")
        XCTAssertFalse(try judge(good, "other.example", pump), "another name"); XCTAssertFalse(try judge(good, "example", pump)); XCTAssertFalse(try judge(good, "evil-files.example", pump)); XCTAssertFalse(try judge(good, "", pump))
        XCTAssertFalse(try judge(good, "files.example", isKnown: false), "nobody has ever heard of who has signed it")
        XCTAssertFalse(try judge(long, "files.example"), "good for longer than macOS allows")
    }

    /// Many connections at once, all of them emptied by the same pump, with somebody changing their mind all the time.
    /// Whoever comes in a moment finds the connection there. If nobody comes, it doesn't stay.
    func testDialledAhead() throws {
        let server = try RawServer(size: 100_000), other = try RawServer(size: 100_000), l = Listener(), wire = Wire(for: l, cookies: nil)
        func isOpen(_ n: Int, _ s: RawServer) -> Bool { let end = Date().addingTimeInterval(1); while s.guests < n, Date() < end { usleep(5000) }; return s.guests == n }
        wire.dialAhead(for: request(server.url, 0..<1)); wire.dialAhead(for: request(server.url, 0..<1))
        XCTAssertTrue(isOpen(1, server)); usleep(100_000); XCTAssertEqual(server.requests.count, 0, "asked already")
        _ = try fetch(wire, l, server, 5..<1000)
        XCTAssertNil(l.ends[0]); XCTAssertEqual(l.data, server.body[5..<1000]); XCTAssertEqual(server.guests, 1, "dialled twice")
        // Wanted right away, while it still dials, and somewhere else.
        let second = Listener(), next = Wire(for: second, cookies: nil)
        next.dialAhead(for: request(server.url, 0..<1)); _ = try fetch(next, second, server, 0..<10)
        XCTAssertEqual(second.data, server.body[0..<10]); XCTAssertEqual(server.guests, 2)
        let third = Listener(), last = Wire(for: third, cookies: nil)
        last.dialAhead(for: request(server.url, 0..<1)); _ = try fetch(last, third, other, 0..<10)
        XCTAssertEqual(third.data, other.body[0..<10]); XCTAssertEqual(other.guests, 1)
        // Nobody comes, or the server has hung up by the time that somebody does.
        let fourth = Listener(), idle = Wire(for: fourth, cookies: nil), before = server.guests
        idle.dialAhead(for: request(server.url, 0..<1)); XCTAssertTrue(isOpen(before + 1, server)); usleep(3_600_000)
        XCTAssertEqual(server.stillThere, 2, "two keep theirs for the next request, and the others have gone")
        _ = try fetch(idle, fourth, server, 0..<10); XCTAssertEqual(fourth.data, server.body[0..<10])
        let fifth = Listener(), stale = Wire(for: fifth, cookies: nil)
        stale.dialAhead(for: request(server.url, 0..<1)); usleep(200_000); server.isAway = true; usleep(200_000); server.isAway = false
        _ = try fetch(stale, fifth, server, 0..<10); XCTAssertEqual(fifth.data, server.body[0..<10])
        // Nobody is there at all, and it is closed in between.
        let sixth = Wire(for: Listener(), cookies: nil)
        sixth.dialAhead(for: request(URL(string: "http://127.0.0.1:9/a")!, 0..<1)); usleep(100_000); sixth.dialAhead(for: request(server.url, 0..<1)); sixth.close(); sixth.dialAhead(for: request(server.url, 0..<1)); usleep(200_000)
        withExtendedLifetime((wire, next, last, idle, stale)) {}
    }

    func testManyAtOnce() throws {
        let server = try RawServer(size: 3_000_000), pump = Pump(), done = DispatchGroup()
        let wires = (0..<24).map { _ in let l = Listener(); return (l, Wire(for: l, cookies: nil, pump: pump)) }
        for (n, (l, wire)) in wires.enumerated() {
            DispatchQueue.global().async(group: done) {
                var g = Generator(seed: UInt64(n + 1))
                for _ in 0..<40 {
                    let a = Int64.random(in: 0..<2_900_000, using: &g), b = min(3_000_000, a + Int64.random(in: 1...600_000, using: &g)), isStopped = Int.random(in: 0..<4, using: &g) == 0
                    l.forget()
                    guard let f = wire.fetch(self.request(server.url, a..<b), a..<b) else { return XCTFail("nothing for a wire") }
                    f.resume()
                    if isStopped { usleep(.random(in: 0...3000, using: &g)); f.cancel() }
                    l.wait()
                    XCTAssertEqual(l.ends.count, 1); XCTAssertEqual(l.data, server.body[Int(a)..<Int(a) + l.data.count])
                    if l.ends[0] == nil { XCTAssertEqual(l.data.count, Int(b - a)) } else { XCTAssertTrue(isStopped, "\(l.ends)") }
                }
            }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 60), .success)
        wires.forEach { $0.1.close() }
        server.waitUntilGone(server.guests)
    }

    /// Thousands of requests, with and without a new connection for each.
    func testNothingIsLeftBehind() throws {
        func open() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
        func threads() -> Int { var list: thread_act_array_t?, n = mach_msg_type_number_t(); task_threads(mach_task_self_, &list, &n); if let list { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(n) * MemoryLayout<thread_t>.stride)) }; return Int(n) }
        let server = try RawServer(size: 1_000_000)
        var before = 0
        weak var last: Wire?
        for round in 0..<30 {
            try autoreleasepool {
                let l = Listener(), wire = Wire(for: l, cookies: nil)
                last = wire
                for n in 0..<50 {
                    server.answer = { r in [.say(n % 5 == 0 ? r.part(more: "Connection: close\r\n") : r.part)] }
                    let a = Int64(n * 100), f = try fetch(wire, l, server, a..<a + 10_000)
                    XCTAssertNil(l.ends[0]); XCTAssertEqual(l.data, server.body[Int(a)..<Int(a) + 10_000]); XCTAssertEqual(f.leavesOpen, n % 5 != 0)
                }
                // Some are closed, some are forgotten, and some are in the middle of something.
                if round % 3 == 0 { wire.close() } else if round % 3 == 1 { let f = wire.fetch(request(server.url, 0..<1_000_000), 0..<1_000_000); f?.resume() }
            }
            if round == 4 { usleep(300_000); before = open() }
        }
        server.waitUntilGone(server.guests)
        usleep(300_000)
        XCTAssertNil(last)
        XCTAssertLessThanOrEqual(open(), before + 3)
        XCTAssertLessThan(threads(), 40)
    }

    // MARK: - What a server gets to see

    /// The first request comes from URLSession and the others don't. What they say has to be the same, and the same as without wires.
    func testServersSeeTheSameRequests() async throws {
        let paths = ["/file.zip", "/", "", "/a%20b//c/../d;x=1?y=%7C&z=[1]&q='()*!$,+", "/?", "?a=b/c?d", "/%E4%BD%A0%2F.bin?x=%25#part", "/a|b?c|d=\"e\"", "/über/ß.zip?ü=1"]
        for (n, path) in paths.enumerated() {
            var seen: [Set<Set<String>>] = []
            for usesWires in [true, false] {
                let server = try RawServer(size: 6_000_000)
                server.speed = 4_000_000
                server.answer = { r in [.say(r.part(more: "Set-Cookie: seen=\(n); Path=/\r\nSet-Cookie: abc=1; Path=/; Max-Age=1000\r\nSet-Cookie: other=x; Path=/nowhere\r\n"))] }
                let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)\(path)"))
                var spec = RequestSpec(url: url, referrer: "https://page.example/a?b=c", headers: n % 2 == 0 ? ["X-Key": "secret, really", "Accept": "video/*;q=0.9", "Sec-GPC": "1", "Origin": "https://page.example", "x-lower": "  a  b ", "sec-ch-ua": "\"Chromium\";v=\"142\"", "Empty": ""] : [:])
                spec.cookies = [("b", "2", "/"), ("a", "1=2==", "/"), ("deep", "x", "/a%20b"), ("elsewhere", "no", "/nowhere"), ("quoted", "\"x y\"", "/"), ("list", "1,2;3", "/"), ("empty", "", "/"), ("_ga.x", "GA1.2%7C3", "/")].map { BrowserCookie(name: $0, value: $1, domain: "127.0.0.1", path: $2) }
                spec.cookies.append(BrowserCookie(name: "safe", value: "1", domain: "127.0.0.1", secure: true)) // not for plain http
                if n == 3 { spec.headers["Accept-Language"] = "de, en;q=0.5"; spec.headers["Cache-Control"] = "max-age=0" }
                if n == 5 { spec.headers["accept-language"] = "fr"; spec.headers["cache-control"] = "no-store"; spec.headers["pragma"] = "no-cache" }
                let job = try await finish(spec, server) { $0.usesWires = usesWires }
                XCTAssertEqual(job.overWires > 5, usesWires, path)
                // Cookies come in the order in which they were made, as far as that can be told apart, and that isn't the same every time.
                func sorted(_ line: String) -> String { line.hasPrefix("Cookie: ") ? line.dropFirst(8).components(separatedBy: "; ").sorted().joined(separator: "; ") : line }
                let heads = server.requests.map { $0.head.replacingOccurrences(of: "\(server.port)", with: "PORT").components(separatedBy: "\r\n").filter { !$0.hasPrefix("Range:") }.map(sorted) }
                for head in heads { XCTAssertEqual(Set(head).count, head.count, "something is there twice: \(head)") }
                seen.append(Set(heads.map { Set($0) }))
            }
            XCTAssertEqual(seen[0], seen[1], path)
            XCTAssertEqual(seen[0].count, 2, "one kind before there are more cookies, and one after")
        }
    }

    /// Load balancers put a cookie into every answer. Apple's jars crash when two are busy with one at the same time.
    func testACookieInEveryAnswer() async throws {
        let server = try RawServer(size: 12_000_000)
        server.answer = { r in [.say(r.part(more: "Set-Cookie: node=\(r.number % 7); Path=/\r\nSet-Cookie: seen=\(r.number); Path=/\r\n"))] }
        for _ in 0..<10 {
            let job = try await finish(RequestSpec(url: server.url), server) { $0.largestRequest = 100_000 }
            XCTAssertGreaterThan(job.overWires, 50)
        }
    }

    /// Whatever one side has been told, the other has to say as well.
    func testCookiesGoFromWiresToURLSession() async throws {
        let server = try RawServer(size: 12_000_000)
        server.speed = 4_000_000
        server.answer = { r in
            let pass = r.head.components(separatedBy: "\r\n").first { $0.hasPrefix("Cookie: ") }
            // Only wires hear of the second pass, and after that they get nothing that they could read.
            if r.number <= 16 { return [.say(r.part(more: "Set-Cookie: pass=\(r.number == 1 ? 1 : 2); Path=/\r\n"))] }
            guard pass == "Cookie: pass=2" else { return [.say(Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".utf8))] }
            return [.say(Data("HTTP/1.1 103 Early Hints\r\n\r\n".utf8) + r.part)]
        }
        let job = try await finish(RequestSpec(url: server.url), server) { $0.largestRequest = 400_000 }
        XCTAssertTrue((5...15).contains(job.overWires), "\(job.overWires)")
        XCTAssertGreaterThan(server.requests.count, 30)
    }

    /// After a while, the old pass isn't good any more, and the new one comes with the refusal.
    func testANewCookieComesWithARefusal() async throws {
        var refused: [Int] = []
        for usesWires in [true, false] {
            let server = try RawServer(size: 16_000_000), begun = Date()
            server.speed = 1_000_000
            nonisolated(unsafe) var count = 0
            server.answer = { r in
                // The first one breaks off, so that everybody goes over wires after that.
                if r.number == 1 { return [.say(r.head(more: "Set-Cookie: pass=1; Path=/\r\n") + r.body.prefix(300_000)), .hangUp] }
                let isLate = Date().timeIntervalSince(begun) > 0.6, pass = r.head.components(separatedBy: "\r\n").first { $0.hasPrefix("Cookie: ") }
                if isLate, pass != "Cookie: pass=2" { count += 1; return [.say(Data("HTTP/1.1 503 Busy\r\nSet-Cookie: pass=2; Path=/\r\nContent-Length: 0\r\n\r\n".utf8))] }
                return [.say(r.part)]
            }
            _ = try await finish(RequestSpec(url: server.url), server) { $0.largestRequest = 400_000; $0.usesWires = usesWires }
            refused.append(count)
        }
        XCTAssertGreaterThan(refused[0], 0)
        XCTAssertLessThanOrEqual(refused[0], refused[1] + 16, "sixteen may have asked before they knew")
    }

    /// Asked through a proxy, which is the only way to see that for addresses that don't exist.
    func testTheServerIsWrittenTheWayURLSessionDoesIt() async throws {
        let server = try RawServer(size: 10), configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(server.port)]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for text in ["http://files.example/a", "http://files.example:80/a", "http://files.example:8080", "http://FILES.example:080/a?b", "http://files.example./a", "http://my_files.example/a", "http://[2001:db8::1]:80/a", "http://[2001:DB8::1]/a", "http://bücher.example/ü", "http://1.2.3/a"] {
            let request = URLRequest(url: try XCTUnwrap(URL(string: text)))
            _ = try await session.data(for: request)
            let lines = server.requests.last!.head.components(separatedBy: "\r\n"), ours = Wire.Address(request)
            XCTAssertTrue(lines.contains("Host: \(ours?.host ?? "-")"), "\(ours?.host ?? "-") for \(lines)")
            XCTAssertEqual(lines[0], "GET http://\(ours?.host ?? "-")\(ours?.target ?? "-") HTTP/1.1")
        }
    }

    func testAddressesThatAreNotForAWire() {
        func address(_ s: String, _ change: (inout URLRequest) -> Void = { _ in }) -> Wire.Address? { URL(string: s).flatMap { var r = URLRequest(url: $0); change(&r); return Wire.Address(r) } }
        let plain = address("https://Files.Example.com/a?b#c")
        XCTAssertEqual(plain?.server.name, "files.example.com"); XCTAssertEqual(plain?.host, "files.example.com"); XCTAssertEqual(plain?.server.port, 443); XCTAssertEqual(plain?.server.isSecure, true); XCTAssertEqual(plain?.target, "/a?b")
        XCTAssertEqual(address("http://example.com:80/")?.host, "example.com:80"); XCTAssertEqual(address("http://example.com:8080")?.host, "example.com:8080"); XCTAssertEqual(address("http://example.com:8080")?.target, "/")
        XCTAssertEqual(address("http://[::1]:8080/a")?.server.name, "::1"); XCTAssertEqual(address("http://[::1]:8080/a")?.host, "[::1]:8080")
        for odd in ["ftp://example.com/a", "file:///a", "http://user@example.com/", "http://user:secret@example.com/", "http://example.com:0/", "http://example.com:70000/", "http://ex%41mple.com/", "http://example.com:/", "data:,x", "https://example.com./a", "https://192.0.2.7/a", "https://[2001:db8::1]/a", "https://3221225991/a"] { XCTAssertNil(address(odd), odd) }
        XCTAssertNil(address("http://example.com/") { $0.httpMethod = "POST" }); XCTAssertNil(address("http://example.com/") { $0.httpBody = Data([1]) })
        // Two servers are the same if they are spoken to in the same way.
        XCTAssertEqual(address("http://a.example/1"), address("http://A.example:80/2")); XCTAssertNotEqual(address("http://a.example/"), address("https://a.example/")); XCTAssertNotEqual(address("http://a.example/"), address("http://b.example/")); XCTAssertNotEqual(address("http://a.example/"), address("http://a.example:81/"))
        for (name, value) in [("X", "a\r\nY: b"), ("X", "ü"), ("X", "a\0"), ("X\r\nY", "b")] {
            var r = URLRequest(url: URL(string: "http://example.com/")!)
            r.setValue(value, forHTTPHeaderField: name)
            let text = Wire.Address(r)?.text(r, cookies: nil).map { String(decoding: $0, as: UTF8.self) }
            XCTAssertTrue(text == nil || !text!.contains("\r\nY") && !text!.contains("ü"), "\(name): \(value)")
        }
    }

    /// macOS has a list of names that are only for https, whatever a link says, and only URLSession gets to see it. So where nothing is encrypted, it
    /// goes first.
    func testURLSessionGoesFirstWhereNothingIsEncrypted() async throws {
        let server = try RawServer(size: 400_000), other = try RawServer(size: 100_000), folder = FileManager.default.temporaryDirectory.appendingPathComponent("first-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertFalse(Wire.isFor(request(server.url, 0..<10)), "nobody has been there")
        XCTAssertTrue(Wire.isFor(request(URL(string: "https://files.example/a")!, 0..<10)), "with a certificate, there is nothing to find out")
        let parts = (0..<40).map { StreamPlan.Part(url: server.url, range: Int64($0) * 10_000..<Int64($0 + 1) * 10_000) }
        let files = try await PieceDownload([.init(isVideo: false, request: RequestSpec(url: server.url), parts: parts, container: "zip", id: "1")], work: folder, connections: 4, proxy: nil, limiters: []).run {}
        XCTAssertEqual(try Data(contentsOf: files[0]), server.body)
        XCTAssertTrue(Wire.isFor(request(server.url, 0..<10)), "URLSession was there, and nothing was encrypted")
        XCTAssertFalse(Wire.isFor(request(other.url, 0..<10)), "that says nothing about others")
    }

    func testProxies() {
        let there = URL(string: "https://files.example.com/a")!, plain = URL(string: "http://files.example.com/a")!, all: [String: Any] = ["HTTPEnable": 1, "HTTPProxy": "p", "HTTPPort": 80, "HTTPSEnable": 1, "HTTPSProxy": "p", "HTTPSPort": 80]
        XCTAssertFalse(Wire.isBehindProxy(there, [:])); XCTAssertFalse(Wire.isBehindProxy(there, nil))
        XCTAssertFalse(Wire.isBehindProxy(there, ["ExceptionsList": ["*.local"], "FTPPassive": 1, "__SCOPED__": ["en0": ["ExceptionsList": ["*.local"], "FTPPassive": 1]]]), "what a Mac without any looks like")
        XCTAssertTrue(Wire.isBehindProxy(there, all)); XCTAssertTrue(Wire.isBehindProxy(plain, all))
        XCTAssertFalse(Wire.isBehindProxy(there, ["HTTPSEnable": 0, "HTTPSProxy": "p", "HTTPSPort": 80]), "switched off")
        XCTAssertFalse(Wire.isBehindProxy(there, all.merging(["ExceptionsList": ["*.example.com"]]) { $1 }), "not for this one")
        XCTAssertTrue(Wire.isBehindProxy(there, ["SOCKSEnable": 1, "SOCKSProxy": "p", "SOCKSPort": 1080]))
        // Whatever the script says, only URLSession asks it.
        XCTAssertTrue(Wire.isBehindProxy(there, ["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "http://wpad/proxy.pac"]))
        XCTAssertTrue(Wire.isBehindProxy(there, ["ProxyAutoConfigEnable": 1, "ProxyAutoConfigJavaScript": "function FindProxyForURL(url, host) { return \"DIRECT\"; }"]))
        XCTAssertTrue(Wire.isBehindProxy(there, ["ProxyAutoDiscoveryEnable": 1]))
        // Those of a VPN, which count for some addresses only.
        XCTAssertTrue(Wire.isBehindProxy(there, ["__SCOPED__": ["utun3": all]])); XCTAssertTrue(Wire.isBehindProxy(there, ["__SUPPLEMENTAL__": [all]]))
    }

    // MARK: - The way back

    private func finish(_ spec: RequestSpec, _ server: RawServer, _ change: (inout EngineOptions) -> Void = { _ in }, line: UInt = #line) async throws -> SegmentedDownload {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wire-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var options = EngineOptions()
        change(&options)
        let job = SegmentedDownload(spec: spec, part: folder.appendingPathComponent("part"), state: folder.appendingPathComponent("state"), options: options), file = try await job.run()
        XCTAssertEqual(try Data(contentsOf: file), server.body, line: line)
        return job
    }

    /// From the second request on, the server says something that is allowed, or common, or neither. URLSession copes with all of it.
    func testURLSessionTakesOver() async throws {
        let ways: [(String, (RawServer.Request) -> [RawServer.Step])] = [
            ("in portions", { r in [.say(r.words(length: nil, more: "Transfer-Encoding: chunked\r\n"))] + r.chunks }), ("an older version", { r in [.say(Data(String(decoding: r.head(), as: UTF8.self).replacingOccurrences(of: "HTTP/1.1", with: "HTTP/1.0").utf8) + r.body), .hangUp] }),
            ("lines that end differently", { r in [.say(Data(String(decoding: r.head(), as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n").utf8) + r.body)] }), ("early hints", { r in [.say(Data("HTTP/1.1 103 Early Hints\r\nLink: </style.css>\r\n\r\n".utf8) + r.part)] }),
            ("a line that goes on", { r in [.say(r.part(more: "X-Long: one\r\n two\r\n"))] }), ("no length", { r in [.say(r.words(length: nil, more: "Connection: close\r\n") + r.body), .hangUp] }), ("the length twice", { r in [.say(r.part(more: "Content-Length: \(r.body.count)\r\n"))] }),
            ("elsewhere", { r in r.head.hasPrefix("GET /there") ? [.say(r.part)] : [.say(Data("HTTP/1.1 302 Found\r\nLocation: /there?again\r\nContent-Length: 0\r\n\r\n".utf8))] }),
        ]
        for (name, way) in ways {
            let server = try RawServer(size: 6_000_000)
            server.answer = { r in r.number == 1 ? [.say(r.part)] : way(r) }
            server.speed = 5_000_000
            let job = try await finish(RequestSpec(url: server.url), server), site = try XCTUnwrap(Site(server.url))
            XCTAssertEqual(job.overWires, 0, name); XCTAssertEqual(job.repairs, 0, name)
            // And the next one doesn't even try. Somebody who sends everybody elsewhere has to do so twice, for which a small file can be too short.
            if name != "elsewhere" { XCTAssertTrue(Wire.isAvoided(site), name) }
            let before = server.requests.count
            _ = try await finish(RequestSpec(url: server.url), server)
            XCTAssertLessThan(server.requests.count - before, name == "elsewhere" ? 80 : 40, name)
        }
    }

    /// Some links only work once, and some servers have one connection for each guest. They shouldn't be asked more often because there are two ways to do it.
    func testAServerThatSaysNoToEverybodyIsNotAskedTwice() async throws {
        let answers = ["HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 5\r\n\r\n<h1>!", "HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n", ""]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for answer in answers {
                group.addTask {
                    async let with = self.requests(when: answer, usesWires: true), without = self.requests(when: answer, usesWires: false)
                    let (a, b) = try await (with, without)
                    XCTAssertLessThanOrEqual(a, b + 8, answer)
                }
            }
            try await group.waitForAll()
        }
    }

    /// How many a server gets that gives away the file once, and then only says this.
    private func requests(when answer: String, usesWires: Bool) async throws -> Int {
        let server = try RawServer(size: 10_000_000)
        server.speed = 20_000_000
        server.answer = { r in r.number == 1 ? [.say(r.part)] : answer.isEmpty ? [.hangUp] : [.say(Data(answer.utf8))] }
        let job = try await finish(RequestSpec(url: server.url), server) { $0.usesWires = usesWires }
        XCTAssertEqual(job.overWires, 0)
        return server.requests.count
    }

    /// The first answer comes at once, and all others take their time. Whether they say yes or no, nobody should ask for the same twice because of that.
    func testAServerThatTakesItsTimeIsNotAskedTwice() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (delay, answer) in [(2.5, ""), (0.8, "HTTP/1.1 429 Busy\r\nContent-Length: 0\r\n\r\n"), (0.8, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")] {
                group.addTask {
                    var asked: [Int] = []
                    for usesWires in [true, false] {
                        let server = try RawServer(size: 10_000_000)
                        server.speed = 2_000_000
                        server.answer = { r in r.number == 1 ? [.say(r.part)] : [.wait(delay), .say(answer.isEmpty ? r.part : Data(answer.utf8))] }
                        _ = try await self.finish(RequestSpec(url: server.url), server) { $0.usesWires = usesWires }
                        asked.append(server.requests.count)
                    }
                    XCTAssertLessThanOrEqual(asked[0], max(asked[1] + 8, 18), "\(delay) s, \(answer)")
                }
            }
            try await group.waitForAll()
        }
    }

    /// Four are let in, and after a while nobody is any more, because the link has died. Everybody hears that, but not twice.
    func testALinkThatHasDiedIsNotAskedForTwice() async throws {
        try await withThrowingTaskGroup(of: (Bool, Int).self) { group in
            for usesWires in [true, false] {
                group.addTask {
                    let server = try RawServer(size: 40_000_000), begun = Date(), no = { (status: Int) in [RawServer.Step.say(Data("HTTP/1.1 \(status) No\r\nContent-Length: 0\r\n\r\n".utf8))] }
                    nonisolated(unsafe) var late = 0
                    server.speed = 1_000_000
                    server.answer = { r in if Date().timeIntervalSince(begun) > 1.5 { late += 1; return no(403) }; return r.number <= 4 ? [.say(r.part)] : no(503) }
                    do { _ = try await self.finish(RequestSpec(url: server.url), server) { $0.usesWires = usesWires }; XCTFail("it can't be whole") } catch { XCTAssertEqual(error as? DownloadError, .linkExpired(403)) }
                    return (usesWires, late)
                }
            }
            var late: [Bool: Int] = [:]
            for try await (usesWires, n) in group { late[usesWires] = n }
            XCTAssertGreaterThan(late[true]!, 5); XCTAssertLessThan(Double(late[true]!), Double(late[false]!) * 1.2 + 4, "\(late)")
        }
    }

    /// The server was busy a minute ago. By now, everybody is welcome, and it doesn't take half a minute until somebody finds out.
    func testAServerThatWasBusyIsAskedAgainSoon() async throws {
        let server = try RawServer(size: 16_000_000), site = Site(server.url), begun = Date()
        server.speed = 1_000_000
        Manners.shared.note(site, refusesMoreThan: 1, now: monotonicNow() - 60)
        _ = try await finish(RequestSpec(url: server.url), server)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 13) // over one connection, it takes 16 s, and 5 s are for waiting
        XCTAssertEqual(Manners.shared.known(site)?.isLimit, false)
    }

    /// "Your download starts in five seconds": browsers get a page, or nothing, and programs get the file. Whoever comes with a link that was copied somewhere is neither.
    func testFilesThatBrowsersDontGet() async throws {
        func page(_ status: String = "200 OK") -> [RawServer.Step] { [.say(Data("HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: 1000\r\n\r\n".utf8) + Data(repeating: 65, count: 1000))] }
        func isBrowser(_ r: RawServer.Request) -> Bool { r.head.contains("User-Agent: Mozilla") }
        func get(_ spec: RequestSpec) async throws -> (ResourceInfo?, Data) {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("name-\(UUID().uuidString)"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
            nonisolated(unsafe) var info: ResourceInfo?
            let job = SegmentedDownload(spec: spec, part: folder.appendingPathComponent("part"), state: folder.appendingPathComponent("state"))
            let file: URL = try await withCheckedThrowingContinuation { c in job.onEvent = { switch $0 { case .ready(let i): info = i; case .finished(let f): c.resume(returning: f); case .failed(let e): c.resume(throwing: e) } }; job.start() }
            XCTAssertEqual(job.repairs, 0)
            return (info, try Data(contentsOf: file))
        }
        let file = "/file.zip", ways: [(String, String, (RawServer.Request) -> [RawServer.Step], [Bool], String?)] = [
            // What it is, the link, what the server does, who has asked for how much, and what has come of it.
            ("a page around it", file, { isBrowser($0) ? page() : [.say($0.part)] }, [true, false], nil), ("hangs up on browsers", file, { isBrowser($0) ? [.hangUp] : [.say($0.part)] }, [true, false], nil),
            ("turns browsers away", file, { isBrowser($0) ? page("403 Forbidden") : [.say($0.part)] }, [true, false], nil), ("turns everybody else away", file, { isBrowser($0) ? [.say($0.part)] : page("403 Forbidden") }, [true], nil),
            ("it is a page", "/files/latest", { _ in page() }, [true, false, true], "text/html; charset=utf-8"), ("a page for browsers only", "/files/latest", { isBrowser($0) ? page() : page("403 Forbidden") }, [true, false, true], "text/html; charset=utf-8"),
            ("a page that says so", "/about.html", { _ in page() }, [true], "text/html; charset=utf-8"), ("the front page", "/", { _ in page() }, [true], "text/html; charset=utf-8"), ("nobody gets it", file, { _ in page("403 Forbidden") }, [true, false, true], "403"), ("it isn't there", file, { _ in page("404 Not Found") }, [true], "404"),
        ]
        for (name, path, way, askers, end) in ways {
            let server = try RawServer(size: 3_000_000), url = URL(string: "http://127.0.0.1:\(server.port)\(path)")!
            server.answer = way
            var said = "nothing"
            do {
                let (info, data) = try await get(RequestSpec(url: url))
                said = info?.mime ?? "a file"
                XCTAssertEqual(data == server.body, end == nil, name); XCTAssertEqual(info?.askedAs, askers.last == false ? RequestSpec.ownName : nil, name)
            } catch { said = "\((error as? DownloadError).flatMap { if case .http(let code) = $0 { "\(code)" } else { nil } } ?? "\(error)")" }
            XCTAssertEqual(said, end ?? "a file", name)
            // If a server just hangs up, macOS asks the same again by itself.
            let asked = server.requests.map(isBrowser), turns = asked.indices.filter { $0 == 0 || asked[$0] != asked[$0 - 1] }.map { asked[$0] }
            XCTAssertEqual(turns, askers, "\(name): the others come as the one that got it")
            if end != nil { XCTAssertEqual(asked.count, askers.count, name) }
        }
        // A browser has said who it is, and has cookies and a page that the link was on. Nobody else speaks in its name. A page in the browser's place is for the browser.
        for spec in [{ RequestSpec(url: $0, userAgent: "Mozilla/5.0 (Test)") }, { RequestSpec(url: $0, referrer: "https://example.com/") }] as [(URL) -> RequestSpec] {
            let server = try RawServer(size: 1000)
            server.answer = { isBrowser($0) ? page() : [.say($0.part)] }
            let (info, _) = try await get(spec(server.url)); XCTAssertEqual(info?.mime, "text/html; charset=utf-8"); XCTAssertEqual(server.requests.map(isBrowser), [true])
        }
        // Somebody who goes on later says the same as before. And whoever only has the link, and what was noted down, finds out again.
        for name in [RequestSpec.ownName, nil] {
            let server = try RawServer(size: 4_000_000)
            server.answer = { isBrowser($0) ? page() : [.say($0.part)] }
            server.speed = 1_000_000
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("name-\(UUID().uuidString)"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
            func job(_ name: String?) -> SegmentedDownload { SegmentedDownload(spec: RequestSpec(url: server.url, userAgent: name), part: folder.appendingPathComponent("part"), state: folder.appendingPathComponent("state")) }
            let first = job(nil); first.start()
            for _ in 0..<300 where first.snapshot().received < 1_000_000 { try await Task.sleep(for: .milliseconds(10)) }
            await withCheckedContinuation { c in first.stop { c.resume() } }
            let before = server.requests.count, second = job(name); server.speed = 0
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in second.onEvent = { switch $0 { case .finished: c.resume(); case .failed(let e): c.resume(throwing: e); case .ready: break } }; second.start() }
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("part")), server.body); XCTAssertEqual(server.requests.dropFirst(before).map(isBrowser).filter { $0 }.count, name == nil ? 1 : 0)
        }
    }

    /// The other name is only a try. It costs nobody their time, and nobody loses anything by it.
    func testWhenTheOtherNameIsOfNoUse() async throws {
        func page(_ status: String = "200 OK") -> [RawServer.Step] { [.say(Data("HTTP/1.1 \(status)\r\nContent-Type: text/html\r\nContent-Length: 1000\r\n\r\n".utf8) + Data(repeating: 65, count: 1000))] }
        func isBrowser(_ r: RawServer.Request) -> Bool { r.head.contains("User-Agent: Mozilla") }
        func turns(_ requests: some Sequence<RawServer.Request>) -> [Bool] { requests.map(isBrowser).reduce(into: []) { if $0.last != $1 { $0.append($1) } } }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("name-\(UUID().uuidString)"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
        var options = EngineOptions(); options.firstAnswerTimeout = 1; options.patience = 5
        func job(_ url: URL, _ name: String? = nil) -> SegmentedDownload { SegmentedDownload(spec: RequestSpec(url: url, userAgent: name), part: folder.appendingPathComponent("part"), state: folder.appendingPathComponent("state"), options: options) }
        func end(_ job: SegmentedDownload) async -> String { await withCheckedContinuation { c in job.onEvent = { switch $0 { case .ready: break; case .finished: c.resume(returning: "finished"); case .failed(let e): c.resume(returning: "\(e)") } }; job.start() } }

        let ways: [(String, (RawServer.Request) -> [RawServer.Step], [Bool], String)] = [
            // Many sites have nothing for those that they don't know, and they don't say so.
            ("silence for programs", { isBrowser($0) ? page() : [] }, [true, false, true], "finished"), ("hangs up on programs", { isBrowser($0) ? page() : [.hangUp] }, [true, false, true], "finished"),
            // The browser has only been hung up on, so this is all that anybody knows. Asking on and on wouldn't change it.
            ("hangs up on browsers, and it isn't there", { isBrowser($0) ? [.hangUp] : page("404 Not Found") }, [true, false], "http(404)"),
        ]
        for (name, way, askers, wanted) in ways {
            let server = try RawServer(size: 1000), began = Date()
            server.answer = way
            let said = await end(job(URL(string: "http://127.0.0.1:\(server.port)/files/latest")!))
            XCTAssertEqual(said, wanted, name); XCTAssertEqual(turns(server.requests), askers, name); XCTAssertLessThan(Date().timeIntervalSince(began), 5, name)
        }

        // Whoever goes on under the name that got the file keeps it, even if the server is busy for a moment, or hangs up. As a browser, there would only be a page.
        for (name, trouble, times) in [("busy", page("503 Service Unavailable"), 1), ("hangs up", [.hangUp], 2)] as [(String, [RawServer.Step], Int)] {
            let server = try RawServer(size: 4_000_000), first = job(server.url)
            server.speed = 1_000_000
            server.answer = { isBrowser($0) ? page() : [.say($0.part)] }
            first.start()
            for _ in 0..<300 where first.snapshot().received < 1_000_000 { try await Task.sleep(for: .milliseconds(10)) }
            await withCheckedContinuation { c in first.stop { c.resume() } }
            let before = server.requests.count
            nonisolated(unsafe) var left = times
            server.speed = 0
            server.answer = { r in if isBrowser(r) { return page() }; if left > 0 { left -= 1; return trouble }; return [.say(r.part)] }
            let said = await end(job(server.url, RequestSpec.ownName))
            XCTAssertEqual(said, "finished", name); XCTAssertEqual(turns(server.requests.dropFirst(before)), [false], name); XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("part")), server.body, name)
        }
    }

    /// Where every request counts, one asks after the other. The speed limit is still the limit: nobody takes the turn of one that has to wait.
    func testTheSpeedLimitWhereRequestsCount() async throws {
        let server = try RawServer(size: 16_000_000), folder = FileManager.default.temporaryDirectory.appendingPathComponent("limit-\(UUID().uuidString)"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
        nonisolated(unsafe) var n = 0
        server.answer = { r in n += 1; return (5...9).contains(n) ? [.say(Data("HTTP/1.1 429 Too Many Requests\r\nContent-Length: 0\r\n\r\n".utf8))] : [.wait(0.03), .say(r.part)] }
        let job = SegmentedDownload(spec: RequestSpec(url: server.url), part: folder.appendingPathComponent("part"), state: folder.appendingPathComponent("state"), limiters: [RateLimiter(bytesPerSecond: 400_000)])
        job.start()
        try await Task.sleep(for: .seconds(4))
        let before = job.snapshot().received
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(Double(job.snapshot().received - before) / 4, 400_000, accuracy: 120_000)
        await withCheckedContinuation { c in job.stop { c.resume() } }
    }

    /// Something on the way has nothing against URLSession, but it cuts wires off in the middle, or never lets them have an answer. The pieces of a video have to get past that as well.
    func testPiecesThatOnlyURLSessionGets() async throws {
        for cutsOff in [true, false] {
            let server = try RawServer(size: 100_000), site = try XCTUnwrap(Site(server.url)), folder = FileManager.default.temporaryDirectory.appendingPathComponent("wire-\(UUID().uuidString)"), begun = Date()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            server.answer = { r in
                let all = Data("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nContent-Length: \(r.size)\r\n\r\n".utf8) + r.body
                return !r.isOverWire ? [.say(all)] : cutsOff ? [.say(all.prefix(60_000)), .hangUp] : []
            }
            let parts = (0..<40).map { StreamPlan.Part(url: server.url.appendingPathComponent("\($0).ts"), duration: 1) }
            let job = PieceDownload([.init(isVideo: true, request: RequestSpec(url: server.url), parts: parts, container: "ts", id: "x")], work: folder, connections: 16, proxy: nil, limiters: []), files = try await job.run {}
            XCTAssertEqual(try Data(contentsOf: files[0]), Data((0..<40).flatMap { _ in server.body })); XCTAssertEqual(job.lost.0, 0)
            XCTAssertLessThan(Date().timeIntervalSince(begun), 12, cutsOff ? "cut off" : "never answered")
            XCTAssertTrue(server.requests.contains(where: \.isOverWire)); XCTAssertTrue(Wire.isAvoided(site), "there is no point in trying again and again")
        }
    }

    /// The network is gone for a moment, as when a router starts again. That is neither the fault of the server nor of wires.
    func testAMomentWithoutNetworkIsNotHeldAgainstTheServer() async throws {
        let server = try RawServer(size: 24_000_000), site = try XCTUnwrap(Site(server.url))
        server.speed = 1_000_000
        let trouble = Task {
            for _ in 0..<2 {
                try await Task.sleep(for: .milliseconds(500))
                server.isAway = true
                try await Task.sleep(for: .milliseconds(900))
                server.isAway = false
            }
        }
        let job = try await finish(RequestSpec(url: server.url), server)
        trouble.cancel()
        XCTAssertGreaterThan(job.overWires, 10)
        XCTAssertFalse(Wire.isAvoided(site))
    }

    /// Nothing of that may ever go over a wire.
    func testWhatIsNotForWires() async throws {
        let server = try RawServer(size: 4_000_000)
        server.speed = 4_000_000
        let works = try await finish(RequestSpec(url: server.url), server)
        XCTAssertGreaterThan(works.overWires, 5)
        let off = try await finish(RequestSpec(url: server.url), server) { $0.usesWires = false }
        XCTAssertEqual(off.overWires, 0)
        let login = try await finish(RequestSpec(url: server.url, username: "bob", password: "secret"), server)
        XCTAssertEqual(login.overWires, 0)
        // The proxy is the server itself, which doesn't mind being asked for a whole address.
        let proxied = try await finish(RequestSpec(url: URL(string: "http://files.example/x.zip")!), server) { $0.proxy = ProxySettings(kind: .http, host: "127.0.0.1", port: Int(server.port)) }
        XCTAssertEqual(proxied.overWires, 0)
        XCTAssertTrue(server.requests.last!.head.hasPrefix("GET http://files.example/x.zip HTTP/1.1\r\n"))
    }
}

/// A server that says exactly what a test wants it to, byte for byte.
final class RawServer: @unchecked Sendable {
    enum Step { case say(Data), wait(Double), hangUp }
    struct Request {
        /// Counted from one.
        let number: Int, guest: Int, head: String, range: Range<Int>, size: Int, body: Data
        func words(length: Int?, more: String = "") -> Data {
            Data("HTTP/1.1 206 Partial Content\r\n\(length.map { "Content-Length: \($0)\r\n" } ?? "")Content-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)\r\nETag: \"1\"\r\n\(more)\r\n".utf8)
        }
        func head(more: String = "") -> Data { words(length: range.count, more: more) }
        /// Wires say the same as URLSession, but they put most of it in the order of the alphabet.
        var isOverWire: Bool { let names = head.components(separatedBy: "\r\n").dropFirst().map { String($0.prefix { $0 != ":" }) }, rest = Array(names.drop { $0 != "Connection" }.dropFirst()); return rest.count > 3 && rest == rest.sorted() }
        func part(more: String) -> Data { head(more: more) + body }
        var part: Data { part(more: "") }
        /// "Transfer-Encoding: chunked"
        var chunks: [Step] { stride(from: 0, to: body.count, by: 100_000).map { let c = body.dropFirst($0).prefix(100_000); return .say(Data("\(String(c.count, radix: 16))\r\n".utf8) + c + Data("\r\n".utf8)) } + [.say(Data("0\r\n\r\n".utf8))] }
    }

    let body: Data
    /// Bytes per second, if somebody is in a hurry.
    var speed = 0
    var answer: (Request) -> [Step] = { [.say($0.part)] }
    /// Throws everybody out, and lets nobody in.
    var isAway = false { didSet { if isAway { lock.withLock { Array(open.values) }.forEach { $0.forceCancel() } } } }
    var port: UInt16 { listener.port!.rawValue }
    var url: URL { URL(string: "http://127.0.0.1:\(port)/file.zip")! }
    var requests: [Request] { lock.withLock { log } }
    var guests: Int { lock.withLock { arrived } }
    var stillThere: Int { lock.withLock { open.count } }

    private let listener: NWListener, queue = DispatchQueue(label: "raw server"), lock = NSLock()
    private var log: [Request] = [], arrived = 0, gone = Set<Int>(), open: [Int: NWConnection] = [:]

    init(size: Int) throws {
        var g = Generator(seed: 4711)
        body = Data((0..<size / 8 + 1).flatMap { _ in withUnsafeBytes(of: g.next()) { Array($0) } }.prefix(size))
        let p = NWParameters.tcp
        p.requiredInterfaceType = .loopback
        listener = try NWListener(using: p, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self, !isAway else { return c.cancel() }
            let n = lock.withLock { self.arrived += 1; self.open[self.arrived] = c; return self.arrived }
            c.stateUpdateHandler = { [weak self] in if case .failed = $0 { self?.left(n); c.cancel() } }
            c.start(queue: queue); read(c, n, Data())
        }
        listener.start(queue: queue)
        ready.wait()
    }
    deinit { listener.cancel() }

    private func left(_ n: Int) { lock.withLock { open[n] = nil; _ = gone.insert(n) } }
    /// Until this many have hung up, or the server has.
    func waitUntilGone(_ count: Int, line: UInt = #line) {
        for _ in 0..<500 { if lock.withLock({ gone.count }) >= count { return }; usleep(10_000) }
        XCTFail("\(lock.withLock { gone.count }) of \(count) connections are closed", line: line)
    }

    private func read(_ c: NWConnection, _ guest: Int, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, end, error in
            guard let self else { return c.cancel() }
            let all = soFar + (data ?? Data())
            guard let stop = all.range(of: Data("\r\n\r\n".utf8)) else {
                if end || error != nil { left(guest); return c.cancel() }
                return read(c, guest, all)
            }
            let head = String(decoding: all[..<stop.lowerBound], as: UTF8.self)
            var a = 0, b = body.count - 1
            if let r = head.range(of: #"bytes=\d+-\d*"#, options: .regularExpression) {
                let p = head[r].dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                a = Int(p[0])!; b = min(b, Int(p[1]) ?? b)
            }
            let r = lock.withLock { () -> Request in let r = Request(number: self.log.count + 1, guest: guest, head: head, range: a..<b + 1, size: self.body.count, body: self.body[a...b]); self.log.append(r); return r }
            follow(answer(r)[...], c, guest)
            // Listens on, to notice when somebody hangs up.
            read(c, guest, Data(all[stop.upperBound...]))
        }
    }

    private func follow(_ steps: ArraySlice<Step>, _ c: NWConnection, _ guest: Int) {
        guard let step = steps.first else { return }
        switch step {
        case .hangUp: left(guest); c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
        case .wait(let s): queue.asyncAfter(deadline: .now() + s) { self.follow(steps.dropFirst(), c, guest) }
        case .say(let d):
            let n = speed > 0 ? min(d.count, max(1024, speed / 50)) : d.count
            c.send(content: d.prefix(n), completion: .contentProcessed { [weak self] e in
                guard let self, e == nil else { return }
                let next = n < d.count ? [.say(d.dropFirst(n))] + steps.dropFirst() : steps.dropFirst()
                if speed > 0 { queue.asyncAfter(deadline: .now() + 0.02) { self.follow(next, c, guest) } } else { follow(next, c, guest) }
            })
        }
    }
}

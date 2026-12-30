import CryptoKit
import XCTest
@testable import DownpourCore

/// The engine's own connections to real servers: whether they get the same as URLSession, and whether they stay away from where nobody should go.
/// Each server is asked for a few bytes. Servers change and connections fail, so this only runs when asked to:
/// DOWNPOUR_LIVE=1 swift test --filter LiveWireTests
final class LiveWireTests: XCTestCase {
    override func setUpWithError() throws { try XCTSkipUnless(ProcessInfo.processInfo.environment["DOWNPOUR_LIVE"] != nil) }

    private final class Asker: WireUser, @unchecked Sendable {
        private let lock = NSLock()
        private var status: Int?, bytes = 0, then: ((String) -> Void)?
        init(_ then: @escaping (String) -> Void) { self.then = then }
        func end(_ text: String) { let t = lock.withLock { defer { then = nil }; return then }; t?(text) }
        func fetch(_ f: Wire.Fetch, answered http: HTTPURLResponse, goOn: @escaping (Bool) -> Void) { lock.withLock { status = http.statusCode }; goOn(true) }
        func fetch(_ f: Wire.Fetch, received data: Data) { lock.withLock { bytes += data.count } }
        func fetch(_ f: Wire.Fetch, ended error: Error?) {
            let (status, bytes) = lock.withLock { (self.status, self.bytes) }
            end(status.map { "\($0)" + (error == nil ? " \(bytes) bytes" : "") } ?? (error as? Wire.Odd).map { "odd: " + $0.why } ?? "\((error as? DownloadError)?.message ?? "\(error!)")")
        }
    }

    private func request(_ url: URL) -> URLRequest { RequestSpec(url: url).urlRequest(range: "bytes=0-9") }

    /// What a connection of our own gets, and how long that takes.
    private func ask(_ url: URL, _ pump: Pump) async -> (String, Double) {
        let begun = Date()
        var wire: Wire?
        let said = await withCheckedContinuation { (c: CheckedContinuation<String, Never>) in
            let asker = Asker { c.resume(returning: $0) }, w = Wire(for: asker, cookies: nil, pump: pump)
            wire = w
            guard let f = w.fetch(request(url), 0..<10) else { return asker.end("not for a wire") }
            f.resume()
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { withExtendedLifetime(w) { asker.end("no answer") } }
        }
        wire?.close()
        return (said, Date().timeIntervalSince(begun))
    }

    /// What URLSession gets.
    private func askURLSession(_ url: URL) async -> String {
        final class Stay: NSObject, URLSessionTaskDelegate, Sendable { func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? { nil } }
        var r = request(url)
        r.timeoutInterval = 15
        do {
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let (_, response) = try await session.data(for: r, delegate: Stay())
            return "\((response as! HTTPURLResponse).statusCode)"
        } catch { return "\((error as NSError).code)" }
    }

    private func each(_ hosts: [String], atOnce: Int = 16, _ body: @escaping @Sendable (String) async -> (String, String)) async -> [(String, String)] {
        await withTaskGroup(of: (String, String).self) { group in
            var rest = hosts.makeIterator(), all: [(String, String)] = []
            for _ in 0..<atOnce { if let h = rest.next() { group.addTask { await body(h) } } }
            while let one = await group.next() { all.append(one); if let h = rest.next() { group.addTask { await body(h) } } }
            return all
        }
    }

    /// Certificates that have run out, are for somebody else, were called back, or signed by nobody in particular, and encryption that has been broken.
    /// Where URLSession doesn't go, we don't go either.
    func testWhereNobodyShouldGo() async {
        let pump = Pump()
        let bad = ["expired", "wrong.host", "self-signed", "untrusted-root", "revoked", "no-common-name", "no-subject", "incomplete-chain", "sha1-intermediate", "rc4", "rc4-md5", "3des", "null", "dh480", "dh512", "dh1024", "superfish", "edellroot", "dsdtestprovider", "preact-cli", "webpack-dev-server", "captive-portal", "mitm-software", "tls-v1-0", "tls-v1-1", "tls-v1-2", "sha256", "ecc256", "ecc384", "rsa2048", "hsts", "cbc", "static-rsa"]
        let port = ["tls-v1-0": ":1010", "tls-v1-1": ":1011", "tls-v1-2": ":1012"]
        let all = await each(bad, atOnce: 3) { [self] n in
            let url = URL(string: "https://\(n).badssl.com\(port[n] ?? "")/")!, (wire, _) = await ask(url, pump), isIn = Int(wire.prefix(3)) != nil
            var session = await askURLSession(url)
            // The site is small, and often too busy for an answer. That says nothing about its certificate.
            for _ in 0..<5 where isIn && session.hasPrefix("-") { try? await Task.sleep(for: .seconds(2)); session = await askURLSession(url) }
            if isIn, session.hasPrefix("-") { XCTFail("\(n): \(wire), but URLSession says \(session)") }
            return (n, "\(wire) | URLSession \(session)")
        }
        for (n, text) in all.sorted(by: { $0.0 < $1.0 }) { print("   \(n.padding(toLength: 22, withPad: " ", startingAt: 0)) \(text)") }
    }

    /// "Your download starts in five seconds": links as they are copied from these sites, in the list of the app. Browsers get a page there, or nothing.
    @MainActor func testLinksThatBrowsersCannotOpen() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: home) }
        let c = DownloadCenter(home: home.appendingPathComponent("support"))
        c.settings.folder = home.appendingPathComponent("Downloads").path
        for (link, name, sum) in [
            ("https://get.videolan.org/libdvdcss/1.4.3/libdvdcss-1.4.3.tar.bz2", "libdvdcss-1.4.3.tar.bz2", "233cc92f5dc01c5d3a96f5b3582be7d5cee5a35a52d3a08158745d3d86070079" as String?), ("https://sourceforge.net/projects/keepass/files/latest/download", "KeePass-*", nil),
            ("https://sourceforge.net/projects/sevenzip/files/7-Zip/24.09/7z2409-src.tar.xz/download", "7z2409-src.tar.xz", nil),
        ] {
            let d = c.add(.init(request: RequestSpec(url: URL(string: link)!)))
            c.begin(d)
            for _ in 0..<600 where d.status != .failed && (d.status != .finished || d.record.ready != nil) { try await Task.sleep(for: .milliseconds(100)) }
            print("   \(d.record.name): \(d.status), \(d.received) bytes as \(d.record.request.userAgent ?? "a browser") \(d.record.error.map { "\($0)" } ?? "")")
            XCTAssertEqual(d.status, .finished, link); XCTAssertTrue(name.hasSuffix("*") ? d.record.name.hasPrefix(name.dropLast()) : d.record.name == name, d.record.name); XCTAssertNotNil(d.record.request.userAgent)
            let data = try Data(contentsOf: d.record.file); XCTAssertNotEqual(data.first, UInt8(ascii: "<"), "a page")
            if let sum { XCTAssertEqual(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), sum) }
        }
    }

    func testManyServers() async throws {
        let list = try XCTUnwrap(ProcessInfo.processInfo.environment["DOWNPOUR_LIVE_HOSTS"]).split(separator: " ").map(String.init), pump = Pump()
        let all = await each(list) { [self] h in
            let url = URL(string: "https://\(h)/robots.txt")!, session = await askURLSession(url), (wire, time) = await ask(url, pump)
            let verdict = session.hasPrefix("-") ? "NOBODY" : wire.hasPrefix(session) ? "same" : Int(wire.prefix(3)) != nil ? "OTHER" : "URLSESSION ONLY"
            return (h, "\(verdict) | \(wire) in \(String(format: "%.2f", time)) s | URLSession \(session)")
        }
        for (h, text) in all.sorted(by: { $0.1 < $1.1 }) { print("   \(h.padding(toLength: 46, withPad: " ", startingAt: 0)) \(text)") }
        print("\(all.filter { $0.1.hasPrefix("same") }.count) of \(all.count) the same")
    }
}

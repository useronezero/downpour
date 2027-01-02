import XCTest
@testable import DownpourCore

final class ProxyTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// Whoever has the address of one copies all of it.
    func testAWholeAddressWhereOnlyTheNameBelongs() throws {
        let before = ProxySettings(kind: .http, host: "old.example", port: 8080)
        for (text, kind, host, port) in [("proxy.example", .http, "proxy.example", 8080), ("proxy.example:3128", .http, "proxy.example", 3128), (" http://proxy.example:3128/ ", .http, "proxy.example", 3128), ("https://proxy.example", .http, "proxy.example", 8080),
                                         ("socks5://proxy.example", .socks, "proxy.example", 1080), ("SOCKS5H://kim:secret@Proxy.example:9050", .socks, "Proxy.example", 9050), ("10.0.0.7:8081", .http, "10.0.0.7", 8081), ("", .http, "", 8080)] as [(String, ProxySettings.Kind, String, Int)] {
            var proxy = before
            proxy.understand(text)
            XCTAssertEqual(proxy, ProxySettings(kind: kind, host: host, port: port), text)
        }
        var chosen = ProxySettings(kind: .http, host: "", port: 9050)
        chosen.understand("socks5://proxy.example")
        XCTAssertEqual(chosen, ProxySettings(kind: .socks, host: "proxy.example", port: 9050), "somebody has chosen that port")
        // Up to 1.4.0, it was kept like that, and no download worked.
        let saved = try JSONDecoder().decode(Settings.self, from: Data(#"{"proxy":{"kind":"http","host":"socks5://proxy.example:9050","port":8080}}"#.utf8))
        XCTAssertEqual(saved.proxy, ProxySettings(kind: .socks, host: "proxy.example", port: 9050))
    }

    /// A proxy on another computer would look for what is on this Mac on itself, and not find it.
    func testWhatIsOnThisMacIsFetchedWithoutTheProxy() async throws {
        let body = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let here = try FlexServer { $0.path == "/away" ? .init(status: 302, headers: ["Location": "http://files.example/away.bin"]) : FlexServer.file(body, $0) }, port = here.url().port!
        let proxy = try FlexServer { $0.path.hasPrefix("http://files.example/") ? FlexServer.file(body, $0) : .init(status: 403) }
        func fetch(_ address: String) async throws -> Data {
            var options = EngineOptions()
            (options.proxy, options.maxAttempts) = (ProxySettings(kind: .http, host: "127.0.0.1", port: proxy.url().port!), 1)
            let name = UUID().uuidString, job = SegmentedDownload(spec: RequestSpec(url: URL(string: address)!), part: folder.appendingPathComponent(name), state: folder.appendingPathComponent(name + ".json"), options: options)
            return try Data(contentsOf: try await job.run())
        }
        for host in ["127.0.0.1", "localhost", "[::1]"] {
            do { let got = try await fetch("http://\(host):\(port)/\(host).bin"); XCTAssertEqual(got, body, host) } catch { XCTFail("\(host): \(error)") }
        }
        XCTAssertEqual(proxy.log.map(\.path), [], "the proxy was asked for what is on this Mac")
        // Everything else still goes through it, also what one of these pages leads to.
        for address in ["http://files.example/x.bin", "http://127.0.0.1:\(port)/away"] { let got = try await fetch(address); XCTAssertEqual(got, body, address) }
        XCTAssertEqual(Set(proxy.log.map(\.path)), ["http://files.example/x.bin", "http://files.example/away.bin"])
    }
}

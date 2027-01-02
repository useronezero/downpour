import XCTest
@testable import DownpourCore

final class ProxyTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// The Mac's settings can also name a file that says which proxy is for which address.
    func testAProxyFromAConfigurationFile() async throws {
        var port = 0
        let server = try FlexServer {
            let script = """
            function FindProxyForURL(url, host) {
              if (host == "here.example") return "DIRECT";
              if (host == "sail.example") return "SOCKS 127.0.0.1:1081";
              if (host == "home.example") return "PROXY 127.0.0.1:9; DIRECT";
              if (host == "work.example") return "PROXY 127.0.0.1:9; PROXY 127.0.0.1:\(port); DIRECT";
              return "PROXY proxy.example:3128";
            }
            """
            return $0.path == "/proxy.pac" ? .init(status: 200, body: Data(script.utf8), type: "application/x-ns-proxy-autoconfig") : .init(status: 404)
        }
        port = server.url().port!
        func proxy(_ address: String, _ settings: [String: Any]?) async -> String? { await ProxySettings.fromFile(for: URL(string: address)!, settings, within: 60)?.address }
        func file(_ url: URL) -> [String: Any] { ["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": url.absoluteString] }
        for (address, want) in [("https://video.example/watch?v=1", "http://proxy.example:3128"), ("http://video.example/", "http://proxy.example:3128"), ("https://sail.example/a", "socks5h://127.0.0.1:1081"), ("https://here.example/a", nil),
                                // Nobody answers at the first one.
                                ("https://home.example/a", nil), ("https://work.example/a", "http://127.0.0.1:\(port)")] as [(String, String?)] {
            let got = await proxy(address, file(server.url("/proxy.pac")))
            XCTAssertEqual(got, want, address)
        }
        // The file can't be had, or nobody is there.
        for url in [server.url("/other.pac"), URL(string: "http://127.0.0.1:9/proxy.pac")!] {
            let got = await proxy("https://video.example/", file(url))
            XCTAssertNil(got, url.path)
        }
        // Without such a file, or with one that is turned off, nobody asks for anything.
        let before = server.log.count
        XCTAssertGreaterThan(before, 0)
        for other in [nil, [:], ["ProxyAutoConfigEnable": 0, "ProxyAutoConfigURLString": server.url("/proxy.pac").absoluteString], ["HTTPSEnable": 1, "HTTPSProxy": "proxy.example", "HTTPSPort": 3128], ["SOCKSEnable": 1, "SOCKSProxy": "proxy.example", "SOCKSPort": 1080]] as [[String: Any]?] {
            let got = await proxy("https://video.example/", other)
            XCTAssertNil(got)
        }
        XCTAssertEqual(server.log.count, before)
    }

    /// The engine finds these by itself.
    func testProxiesThatTheEngineGoesBy() {
        func all(_ environment: [String: String], _ settings: [String: Any]?) -> [String] { ProxySettings.withoutBeingTold(environment, settings).map(\.address).sorted() }
        XCTAssertEqual(all([:], ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 7890, "HTTPSEnable": 1, "HTTPSProxy": "localhost", "HTTPSPort": 7891]), ["http://127.0.0.1:7890", "http://localhost:7891"])
        XCTAssertEqual(all([:], ["HTTPEnable": 0, "HTTPProxy": "127.0.0.1", "HTTPPort": 7890, "HTTPSEnable": 1, "HTTPSProxy": "::1"]), ["http://::1:80"])
        XCTAssertEqual(all(["https_proxy": "http://127.0.0.1:7892", "ALL_PROXY": "socks5://127.0.0.1:7893", "no_proxy": "localhost", "http_proxy": ""], nil), ["http://127.0.0.1:7892", "socks5h://127.0.0.1:7893"])
        XCTAssertEqual(all([:], [:]) + all([:], nil), [])
    }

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

import CryptoKit
import XCTest
@testable import DownpourCore

/// The library, the five services and the pretend server together: what a user gets in the end, byte for byte.
@MainActor
final class ServiceWholeTests: XCTestCase {
    private var home: URL!
    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("whole-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    private func until(_ what: String, _ seconds: Double = 90, _ test: @escaping () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !test() { if Date() > end { XCTFail("timed out: \(what)"); throw CancellationError() }; try await Task.sleep(for: .milliseconds(50)) }
    }
    private func magnet(_ name: String) -> String { "magnet:?xt=urn:btih:\(String(format: "%040x", name.utf8.reduce(7) { ($0 &* 31 &+ Int($1)) & 0xFFFF_FFFF }))&dn=" + name.replacingOccurrences(of: " ", with: "%20") }

    func testEachService() async throws {
        let server = try PretendServer(life: 60)
        for id in ServiceID.allCases {
            let support = home.appendingPathComponent("support-\(id.rawValue)"), folder = home.appendingPathComponent(id.rawValue)
            let c = DownloadCenter(home: support, desk: ServiceDesk(home: support) { server.base($0) })
            c.settings.folder = folder.path
            c.settings.sortByCategory = false
            c.settings.services = [ServiceChoice(id, isOn: true)]
            c.serviceKey = { "good-key-\($0.rawValue)" }
            try await until("\(id): its hosts", 20) { !c.desk.services(for: URL(string: "https://hoster.test/file/x")!).isEmpty }
            func add(_ link: String, asks: Bool = false) -> Download { let d = c.add(.init(request: RequestSpec(url: URL(string: link)!)), provisional: asks); c.begin(d); return d }
            func end(_ d: Download) async throws { try await until("\(id): \(d.record.name)") { [.finished, .failed].contains(d.status) && d.record.ready == nil } }

            let singles = ["file/At%20once%201MB.bin", "slow/Later%201MB.bin?d=7k2m9q4h"].map { add("https://hoster.test/" + $0) } + [add("https://queue-hoster.test/file/Cloud%201MB.bin")], several = add("https://hoster.test/folder/Weather")
            let locked = add("https://hoster.test/secret/Locked%201MB.bin?d=7k2m9q4h"), gone = add("https://hoster.test/gone/Gone.bin?d=7k2m9q4h"), torrent = add(magnet("Rain")), choice = add(magnet("Two of three"), asks: true)
            try await until("\(id): what there is to choose from") { choice.live.contents.count == 3 }
            c.confirm(choice, name: "Two of three", folder: folder, later: false, files: choice.live.contents.map(\.path).filter { !$0.hasSuffix("2.bin") })
            for d in singles + [several, locked, gone, torrent, choice] { try await end(d) }
            XCTAssertEqual(gone.status, .failed, "\(id)")
            XCTAssertEqual(locked.record.error, .passwordRequired, "\(id)")
            c.unlock(locked, password: "sesame")
            try await until("\(id): unlocked") { locked.status == .finished && locked.record.ready == nil }

            XCTAssertEqual(singles.map(\.record.name), ["At once 1MB.bin", "Later 1MB.bin", "Cloud 1MB.bin"], "\(id)")
            func inside(_ d: Download) -> [String] { ((try? FileManager.default.subpathsOfDirectory(atPath: d.record.file.path)) ?? []).filter { ($0 as NSString).pathExtension != "" }.sorted() }
            XCTAssertEqual(inside(several), ["Grüße aus Köln 20KB.txt", "Rain 1.bin", "Rain 2.bin"], "\(id)")
            XCTAssertEqual(torrent.record.name, "Rain", "\(id)")
            XCTAssertEqual(inside(torrent), ["Grüße aus Köln 20KB.txt", "Season 1/Rain 1.bin", "Season 1/Rain 2.bin"], "\(id)")
            XCTAssertEqual(inside(choice), ["Grüße aus Köln 20KB.txt", "Season 1/Rain 1.bin"], "\(id)")
            for path in (try FileManager.default.subpathsOfDirectory(atPath: folder.path)) where (path as NSString).pathExtension != "" {
                let file = folder.appendingPathComponent(path), data = try Data(contentsOf: file), sum = try await server.sum(of: file.lastPathComponent, size: data.count)
                XCTAssertEqual(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), sum, "\(id): \(path)")
            }
            await withCheckedContinuation { done in c.shutDown { done.resume() } }
        }
        let complaints = try await server.complaints()
        XCTAssertEqual(complaints, [])
    }
}

import XCTest
@testable import DownpourCore

/// Which links go to a service, and which are none of its business, with lists of hosts such as the services have them.
final class ServiceLinksTests: XCTestCase {
    /// Knows some hosts, and nothing else.
    private struct Known: LinkService {
        let id: ServiceID, list: [ServiceHost]
        func hosts() async throws -> [ServiceHost] { list }
        func account() async throws -> ServiceAccount { throw ServiceProblem(.later) }
        func open(_ link: URL, password: String?) async throws -> ServiceAnswer { throw ServiceProblem(.later) }
        func look(atLink ticket: String) async throws -> ServiceAnswer { throw ServiceProblem(.later) }
        func add(_ torrent: TorrentSource) async throws -> String { throw ServiceProblem(.later) }
        func look(atTorrent ticket: String) async throws -> ServiceAnswer { throw ServiceProblem(.later) }
        func remove(_ ticket: String) async throws {}
        func choose(_ files: [String], of ticket: String) async throws {}
        func address(of file: RemoteFile) async throws -> DirectAddress { throw ServiceProblem(.later) }
    }
    /// A desk that has read all of its lists.
    private func desk(_ services: [ServiceID], _ make: @escaping (ServiceID) -> any LinkService) async -> ServiceDesk {
        let desk = ServiceDesk(home: nil) { id, _, _ in make(id) }, isRead = expectation(description: "the lists")
        isRead.expectedFulfillmentCount = services.count + 1
        desk.onChange = { isRead.fulfill() }
        desk.use(services.map { ($0, { "key" }) }, proxy: nil)
        await fulfillment(of: [isRead], timeout: 10)
        return desk
    }
    private func desk(_ hosts: [ServiceHost]) async -> ServiceDesk { await desk([.realDebrid]) { Known(id: $0, list: hosts) } }
    private func takes(_ desk: ServiceDesk, _ link: String, line: UInt = #line) throws -> Bool { try !desk.services(for: XCTUnwrap(URL(string: link), link, line: line)).isEmpty }

    func testLinksWithEverythingBehindTheHash() async throws {
        let d = await desk([ServiceHost(name: "mega", domains: ["mega.nz", "mega.co.nz"], patterns: [#"(mega(\.co)?\.nz/#F?![0-9a-zA-Z_-]{8})"#])])
        for link in ["https://mega.nz/#!Ab3dE5fG!7hIjK9lMnO1pQrS3tUvW5x", "https://mega.co.nz/#F!Ab3dE5fG!7hIjK9lMnO1pQrS3tUvW5x"] { XCTAssertTrue(try takes(d, link), link) }
        for link in ["https://mega.nz/", "https://mega.nz", "https://mega.nz/#pricing"] { XCTAssertFalse(try takes(d, link), link) }
    }

    /// Tests/services/links.txt, which the extension is tested with as well.
    func testPagesOfFileHosts() async throws {
        let list = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("services/links.txt")
        let lines = try String(contentsOf: list, encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }.map { $0.split(separator: " ").map(String.init) }
        XCTAssertGreaterThan(lines.count, 80)
        // Premiumize says no more than the name of a site, and TorBox has a pattern that takes all of it.
        let sites = Set(lines.map { $0[1] }), all = sites.map { ServiceHost(name: $0, domains: [$0], patterns: ["^https?://(?:[^./]+\\.)*(\(NSRegularExpression.escapedPattern(for: $0)))(/|$)"]) }
        for hosts in [sites.map { ServiceHost(name: $0, domains: [$0]) }, all] {
            let d = await desk(hosts)
            for line in lines { XCTAssertEqual(try takes(d, line[2]), line[0] == "file", line[2]) }
        }
    }

    /// Some of what the programs behind Premiumize have really answered, in 2019. Its page says that the patterns are for guessing.
    func testWhatPremiumizeKnows() async throws {
        let server = try PreparedServer(["GET /services/list": [#"""
        {"cache":["1fichier.com","rapidgator.net"],"directdl":["1fichier.com","rapidgator.net","turbobit.net","mega.nz","modsbase.com","filesmonster.com","filer.net"],"fairusefactor":{"1fichier.com":1},"status":"success",
         "aliases":{"1fichier.com":["1fichier.com","alterupload.com"],"rapidgator.net":["rg.to","rapidgator.net","rapidgator.host"],"turbobit.net":["turbo-bit.net","turbobit.net","turbo.to"],"mega.nz":["mega.nz","mega.co.nz"],"modsbase.com":["modsbase.com"],"filesmonster.com":["filesmonster.com"],"filer.net":["filer.net"]},
         "regexpatterns":{"1fichier.com":["https?:\/\/1fichier\\.com\/.*"],"rapidgator.net":["http:\/\/(www\\.)?(rapidgator\\.net|rg\\.to)\/file\/([a-z0-9]{32}(\/[^\/<>]+\\.html)?|\\d+(\/[^\/<>]+\\.html)?)","https?:\/\/(www\\.)?rapidgator\\.host\/.*"],
          "turbobit.net":["([^\/]+\\.)?turbobit\\.net\/[a-zA-Z0-9]+\/?.*\\.html","https:\/\/turo-bit.net\/.*","https:\/\/turbo.to\/.*"],"mega.nz":["https?:\/\/[^\/]*mega.nz\/\\?.*","https?:\/\/[^\/]*mega.co.nz*?\/\\?.*"],"modsbase.com":["https?:\/\/(www\\.)?xubster\\.com\/([^\/]+\/?[^\/]*)"],
          "filesmonster.com":["https?:\/\/(www\\.)?filesmonster\\.com\/download.php\\?id=.+"],"filer.net":["https?:\/\/[^\/]*filer.net\/get\/.*"]}}
        """#]])
        let d = await desk([.premiumize]) { ServiceID.client($0, ServiceLine($0, key: "k", base: server.base)) }, number = "0123456789abcdef0123456789abcdef"
        for link in ["https://rapidgator.net/file/\(number)/Rain.rar.html", "https://rg.to/file/\(number)", "http://rapidgator.net/file/\(number)", "https://mega.nz/file/Ab3dE5fG#7hIjK9lMnO1pQrS3tUvW5x", "https://mega.nz/#!Ab3dE5fG!7hIjK9lMnO1pQrS3tUvW5x", "https://modsbase.com/x7k2m9q4h1zz/Rain.zip.html",
                     "https://www.1fichier.com/?k3j4h5g6f7d8s9a0q1w2", "https://alterupload.com/?k3j4h5g6f7", "https://turbo-bit.net/x7k2m9q4h1zz.html", "https://filer.net/folder/k3j4h5g6f7d8s9a0", "https://filesmonster.com/download.php?id=Ab3dE5fG7hIjK"] { XCTAssertTrue(try takes(d, link), link) }
        for link in ["https://rapidgator.net/article/premium", "https://1fichier.com/tarifs.html", "https://mega.nz/desktop", "https://xhoster.test/file/\(number)"] { XCTAssertFalse(try takes(d, link), link) }
    }

    /// What the lists have besides file hosts. A click on a link to a newspaper has to open the newspaper.
    func testSitesThatPeopleLookAt() async throws {
        func hoster(_ name: String, _ domains: String...) -> String { #"{"id":1,"name":"\#(name)","domains":[\#(domains.map { "\"\($0)\"" }.joined(separator: ","))],"status":true,"type":"hoster","note":null,"nsfw":false,"regex":"^https?://(?:[^./]+\\.)*(\#(domains.map { $0.replacingOccurrences(of: ".", with: "\\\\.") }.joined(separator: "|")))(/|$)"}"# }
        let list = [hoster("1Fichier", "1fichier.com"), hoster("Nexusmods", "nexusmods.com"), hoster("Scribd", "scribd.com"), hoster("Google Drive", "drive.google.com", "docs.google.com"), hoster("Kaggle", "kaggle.com"), hoster("Telegram", "t.me", "telegram.org"), hoster("Yandex Disk", "disk.yandex.ru", "yadi.sk")].joined(separator: ",")
        let server = try PreparedServer(["GET /webdl/hosters": [.init(stringLiteral: #"{"success":true,"error":null,"detail":"","data":[\#(list)]}"#)],
                                         "GET /services/list": [#"{"status":"success","cache":[],"directdl":["1fichier.com","nytimes.com","archive.org","rtve.es"],"queue":["soundcloud.com"],"aliases":{},"regexpatterns":{"nytimes.com":["^https?://(?:www\\.)?nytimes\\.com/.*$"]}}"#]])
        let d = await desk([.torBox, .premiumize]) { ServiceID.client($0, ServiceLine($0, key: "k", base: server.base)) }
        XCTAssertEqual(d.domains, ["1fichier.com", "disk.yandex.ru", "yadi.sk"], "where the browser hands over a click")
        for link in ["https://www.nytimes.com/2026/12/29/science/covid19-rain-0a1b2c.html", "https://www.rtve.es/noticias/20261229/rain/16374859.shtml", "https://archive.org/details/rain1234", "https://soundcloud.com/rain123/song", "https://t.me/rain12345/678", "https://www.kaggle.com/datasets/rain/data2026a",
                     "https://drive.google.com/file/d/1Ab3dE5fG7hIjK9lMnO1pQrS3tUvW5x/view"] { XCTAssertFalse(try takes(d, link), link) }
        for link in ["https://www.scribd.com/document/123456789/Rain", "https://disk.yandex.ru/d/Ab3dE5fG7hIjK", "https://1fichier.com/?k3j4h5g6f7d8s9a0q1w2"] { XCTAssertTrue(try takes(d, link), link) }
    }

    func testPatternsThatKnowBetter() async throws {
        // What says how a file's address looks is right about that, also where it has no number in it. The others only know the site.
        let d = await desk([ServiceHost(name: "a", domains: ["a.test"], patterns: [#"^https?://(\w+\.)?a\.test/get-it/[a-z]+$"#]), ServiceHost(name: "b", domains: ["b.test"], patterns: [#"https?://[^/]*b.test/.*"#, #"b\.test/get-it/[a-z]+"#]),
                            ServiceHost(name: "c", domains: ["c.test"], patterns: [#"(http|https)://[a-z0-9]+\.c\.test([^( |"|'|>|<|\r\n\|\r|\n|:|$)]+)"#]), ServiceHost(name: "d", domains: ["d.test"], patterns: [#"d\.test/[0-9]+"#])])
        for link in ["https://a.test/get-it/rain", "https://s1.a.test/get-it/rain", "https://b.test/get-it/rain", "https://b.test/x7k2m9q4h1zz", "https://www.c.test/?0a1b2c3d", "https://d.test/12"] { XCTAssertTrue(try takes(d, link), link) }
        for link in ["https://a.test/x7k2m9q4h1zz", "https://b.test/get-it/", "https://b.test/desktop", "https://www.c.test/tarifs.html", "https://d.test/file/rain"] { XCTAssertFalse(try takes(d, link), link) }
    }
}

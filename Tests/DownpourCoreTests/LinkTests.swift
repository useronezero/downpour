import XCTest
@testable import DownpourCore

/// What the browser's extension needs from here.
final class LinkTests: XCTestCase {
    private func be<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: n.bigEndian) { Data($0) } }
    private func box(_ type: String, _ parts: Data...) -> Data { let body = parts.reduce(Data(), +); return be(UInt32(body.count + 8)) + Data(type.utf8) + body }
    /// - Parameter isLong: with times of eight bytes, as in the second version of these.
    private func header(_ time: UInt64, isLong: Bool = false) -> Data {
        let clock = isLong ? be(UInt32(1 << 24)) + Data(count: 16) + be(UInt32(1000)) + be(time) : Data(count: 12) + be(UInt32(1000)) + be(UInt32(truncatingIfNeeded: time))
        func track(_ w: UInt32, _ h: UInt32) -> Data { box("trak", box("tkhd", Data(count: 76), be(w << 16), be(h << 16)), box("mdia", Data(count: 40))) }
        return box("moov", box("mvhd", clock, Data(count: 80)), track(0, 0), track(720, 1280))
    }

    func testKnowsHowLongAFileLasts() async throws {
        let start = box("ftyp", Data("isom".utf8), Data(count: 12)), film = box("mdat", Data(count: 300_000))
        let site = try PageServer(["/front": .init(type: "video/mp4", body: start + header(12_282) + film), "/behind": .init(type: "video/mp4", body: start + film + header(6_872, isLong: true)),
                                   "/pieces": .init(type: "video/mp4", body: start + header(0) + film), "/unknown": .init(type: "video/mp4", body: start + header(0xFFFF_FFFF) + film), "/text": .init(body: Data("<!doctype html><h1>No</h1>".utf8))])
        func look(_ path: String) async -> MediaOffer { await MediaInspector.inspectFile(RequestSpec(url: site.base.appendingPathComponent(path)), on: site.base) }
        let front = await look("front"), behind = await look("behind")
        XCTAssertEqual(front.seconds, 12.282)
        XCTAssertEqual(front.choices.map { [$0.label, $0.detail ?? "", "\($0.size ?? 0)"] }, [["720p", "0:12", "\((start + header(12_282) + film).count)"]])
        XCTAssertEqual(behind.seconds, 6.872)
        XCTAssertEqual(site.requests.count, 3, "only as much as it takes")
        for path in ["pieces", "unknown", "text", "gone"] { let offer = await look(path); XCTAssertTrue(offer.choices.isEmpty && offer.seconds == nil, path) }
        // A page somewhere else has no business in the user's own network.
        let asked = site.requests.count, stranger = await MediaInspector.inspectFile(RequestSpec(url: site.base.appendingPathComponent("front")), on: URL(string: "https://example.com/"))
        XCTAssertTrue(stranger.choices.isEmpty && site.requests.count == asked)
    }

    func testStrangeHeaders() {
        let huge = be(UInt32(1)) + Data("mdat".utf8), good = header(5000), tiny = box("trak", box("tkhd", Data(count: 2)))
        let strange: [(String, Data)] = [
            ("empty", Data()), ("short", Data([0, 0])), ("a box without room for itself", be(UInt32(4)) + Data("free".utf8) + good),
            ("too small for its size", huge + be(UInt64(9)) + good), ("larger than any file", huge + be(UInt64.max) + good),
            ("a header that is cut off at once", be(UInt32(5000)) + Data("moov".utf8)), ("no ticks", box("moov", box("mvhd", Data(count: 100)))),
            ("no size in it", box("moov", box("mvhd", Data(count: 3)), tiny)),
        ]
        for (name, data) in strange {
            if case .header = MP4Header.find(in: data) { XCTFail(name) }
        }
        XCTAssertEqual(MP4Header.find(in: huge + be(UInt64(1 << 40)) + Data(count: 50)), .further(1 << 40))
        // Cut off after what matters, and not at the beginning of its memory.
        XCTAssertEqual(MP4Header.find(in: (Data(count: 7) + good.dropLast(30)).dropFirst(7)), .header(.init(seconds: 5, width: 720, height: 1280)))
    }

    /// A browser that is gone leaves its number to whatever is opened next. The answer it was waiting for must not end up in there.
    func testAnswersToABrowserThatIsGoneGoNowhere() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("gone-\(getpid())"), gone = expectation(description: "gone")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var client: SocketServer.Client? // only on the server's own queue, and here once that is done
        let server = try XCTUnwrap(SocketServer(path: folder.appendingPathComponent("s").path, onMessage: { c, _ in client = c }, onClose: { _ in gone.fulfill() }))
        defer { server.stop() }
        let browser = try XCTUnwrap(SocketServer.connect(to: folder.appendingPathComponent("s").path))
        XCTAssertEqual(write(browser, "{}\n", 3), 3)
        close(browser)
        wait(for: [gone], timeout: 10)
        Thread.sleep(forTimeInterval: 0.2)
        let files = (0..<30).map { folder.appendingPathComponent("\($0)") }, open = files.map { Darwin.open($0.path, O_RDWR | O_CREAT, 0o600) }
        defer { open.forEach { close($0) } }
        try XCTUnwrap(client).send(["type": "answer", "taken": true])
        Thread.sleep(forTimeInterval: 0.2)
        for f in files { XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "") }
    }

    /// macOS only takes paths of up to 103 bytes for a socket, and some home folders need most of that by themselves. The app took that for another copy of itself, and
    /// closed without a word every time it was opened.
    func testAHomeFolderWithALongPath() throws {
        let top = FileManager.default.temporaryDirectory.appendingPathComponent("homes-\(getpid())"), before = ProcessInfo.processInfo.environment["DOWNPOUR_HOME"], fm = FileManager.default
        defer { if let before { setenv("DOWNPOUR_HOME", before, 1) } else { unsetenv("DOWNPOUR_HOME") }; try? fm.removeItem(at: top) }
        for (name, isInside) in [("short", true), (String(repeating: "long ", count: 25), false)] {
            let home = top.appendingPathComponent(name), socket = home.appendingPathComponent("bridge.sock").path, heard = expectation(description: name)
            try fm.createDirectory(at: home, withIntermediateDirectories: true)
            setenv("DOWNPOUR_HOME", home.path, 1)
            XCTAssertNil(SocketServer.connect(), name)
            let server = try XCTUnwrap(SocketServer(onMessage: { _, m in if m["type"] as? String == "show" { heard.fulfill() } }, onClose: { _ in }), name)
            XCTAssertEqual(fm.fileExists(atPath: socket), isInside, name)
            let other = try XCTUnwrap(SocketServer.connect(), name), text = "{\"type\":\"show\"}\n"
            XCTAssertEqual(write(other, text, text.utf8.count), text.utf8.count)
            wait(for: [heard], timeout: 10)
            XCTAssertNil(SocketServer(onMessage: { _, _ in }, onClose: { _ in }), "\(name): a second copy")
            close(other)
            server.stop()
            XCTAssertNil(SocketServer.connect(), name)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.path), [], name)
        }
        // Nowhere at all. Browsers can't reach it then, but everything else works.
        let alone = try XCTUnwrap(SocketServer(path: top.appendingPathComponent(String(repeating: "s", count: 200)).path, onMessage: { _, _ in }, onClose: { _ in }))
        alone.broadcast(["type": "settings"])
        alone.stop()
    }

    func testLongMessagesArriveQuickly() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("link-\(getpid()).sock").path, both = expectation(description: "both messages")
        var got: [Int] = [] // only on the server's own queue
        let server = try XCTUnwrap(SocketServer(path: path, onMessage: { _, m in got.append((m["text"] as? String)?.count ?? 0); if got.count == 2 { both.fulfill() } }, onClose: { _ in }))
        defer { server.stop() }
        let fd = try XCTUnwrap(SocketServer.connect(to: path)), text = Data("{\"text\":\"".utf8) + Data(repeating: 97, count: 8_000_000) + Data("\"}\n{\"text\":\"end\"}\n".utf8)
        Thread.detachNewThread { text.withUnsafeBytes { raw in var at = 0; while at < raw.count { let n = write(fd, raw.baseAddress! + at, raw.count - at); if n <= 0 { return }; at += n } } }
        // Looking through all of it again for every piece would take minutes.
        wait(for: [both], timeout: 10)
        XCTAssertEqual(got, [8_000_000, 3])
        close(fd)
    }
}

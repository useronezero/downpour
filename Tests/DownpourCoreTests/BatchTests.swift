import XCTest
@testable import DownpourCore

/// What is started together ends with one message. And what is on for a new user, and stays on.
@MainActor
final class BatchTests: XCTestCase {
    private var home: URL!
    private var said: [(arrived: Int, failed: Int, queue: String?)] = [], alone: [String] = []

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("batch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    private var support: URL { home.appendingPathComponent("support") }
    private func center() -> DownloadCenter {
        let c = DownloadCenter(home: support)
        c.settings.folder = home.appendingPathComponent("Downloads").path
        c.retryDelay = 0.2
        c.onBatchDone = { [unowned self] in said.append(($0.count, $1.count, $2?.id)) }
        c.onFinished = { [unowned self, unowned c] d in if !c.isInBatch(d) { alone.append(d.record.name) } }
        c.onFailed = { [unowned self, unowned c] d, _ in if !c.isInBatch(d) { alone.append(d.record.name) } }
        return c
    }
    private func add(_ c: DownloadCenter, _ url: URL, _ names: [String]) -> [Download] { c.add(names.map { .init(request: RequestSpec(url: url), name: $0) }) }
    private func wait(_ what: String, _ seconds: Double = 40, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() { guard Date() < end else { return XCTFail("timed out waiting for \(what)") }; try await Task.sleep(for: .milliseconds(20)) }
    }
    private func says(_ expected: [(Int, Int, String?)], file: StaticString = #filePath, line: UInt = #line) { XCTAssertEqual(said.map { "\($0)" }, expected.map { "(arrived: \($0.0), failed: \($0.1), queue: \($0.2 as Any))" }, file: file, line: line) }

    func testAFewThatWereChosenTogether() async throws {
        let server = try MiniServer(size: 300_000), bad = try MiniServer(size: 1000), c = center(); bad.status = 404
        let list = add(c, server.url, ["a.zip", "b.zip"]) + add(c, bad.url, ["c.zip"])
        c.download(list)
        try await wait("the message") { !said.isEmpty }
        says([(2, 1, nil)]); XCTAssertEqual(alone, [], "each spoke for itself")
        XCTAssertTrue(list.prefix(2).allSatisfy { FileManager.default.fileExists(atPath: $0.record.file.path) }, "said before the files were there")
        XCTAssertFalse(c.isInBatch(list[0])); try await Task.sleep(for: .milliseconds(700)); XCTAssertEqual(said.count, 1, "twice")
        // One alone is nothing that anybody has to sum up.
        c.download(add(c, server.url, ["d.zip"])); try await wait("the fourth") { alone == ["d.zip"] }; try await Task.sleep(for: .milliseconds(500)); XCTAssertEqual(said.count, 1)
    }

    func testAQueueEndsWithOneMessage() async throws {
        let server = try MiniServer(size: 200_000), c = center()
        c.settings.queues.append(Queue(id: "night", name: "Night")); c.settings.queues[1].retries = 1
        c.enqueue(add(c, server.url, (1...9).map { "\($0).zip" }) + add(c, URL(string: "http://127.0.0.1:9/x.zip")!, ["lost.zip"]), to: "night")
        c.startQueue("night"); try await wait("the message") { !said.isEmpty }
        says([(9, 1, "night")]); XCTAssertEqual(alone, []); XCTAssertFalse(c.isRunning(queue: "night"))
        // Nothing new: a queue that runs every fifteen minutes would become a nuisance.
        c.startQueue("night"); try await wait("the end") { !c.isRunning(queue: "night") }; try await Task.sleep(for: .milliseconds(600)); XCTAssertEqual(said.count, 1)
        // More than run at once take their turn in the main queue.
        c.download(add(c, server.url, (1...6).map { "m\($0).zip" })); try await wait("the second message") { said.count == 2 }; says([(9, 1, "night"), (6, 0, Queue.main)])
    }

    /// Whether files go along when downloads are deleted is asked until somebody has said so for good. Whoever comes from an older version has never been asked.
    func testWhatBecomesOfDeletedFilesIsRemembered() throws {
        XCTAssertNil(Settings().deletesFiles); XCTAssertNil(try JSONDecoder().decode(Settings.self, from: Data("{\"playSound\":false}".utf8)).deletesFiles)
        for answer in [nil, true, false] {
            var s = Settings(); s.deletesFiles = answer
            XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(s)).deletesFiles, answer)
        }
    }

    func testWhoeverStopsItKnowsAlready() async throws {
        let server = try MiniServer(size: 3_000_000), quick = try MiniServer(size: 1000), c = center(); server.speed = 60_000
        // One of three is stopped. The other two are still a pair.
        let list = add(c, server.url, ["slow.zip"]) + add(c, quick.url, ["a.zip", "b.zip"]); c.download(list)
        try await wait("the quick ones") { list[1].status == .finished && list[2].status == .finished }; try await Task.sleep(for: .milliseconds(400)); XCTAssertEqual(said.count, 0, "one is still on its way")
        c.pause(list[0]); try await wait("the message", 5) { !said.isEmpty }; says([(2, 0, nil)])
        server.speed = 0; c.startNow(list[0]); try await wait("the third") { alone == ["slow.zip"] }
        // A queue that was stopped has nothing to say.
        server.speed = 60_000; c.enqueue(add(c, quick.url, ["q1.zip"]) + add(c, server.url, ["q2.zip", "q3.zip"])); c.startQueue(); try await wait("the first") { c.downloads.first { $0.record.name.hasPrefix("q1") }?.status == .finished }
        c.stopQueue(); try await Task.sleep(for: .milliseconds(900)); XCTAssertEqual(said.count, 1)
    }

    // MARK: Copied links

    private func watches(_ files: [String: String]) throws -> Bool {
        try? FileManager.default.removeItem(at: support); try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        for (name, text) in files { try Data(text.utf8).write(to: support.appendingPathComponent(name)) }
        return DownloadCenter(home: support, startsWorking: false).settings.watchClipboard
    }

    func testCopiedLinksAreOfferedToNewUsers() async throws {
        XCTAssertTrue(try watches([:])); XCTAssertFalse(try watches(["settings.json": "{}"])); XCTAssertFalse(try watches(["settings.json": "{\"playSound\":false}", "downloads.json": "[]"]))
        XCTAssertFalse(try watches(["settings.json": "{\"watchClipboard\":false}"])); XCTAssertTrue(try watches(["settings.json": "{\"watchClipboard\":true}", "downloads.json": "[]"]))
        XCTAssertFalse(try watches(["downloads.json": "[]"]), "somebody who has never changed a setting, and isn't new")
        // It is still on for a new user once there is something in the list.
        try? FileManager.default.removeItem(at: support)
        let server = try MiniServer(size: 1000), c = DownloadCenter(home: support); XCTAssertTrue(c.settings.watchClipboard); try await wait("the start") { FileManager.default.fileExists(atPath: support.appendingPathComponent("settings.json").path) }
        c.begin(c.add(.init(request: RequestSpec(url: server.url), folder: home))); try await wait("the list") { FileManager.default.fileExists(atPath: support.appendingPathComponent("downloads.json").path) }
        XCTAssertTrue(DownloadCenter(home: support, startsWorking: false).settings.watchClipboard)
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
    }
}

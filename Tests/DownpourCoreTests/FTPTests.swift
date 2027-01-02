import XCTest
@testable import DownpourCore

/// What FTP downloads do when nobody answers. How they get on with servers is tested in Tests/engine/run.mjs.
final class FTPTests: XCTestCase {
    private var folder: URL!
    private var part: URL { folder.appendingPathComponent("a.part") }
    private var state: URL { folder.appendingPathComponent("a.state") }
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ftp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { Reachability.shared.become(true); try? FileManager.default.removeItem(at: folder) }

    private func until(_ seconds: Double = 30, _ what: String = #function, _ done: () throws -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while try !done() {
            guard Date() < end else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Nobody listens there.
    private func job(patience: Double = 3600) -> FTPDownload {
        var options = EngineOptions()
        options.patience = patience
        return FTPDownload(spec: RequestSpec(url: URL(string: "ftp://127.0.0.1:9/a.bin")!), part: part, state: state, options: options, limiters: [])
    }

    /// Without a network, it isn't the server's fault that nobody can be reached.
    func testItWaitsForANetwork() async throws {
        let job = job(patience: 0)
        nonisolated(unsafe) var problem: DownloadError?
        job.onEvent = { if case .failed(let error) = $0 { problem = error } }
        job.start()
        // What macOS says about the real network can still come in between.
        try await until { Reachability.shared.become(false); return job.snapshot().phase == .offline }
        Reachability.shared.become(true)
        try await until { job.snapshot().phase == .retrying }
        try await until { problem != nil }
        guard case .network? = problem else { return XCTFail("\(problem!)") }
    }

    private let note = Data(#"{"map": {"total": 9000, "segments": [[0, 4000, 4000], [4000, 9000, 6000]]}, "lastModified": "1704067200", "finalURL": "ftp://127.0.0.1:9/a.bin"}"#.utf8)

    /// After a restart, the server may not be there yet. What has arrived before is in view all the same, and nothing happens to it.
    func testWhatIsThereIsInViewBeforeAnybodyAnswers() async throws {
        try Data(repeating: 7, count: 9000).write(to: part); try note.write(to: state)
        let job = job()
        job.start()
        try await until { [.retrying, .offline].contains(job.snapshot().phase) }
        let s = job.snapshot()
        XCTAssertEqual(s.received, 6000); XCTAssertEqual(s.total, 9000); XCTAssertEqual(s.spans.count, 2)
        await withCheckedContinuation { done in job.stop { done.resume() } }
        XCTAssertEqual(job.snapshot().phase, .stopped); XCTAssertEqual(job.snapshot().received, 6000)
        XCTAssertEqual(try Data(contentsOf: state), note)
    }

    /// The same in the list. It was under way when the app was closed, and goes on by itself, however long it takes until somebody answers.
    @MainActor func testItIsStillUnderWayAfterARestart() async throws {
        let home = folder.appendingPathComponent("support")
        var c = DownloadCenter(home: home, startsWorking: false)
        c.settings.folder = folder.path
        let d = c.add(.init(request: RequestSpec(url: URL(string: "ftp://127.0.0.1:9/a.bin")!))), id = d.id
        (d.record.received, d.record.total, d.record.status) = (6000, 9000, .running)
        c.save()
        try FileManager.default.createDirectory(at: d.record.part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 9000).write(to: d.record.part); try note.write(to: home.appendingPathComponent("State/\(id.uuidString).json"))
        c = DownloadCenter(home: home)
        try await until { [.retrying, .offline].contains(c[id]!.phase) }
        XCTAssertTrue(c[id]!.isRunning); XCTAssertEqual(c[id]!.received, 6000)
        c.pause(c[id]!)
        try await until { c[id]!.phase == .stopped }
        XCTAssertEqual(c[id]!.status, .paused); XCTAssertEqual(c[id]!.record.received, 6000)
    }

    /// Somebody has paused it in the very moment in which the last byte arrived. Then there is nothing left to ask for.
    func testNobodyIsAskedForWhatIsThere() async throws {
        let body = Data((0..<9000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        try body.write(to: part); try Data(#"{"map": {"total": 9000, "segments": [[0, 4000, 4000], [4000, 9000, 9000]]}, "finalURL": "ftp://127.0.0.1:9/a.bin"}"#.utf8).write(to: state)
        let file = try await job(patience: 0).run()
        XCTAssertEqual(try Data(contentsOf: file), body); XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
    }

    /// What servers say together with “530”.
    func testAFullServerAndAWrongPassword() {
        for full in ["530 Sorry, the maximum number of allowed clients (30) are already connected.\r\n", "530 Sorry, the maximum number clients (2) from your host are already connected.\r\n", "530-Welcome!\r\n530 Too many users, please try again later.\r\n",
                     "530 Sorry, max 10 users -- try again later\r\n", "530 Too many connections from your address\r\n", "530 Sorry, the maximum # of logins has been reached.\r\n", "530 Sorry, you may not connect more than one time.\r\n", "530 User alice already logged in\r\n",
                     "421 There are too many connected users, please try later.\r\n"] { XCTAssertTrue(FTPDownload.isFull(full), full) }
        for wrong in ["530 Login incorrect.\r\n", "530 Login or password incorrect!\r\n", "530 User cannot log in.\r\n", "530 Not logged in.\r\n", "530 Too many failed login attempts for this user\r\n", "530 Maximum login attempts exceeded\r\n",
                      "530 This user has already been blocked\r\n", "530 User hasn't been here for more than 90 days\r\n", "530 This FTP server is anonymous only.\r\n", "530 Login authentication failed\r\n", "530 Access is limited to registered users\r\n", "530 Password must have more than 8 letters, user\r\n", ""] { XCTAssertFalse(FTPDownload.isFull(wrong), wrong) }
    }
}

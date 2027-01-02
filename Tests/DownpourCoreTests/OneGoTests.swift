@testable import DownpourCore
import XCTest

/// Servers that only send a file from the beginning to the end. Whoever hangs up there loses everything, and sometimes nobody knows how much it will be.
final class OneGoTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("onego-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private var part: URL { folder.appendingPathComponent("part") }
    private var state: URL { folder.appendingPathComponent("state") }

    /// One download, and how it ends.
    private final class Run: @unchecked Sendable {
        let job: SegmentedDownload
        private let answer = Answer<String>()
        init(_ url: URL, _ part: URL, _ state: URL, _ change: (inout EngineOptions) -> Void = { _ in }) {
            var options = EngineOptions(); change(&options)
            job = SegmentedDownload(spec: RequestSpec(url: url), part: part, state: state, options: options)
            job.onEvent = { [answer] in switch $0 { case .ready: break; case .finished: answer.give(.success("finished")); case .failed(let e): answer.give(.success("\(e)")) } }
            job.start()
        }
        var end: String { get async throws { try await withCheckedThrowingContinuation { answer.wait($0) } } }
        func reach(_ count: Int64) async throws { for _ in 0..<3000 where job.snapshot().received < count { try await Task.sleep(for: .milliseconds(5)) }; XCTAssertGreaterThanOrEqual(job.snapshot().received, count) }
        func stop() async { await withCheckedContinuation { c in job.stop { c.resume() } } }
    }
    private var got: Data? { try? Data(contentsOf: part) }

    /// All of it, with its size or in portions.
    private static func head(_ size: Int?, _ more: String = "") -> Data { Data("HTTP/1.1 200 OK\r\n\(size.map { "Content-Length: \($0)" } ?? "Transfer-Encoding: chunked")\r\n\(more)\r\n".utf8) }
    private static func chunk(_ d: Data) -> Data { Data("\(String(d.count, radix: 16))\r\n".utf8) + d + Data("\r\n".utf8) }
    private static let nothing = RawServer.Step.say(Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8))
    private func files(_ s: RawServer) -> [RawServer.Request] { s.requests.filter { $0.head.hasPrefix("GET /file.zip ") } }

    // MARK: - Waking up

    /// A disk that is full for a moment holds up a write, and meanwhile the Mac wakes up. The bytes of that write belong to what came before.
    func testAWriteThatTakesItsTime() async throws {
        let disk = try SmallDisk(), ask = PartFile.mostRoom; defer { PartFile.mostRoom = ask; disk.giveBack() }
        let server = try RawServer(size: 18_000_000), body = server.body, part = disk.url.appendingPathComponent("late.part"); defer { try? FileManager.default.removeItem(at: part) }
        PartFile.mostRoom = { _ in 1 << 30 }
        try disk.leave(12_000_000)
        server.speed = 40_000_000
        server.answer = { r in r.head.hasPrefix("HEAD") ? [Self.nothing] : [.say(Self.head(nil) + Self.chunk(body) + Data("0\r\n\r\n".utf8))] }
        let run = Run(server.url, part, state)
        var before: Int64 = -1
        for _ in 0..<400 { let now = run.job.snapshot().received; if now > 0, now == before { break }; before = now; try await Task.sleep(for: .milliseconds(600)) }
        run.job.reconnect()
        try await Task.sleep(for: .milliseconds(300))
        disk.makeRoom()
        let end = try await run.end
        XCTAssertEqual(end, "finished"); XCTAssertEqual(try Data(contentsOf: part).count, body.count); XCTAssertTrue(try Data(contentsOf: part) == body)
    }
}

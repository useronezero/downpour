import XCTest
@testable import DownpourCore

/// The user's own program, such as a virus scanner, that gets every finished file.
@MainActor
final class OwnProgramTests: XCTestCase {
    private var home: URL!

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("program-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    /// Writes down when it begins and when it is done.
    private func program(_ name: String = "scan me.sh", takes seconds: Double) throws -> String {
        let script = home.appendingPathComponent(name)
        try "#!/bin/sh\nprintf '%s %s %s\\n' + $$ \"$1\" >> \"\(log.path)\"\n\(seconds > 5 ? "exec " : "")sleep \(seconds)\nprintf '%s %s %s\\n' - $$ \"$1\" >> \"\(log.path)\"\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }
    private var log: URL { home.appendingPathComponent("log") }
    private var lines: [[String]] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map { $0.split(separator: " ", maxSplits: 2).map(String.init) }.filter { $0.count == 3 } }
    private var done: [String] { lines.filter { $0[0] == "-" }.map { $0[2] } }
    /// How many of it were at work at the same time.
    private var most: Int { lines.reduce(into: (now: 0, most: 0)) { $0.now += $1[0] == "+" ? 1 : -1; $0.most = max($0.most, $0.now) }.most }

    private func wait(_ what: String, _ seconds: Double = 60, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() { guard Date() < end else { return XCTFail("timed out waiting for \(what)") }; try await Task.sleep(for: .milliseconds(20)) }
    }

    /// Many copies of it at once can be too much for a Mac. And that mustn't shut down before the last one is done.
    func testManyFilesAreHandedOverAFewAtATime() async throws {
        let server = try MiniServer(size: 1000), c = DownloadCenter(home: home.appendingPathComponent("support"), startsWorking: false)
        c.settings.folder = home.appendingPathComponent("files").path
        c.settings.script = try program(takes: 0.3)
        c.settings.queues[0].after = .shutDown
        var doneBefore: Int?
        c.onAllDone = { [unowned self] _ in doneBefore = done.count }
        c.startWorking()
        let list = c.add((0..<10).map { _ in .init(request: RequestSpec(url: server.url)) })
        c.download(list)
        try await wait("the goodbye") { doneBefore != nil }
        try await wait("all files") { done.count == 10 }
        XCTAssertEqual(Set(done), Set(list.map(\.record.file.path)))
        XCTAssertLessThanOrEqual(most, 2)
        XCTAssertEqual(doneBefore, 10)
    }

    /// When Downpour quits, some may not have had their turn. Their names can be anything.
    func testWhatIsStillWaitingGetsItsTurnWithoutDownpour() async throws {
        let own = Tool.OwnProgram(), script = try program(takes: 0.1), names = ["one.zip", "it's two.zip", "-3 $HOME `ls`.zip", "“vier” & fünf;.zip", "six\\n\\.zip", "seven  .zip", "*.zip"].map { home.path + "/" + $0 }
        names.forEach { own.add([script, $0]) }
        try await wait("the first one") { !lines.isEmpty }
        own.handOn()
        try await wait("all of them") { done.count == names.count }
        XCTAssertEqual(done.sorted(), names.sorted())
        XCTAssertLessThanOrEqual(most, 3, "two that were at work, and one after the other for the rest")
        let folder = FileManager.default.temporaryDirectory, lists = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { UUID(uuidString: $0) != nil }
        XCTAssertFalse(lists.contains { (try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8))?.contains(home.path) == true }, "left a list behind")
    }

    /// Somebody can have chosen a program that stays open. Or one that isn't there any more.
    func testOneThatNeverEndsHoldsNobodyUp() async throws {
        let own = Tool.OwnProgram(), slow = try program("slow.sh", takes: 60), quick = try program("quick.sh", takes: 0)
        own.patience = 0.3
        for command in [[slow, "1"], [slow, "2"], ["/nowhere/at all", "3"], [quick, "4"]] { own.add(command) }
        try await wait("the last one") { done == ["4"] }
        try await wait("the end") { !own.isBusy }
        let pids = lines.filter { ["1", "2"].contains($0[2]) }.compactMap { pid_t($0[1]) }
        XCTAssertEqual(pids.map { kill($0, 0) }, [0, 0], "nobody has stopped them")
        pids.forEach { kill($0, SIGKILL) }
    }
}

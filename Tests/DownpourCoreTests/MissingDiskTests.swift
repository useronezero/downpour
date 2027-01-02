import XCTest
@testable import DownpourCore

/// A disk that is pulled out, and one that isn't there yet when Downpour opens.
@MainActor
final class MissingDiskTests: XCTestCase {
    private var home: URL!, disk = "", problems: [DownloadError] = []
    private var folder: URL { URL(fileURLWithPath: "/Volumes/\(disk)/Downloads") }

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("disks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        disk = "Downpour test \(UUID().uuidString.prefix(8))"
        guard hdiutil("create", "-size", "20m", "-fs", "HFS+", "-volname", disk, image), connect() else { throw XCTSkip("can’t make a disk here") }
    }
    override func tearDown() async throws {
        _ = disconnect()
        try? FileManager.default.removeItem(at: home)
    }

    private var image: String { home.appendingPathComponent("disk.dmg").path }
    private func connect() -> Bool { hdiutil("attach", "-nobrowse", image) }
    private func disconnect() -> Bool { (0..<20).contains { _ in hdiutil("detach", "-force", "/Volumes/\(disk)") || !FileManager.default.fileExists(atPath: "/Volumes/\(disk)") } }
    private func hdiutil(_ arguments: String...) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = arguments + ["-quiet"]
        (p.standardOutput, p.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private func center(_ change: (DownloadCenter) -> Void = { _ in }) -> DownloadCenter {
        let c = DownloadCenter(home: home.appendingPathComponent("support"), startsWorking: false)
        c.settings.folder = folder.path
        c.settings.sortByCategory = false
        c.settings.connections = 1
        c.onFailed = { [unowned self] _, error in problems.append(error) }
        change(c)
        c.startWorking()
        return c
    }
    private func add(_ c: DownloadCenter, _ server: MiniServer, _ count: Int) -> [Download] { c.add((0..<count).map { .init(request: RequestSpec(url: server.url), name: "\($0 + 1).zip") }) }
    private func isDone(_ d: Download) -> Bool { d.status == .finished && d.record.ready == nil }
    private func wait(_ what: String, _ seconds: Double = 60, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() { guard Date() < end else { return XCTFail("timed out waiting for \(what)") }; try await Task.sleep(for: .milliseconds(20)) }
    }

    func testAQueueWaitsForItsDisk() async throws {
        let server = try MiniServer(size: 400_000), c = center { $0.settings.queues[0].maxActive = 2; $0.settings.queues[0].after = .shutDown }, list = add(c, server, 5)
        var goodbyes = 0
        c.onAllDone = { _ in goodbyes += 1 }
        server.speed = 50_000
        c.enqueue(list); c.startQueue()
        try await wait("the first two") { c.active.count == 2 && c.active.allSatisfy { $0.received > 30_000 } }
        XCTAssertTrue(disconnect())
        try await wait("all of them to wait") { list.allSatisfy { $0.status == .queued && $0.missingDisk == disk } || !c.isRunning(queue: Queue.main) }
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertTrue(c.isRunning(queue: Queue.main) && c.isBusy)
        XCTAssertEqual(list.map(\.status), Array(repeating: .queued, count: 5))
        XCTAssertEqual(problems, [])
        XCTAssertEqual(goodbyes, 0)
        XCTAssertTrue(connect())
        server.speed = 0
        try await wait("all of them") { list.allSatisfy { isDone($0) || $0.status == .failed } }
        XCTAssertEqual(list.map(isDone), Array(repeating: true, count: 5))
        for d in list where isDone(d) { XCTAssertEqual(try Data(contentsOf: d.record.file), server.body) }
        XCTAssertEqual(problems, [])
        try await wait("the goodbye", 10) { goodbyes == 1 }
    }

    /// Nobody connects that disk. The others have arrived, so after a while the queue is through, and what was to follow does.
    func testAQueueDoesNotWaitForADiskForEver() async throws {
        let server = try MiniServer(size: 1000), away = "/Volumes/\(UUID().uuidString)/Downloads"
        /// How many are for this Mac, and how many for that disk.
        for (here, there) in [(4, 1), (0, 3)] {
            let c = center { $0.settings.queues[0].after = .shutDown; $0.longestCut = 1 }, list = add(c, server, here) + c.add((0..<there).map { .init(request: RequestSpec(url: server.url), name: "far \($0).zip", folder: URL(fileURLWithPath: away)) })
            var goodbyes = 0, messages: [(arrived: Int, failed: Int)] = []
            c.onAllDone = { _ in goodbyes += 1 }
            c.onBatchDone = { arrived, failed, _ in messages.append((arrived.count, failed.count)) }
            c.onFailed = { [unowned c] d, _ in XCTAssertTrue(c.isInBatch(d), "one message is enough") }
            c.enqueue(list); c.startQueue()
            try await wait("the goodbye", 30) { goodbyes == 1 }
            XCTAssertFalse(c.isRunning(queue: Queue.main))
            XCTAssertEqual(messages.map(\.arrived), [here]); XCTAssertEqual(messages.map(\.failed), [there])
            XCTAssertTrue(list.suffix(there).allSatisfy { $0.status == .failed && $0.missingDisk != nil && $0.record.error?.message.contains("isn’t connected") == true })
            await withCheckedContinuation { done in c.shutDown { done.resume() } }
            try FileManager.default.removeItem(at: home.appendingPathComponent("support"))
        }
    }

    /// The same, but then it is there after all. Many take their turns again.
    func testADiskThatIsConnectedAfterTheEnd() async throws {
        var now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 3))!, goodbyes = 0
        let server = try MiniServer(size: 1000), c = center { c in
            (c.settings.queues[0].maxActive, c.settings.queues[0].after, c.longestCut) = (2, .shutDown, 0.5)
            c.settings.queues.append(Queue(id: "night", name: "Night"))
            (c.settings.queues[1].schedule.isOn, c.settings.queues[1].schedule.start, c.settings.queues[1].schedule.stop) = (true, 2 * 60, 7 * 60)
            c.clock = { now }
        }
        let list = add(c, server, 5), night = add(c, server, 2)
        c.onAllDone = { _ in goodbyes += 1 }
        XCTAssertTrue(disconnect())
        c.enqueue(list); c.startQueue(); c.enqueue(night, to: "night"); c.startQueue("night")
        try await wait("the end of both queues") { (list + night).allSatisfy { $0.status == .failed } && c.runningQueues.isEmpty }
        try await wait("the goodbye") { goodbyes == 1 }
        now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 9))!
        server.speed = 500
        XCTAssertTrue(connect())
        try await wait("them to go on") { c.active.count == 2 || c.active.count > 2 || list.allSatisfy(isDone) }
        XCTAssertEqual(list.filter(\.isRunning).count, 2, "not all at once")
        server.speed = 0
        try await wait("all of them") { list.allSatisfy(isDone) }
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(goodbyes, 1, "somebody has only connected a disk")
        XCTAssertTrue(night.allSatisfy { $0.status == .queued && $0.record.error == nil } && c.runningQueues.isEmpty, "that queue has hours")
        now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 2, minute: 1))!
        try await wait("its hours") { night.allSatisfy(isDone) }
    }

    /// Somebody starts the Mac, and Downpour is there before the disk. After a while it says what is missing, and goes on all the same once it is there.
    func testADiskThatIsConnectedLater() async throws {
        let server = try MiniServer(size: 400_000)
        server.speed = 50_000
        var c = center(), list = add(c, server, 2)
        list.forEach(c.begin)
        try await wait("some of them") { list.allSatisfy { $0.received > 30_000 } }
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
        for isPatient in [true, false] {
            XCTAssertTrue(disconnect())
            c = center { $0.diskPatience = isPatient ? 60 : 1 }; list = c.downloads
            try await wait("the name of the disk") { list.allSatisfy { $0.missingDisk == disk } }
            if isPatient { XCTAssertTrue(list.allSatisfy { $0.isRunning } && problems.isEmpty) } else {
                try await wait("somebody to be told") { problems.count == 2 }
                XCTAssertTrue(list.allSatisfy { $0.status == .failed } && problems.allSatisfy { $0.message.contains("“\(disk)” isn’t connected") })
                // Also if Downpour is closed once more before that.
                await withCheckedContinuation { done in c.shutDown { done.resume() } }
                c = center(); list = c.downloads
            }
            if !isPatient { server.speed = 0 }
            XCTAssertTrue(connect())
            try await wait("all of them to go on") { list.allSatisfy { $0.isRunning && $0.missingDisk == nil && $0.job != nil || isDone($0) } }
            if isPatient { await withCheckedContinuation { done in c.shutDown { done.resume() } } }
        }
        try await wait("all of them") { list.allSatisfy(isDone) }
        for d in list { XCTAssertEqual(try Data(contentsOf: d.record.file), server.body) }
    }

    /// The disk is there, but nothing can be saved on it.
    func testAFolderThatIsLocked() async throws {
        let server = try MiniServer(size: 1000), c = center(), list = add(c, server, 2)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        c.begin(list[0]); c.enqueue([list[1]]); c.startQueue()
        try await wait("the truth", 15) { list.allSatisfy { $0.status == .failed } }
        XCTAssertTrue(problems.count == 2 && problems.allSatisfy { if case .cannotWrite(let why) = $0 { !why.contains("connected") } else { false } }, "\(problems)")
        // Another folder is as good as ever.
        c.begin(list[0], in: home.appendingPathComponent("Elsewhere"))
        try await wait("the other folder", 15) { isDone(list[0]) }
        XCTAssertEqual(list[0].record.file.deletingLastPathComponent().lastPathComponent, "Elsewhere")
    }

    func testWhichDiskItIs() {
        func missing(_ path: String, _ disks: Set<String> = ["/", "/volumes/nas"]) -> String? { DownloadCenter.missingDisk(of: URL(fileURLWithPath: path), among: disks) }
        XCTAssertNil(missing("/Users/me/Downloads/a.zip"))
        XCTAssertNil(missing("/Volumes/NAS/Films/a.mkv"))
        XCTAssertEqual(missing("/Volumes/Nowhere at all/Films/a.mkv"), "Nowhere at all")
        XCTAssertEqual(missing("/Volumes/NAS 1/a.mkv"), "NAS 1")
        XCTAssertNil(DownloadCenter.missingDisk(of: folder))
        for link in (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? [] where (try? FileManager.default.destinationOfSymbolicLink(atPath: "/Volumes/" + link)) != nil {
            XCTAssertNil(missing("/Volumes/\(link)/Users/me/a.zip"), "that is the startup disk")
        }
    }
}

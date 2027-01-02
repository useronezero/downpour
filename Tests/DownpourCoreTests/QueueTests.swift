import XCTest
@testable import DownpourCore

/// What starts, what stops, and what follows from it: queues and their hours, the data limit, and somebody who presses “Pause”.
@MainActor
final class QueueTests: XCTestCase {
    private var home: URL!
    /// What the centers take for the time of day.
    private var now = Date()

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("queues-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    /// - Parameter name: for several that don't know of each other.
    private func center(_ name: String = "support", _ change: (inout Settings) -> Void = { _ in }) -> DownloadCenter {
        let c = DownloadCenter(home: home.appendingPathComponent(name), startsWorking: false)
        var s = c.settings
        s.folder = home.appendingPathComponent(name + " files").path
        s.connections = 1 // then a server is as fast as it says
        change(&s)
        c.settings = s
        c.clock = { [unowned self] in now }
        c.startWorking()
        return c
    }
    private func add(_ c: DownloadCenter, _ server: MiniServer, _ count: Int = 1) -> [Download] { c.add((0..<count).map { _ in .init(request: RequestSpec(url: server.url)) }) }
    func testMovingWithinAQueue() throws {
        let c = center { $0.queues.append(Queue(id: "night", name: "Night")) }, server = try MiniServer(size: 1000)
        let list = add(c, server, 8), names = Dictionary(uniqueKeysWithValues: zip(list.map(\.id), "a1bx23cy".map(String.init)))
        func order(_ id: String = Queue.main) -> String { c.waiting(in: id).map { names[$0.id]! }.joined() }
        func move(_ which: String, _ offset: Int) -> String { c.move(Set(names.filter { which.contains($0.value) }.keys), by: offset); return order() }
        // Between those that wait are others: some are done, one is paused, and two are in another queue.
        for d in list where "123".contains(names[d.id]!) { d.record.status = .finished }
        list[5].record.status = .paused
        c.enqueue([0, 2, 6].map { list[$0] }); c.enqueue([3, 7].map { list[$0] }, to: "night")
        XCTAssertEqual(order(), "abc")
        XCTAssertEqual(move("b", -1), "bac", "the first click already")
        XCTAssertEqual(move("b", -1), "bac", "there is nobody before it")
        XCTAssertEqual(move("b", 1), "abc")
        XCTAssertEqual(move("bc", -1), "bca", "several keep their order")
        XCTAssertEqual(move("bc", -1), "bca", "also at the edge")
        XCTAssertEqual(move("bc", 1), "abc")
        XCTAssertEqual(move("ab", 1), "cab")
        XCTAssertEqual(order("night"), "xy", "that is none of their business")
    }
}

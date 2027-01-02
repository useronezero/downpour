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
    /// Closes Downpour, and opens it again at another time.
    private func reopened(_ c: DownloadCenter, at time: Date? = nil, _ change: (inout Settings) -> Void = { _ in }) async -> DownloadCenter {
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
        now = time ?? now
        return center("support", change)
    }
    private func at(_ day: Int, _ h: Int, _ m: Int = 0) -> Date { Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: day, hour: h, minute: m))! }
    private func add(_ c: DownloadCenter, _ server: MiniServer, _ count: Int = 1) -> [Download] { c.add((0..<count).map { _ in .init(request: RequestSpec(url: server.url)) }) }
    private func serving(_ size: Int, speed: Int = 0, sendsAll: Bool = false) throws -> MiniServer { let s = try MiniServer(size: size); (s.speed, s.sendsAll) = (speed, sendsAll); return s }

    private func wait(_ what: String, _ seconds: Double = 60, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() { guard Date() < end else { return XCTFail("timed out waiting for \(what)") }; try await Task.sleep(for: .milliseconds(20)) }
    }
    /// Long enough for everything that looks around every second.
    private func moment() async throws { try await Task.sleep(for: .milliseconds(1300)) }

    // MARK: What can't go on later

    /// Some servers only send a file from the beginning. To stop it in the middle would mean to fetch all of it again, every night anew.
    func testWhatWouldHaveToBeginAgainRunsToItsEnd() async throws {
        let whole = try serving(1_600_000, sendsAll: true), steady = try serving(4_000_000, speed: 50_000)
        now = at(2, 6, 50)
        var c = center { $0.queues[0].schedule.isOn = true; $0.queues[0].maxActive = 2 } // until seven
        for isByHand in [true, false] {
            let one = add(c, whole)[0], others = add(c, steady, 2)
            whole.speed = 200_000
            c.enqueue([one] + others); c.startQueue()
            try await wait("both") { one.isAllOrNothing && one.received > 50_000 && others[0].resumable == true }
            if isByHand { c.stopQueue() } else { now = at(2, 7, 1); try await wait("the stop time") { !c.isRunning(queue: Queue.main) } }
            XCTAssertTrue([.running, .finished].contains(one.status), "\(one.status)")
            XCTAssertEqual(others.map(\.status), [.queued, .queued])
            whole.speed = 0
            try await wait("the end of it") { one.status == .finished && one.record.ready == nil }
            XCTAssertEqual(try Data(contentsOf: one.record.file), whole.body)
            XCTAssertTrue(c.active.isEmpty && !c.isRunning(queue: Queue.main), "something new has begun")
            c.remove(others, deleteFiles: false)
        }
        // If Downpour is closed before that, all of it is lost anyway. So it begins again when its queue does.
        let one = add(c, whole)[0]
        whole.speed = 200_000
        c.enqueue([one]); c.startQueue()
        try await wait("the last one") { one.isAllOrNothing && one.received > 50_000 }
        c.stopQueue()
        XCTAssertTrue(one.isRunning)
        c = await reopened(c)
        XCTAssertTrue(c[one.id]?.status == .queued && c.runningQueues.isEmpty)
    }

    /// The data limit stops everything, because more may cost money. But what would never get through under it doesn't use it up again and again.
    func testWhatIsLargerThanTheDataLimit() async throws {
        let whole = try serving(6_000_000, speed: 1_000_000, sendsAll: true), small = try serving(900_000, speed: 40_000, sendsAll: true), steady = try serving(3_000_000, speed: 40_000)
        let c = center { $0.quota.isOn = true; $0.quota.bytes = 1_000_000; $0.queues[0].after = .shutDown }
        var failed: [UUID] = [], goodbye: WhenDone?
        c.onFailed = { d, _ in failed.append(d.id) }
        c.onAllDone = { goodbye = $0 }
        let large = add(c, whole)[0], little = add(c, small)[0], other = add(c, steady)[0]
        [little, other].forEach(c.begin)
        try await wait("the small ones") { little.isAllOrNothing && other.resumable == true }
        c.enqueue([large]); c.startQueue()
        try await wait("the limit") { c.dataLimitUntil != nil && c.active.isEmpty && large.status == .failed }
        XCTAssertTrue(large.record.error?.message.contains("larger than your data limit") == true, "\(String(describing: large.record.error))")
        XCTAssertEqual(failed, [large.id])
        XCTAssertTrue([little, other].allSatisfy { $0.status == .paused && $0.record.waitsForData }, "these go on by themselves")
        // There is nothing left to do in this queue, and no reason to wait for the end of the limit to say so.
        try await wait("the end of the queue") { !c.isRunning(queue: Queue.main) }
        c.liftDataLimit()
        XCTAssertEqual([large, little, other].map(\.status), [.failed, .running, .running])
        c.resumeAll()
        XCTAssertEqual(large.status, .failed, "it would only use up the limit once more")
        XCTAssertNil(goodbye, "others were only held back")
        c.settings.quota.bytes = 100_000_000
        (small.speed, steady.speed) = (0, 0)
        try await wait("the others") { goodbye == .shutDown }
        XCTAssertTrue([little, other].allSatisfy { $0.status == .finished })
        // With a higher limit, it can get through.
        XCTAssertTrue(c.canResumeAll)
        whole.speed = 0
        c.resumeAll()
        try await wait("the large one") { large.status == .finished && large.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: large.record.file), whole.body)

        // Not every server says how much there is to come.
        let silent = try RawServer(size: 8_000_000), d = c.add(.init(request: RequestSpec(url: silent.url)))
        silent.speed = 1_000_000
        silent.answer = { r in [.say(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))] + r.chunks }
        c.liftDataLimit(); c.settings.quota.bytes = 300_000
        c.begin(d)
        try await wait("the limit") { d.status == .failed }
        XCTAssertTrue(d.record.error?.message.contains("larger than your data limit") == true, "\(String(describing: d.record.error))")
    }

    /// Each of them would fit, but not both. So after the limit, one goes on after the other, or none of them would ever arrive.
    func testTwoThatAreTooLargeTogether() async throws {
        let whole = try serving(100_000, speed: 80_000, sendsAll: true)
        func isDone(_ pair: [Download]) -> Bool { pair.allSatisfy { $0.status == .finished } }
        let all = ["on their own", "in a queue"].map { name -> (c: DownloadCenter, pair: [Download]) in
            let c = center(name) { $0.quota.isOn = true; $0.quota.bytes = 140_000 }, pair = add(c, whole, 2)
            if name == "in a queue" { c.enqueue(pair); c.startQueue() } else { pair.forEach(c.begin) }
            return (c, pair)
        }
        try await wait("the limit") { all.allSatisfy { $0.c.dataLimitUntil != nil && $0.c.active.isEmpty || isDone($0.pair) } }
        all.forEach { $0.c.liftDataLimit() }
        let (c, pair) = all[0]
        if !isDone(pair) { XCTAssertEqual(pair.map(\.isRunning), [true, false]); XCTAssertTrue(pair[1].record.waitsForData) }
        for _ in 0..<4 where !all.allSatisfy({ isDone($0.pair) }) {
            try await wait("the next limit") { all.allSatisfy { $0.c.dataLimitUntil != nil && $0.c.active.isEmpty || isDone($0.pair) } }
            for (c, pair) in all where !isDone(pair) { c.liftDataLimit() }
        }
        try await wait("both of them", 10) { all.allSatisfy { isDone($0.pair) } }
        XCTAssertTrue(c.active.isEmpty && !all[1].c.isRunning(queue: Queue.main))
    }

    /// What has been started by hand goes on after the limit, although it is from a queue that isn't at work.
    func testTheEndOfTheDataLimit() async throws {
        let server = try serving(3_000_000, speed: 200_000), c = center { $0.quota.isOn = true; $0.quota.bytes = 50_000 }
        let list = add(c, server, 2)
        c.enqueue(list)
        c.begin(list[0]) // “Try again”
        try await wait("the limit") { c.dataLimitUntil != nil && c.active.isEmpty }
        XCTAssertTrue(list[0].record.waitsForData && !list[1].record.waitsForData)
        c.liftDataLimit()
        XCTAssertEqual(list.map(\.status), [.running, .queued])
        XCTAssertFalse(c.isRunning(queue: Queue.main))
    }

    // MARK: Whoever stops something hasn't waited for the end

    func testNothingFollowsFromWhatSomebodyStops() async throws {
        let server = try serving(3_000_000, speed: 50_000)
        let ways: [(String, (DownloadCenter, [Download]) -> Void)] = [
            ("pause", { $0.pause($1) }), ("pause one by one", { c, list in list.forEach { c.pause($0) } }), ("remove", { $0.remove($1, deleteFiles: false) }), ("stop", { c, _ in c.stopQueue() }), ("pause all", { c, _ in c.pauseAll() }),
        ]
        var goodbyes: [String] = [], done: [String] = []
        let all = ways.map { name, _ in center(name) { $0.queues[0].after = .shutDown; $0.queues[0].maxActive = 2 } }, lists = all.map { add($0, server, 3) }
        for (c, (name, _)) in zip(all, ways) { c.onAllDone = { _ in goodbyes.append(name) }; c.onQueueDone = { _ in done.append(name) } }
        for (c, list) in zip(all, lists) { c.enqueue(list); c.startQueue() }
        try await wait("all of them") { all.allSatisfy { $0.active.count == 2 && $0.active.allSatisfy { $0.received > 0 } } }
        for (n, way) in ways.enumerated() { way.1(all[n], lists[n]) }
        try await moment()
        XCTAssertEqual(goodbyes, [])
        XCTAssertEqual(done, [])
        XCTAssertTrue(all.allSatisfy { $0.active.isEmpty && $0.runningQueues.isEmpty })
        // It is only put off: the next time, they come to their end by themselves.
        server.speed = 0
        all[0].enqueue(lists[0]); all[0].startQueue()
        try await wait("the end") { goodbyes == ["pause"] }
        XCTAssertTrue(lists[0].allSatisfy { $0.status == .finished })
    }

    /// One is done, and the Mac is to shut down, but it waits for another one. Somebody stops that.
    func testAGoodbyeIsForgottenWithWhatItWaitedFor() async throws {
        let server = try serving(3_000_000, speed: 50_000), quick = try serving(50_000)
        // What is to happen, and whether the Mac still shuts down after that.
        let ways: [(String, Bool, (DownloadCenter, [Download], Download) -> Void)] = [
            ("pause", false, { c, list, _ in c.pause(list) }), ("pause all", false, { c, _, _ in c.pauseAll() }), ("remove", false, { c, list, _ in c.remove(list, deleteFiles: false) }), ("stop", false, { c, _, _ in c.stopQueue() }),
            ("no to a question", true, { c, _, question in c.remove([question], deleteFiles: false) }),
        ]
        var goodbyes: [String] = []
        var all: [(c: DownloadCenter, list: [Download], question: Download)] = []
        for (name, _, _) in ways {
            let c = center(name), first = add(c, quick)[0], isQuestion = name.hasPrefix("no")
            c.onAllDone = { _ in goodbyes.append(name) }
            let list = isQuestion ? [] : add(c, server, 2), question = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
            if isQuestion { c.begin(question) } else if name == "stop" { c.enqueue(list); c.startQueue() } else { list.forEach(c.begin) }
            c.setAfter(.shutDown, for: first); c.begin(first)
            all.append((c, list, question))
        }
        try await wait("the quick ones") { all.allSatisfy { $0.c.downloads[0].status == .finished && $0.c.downloads[0].record.ready == nil } }
        try await moment()
        XCTAssertEqual(goodbyes, [], "something is still on its way")
        for (n, way) in ways.enumerated() { way.2(all[n].c, all[n].list, all[n].question) }
        try await wait("the goodbye") { !goodbyes.isEmpty }
        try await moment()
        XCTAssertEqual(goodbyes, ways.filter(\.1).map(\.0))

        // One of two is paused. The other one still comes to its end.
        let c = all[0].c, first = add(c, quick)[0], pair = all[0].list
        pair.forEach(c.begin); c.setAfter(.shutDown, for: first); c.begin(first)
        try await wait("the first") { first.status == .finished && first.record.ready == nil && pair.allSatisfy { $0.received > 0 } }
        try await Task.sleep(for: .milliseconds(400))
        c.pause(pair[0])
        server.speed = 0
        try await wait("the other") { goodbyes.last == "pause" }
        XCTAssertEqual(pair.map(\.status), [.paused, .finished])
    }

    /// Somebody needs the line for a moment. That changes nothing about what is to happen in the end.
    func testAShortPause() async throws {
        let server = try serving(3_000_000, speed: 50_000), quick = try serving(50_000)
        // What somebody does, and whether the Mac still shuts down after that. The queue wants it to, or another one that is done.
        let ways: [(String, Bool, (DownloadCenter, [Download]) -> Void)] = [
            ("pause", true, { $0.pause($1); $0.resume($1) }), ("pause one by one", true, { c, list in list.forEach { c.pause($0) }; c.resume([list[1]]) }), ("pause all", true, { c, _ in c.pauseAll(); c.resumeAll() }),
            ("other plans", false, { $0.pause($1); $0.settings.queues[0].after = .nothing; $0.resume($1) }), ("remove", false, { $0.pause($1); $0.remove([$1[0]], deleteFiles: false); $0.startOver($1[1]); $0.remove([$1[1]], deleteFiles: false) }),
            ("own, pause", true, { $0.pause($1); $0.resume($1) }), ("own, pause all", true, { c, _ in c.pauseAll(); c.resumeAll() }), ("own, stop", true, { c, _ in c.stopQueue(); c.startQueue() }),
        ]
        var goodbyes: [String] = []
        let all = ways.map { name, _, _ in center(name) { $0.queues[0].after = name.hasPrefix("own") ? .nothing : .shutDown } }, lists = all.map { add($0, server, 2) }
        for (c, list, name) in zip3(all, lists, ways.map(\.0)) {
            c.onAllDone = { _ in goodbyes.append(name) }
            if name.hasPrefix("own") { let first = add(c, quick)[0]; c.setAfter(.shutDown, for: first); c.begin(first) }
            if name == "own, pause" { list.forEach(c.begin) } else { c.enqueue(list); c.startQueue() }
        }
        try await wait("all of them") { all.allSatisfy { c in c.active.count == 2 && c.active.allSatisfy { $0.received > 0 } } }
        try await moment()
        for (n, way) in ways.enumerated() { way.2(all[n], lists[n]) }
        try await moment()
        XCTAssertEqual(goodbyes, [], "something is still on its way")
        server.speed = 0
        let expected = ways.filter(\.1).map(\.0).sorted()
        try await wait("the goodbyes", 30) { goodbyes.count >= expected.count }
        try await moment()
        XCTAssertEqual(goodbyes.sorted(), expected)
    }
    /// Somebody has paused it in the evening, and goes on while they have their coffee.
    func testALongPause() async throws {
        let server = try serving(3_000_000, speed: 50_000), c = center { $0.queues[0].after = .shutDown }, d = add(c, server)[0]
        var goodbyes = 0
        c.onAllDone = { _ in goodbyes += 1 }
        now = at(2, 23)
        c.enqueue([d]); c.startQueue()
        try await wait("some of it") { d.received > 0 }
        c.pause(d)
        now = at(3, 9)
        c.resume([d])
        server.speed = 0
        try await wait("the rest") { d.status == .finished && d.record.ready == nil }
        try await moment()
        XCTAssertEqual(goodbyes, 0)
    }
    private func zip3<A, B, C>(_ a: [A], _ b: [B], _ c: [C]) -> [(A, B, C)] { a.indices.map { (a[$0], b[$0], c[$0]) } }

    /// A queue is through, and waits for something else with what it wanted to do after that. Until then, somebody can change their mind.
    func testAQueueThatIsToldOtherwise() async throws {
        let server = try serving(3_000_000, speed: 50_000), quick = try serving(50_000)
        var goodbyes: [WhenDone] = []
        let wishes: [WhenDone] = [.nothing, .sleep], all = wishes.map { w in center("\(w)") { $0.queues[0].after = .shutDown } }
        for c in all {
            c.onAllDone = { goodbyes.append($0) }
            add(c, server).forEach(c.begin)
            c.enqueue(add(c, quick)); c.startQueue()
        }
        try await wait("the queues") { all.allSatisfy { c in !c.isRunning(queue: Queue.main) && c.downloads[1].record.ready == nil && c.downloads[0].received > 0 } }
        for (c, wish) in zip(all, wishes) { c.settings.queues[0].after = wish }
        server.speed = 0
        try await wait("the rest") { !goodbyes.isEmpty && all.allSatisfy { $0.downloads[0].status == .finished && $0.downloads[0].record.ready == nil } }
        try await moment()
        XCTAssertEqual(goodbyes, [.sleep])
    }

    /// What waits for its next try doesn't get it from a queue that has been stopped. It must not go on saying so.
    func testNothingIsTriedAgainInAStoppedQueue() throws {
        let c = center { $0.queues[0].maxActive = 0 }, d = add(c, try serving(1000))[0] // at work, but nothing begins
        c.enqueue([d])
        for stop in [{ c.stopQueue() }, { c.pauseAll() }] {
            c.startQueue()
            (d.record.tries, d.record.notBefore) = (2, Date().addingTimeInterval(30))
            stop()
            XCTAssertTrue(d.status == .queued && d.record.tries == 0 && d.record.notBefore == nil)
        }
        c.startQueue()
        d.record.waitsForData = true
        c.stopQueue()
        XCTAssertFalse(d.record.waitsForData, "it doesn’t go on by itself once the limit is over")
    }

    // MARK: The order

    func testMovingWithinAQueue() throws {
        let c = center { $0.queues.append(Queue(id: "night", name: "Night")) }, server = try serving(1000)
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

    // MARK: Hours

    /// The lid is closed in the evening, and opened after midnight.
    func testHoursThatTheMacSleptThrough() async throws {
        let server = try serving(3_000_000, speed: 20_000), c = center { $0.queues[0].schedule.isOn = true }
        /// What the clock said when Downpour last looked at it, and what it says now.
        func sleeps(from then: Date, to morning: Date) { now = then; c.clock = { [unowned self] in now }; now = morning }
        c.enqueue(add(c, server, 2))
        (c.settings.queues[0].schedule.start, c.settings.queues[0].schedule.stop) = (20 * 60, 23 * 60)
        c.startQueue()
        try await wait("the downloads") { c.active.count == 2 }
        sleeps(from: at(2, 22), to: at(3, 9))
        try await wait("the stop time") { !c.isRunning(queue: Queue.main) && c.active.isEmpty }

        (c.settings.queues[0].schedule.start, c.settings.queues[0].schedule.stop) = (23 * 60, 7 * 60)
        sleeps(from: at(3, 22, 30), to: at(4, 0, 30))
        try await wait("the start") { c.isRunning(queue: Queue.main) && c.active.count == 2 }
        c.stopQueue()
        // All of it was slept through, so that run is over.
        sleeps(from: at(4, 22, 30), to: at(5, 9))
        try await moment()
        XCTAssertFalse(c.isRunning(queue: Queue.main))
        // The clock was wrong, and has been put right. On a slow Mac, it takes more than a moment until Downpour has looked at it.
        sleeps(from: at(20, 12), to: at(6, 20))
        for day in 7...12 where !c.isRunning(queue: Queue.main) { try await moment(); now = at(day, 23) }
        try await wait("the next start") { c.isRunning(queue: Queue.main) }
    }

    /// Whether the Mac was asleep or Downpour was closed makes no difference.
    func testHoursWhileDownpourWasClosed() async throws {
        let server = try serving(3_000_000, speed: 20_000)
        func isAtWork(_ c: DownloadCenter) -> Bool { c.isRunning(queue: Queue.main) }
        now = at(2, 18)
        var c = center { $0.queues[0].schedule.isOn = true; $0.queues[0].schedule.start = 9 * 60; $0.queues[0].schedule.stop = 17 * 60 }
        c.enqueue(add(c, server, 2))
        // It is opened at a quarter past nine.
        c = await reopened(c, at: at(3, 9, 15))
        XCTAssertTrue(isAtWork(c) && c.active.count == 2, "they would have to wait until the next day")
        c = await reopened(c, at: at(3, 9, 20))
        XCTAssertTrue(isAtWork(c) && c.active.count == 2, "it only was interrupted")
        // Somebody has stopped it. That counts until the next start.
        c.stopQueue()
        c = await reopened(c, at: at(3, 9, 30))
        try await moment()
        XCTAssertFalse(isAtWork(c))
        c = await reopened(c, at: at(4, 9, 10))
        XCTAssertTrue(isAtWork(c))

        // It was at work when Downpour was closed. By now, its hours are over.
        c = await reopened(c, at: at(4, 20))
        try await moment()
        XCTAssertTrue(!isAtWork(c) && c.downloads.allSatisfy { $0.status == .queued }, "\(c.downloads.map(\.status))")
        // Started by hand, it may also work outside of its hours.
        c.startQueue()
        c = await reopened(c, at: at(4, 20, 30))
        XCTAssertTrue(isAtWork(c) && c.active.count == 2)
        // Slept through the whole day, and also closed.
        c = await reopened(c, at: at(6, 8))
        XCTAssertFalse(isAtWork(c))

        // Nothing of it is running at this moment. It is at work all the same.
        c.settings.queues[0].maxActive = 0
        c.startQueue()
        c = await reopened(c, at: at(6, 8, 5)) { $0.queues[0].maxActive = 4 }
        XCTAssertTrue(isAtWork(c) && c.active.count == 2)
        c = await reopened(c, at: at(6, 8, 10)) { $0.resumeAtLaunch = false }
        XCTAssertTrue(!isAtWork(c) && c.active.isEmpty, "nothing goes on by itself")
        XCTAssertTrue(c.canResumeAll)
        c.resumeAll()
        XCTAssertTrue(isAtWork(c))

        // It only works on one day of the week, and nothing stops it. On the evening of that day, it still begins, but not the day after.
        c.stopQueue()
        (c.settings.queues[0].schedule.stop, c.settings.queues[0].schedule.days) = (nil, [Calendar.current.component(.weekday, from: at(8, 12))])
        for (day, hour, isLate) in [(8, 20, false), (9, 10, true)] {
            c = await reopened(c, at: at(7, 12)); XCTAssertFalse(isAtWork(c))
            c = await reopened(c, at: at(day, hour)); XCTAssertEqual(isAtWork(c), !isLate, "\(day), \(hour)")
            c.stopQueue()
        }
    }

    /// Lists that an older version has left behind say nothing about when it was closed, or which queues were at work.
    func testAListWithoutNotes() async throws {
        let server = try serving(3_000_000, speed: 20_000), support = home.appendingPathComponent("support")
        now = at(2, 20)
        var c = center { $0.queues[0].schedule.isOn = true; $0.queues[0].maxActive = 1; $0.queues.append(Queue(id: "night", name: "Night")) }
        c.enqueue(add(c, server, 2)); c.startQueue()
        let later = add(c, server)
        c.enqueue(later, to: "night")
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
        try FileManager.default.removeItem(at: support.appendingPathComponent("queues.json"))
        now = at(3, 9)
        c = center()
        XCTAssertTrue(c.isRunning(queue: Queue.main) && c.active.count == 1 && !c.isRunning(queue: "night"))
        // Without the settings, there is only the main queue. What was in others has to be somewhere.
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
        try Data("nonsense".utf8).write(to: support.appendingPathComponent("settings.json"))
        XCTAssertEqual(DownloadCenter(home: support, startsWorking: false)[later[0].id]?.record.queue, Queue.main)
    }

    /// After a restart, only that goes on by itself which was running, and not everything else in the same queue.
    func testARestartStartsNothingNew() async throws {
        let server = try serving(200_000, speed: 20_000)
        var c = center { $0.queues[0].maxActive = 1 }
        let list = add(c, server, 2), mine = add(c, server, 2)
        func states(_ of: [Download]) -> [Record.Status?] { of.map { c[$0.id]?.status } }
        c.enqueue(list + mine); c.pause(mine)
        c.begin(list[0]) // “Try again”
        c = await reopened(c)
        XCTAssertEqual(states(list), [.running, .queued])
        XCTAssertTrue(c.runningQueues.isEmpty)
        // The queue is only at work for two others.
        c.stopQueue()
        c.resume(mine.compactMap { c[$0.id] })
        XCTAssertEqual(states(list + mine), [.queued, .queued, .running, .queued])
        c = await reopened(c)
        XCTAssertEqual(states(list + mine), [.queued, .queued, .running, .queued])
        server.speed = 0
        try await wait("its end") { !c.isRunning(queue: Queue.main) }
        XCTAssertEqual(states(list + mine), [.queued, .queued, .finished, .finished])
    }

    /// The same for what the server only sends from the beginning. It makes a difference whether its queue has started it or somebody by hand.
    func testARestartOfWhatCannotBeResumed() async throws {
        let whole = try serving(1_600_000, speed: 200_000, sendsAll: true)
        var c = center()
        let mine = add(c, whole)[0], spared = add(c, whole)[0]
        c.enqueue([spared]); c.startQueue(); c.enqueue([mine], to: Queue.main)
        try await wait("both") { [mine, spared].allSatisfy { $0.isAllOrNothing && $0.received > 50_000 } }
        c.stopQueue()
        XCTAssertTrue(mine.isRunning && spared.isRunning)
        // “Start over” in its window
        c.startOver(mine)
        try await wait("its new start") { mine.isAllOrNothing && mine.received > 50_000 }
        for _ in 1...2 {
            c = await reopened(c)
            XCTAssertEqual([mine, spared].map { c[$0.id]?.status }, [.running, .queued])
            XCTAssertTrue(c.runningQueues.isEmpty)
            try await wait("some of it") { c[mine.id]!.received > 50_000 }
        }
    }

    // MARK: Pausing and resuming many

    func testManyTakeTurns() async throws {
        let server = try serving(40_000, speed: 80_000), c = center { $0.queues[0].maxActive = 2; $0.queues.append(Queue(id: "night", name: "Night")); $0.queues[1].maxActive = 1 }
        func isMost(_ n: Int, _ list: [Download], _ what: String) async throws {
            var most = 0
            try await wait(what) { most = max(most, c.active.count); return list.allSatisfy { $0.status == .finished && $0.record.ready == nil } }
            XCTAssertEqual(most, n, what)
        }
        let list = add(c, server, 6), later = add(c, server)
        // They are from the same queue as one that is there for later.
        c.enqueue(list + later)
        c.pause(list)
        XCTAssertTrue(list.allSatisfy { $0.status == .paused && !$0.record.inQueue })
        c.resumeAll()
        try await isMost(2, list, "“Resume all”")
        XCTAssertEqual(later[0].status, .queued, "this one is for later")
        XCTAssertFalse(c.isRunning(queue: Queue.main))

        // All of them have failed in a queue of their own, which has other limits.
        let lost = add(c, server, 3)
        for d in lost { (d.record.status, d.record.error, d.record.inQueue, d.record.queue) = (.failed, .network("No answer."), true, "night") }
        c.resumeAll()
        try await isMost(1, lost, "what has failed")
        // “Download again”
        c.startOver(list)
        try await isMost(2, list, "“Download again”")
        XCTAssertEqual(later[0].status, .queued)
    }

    /// What goes for the queue isn't meant for them: its hours, and that the Mac shuts down once it is through.
    func testWhatWasNeverInAQueueStaysOutOfIt() async throws {
        let server = try serving(3_000_000, speed: 20_000)
        var goodbyes = 0
        func opened(_ c: DownloadCenter) -> DownloadCenter { c.onAllDone = { _ in goodbyes += 1 }; return c }
        var c = opened(center { $0.queues[0].maxActive = 2; $0.queues[0].after = .shutDown })
        let ids = add(c, server, 3).map(\.id)
        func list() -> [Download] { ids.compactMap { c[$0] } }
        func check(_ what: String) { XCTAssertTrue(list().allSatisfy { $0.isRunning && !$0.record.inQueue } && c.runningQueues.isEmpty, what) }
        list().forEach(c.begin)
        c.pause(list()); c.resume(list()); check("“Resume”")
        c.pause(list()); c.resumeAll(); check("“Resume all”")
        c.pauseAll(); c = opened(await reopened(c)); c.resumeAll(); check("after a restart")
        c.pause(list())
        for d in list() { (d.record.status, d.record.error) = (.failed, .network("No answer.")) }
        c.resumeAll(); check("what has failed")
        server.speed = 0
        try await wait("all of them") { list().allSatisfy { $0.status == .finished && $0.record.ready == nil } }
        server.speed = 20_000
        c.startOver(list()); check("“Download again”")
        server.speed = 0
        try await wait("all of them once more") { list().allSatisfy { $0.status == .finished && $0.record.ready == nil } }
        try await moment()
        XCTAssertEqual(goodbyes, 0)

        // Those that were in one still have their turns, also after a restart.
        server.speed = 20_000
        let some = add(c, server, 5).map(\.id)
        c.enqueue(some.compactMap { c[$0] }); c.pause(some.compactMap { c[$0] })
        c = opened(await reopened(c))
        c.resume([c[some[0]]!]) // from now on, this one is on its own
        c.resumeAll()
        XCTAssertEqual(some.map { c[$0]!.record.inQueue }, [false, true, true, true, true])
        XCTAssertEqual(some.map { c[$0]!.isRunning }, [true, true, true, false, false])
    }

    /// A few simply start, and so does what has been running before.
    func testAFewDoNotTakeTurns() async throws {
        let server = try serving(3_000_000, speed: 20_000), c = center { $0.queues[0].maxActive = 2 }
        let mine = add(c, server, 4)
        mine.forEach(c.begin)
        c.pauseAll()
        XCTAssertTrue(mine.allSatisfy { $0.status == .paused })
        c.resumeAll()
        XCTAssertTrue(mine.allSatisfy { $0.isRunning && !$0.record.inQueue }, "these were not in a queue")
        c.pause(mine)
        // More than that of a queue are wanted before the others.
        let list = add(c, server, 8)
        c.enqueue(list); c.startQueue()
        XCTAssertEqual(list.map(\.isRunning), [true, true] + Array(repeating: false, count: 6))
        c.resume(list.suffix(3))
        XCTAssertEqual(c.waiting(in: Queue.main).map(\.id), (list.suffix(3) + list[2..<5]).map(\.id))
        XCTAssertEqual(c.active.count, 2)
        c.resume([list[2]])
        XCTAssertTrue(list[2].isRunning && !list[2].record.inQueue, "one alone jumps the queue")
        c.pause(list)
        XCTAssertTrue(c.active.isEmpty && list.allSatisfy { $0.status == .paused && $0.job == nil })
    }

    /// “Pause all” can be undone, whatever was running.
    func testPauseAllCanBeUndone() async throws {
        let server = try serving(3_000_000, speed: 20_000)
        var c = center { $0.queues[0].maxActive = 2; $0.queues.append(Queue(id: "night", name: "Night")) }
        c.enqueue(add(c, server), to: "night")
        let expired = add(c, server)[0]
        (expired.record.status, expired.record.error) = (.failed, .linkExpired(403))
        XCTAssertFalse(c.canResumeAll, "one is for later, and the other one needs a new link")
        let list = add(c, server, 4)
        c.download(list)
        XCTAssertEqual(c.active.count, 2)
        XCTAssertFalse(c.canResumeAll)
        c.pauseAll()
        XCTAssertTrue(c.active.isEmpty && list.allSatisfy { $0.status == .queued })
        XCTAssertTrue(c.canResumeAll)
        // Something else is paused after that. The queue isn't forgotten, nor after a restart.
        let other = add(c, server)[0]
        c.begin(other); c.pauseAll()
        c = await reopened(c)
        XCTAssertTrue(c.canResumeAll && c.active.isEmpty)
        c.resumeAll()
        XCTAssertEqual(c.active.count, 3)
        XCTAssertTrue(c.isRunning(queue: Queue.main) && !c.isRunning(queue: "night"))
        XCTAssertEqual(c[expired.id]?.status, .failed)
        // Whoever stops the queue doesn't want it back with the rest. The button has to hear of that.
        c.remove(c.downloads.filter { $0.id == other.id }, deleteFiles: false)
        c.pauseAll()
        var changed = false
        withObservationTracking { XCTAssertTrue(c.canResumeAll) } onChange: { changed = true }
        c.stopQueue()
        XCTAssertTrue(changed && !c.canResumeAll)
    }

    /// After “Pause all”, somebody only wants some of them for now.
    func testSomeOfWhatPauseAllHasStopped() async throws {
        let server = try serving(200_000, speed: 20_000), c = center { $0.queues[0].maxActive = 2; $0.queues[0].after = .shutDown }, list = add(c, server, 7), chosen = Array(list[2...4])
        func areDone(_ some: [Download]) -> Bool { some.allSatisfy { $0.status == .finished && $0.record.ready == nil } }
        var goodbyes = 0
        c.onAllDone = { _ in goodbyes += 1 }
        c.enqueue(list); c.startQueue(); c.pauseAll()
        c.resume(chosen)
        XCTAssertEqual(c.active.map(\.id), chosen.prefix(2).map(\.id))
        server.speed = 0
        try await wait("those three") { areDone(chosen) }
        try await moment()
        XCTAssertEqual(list.filter { $0.status == .queued }.count, 4, "nobody has asked for the others")
        XCTAssertEqual(goodbyes, 0)
        XCTAssertTrue(c.canResumeAll)
        c.resumeAll()
        try await wait("the others") { areDone(list) }
        try await wait("the goodbye") { goodbyes == 1 }
    }

    // MARK: Keeping files up to date

    /// Somebody pauses one of them for a moment, or doesn't want to wait for its turn. Later, its queue still looks for newer versions of it.
    func testWhatWasPausedIsKeptUpToDate() async throws {
        func list(_ text: UInt8, _ size: Int, _ day: Int) throws -> PageServer { try PageServer(["/list.txt": .init(type: "text/plain", body: Data(repeating: text, count: size), headers: ["Last-Modified": "Mon, 0\(day) Jan 2024 00:00:00 GMT"])]) }
        let old = try list(65, 5000, 1), newer = try list(66, 7000, 8), file = home.appendingPathComponent("support/downloads.json")
        var c = center { s in s.queues[0].keepsUpToDate = true; s.queues[0].after = .shutDown; s.queues.append(Queue(id: "night", name: "Night")); s.queues[1].keepsUpToDate = true }
        let ids = c.add((0..<7).map { .init(request: RequestSpec(url: old.base.appendingPathComponent("list.txt"), headers: ["X-Token": "\($0)"]), name: "\($0).txt") }).map(\.id)
        func some(_ n: Int...) -> [Download] { n.compactMap { c[ids[$0]] } }
        func areDone(_ of: [Download]) -> Bool { of.allSatisfy { $0.status == .finished && $0.record.ready == nil } }
        // The first two are in the main queue, and the next two in the other one. Paused, and then resumed after a restart, or started before their turn.
        c.enqueue(some(0, 1)); c.enqueue(some(2, 3), to: "night")
        c.pause(some(0, 2))
        c = await reopened(c)
        var goodbyes = 0, alone = 0
        c.onAllDone = { _ in goodbyes += 1 }
        c.onFinished = { if !$0.record.inQueue { alone += 1 } }
        c.resume(some(0, 2)); some(1, 3).forEach(c.startNow)
        XCTAssertTrue(some(0, 1, 2, 3).allSatisfy { $0.isRunning && !$0.record.inQueue } && c.runningQueues.isEmpty, "until they have arrived, they are on their own")
        try await wait("all four") { areDone(some(0, 1, 2, 3)) }
        XCTAssertEqual(alone, 4, "somebody has started them, and wants to hear of it")

        // An older version has left these behind: one that is done and one that is paused, both from the other queue, and one that may never have been in any.
        some(4, 5).forEach { $0.record.queue = "night" }
        some(4, 6).forEach(c.begin)
        try await wait("two more") { areDone(some(4, 6)) }
        try await moment()
        XCTAssertEqual(goodbyes, 0)
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        for i in records.indices where i > 3 { records[i]["inQueue"] = false; records[i]["comesBack"] = nil }
        try JSONSerialization.data(withJSONObject: records).write(to: file)
        c = center()
        c.resume(some(5))
        try await wait("the last one") { areDone(some(5)) }

        XCTAssertEqual(ids.map { c[$0]!.record.inQueue }, [true, true, true, true, true, true, false])
        XCTAssertEqual(some(0, 1, 2, 3, 5).map { $0.record.request.headers["X-Token"] }, ["0", "1", "2", "3", "5"], "still needed for the next look")
        for d in c.downloads { d.record.request.url = newer.base.appendingPathComponent("list.txt") }
        c.startQueue(); c.startQueue("night")
        try await wait("the newer version", 20) { some(0, 1, 2, 3, 4, 5).allSatisfy { areDone([$0]) && (try? Data(contentsOf: $0.record.file))?.count == 7000 } }
        XCTAssertEqual(try Data(contentsOf: some(6)[0].record.file).count, 5000)
    }

    // MARK: Waiting for better times

    /// The data limit is over by the time Downpour is opened again, and nothing goes on by itself there.
    func testNothingIsHeldBackByALimitThatIsOver() async throws {
        let server = try serving(100_000)
        for isOver in [true, false] {
            let c = center("\(isOver)") { $0.resumeAtLaunch = false; $0.quota.isOn = true; $0.quota.bytes = 1000 }
            let held = add(c, server)[0], file = home.appendingPathComponent("\(isOver)/data-use.json")
            (held.record.status, held.record.waitsForData) = (.paused, true)
            await withCheckedContinuation { done in c.shutDown { done.resume() } }
            try JSONEncoder().encode(DownloadCenter.DataUse(began: Date().addingTimeInterval(isOver ? -48 * 3600 : 0), used: 5000)).write(to: file)
            let again = center("\(isOver)") { _ in }, same = again[held.id]!
            XCTAssertEqual(again.dataLimitUntil == nil, isOver)
            XCTAssertEqual(same.record.waitsForData, !isOver, "it goes on once the limit is over")
            XCTAssertEqual(same.status, .paused)
            guard isOver else { continue }
            again.settings.quota.isOn = false
            var goodbye: WhenDone?
            again.onAllDone = { goodbye = $0 }
            let other = add(again, server)[0]
            again.setAfter(.shutDown, for: other); again.begin(other)
            other.record.waitsForData = true // as if the limit had stopped it in the very moment in which it was done
            try await wait("the goodbye") { goodbye == .shutDown }
            XCTAssertFalse(other.record.waitsForData)
        }
    }

    /// For a few minutes, nobody can be reached, although the Mac has a network. That is the fault of none of them.
    func testAQueueOutlastsACutLine() async throws {
        let server = try RawServer(size: 60_000)
        server.isAway = true
        let all = ["comes back", "stays away", "once only"].map { name in center(name) { $0.queues[0].retries = name == "once only" ? 0 : 1; $0.queues[0].after = .shutDown } }
        var goodbyes = [0, 0, 0]
        for (n, c) in all.enumerated() {
            c.retryDelay = 0.2
            c.onAllDone = { _ in goodbyes[n] += 1 }
            c.enqueue(c.add((0..<3).map { _ in .init(request: RequestSpec(url: server.url)) })); c.startQueue()
        }
        all[1].longestCut = 4
        try await wait("more tries than there are") { all[0].downloads.allSatisfy { $0.record.tries > 1 } || all[0].downloads.contains { $0.status == .failed } }
        XCTAssertFalse(all[0].downloads.contains { $0.status == .failed })
        XCTAssertTrue(all[0].isRunning(queue: Queue.main) && goodbyes[0] == 0)
        // Nobody waits for ever, and some don't want to wait at all.
        try await wait("the end of hope") { all[1...].allSatisfy { $0.downloads.allSatisfy { $0.status == .failed } } && goodbyes == [0, 1, 1] }
        XCTAssertEqual(all[2].downloads.map(\.record.tries), [0, 0, 0])
        server.isAway = false
        try await wait("all files") { all[0].downloads.allSatisfy { $0.status == .finished } && goodbyes[0] == 1 }
    }

    /// Two servers that don't exist are given up like before, even if nothing else is left to do.
    func testServersThatDoNotExistHoldNobodyUp() async throws {
        let server = try serving(50_000), c = center { $0.queues[0].retries = 1 }
        c.retryDelay = 0.2
        var done = false
        c.onQueueDone = { _ in done = true }
        // Nothing listens there.
        let gone = c.add(["a", "b"].map { .init(request: RequestSpec(url: URL(string: "http://127.0.0.1:9/\($0).zip")!)) }), good = add(c, server, 3)
        c.enqueue(good + gone); c.startQueue()
        try await wait("the end") { done }
        XCTAssertEqual((good + gone).map(\.status), [.finished, .finished, .finished, .failed, .failed])
        XCTAssertEqual(gone.map(\.record.tries), [1, 1])
    }
}

@testable import DownpourCore
import os
import XCTest

/// The file on the disk while it is being filled.
final class PartFileTests: XCTestCase {
    private func folder() throws -> URL {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("part-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: f) }
        return f
    }
    private func space(_ url: URL) throws -> Int64 { var s = stat(); XCTAssertEqual(stat(url.path, &s), 0); return Int64(s.st_blocks) * 512 }
    /// What this process has written to disks since it was started.
    private var written: Int64 {
        var r = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &r) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
        return Int64(r.ri_diskio_byteswritten)
    }

    /// macOS fills room that belongs to a file with zeros before it saves anything there. A download of 200 GB hung for minutes because of that.
    func testNothingIsWrittenButWhatArrives() throws {
        let folder = try folder(), url = folder.appendingPathComponent("a"), size: Int64 = 900_000_000
        try XCTSkipUnless(PartFile.hasGaps(folder), "this disk has to fill all gaps")
        let piece = Data(repeating: 7, count: 1 << 20), before = written, start = Date(), file = try PartFile(url: url, size: size, startOver: true)
        for i in 0..<16 { try file.write(piece, count: piece.count, at: Int64(i) * 50_000_000) }
        file.barrier()
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
        XCTAssertLessThan(written - before, 100_000_000)
        XCTAssertLessThan(try space(url), 60_000_000)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64, size)
        XCTAssertTrue(file.matches(piece, at: 750_000_000))
        XCTAssertTrue(file.matches(Data(count: 1000), at: 20_000_000), "what is missing reads as nothing")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["a"], "nobody sees what is kept")
    }

    /// Somebody can tidy up while it is being written. macOS knows where it is by then. Not every disk says so in the same way when it was deleted.
    func testItKnowsWhereItIs() throws {
        let disk = try? SmallDisk(), fm = FileManager.default, home = try disk?.url.appendingPathComponent("tidy") ?? folder(), films = home.appendingPathComponent("Films"), link = home.appendingPathComponent("Link")
        if disk != nil { try fm.createDirectory(at: home, withIntermediateDirectories: false) }
        defer { if let disk { try? fm.removeItem(at: home); disk.giveBack() } }
        func at(_ path: String) -> URL { home.appendingPathComponent(path) }
        for f in [films, at(".Trash")] { try fm.createDirectory(at: f, withIntermediateDirectories: false) }
        try fm.createSymbolicLink(at: link, withDestinationURL: films)
        var url = link.appendingPathComponent("a")
        let file = try PartFile(url: url, size: nil, startOver: true)
        XCTAssertEqual(file.place(after: url), .at(url), "nothing has happened, whatever macOS calls that folder")

        /// Goes after it, and says whether that is the right place.
        func hasGone(to path: String) -> Bool {
            guard case .at(let now) = file.place(after: url) else { return false }
            defer { url = now }
            return now != url && now.resolvingSymlinksInPath() == at(path).resolvingSymlinksInPath()
        }
        try fm.moveItem(at: films, to: at("Movies"))
        XCTAssertTrue(hasGone(to: "Movies/a"), url.path)
        try fm.moveItem(at: at("Movies/a"), to: at("b")); try Data("another one".utf8).write(to: at("Movies/a"))
        XCTAssertTrue(hasGone(to: "b"), url.path)
        try fm.moveItem(at: at("b"), to: at(".Trash/b"))
        XCTAssertEqual(file.place(after: url), .inTrash)
        try fm.moveItem(at: at(".Trash/b"), to: at("b"))
        XCTAssertEqual(file.place(after: url), .at(url))

        try fm.removeItem(at: at("b"))
        XCTAssertEqual(file.place(after: url), .deleted)
        // Whoever begins again deletes the old one as well, and that says nothing about the new one.
        let new = try PartFile(url: url, size: nil, startOver: true)
        XCTAssertEqual(new.place(after: url), .at(url))
    }

    /// The disks that people plug in. A file gets its length there from what is in it, or macOS would fill all of it first.
    @MainActor func testADiskThatLeavesNoGaps() async throws {
        let disk = try SmallDisk(); defer { disk.giveBack() }
        try XCTSkipIf(PartFile.hasGaps(disk.url), "this one can")
        let server = try MiniServer(size: 30_000_000), url = disk.url.appendingPathComponent("film.part"), state = disk.url.appendingPathComponent("film.state"), end = expectation(description: "end")
        defer { for f in [url, state] { try? FileManager.default.removeItem(at: f) } }
        var options = EngineOptions(); options.minSplit = 100_000; options.mostFilled = 0
        server.speed = 3_000_000
        let job = SegmentedDownload(spec: RequestSpec(url: server.url), part: url, state: state, options: options)
        nonisolated(unsafe) var isOver = false
        job.onEvent = { if case .ready = $0 { return }; isOver = true; end.fulfill() }
        job.start()
        // Whatever is in front of the farthest byte is filled first. So nobody may be far ahead of the others.
        var ahead: Int64 = 0
        while !isOver {
            let s = job.snapshot(), farthest = s.spans.last { $0.filled > $0.start }.map { Int64($0.filled * 30_000_000) } ?? 0
            ahead = max(ahead, farthest - s.received)
            try await Task.sleep(for: .milliseconds(20))
        }
        await fulfillment(of: [end], timeout: 1)
        XCTAssertEqual(try Data(contentsOf: url), server.body); XCTAssertLessThan(ahead, 10_000_000)
    }

    /// Where every request counts, everybody takes as much as possible. But not half of the file, because macOS would fill the first half with zeros for that.
    @MainActor func testWithoutGapsWhereRequestsCount() async throws {
        let disk = try SmallDisk(); defer { disk.giveBack() }
        try XCTSkipIf(PartFile.hasGaps(disk.url), "this one can")
        let server = try RawServer(size: 20_000_000), url = disk.url.appendingPathComponent("film.part"), state = disk.url.appendingPathComponent("film.state"), end = expectation(description: "end")
        defer { for f in [url, state] { try? FileManager.default.removeItem(at: f) } }
        nonisolated(unsafe) var n = 0, isOver = false
        server.speed = 1_500_000
        server.answer = { r in n += 1; return n == 4 ? [.say(Data("HTTP/1.1 429 Too Many Requests\r\nContent-Length: 0\r\n\r\n".utf8))] : [.say(r.part)] }
        var options = EngineOptions(); options.minSplit = 100_000; options.mostFilled = 0
        let job = SegmentedDownload(spec: RequestSpec(url: server.url), part: url, state: state, options: options)
        job.onEvent = { if case .ready = $0 { return }; isOver = true; end.fulfill() }
        job.start()
        var ahead: Int64 = 0
        while !isOver {
            let s = job.snapshot(), farthest = s.spans.last { $0.filled > $0.start }.map { Int64($0.filled * 20_000_000) } ?? 0
            ahead = max(ahead, farthest - s.received)
            try await Task.sleep(for: .milliseconds(20))
        }
        await fulfillment(of: [end], timeout: 1)
        XCTAssertEqual(try Data(contentsOf: url), server.body); XCTAssertLessThan(ahead, 8_000_000, "somebody was far ahead of the others"); XCTAssertLessThan(server.requests.count, 30)
    }

    /// Nor do they spread over the file when somebody goes on after a pause.
    @MainActor func testGoingOnWithoutGaps() async throws {
        let disk = try SmallDisk(); defer { disk.giveBack() }
        try XCTSkipIf(PartFile.hasGaps(disk.url), "this one can")
        let server = try MiniServer(size: 30_000_000), url = disk.url.appendingPathComponent("film.part"), state = disk.url.appendingPathComponent("film.state")
        defer { for f in [url, state] { try? FileManager.default.removeItem(at: f) } }
        var options = EngineOptions(); options.minSplit = 100_000; options.mostFilled = 0; options.connections = 4
        server.speed = 3_000_000
        for (stop, most) in [(5_000_000, 12_000_000), (11_000_000, 19_000_000)] as [(Int64, Int64)] {
            let job = SegmentedDownload(spec: RequestSpec(url: server.url), part: url, state: state, options: options)
            job.start()
            while job.snapshot().received < stop { try await Task.sleep(for: .milliseconds(20)) }
            await withCheckedContinuation { c in job.stop { c.resume() } }
            let noted = try JSONDecoder().decode(SegmentedDownload.SavedState.self, from: Data(contentsOf: state)).map
            XCTAssertLessThan(try XCTUnwrap(noted.segments.last { $0.written > $0.start }).written, most, "somebody was far ahead of the others")
        }
        server.speed = 0
        let file = try await SegmentedDownload(spec: RequestSpec(url: server.url), part: url, state: state, options: options).run()
        XCTAssertEqual(try Data(contentsOf: file), server.body)
    }

    /// A disk that was unplugged hasn't got everything that was noted down. What it lacks comes again, and only that.
    @MainActor func testWhatADiskHasLost() async throws {
        let server = try MiniServer(size: 8_000_000), folder = try folder(), url = folder.appendingPathComponent("a.part"), state = folder.appendingPathComponent("a.state"), n = server.body.count
        for (what, there) in [("a gap", [0..<2 << 20, 3 << 20..<6_000_000]), ("a file that is too short", [0..<5_000_000])] {
            try? FileManager.default.removeItem(at: url)
            let isShort = there.count == 1, file = try PartFile(url: url, size: nil, startOver: true)
            if !isShort { try XCTSkipUnless(PartFile.hasGaps(folder), "this disk has no gaps"); file.truncate(to: Int64(n)) }
            for r in there { try file.write(server.body.subdata(in: r), count: r.count, at: Int64(r.lowerBound)) }
            try Data(#"{"map": {"total": \#(n), "segments": [[0, 4000000, 4000000], [4000000, \#(n), 6000000]]}, "etag": "\"1\"", "finalURL": "\#(server.url)"}"#.utf8).write(to: state)
            var before = stat(), after = stat()
            stat(url.path, &before)
            _ = try await SegmentedDownload(spec: RequestSpec(url: server.url), part: url, state: state).run()
            stat(url.path, &after)
            XCTAssertTrue(try Data(contentsOf: url) == server.body, "\(what) is in the file")
            XCTAssertEqual(before.st_ino, after.st_ino, "\(what): it has begun again")
        }
    }

    /// A film can come in a single piece, which is written all at once. macOS takes no more than 2 GB at a time. This goes to places that take everything and
    /// give nothing but zeros, so that no disk has to.
    func testMoreThanFitsIntoOneWrite() throws {
        let size = Int(Int32.max) + 5000, zeros = try folder().appendingPathComponent("zeros"), fd = open(zeros.path, O_RDWR | O_CREAT, 0o644)
        ftruncate(fd, off_t(size)); close(fd)
        let film = try Data(contentsOf: zeros, options: .alwaysMapped), nowhere = try PartFile(url: URL(fileURLWithPath: "/dev/zero"), size: nil, startOver: false)
        XCTAssertEqual(film.count, size)
        XCTAssertNoThrow(try nowhere.write(film, skip: 10, count: size - 10, at: 10))
        XCTAssertTrue(nowhere.matches(film, at: 0), "the same, but it has more than can be read at once")
        XCTAssertFalse(nowhere.matches(film.prefix(5 << 20) + Data([1]), at: 0))
    }

    /// Somebody who waits for the disk wants to know that.
    func testADiskThatCannotKeepUp() throws {
        let file = try PartFile(url: folder().appendingPathComponent("a"), size: 1000, startOver: true), done = expectation(description: "both")
        done.expectedFulfillmentCount = 2
        for seconds in [2.2, 3.4] { Thread { file.waits { Thread.sleep(forTimeInterval: seconds) }; done.fulfill() }.start() }
        usleep(500_000); XCTAssertFalse(file.isBusy, "everybody waits for a moment")
        usleep(1_400_000); XCTAssertTrue(file.isBusy)
        usleep(700_000); XCTAssertFalse(file.isBusy, "one of them has got on")
        wait(for: [done], timeout: 5)
        XCTAssertFalse(file.isBusy)
    }

    func testRoomIsKeptAndGivenBack() throws {
        let folder = try folder()
        try XCTSkipUnless(PartFile.hasGaps(folder), "this disk can't do that")
        let r = try XCTUnwrap(Reservation(of: 640_000_000, in: folder))
        XCTAssertEqual(Double(r.size), 640e6, accuracy: 100)
        r.shrink(to: 639_999_999); XCTAssertEqual(Double(r.size), 620e6, accuracy: 100)
        r.shrink(to: 300_000_000); XCTAssertLessThanOrEqual(r.size, 300_000_000); XCTAssertGreaterThan(r.size, 275_000_000)
        XCTAssertTrue(r.letGo())
        r.shrink(to: -5); XCTAssertEqual(r.size, 0); XCTAssertFalse(r.letGo())
        XCTAssertNil(Reservation(of: 1 << 52, in: folder), "nobody has that much")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    /// A disk that takes no more room on this Mac than what is written to it.
    private func largeDisk(_ size: String = "3g") throws -> URL {
        let folder = try folder(), disk = folder.appendingPathComponent("disk"), image = folder.appendingPathComponent("image.sparseimage")
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        func tool(_ words: String...) { let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); p.arguments = words; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; try? p.run(); p.waitUntilExit() }
        tool("create", "-quiet", "-size", size, "-type", "SPARSE", "-fs", "APFS", "-volname", "Downpour tests", image.path)
        tool("attach", "-quiet", image.path, "-nobrowse", "-mountpoint", disk.path)
        addTeardownBlock { tool("detach", "-quiet", "-force", disk.path) }
        var a = stat(), b = stat()
        try XCTSkipUnless(stat(folder.path, &a) == 0 && stat(disk.path, &b) == 0 && a.st_dev != b.st_dev && PartFile.hasGaps(disk), "no such disk here")
        return disk
    }
    private func room(_ disk: URL) -> Int64 { var s = statfs(); return statfs(disk.path, &s) == 0 ? Int64(s.f_bavail) * Int64(s.f_bsize) : 0 }

    /// Not every file is ever noted down: one that can't go on later, or a video that is being joined. Twice its size could fill the disk.
    func testRoomIsGivenBackWhileTheFileGrows() throws {
        let disk = try largeDisk(), before = room(disk), file = try PartFile(url: disk.appendingPathComponent("a"), size: 500_000_000, startOver: true), piece = Data(repeating: 7, count: 1 << 20)
        XCTAssertGreaterThan(before - room(disk), 499_000_000, "nothing is kept")
        for i in 0..<120 { try file.write(piece, count: piece.count, at: Int64(i) << 20) }
        // macOS takes a moment.
        let end = Date().addingTimeInterval(5)
        while before - room(disk) > 610_000_000, Date() < end { usleep(20_000) }
        XCTAssertLessThan(before - room(disk), 610_000_000)
        withExtendedLifetime(file) {}
    }

    /// Whoever looks at how full the disk is sees the whole file from the beginning, and then nothing changes any more. It once went up by 4 GB and
    /// down again, for hours, and somebody asked what was filling their Mac.
    func testTheDiskStandsStillWhileTheFileGrows() throws {
        let disk = try largeDisk("20g"), size: Int64 = 8_000_000_000, all = size + Reservation.spare
        // All the way through, without writing anything.
        let r = try XCTUnwrap(Reservation(of: all, in: disk))
        for arrived in stride(from: Int64(0), through: size, by: 16 << 20) {
            r.shrink(to: all - arrived)
            XCTAssertLessThanOrEqual(r.size + arrived, all, "more than it needs, after \(arrived)")
            XCTAssertGreaterThan(r.size + arrived, all - 2 * Reservation.step - 1000, "too much has come back, after \(arrived)")
        }
        r.shrink(to: 0); XCTAssertEqual(r.size, 0)
        // And with a file, as far as that goes without wearing out anybody's disk. It goes past the end of the first part, which has 250 MB.
        usleep(500_000)
        let before = room(disk), file = try PartFile(url: disk.appendingPathComponent("a"), size: size, startOver: true), piece = Data(repeating: 7, count: 1 << 20)
        var taken: [Int64] = []
        for i in 0..<288 {
            try file.write(piece, count: piece.count, at: Int64(i) << 20)
            if i % 16 == 15 { file.barrier(); usleep(100_000); taken.append(before - room(disk)) } // macOS takes a moment
        }
        XCTAssertLessThan(try XCTUnwrap(taken.max()), all + 40_000_000, "\(taken)")
        XCTAssertGreaterThan(try XCTUnwrap(taken.min()), all - 2 * Reservation.step - 40_000_000, "\(taken)")
    }

    /// There is no room for changing a part into smaller ones. Then all of it comes back, and nothing is kept that nobody needs.
    func testLargePartsOnADiskThatIsAlmostFull() throws {
        let disk = try largeDisk("8g"), r = try XCTUnwrap(Reservation(of: 6_400_000_000, in: disk))
        r.shrink(to: 6_390_000_000)
        XCTAssertEqual(Double(r.size), 6_200e6, accuracy: 100)
    }

    /// The room is kept for this very moment: something else has filled the disk.
    func testKeptRoomIsThereOnAFullDisk() throws {
        let disk = try largeDisk(), file = try PartFile(url: disk.appendingPathComponent("a"), size: 500_000_000, startOver: true), other = open(disk.path + "/other", O_RDWR | O_CREAT, 0o644), piece = Data(repeating: 7, count: 1 << 20)
        defer { close(other) }
        var step: Int64 = 512 << 20
        while step > 4096 { if !Reservation.keep(step, for: other) { step /= 2 } }
        XCTAssertLessThan(room(disk), 60_000_000)
        // As several connections do it.
        let failure = OSAllocatedUnfairLock<Error?>(initialState: nil)
        DispatchQueue.concurrentPerform(iterations: 4) { n in
            for i in 0..<35 { do { try file.write(piece, count: piece.count, at: Int64(n) * 120_000_000 + Int64(i) << 20) } catch { failure.withLock { $0 = error } } }
        }
        XCTAssertNil(failure.withLock { $0 })
    }

    /// Ten links that were chosen at once get their answers at the same time. Then as many begin as there is room for, and not all of them.
    func testManyThatBeginTogether() throws {
        let disk = try SmallDisk(); defer { disk.giveBack() }
        try disk.leave(40_000_000)
        let urls = (0..<10).map { disk.url.appendingPathComponent("many-\($0)") }, begun = OSAllocatedUnfairLock<(files: [PartFile], errors: [DownloadError?])>(uncheckedState: ([], []))
        defer { for f in urls { try? FileManager.default.removeItem(at: f) } }
        DispatchQueue.concurrentPerform(iterations: urls.count) { n in
            do { let f = try PartFile(url: urls[n], size: 15_000_000, startOver: true); begun.withLock { $0.files.append(f) } } catch { begun.withLock { $0.errors.append(error as? DownloadError) } }
        }
        let (files, errors) = begun.withLock { $0 }
        XCTAssertEqual(files.count, 2); XCTAssertEqual(errors, Array(repeating: .diskFull(needed: 15_000_000), count: 8))
    }

    /// macOS says that it could make room, and then takes a moment for that.
    func testADiskThatIsClearedWhileItIsFull() throws {
        let disk = try SmallDisk(), ask = PartFile.mostRoom; defer { PartFile.mostRoom = ask; disk.giveBack() }
        try disk.leave(15_000_000)
        let url = disk.url.appendingPathComponent("a"), piece = Data(repeating: 7, count: 1 << 20); defer { try? FileManager.default.removeItem(at: url) }
        func fill() throws -> Double { let file = try PartFile(url: url, size: nil, startOver: true), start = Date(); for i in 0..<36 { try file.write(piece, count: piece.count, at: Int64(i) << 20) }; return Date().timeIntervalSince(start) }
        PartFile.mostRoom = { _ in 0 }
        let start = Date()
        XCTAssertThrowsError(try fill()) { if case .diskFull = $0 as? DownloadError {} else { XCTFail("\($0)") } }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10, "there is nothing to wait for") // otherwise it would take 30
        PartFile.mostRoom = { _ in 1 << 30 }
        Thread { usleep(1_500_000); disk.makeRoom() }.start()
        XCTAssertGreaterThan(try fill(), 1)
        XCTAssertEqual(try Data(contentsOf: url), Data((0..<36).flatMap { _ in piece }))
    }

    /// The pieces of a video come side by side. Whoever waits for the disk holds up the others, and that is no reason to hang up on anybody.
    func testPiecesWaitUntilTheDiskIsCleared() async throws {
        nonisolated(unsafe) let disk = try SmallDisk(); let ask = PartFile.mostRoom, folder = disk.url.appendingPathComponent(UUID().uuidString); defer { PartFile.mostRoom = ask; try? FileManager.default.removeItem(at: folder); disk.giveBack() }
        let pieces = (0..<12).map { Data(repeating: UInt8(200 + $0), count: 1 << 20) }, server = try PageServer(Dictionary(uniqueKeysWithValues: pieces.enumerated().map { ("/\($0.offset).ts", .init(type: "video/mp2t", body: $0.element)) }))
        func begin(_ connections: Int) throws -> PieceDownload {
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return PieceDownload([.init(isVideo: true, request: RequestSpec(url: server.base), parts: pieces.indices.map { .init(url: server.base.appendingPathComponent("\($0).ts"), duration: 1) }, container: "ts", id: "x")], work: folder, connections: connections, proxy: nil, limiters: [])
        }
        // If macOS has nothing to clear away, it is over at once.
        do { try disk.leave(3_000_000) } catch { throw XCTSkip("this one is never that full") }
        PartFile.mostRoom = { _ in 0 }
        var start = Date()
        do { _ = try await begin(4).run {}; XCTFail("there is no room") } catch { if case .diskFull = error as? DownloadError {} else { XCTFail("\(error)") } }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        // Nobody who pauses has to wait either, not even while a piece that is there waits for its place in the film.
        PartFile.mostRoom = { _ in 1 << 30 }
        let one = try begin(1)
        try disk.leave(1_500_000)
        let paused = Task { try await one.run {} }
        for _ in 0..<200 where one.snapshot().received < 1 << 20 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .seconds(1))
        start = Date()
        paused.cancel()
        _ = await paused.result
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)

        let all = try begin(4)
        Thread { usleep(1_500_000); disk.makeRoom() }.start()
        let files = try await all.run {}
        XCTAssertEqual(try Data(contentsOf: files[0]), pieces.reduce(Data(), +))
    }

    func testNoRoom() throws {
        let folder = try folder(), url = URL(fileURLWithPath: folder.path)
        let free = Int64(try XCTUnwrap(url.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage))
        try XCTSkipIf(free < 5_000_000_000, "there is hardly any room here")
        let start = Date()
        XCTAssertThrowsError(try PartFile(url: folder.appendingPathComponent("large"), size: free * 2, startOver: true)) { XCTAssertEqual($0 as? DownloadError, .diskFull(needed: free * 2)) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "it has tried to fill the disk")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], "an empty file is left")
    }

    /// A stick with FAT32 can have many gigabytes of room, but no file of more than four. Nobody should have to wait for four of them to hear that.
    func testAFileThatIsTooLargeForTheDisk() throws {
        let folder = try folder(), disk = folder.appendingPathComponent("disk"), image = folder.appendingPathComponent("image.sparseimage")
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        func tool(_ words: String...) { let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); p.arguments = words; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; try? p.run(); p.waitUntilExit() }
        tool("create", "-quiet", "-size", "6g", "-type", "SPARSE", "-fs", "MS-DOS FAT32", "-volname", "DPTESTS", image.path)
        tool("attach", "-quiet", image.path, "-nobrowse", "-mountpoint", disk.path)
        addTeardownBlock { tool("detach", "-quiet", "-force", disk.path) }
        var a = stat(), b = stat()
        try XCTSkipUnless(stat(folder.path, &a) == 0 && stat(disk.path, &b) == 0 && a.st_dev != b.st_dev, "no such disk here")
        let url = disk.appendingPathComponent("film.part")
        XCTAssertThrowsError(try PartFile(url: url, size: 4_294_967_296, startOver: true)) { if case .cannotWrite = $0 as? DownloadError {} else { XCTFail("\($0)") } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNoThrow(try PartFile(url: url, size: 4_294_967_295, startOver: true))
    }

    /// Two that would each fit alone. This takes a small disk, because the user's own mustn't get full, not even for a moment.
    func testOthersNeedRoomAsWell() throws {
        let disk = try SmallDisk(); defer { disk.giveBack() }
        try disk.leave(40_000_000)
        let one = disk.url.appendingPathComponent("one"), two = disk.url.appendingPathComponent("two"), old = disk.url.appendingPathComponent("old"), piece = Data(repeating: 7, count: 1 << 20)
        defer { for f in [one, two, old] { try? FileManager.default.removeItem(at: f) } }
        // On other disks, a file has its whole size from the beginning.
        let hasGaps = PartFile.hasGaps(disk.url)
        if hasGaps { let f = try PartFile(url: old, size: 25_000_000, startOver: true); try f.write(piece, count: piece.count, at: 0) }
        do {
            let first = try PartFile(url: one, size: 25_000_000, startOver: true)
            XCTAssertThrowsError(try PartFile(url: two, size: 25_000_000, startOver: true)) { XCTAssertEqual($0 as? DownloadError, .diskFull(needed: 25_000_000)) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: two.path))
            // The window that says how much room there is goes by the same.
            let room = try XCTUnwrap(DownloadCenter.room(in: disk.url.appendingPathComponent("Compressed")))
            XCTAssertLessThan(room.now - room.taken, 25_000_000); XCTAssertEqual(room.taken > 20_000_000, hasGaps, "\(room)")
            // One that has been paused goes on where it was once there is room again. What it has isn't lost.
            if hasGaps { XCTAssertThrowsError(try PartFile(url: old, size: 25_000_000, startOver: false)) }
            withExtendedLifetime(first) {}
        }
        XCTAssertEqual(DownloadCenter.room(in: disk.url)?.taken, 0)
        try FileManager.default.removeItem(at: one)
        if hasGaps { XCTAssertTrue(try PartFile(url: old, size: 25_000_000, startOver: false).matches(piece, at: 0)) }
    }
}

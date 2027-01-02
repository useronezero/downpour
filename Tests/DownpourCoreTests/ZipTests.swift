import Network
import XCTest
@testable import DownpourCore

/// Serves one file slowly, and only over so many connections at a time. Everybody else is turned away.
private final class NarrowServer: @unchecked Sendable {
    private let listener: NWListener, queue = DispatchQueue(label: "narrow"), body: Data, most: Int
    private var served = Set<ObjectIdentifier>()
    /// Bytes per second for each.
    var speed = 50_000
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/all.zip")! }

    init(_ body: Data, most: Int) throws {
        self.body = body; self.most = most
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return c.cancel() }
            c.stateUpdateHandler = { [weak self, id = ObjectIdentifier(c)] in if case .cancelled = $0 { self?.served.remove(id) } }
            c.start(queue: queue); read(c, Data())
        }
        listener.start(queue: queue)
        ready.wait()
    }
    deinit { listener.cancel() }

    private func read(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data else { return c.cancel() }
            let all = soFar + data
            guard all.range(of: Data("\r\n\r\n".utf8)) != nil else { return self.read(c, all) }
            guard self.served.count < self.most else { return c.send(content: Data("HTTP/1.1 503 X\r\nContent-Length: 0\r\n\r\n".utf8), completion: .contentProcessed { _ in self.read(c, Data()) }) }
            let head = String(decoding: all, as: UTF8.self), range = head.range(of: #"bytes=\d+-\d*"#, options: .regularExpression).map { head[$0].dropFirst(6).split(separator: "-").compactMap { Int($0) } } ?? [0]
            let a = range[0], b = min(self.body.count - 1, range.count > 1 ? range[1] : .max)
            self.served.insert(ObjectIdentifier(c))
            c.send(content: Data("HTTP/1.1 206 X\r\nContent-Length: \(b - a + 1)\r\nContent-Range: bytes \(a)-\(b)/\(self.body.count)\r\nETag: \"1\"\r\n\r\n".utf8), completion: .contentProcessed { _ in self.send(c, a, b + 1) })
        }
    }

    private func send(_ c: NWConnection, _ from: Int, _ to: Int) {
        guard from < to else { served.remove(ObjectIdentifier(c)); return read(c, Data()) }
        let n = min(to - from, max(1024, speed / 50))
        c.send(content: body.subdata(in: from..<from + n), completion: .contentProcessed { [weak self] e in
            guard e == nil, let self else { return c.cancel() }
            queue.asyncAfter(deadline: .now() + 0.02) { self.send(c, from + n, to) }
        })
    }
}

final class ZipTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("zip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func run(_ tool: String, _ arguments: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool); p.arguments = arguments; p.currentDirectoryURL = folder
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, tool)
    }

    /// Something that compresses a little, and is different everywhere.
    private func content(_ size: Int, _ seed: UInt64) -> Data {
        var g = Generator(seed: seed)
        return Data((0..<size / 8 + 1).flatMap { _ in Array(String(g.next() % 100_000_000).utf8.prefix(8)) }.prefix(size))
    }

    private func archive() throws -> [String: Data] {
        let files = ["readme.txt": Data("hello".utf8), "photos/a b.bin": content(300_000, 1), "photos/größe.bin": content(9_000_000, 2), "photos/deep/er/c.bin": content(70_000, 3), "empty": Data()]
        for (path, data) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        try run("/usr/bin/zip", ["-q", "-r", "all.zip", "readme.txt", "photos", "empty"])
        try run("/usr/bin/zip", ["-q", "-0", "all.zip", "photos/a b.bin"]) // stored, not packed
        return files
    }

    func testListsWhatIsInside() async throws {
        let files = try archive()
        let index = try await ZipIndex.read(folder.appendingPathComponent("all.zip"))
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: index.entries.map { ($0.path.precomposedStringWithCanonicalMapping, $0.size) }), files.mapValues { Int64($0.count) })
        XCTAssertTrue(index.entries.allSatisfy(\.canBePicked))

        // With a comment, and with a program in front as in a self-extracting archive.
        let zip = folder.appendingPathComponent("all.zip"), front = folder.appendingPathComponent("setup.bin")
        try (Data(repeating: 9, count: 12_345) + Data(contentsOf: zip)).write(to: front)
        let shifted = try await ZipIndex.read(front)
        XCTAssertEqual(shifted.entries.map(\.size), index.entries.map(\.size))
        XCTAssertEqual(shifted.entries.map(\.offset), index.entries.map { $0.offset + 12_345 })
    }

    /// A ZIP file says 2026 everywhere. But on a Mac in Thailand, that is a year in the days of Columbus.
    func testDatesOnAMacWithAnotherCalendar() async throws {
        let isThere = ProcessInfo.processInfo.environment["DOWNPOUR_IN_THAILAND"] != nil, day = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 5, day: 4, hour: 21, minute: 34, second: 56))!
        XCTAssertEqual(Calendar.current.identifier == .buddhist, isThere)
        let file = folder.appendingPathComponent("a.txt"), zip = folder.appendingPathComponent("a.zip")
        try Data("a".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: day], ofItemAtPath: file.path)
        try run("/usr/bin/zip", ["-q", "-X", "a.zip", "a.txt"])
        let index = try await ZipIndex.read(zip)
        var taken = Set<String>()
        let places = try Unzip.unpack(index.entries, from: zip, base: 0, into: folder.appendingPathComponent("out"), taken: &taken)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: places[0].path)[.modificationDate] as? Date, day)
        // The calendar belongs to the whole process, so this takes another one.
        guard !isThere else { return }
        let p = Process(), said = Pipe()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = ["-AppleLocale", "th_TH", "-XCTest", "DownpourCoreTests.ZipTests/testDatesOnAMacWithAnotherCalendar", Bundle(for: Self.self).bundlePath]
        p.environment = ProcessInfo.processInfo.environment.merging(["DOWNPOUR_IN_THAILAND": "yes"]) { $1 }
        p.standardOutput = said; p.standardError = said
        try p.run()
        let text = String(decoding: said.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, text.split(separator: "\n").filter { $0.contains("error:") }.joined(separator: "\n"))
    }

    /// Nobody else tells the server to wait for a moment, and a connection can break off at any time.
    func testABusyServerIsAskedAgain() async throws {
        let files = try archive(), zip = try Data(contentsOf: folder.appendingPathComponent("all.zip"))
        let site = try PageServer(["/all.zip": .init(type: "application/zip", body: zip), "/notes.zip": .init(type: "application/zip", body: Data(repeating: 7, count: 5000))], busyFor: 2)
        let index = try await ZipIndex.read(RequestSpec(url: site.base.appendingPathComponent("all.zip")))
        XCTAssertEqual(index.entries.count, files.count)
        // What isn't a ZIP won't be one a second later.
        do { _ = try await ZipIndex.read(RequestSpec(url: site.base.appendingPathComponent("notes.zip"))); XCTFail("read nonsense") } catch {}
        XCTAssertEqual(site.requests.filter { $0 == "/notes.zip" }.count, 2, "one for its size, and one for its end")
    }

    /// The download has all the connections that this server gives to anybody. Without one of them, nobody could look inside before everything is there.
    @MainActor
    func testLookingInsideWhereConnectionsAreCounted() async throws {
        let files = try archive(), zip = try Data(contentsOf: folder.appendingPathComponent("all.zip")), server = try NarrowServer(zip, most: 3), c = DownloadCenter(home: folder.appendingPathComponent("support"))
        c.settings.folder = folder.appendingPathComponent("Downloads").path
        let d = c.add(.init(request: RequestSpec(url: server.url)), provisional: true)
        func see(_ what: String, _ done: () -> Bool) async throws { let late = Date().addingTimeInterval(40); while !done() { guard Date() < late else { return XCTFail("timed out waiting for \(what)") }; try await Task.sleep(for: .milliseconds(20)) } }
        var all: Bool { d.live.connections.count { $0.status == .receiving } == 3 }
        c.begin(d)
        try await see("the limit") { d.live.allowed == 3 && all }
        let index = try await c.lookInside(d)
        XCTAssertEqual(index.entries.count, files.count)
        XCTAssertTrue(d.isRunning && d.received < zip.count, "was over before that")
        // After that, it is as before.
        try await see("all three") { all || d.status == .finished }
        server.speed = 100_000_000
        c.confirm(d, name: "all.zip", folder: URL(fileURLWithPath: c.settings.folder), later: false)
        try await end(of: d)
        XCTAssertEqual(try Data(contentsOf: d.record.file), zip)
    }

    func testRefusesWhatIsNotAZip() async throws {
        let junk = folder.appendingPathComponent("junk")
        for data in [Data(), Data("PK".utf8), content(100_000, 4), Data([0x50, 0x4B, 5, 6] + Array(repeating: 0xFF, count: 18))] {
            try data.write(to: junk)
            do { _ = try await ZipIndex.read(junk); XCTFail("accepted \(data.count) bytes of nonsense") } catch {}
        }
        // Cut short, and with every byte of the index damaged in turn: never a crash.
        _ = try archive()
        let whole = try Data(contentsOf: folder.appendingPathComponent("all.zip"))
        for i in stride(from: whole.count - 700, to: whole.count, by: 7) {
            var bad = whole
            bad[i] ^= 0xFF
            try bad.write(to: junk)
            if let index = try? await ZipIndex.read(junk) { var taken = Set<String>(); _ = try? Unzip.unpack(index.entries, from: junk, base: 0, into: folder.appendingPathComponent("out-\(i)"), taken: &taken) }
        }
    }

    /// An archive whose index claims these numbers, using the fields meant for very large files.
    private func lying(offset: UInt64, size: UInt64, packed: UInt64) -> Data {
        func le<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: n.littleEndian) { Data($0) } }
        let name = Data("a.txt".utf8), extra = le(UInt16(1)) + le(UInt16(24)) + le(size) + le(packed) + le(offset)
        var entry = le(UInt32(0x0201_4B50)) + Data(count: 6) + le(UInt16(8)) + Data(count: 4) + le(UInt32(0)) + le(UInt32.max) + le(UInt32.max)
        entry += le(UInt16(name.count)) + le(UInt16(extra.count)) + Data(count: 10) + le(UInt32.max) + name + extra
        let front = Data(count: 100) // so that every position is shifted
        return front + entry + le(UInt32(0x0605_4B50)) + Data(count: 4) + le(UInt16(1)) + le(UInt16(1)) + le(UInt32(entry.count)) + le(UInt32(0)) + le(UInt16(0))
    }

    func testLyingArchives() async throws {
        let file = folder.appendingPathComponent("lies.zip")
        let odd: [UInt64] = [0, 1, 99, 1 << 40, 1 << 62, UInt64(Int64.max), UInt64(Int64.max) - 50, 1 << 63, .max]
        for a in odd { for b in odd {
            try lying(offset: a, size: b, packed: a).write(to: file)
            if let index = try? await ZipIndex.read(file) { XCTAssertTrue(index.entries.allSatisfy { $0.size <= 1 << 50 && $0.packedSize < 1000 && $0.offset < 1000 }) }
            try lying(offset: b, size: 5, packed: b).write(to: file)
            _ = try? await ZipIndex.read(file)
        } }
    }

    func testNamesThatMeetOnAMac() throws {
        let entries = ["a/Read.txt", "a/READ.txt", "a/.hidden", "a/hidden"].enumerated().map { n, path in ZipIndex.Entry(path: path, size: 1, packedSize: 1, offset: Int64(n * 100), end: Int64(n * 100 + 100), method: 0, crc: 0, isEncrypted: false) }
        var stretch = Data(count: 400)
        var sums: [ZipIndex.Entry] = []
        for (n, e) in entries.enumerated() {
            stretch.replaceSubrange(n * 100..<n * 100 + 4, with: [0x50, 0x4B, 3, 4])
            stretch[n * 100 + 30] = UInt8(65 + n)
            var crc = CRC32(), e = e
            crc.add(Data([UInt8(65 + n)]))
            e.crc = crc.value
            sums.append(e)
        }
        let file = folder.appendingPathComponent("stretch"), out = folder.appendingPathComponent("meet")
        try stretch.write(to: file)
        var taken = Set<String>()
        let places = try Unzip.unpack(sums, from: file, base: 0, into: out, taken: &taken)
        XCTAssertEqual(places.map(\.lastPathComponent), ["Read.txt", "READ (1).txt", ".hidden", "hidden"])
        XCTAssertEqual(try places.map { try String(contentsOf: $0, encoding: .utf8) }, ["A", "B", "C", "D"])
    }

    func testUnpackingIsChecked() async throws {
        let files = try archive()
        let zip = folder.appendingPathComponent("all.zip"), out = folder.appendingPathComponent("out")
        let index = try await ZipIndex.read(zip)
        var taken = Set<String>()
        try Unzip.unpack(index.entries, from: zip, base: 0, into: out, taken: &taken)
        for e in index.entries { XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(e.path)), files[e.path.precomposedStringWithCanonicalMapping]) }

        var damaged = try Data(contentsOf: zip)
        let big = try XCTUnwrap(index.entries.max { $0.size < $1.size })
        damaged[Int(big.offset) + 5000] ^= 1
        let bad = folder.appendingPathComponent("bad.zip")
        try damaged.write(to: bad)
        XCTAssertThrowsError(try Unzip.unpack([big], from: bad, base: 0, into: out, taken: &taken))
    }

    /// Something on the way can change a byte. Whoever tries again then wants it anew, and not the same damage once more.
    func testWhatArrivedDamagedIsFetchedAgain() async throws {
        let names = ["a.bin", "b.bin", "c.bin"], contents = names.indices.map { content(3_000_000, UInt64($0)) }
        for (name, data) in Swift.zip(names, contents) { try data.write(to: folder.appendingPathComponent(name)) }
        try run("/usr/bin/zip", ["-q", "-0", "all.zip"] + names)
        let site = try PageServer(["/all.zip": .init(type: "application/zip", body: try Data(contentsOf: folder.appendingPathComponent("all.zip")))]), spec = RequestSpec(url: site.base.appendingPathComponent("all.zip"))
        let entries = try await ZipIndex.read(spec).entries.sorted { $0.offset < $1.offset }, work = folder.appendingPathComponent("work")
        /// - Returns: how many requests it took.
        func fetch() async throws -> Int {
            let before = site.requests.count, place = try await StreamDownload(spec: spec, source: .zip(entries: entries), work: work).run()
            for (name, data) in Swift.zip(names, contents) { XCTAssertEqual(try Data(contentsOf: place.appendingPathComponent(name)), data, name) }
            return site.requests.count - before
        }
        let all = try await fetch()
        for bad in [1, 0, 2] {
            let stretch = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil).first { $0.pathExtension == "zip" })
            var damaged = try Data(contentsOf: stretch)
            damaged[Int(entries[bad].offset - entries[0].offset) + 50_000] ^= 1
            try damaged.write(to: stretch)
            do { _ = try await fetch(); XCTFail("took what was damaged") } catch { XCTAssertEqual(error as? DownloadError, .unsupported("“\(names[bad])” arrived damaged. Try again to fetch it once more. If that doesn’t help, the ZIP file itself is damaged.")) }
            // Whatever came before it was good, and nobody has to wait for that again.
            let again = try await fetch()
            XCTAssertTrue(bad == 0 ? again >= all : (1..<all).contains(again), "\(names[bad]): \(again) of \(all) requests")
        }
    }

    func testFilesCannotEscapeTheirFolder() {
        let base = URL(fileURLWithPath: "/tmp/base")
        for (path, expected) in [("../../etc/passwd", "etc/passwd"), ("/etc/passwd", "etc/passwd"), ("a/../../b", "a/b"), ("./x/./y", "x/y"), ("a\u{202E}b", "ab")] {
            XCTAssertEqual(Unzip.safePath(path, below: base).path, "/tmp/base/" + expected, path)
        }
    }

    /// With a link to another folder, and a file that is to be put “into” it, an archive could write anywhere.
    func testLinksCannotLeadOutOfTheirFolder() throws {
        let out = folder.appendingPathComponent("out"), fm = FileManager.default
        func link(_ path: String, _ goal: String) -> ZipIndex.Entry { .init(path: path, size: Int64(goal.utf8.count), packedSize: 0, offset: 0, end: 0, method: 0, crc: 0, isEncrypted: false, mode: S_IFLNK | 0o777) }
        let good = ["a/b/beside": "c", "a/b/up": "../../x/y", "a/b/top": "../..", "here": "./a//b/", "dots": "...", "a/itself": "."], odd = String(repeating: "x/", count: 600)
        let bad = ["a/b/far": "../../../x", "up": "..", "whole": "/etc/hosts", "a/back": "b/../../x", "a/through": "b/top/..", "a/cut": "..\0/x", "a/b/joined": "\u{600}/..", "a/nothing": "", "a/long": odd]
        let entries = (good.merging(bad) { a, _ in a }).sorted { $0.key < $1.key }, files = entries.map { Unzip.safePath($0.key, below: out) }
        for (file, entry) in Swift.zip(files, entries) { try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true); try Data(entry.value.utf8).write(to: file) }
        let left = Unzip.makeLinks(entries.map { link($0.key, $0.value) }, at: files, below: out)
        XCTAssertEqual(Set(left.map(\.path)), Set(bad.keys))
        for (path, goal) in good { XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: out.appendingPathComponent(path).path), goal) }
        for path in bad.keys { XCTAssertThrowsError(try fm.attributesOfItem(atPath: out.appendingPathComponent(path).path), path) }

        // While files are being unpacked, nothing is a link yet, whichever comes first.
        let secret = folder.appendingPathComponent("secret"), goal = Data(secret.path.utf8)
        try fm.createDirectory(at: secret, withIntermediateDirectories: true)
        for paths in [["x", "x/evil"], ["x/evil", "x"]] {
            var stretch = Data(), all: [ZipIndex.Entry] = [], taken = Set<String>(), crc = CRC32()
            crc.add(goal)
            for path in paths {
                all.append(.init(path: path, size: Int64(goal.count), packedSize: Int64(goal.count), offset: Int64(stretch.count), end: 0, method: 0, crc: crc.value, isEncrypted: false, mode: path == "x" ? S_IFLNK | 0o777 : nil))
                stretch += Data([0x50, 0x4B, 3, 4]) + Data(count: 26) + goal
            }
            let file = folder.appendingPathComponent("stretch"), place = folder.appendingPathComponent("trap-\(paths[0].count)")
            try stretch.write(to: file)
            if let places = try? Unzip.unpack(all, from: file, base: 0, into: place, taken: &taken) { XCTAssertEqual(Unzip.makeLinks(all, at: places, below: place).map(\.path), ["x"]) }
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: secret.path), [])
        }
    }

    @MainActor
    func testPickingFilesOutOfAnArchiveOnAServer() async throws {
        let files = try archive()
        let zip = try Data(contentsOf: folder.appendingPathComponent("all.zip"))
        let site = try PageServer(["/all.zip": .init(type: "application/zip", body: zip)])
        let spec = RequestSpec(url: site.base.appendingPathComponent("all.zip"))
        let index = try await ZipIndex.read(spec)
        XCTAssertEqual(index.entries.count, files.count)

        let c = DownloadCenter(home: folder.appendingPathComponent("support"))
        c.settings.folder = folder.appendingPathComponent("Downloads").path
        c.settings.sortByCategory = false
        func fetch(_ names: Set<String>, as name: String) async throws -> URL {
            let picked = index.entries.filter { names.contains($0.path.precomposedStringWithCanonicalMapping) }
            let d = c.add(.init(request: spec, name: name, source: .zip(entries: picked)))
            c.begin(d)
            for _ in 0..<500 where d.status == .running || d.status == .finished && !FileManager.default.fileExists(atPath: d.record.file.path) { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(d.record.error)
            return d.record.file
        }
        let one = try await fetch(["photos/größe.bin"], as: "größe.bin")
        XCTAssertEqual(try Data(contentsOf: one), files["photos/größe.bin"])
        let some = try await fetch(["readme.txt", "photos/deep/er/c.bin", "empty"], as: "all")
        for n in ["readme.txt", "photos/deep/er/c.bin", "empty"] { XCTAssertEqual(try Data(contentsOf: some.appendingPathComponent(n)), files[n]) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: some.appendingPathComponent("photos/größe.bin").path))
        // Marked as downloaded, so macOS checks a program that came out of an archive too.
        XCTAssertNotNil(try some.appendingPathComponent("readme.txt").resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties)
    }

    /// Serves an archive, picks some of it as the window does, and waits for the end.
    @MainActor
    private func pick(from site: PageServer, with c: DownloadCenter, as name: String? = nil, _ isWanted: (ZipIndex.Entry) -> Bool) async throws -> Download {
        c.settings.folder = folder.appendingPathComponent("Downloads").path
        c.settings.sortByCategory = false
        let spec = RequestSpec(url: site.base.appendingPathComponent("all.zip")), index = try await ZipIndex.read(spec), d = c.add(.init(request: spec), provisional: true)
        c.begin(d)
        c.confirm(d, picking: index.entries.filter(isWanted), name: name, folder: URL(fileURLWithPath: c.settings.folder), later: false)
        try await end(of: d)
        return d
    }
    @MainActor
    private func end(of d: Download) async throws {
        let late = Date().addingTimeInterval(40)
        while d.status != .failed, d.status != .finished || d.record.ready != nil { guard Date() < late else { return XCTFail("timed out, \(d.status)") }; try await Task.sleep(for: .milliseconds(20)) }
    }

    /// What a Mac knows about a file besides its contents goes into a second one next to it, “._name”. In an app, that is one file too many, and macOS calls it damaged.
    func testWhatAMacKnowsAboutAFileStaysWithIt() async throws {
        let app = folder.appendingPathComponent("Tool.app/Contents"), fm = FileManager.default, note = "com.example.note"
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        for name in ["Info.plist", "notes"] { try name.write(to: app.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        for file in [app, app.appendingPathComponent("Info.plist")] { XCTAssertEqual(setxattr(file.path, note, "hello", 5, 0, 0), 0) }
        try run("/bin/chmod", ["+a", "everyone allow write", app.appendingPathComponent("Info.plist").path])
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", "Tool.app", "all.zip"])
        let site = try PageServer(["/all.zip": .init(type: "application/zip", body: try Data(contentsOf: folder.appendingPathComponent("all.zip")))]), spec = RequestSpec(url: site.base.appendingPathComponent("all.zip"))
        let entries = try await ZipIndex.read(spec).entries
        XCTAssertTrue(Set(entries.map(\.path)).isSuperset(of: ["Tool.app/._Contents", "Tool.app/Contents/._Info.plist"]), "\(entries.map(\.path))")
        let place = try await StreamDownload(spec: spec, source: .zip(entries: entries), work: folder.appendingPathComponent("work")).run().appendingPathComponent("Tool.app")
        for twin in ["._Contents", "Contents/._Info.plist"] { XCTAssertFalse(fm.fileExists(atPath: place.appendingPathComponent(twin).path), twin) }
        for file in ["Contents", "Contents/Info.plist"] {
            var value = [CChar](repeating: 0, count: 6)
            XCTAssertEqual(getxattr(place.appendingPathComponent(file).path, note, &value, 5, 0, 0), 5, file)
            XCTAssertEqual(String(cString: value), "hello", file)
            XCTAssertNil(acl_get_link_np(place.appendingPathComponent(file).path, ACL_TYPE_EXTENDED), "what others may do comes along")
        }
        // Some only look like it: what belongs to nobody, and a file that is just called like that.
        let odd = ["._", "._.", "._..", "._nobody", "Contents/._notes"].map { place.appendingPathComponent($0) }
        for file in odd { try (file == odd.last ? Data("hello".utf8) : Data([0, 5, 0x16, 7])).write(to: file) }
        Unzip.joinTwins(odd)
        for file in odd { XCTAssertTrue(fm.fileExists(atPath: file.path), file.lastPathComponent) }
    }

    /// The window has a field for the name, and it is there as well while somebody picks files.
    @MainActor
    func testAPickHasTheNameThatWasTyped() async throws {
        _ = try archive()
        let site = try PageServer(["/all.zip": .init(type: "application/zip", body: try Data(contentsOf: folder.appendingPathComponent("all.zip")))]), c = DownloadCenter(home: folder.appendingPathComponent("support"))
        // The field begins with the name of the archive, and typing leaves its ending alone.
        for (count, typed, name) in [(2, "all.zip", "all"), (2, "Lisbon with Eva.zip", "Lisbon with Eva"), (2, "Lisbon 12.2025", "Lisbon 12.2025"), (2, "Lisbon/Porto.ZIP", "Lisbon-Porto"), (2, " .zip", "all"),
                                     (1, "all.zip", "readme.txt"), (1, "Lisbon with Eva.zip", "Lisbon with Eva.txt"), (1, "Lisbon 12.2025", "Lisbon 12.2025.txt"), (1, "Lisbon.md", "Lisbon.md"), (1, "", "readme.txt")] {
            let d = try await pick(from: site, with: c, as: typed) { $0.path == "readme.txt" || count == 2 && $0.path == "empty" }
            XCTAssertEqual(d.record.file.lastPathComponent, name, "\(count) as “\(typed)”")
            XCTAssertEqual(try String(contentsOf: count == 2 ? d.record.file.appendingPathComponent("readme.txt") : d.record.file, encoding: .utf8), "hello")
            try? FileManager.default.removeItem(at: d.record.file)
        }
    }

    /// An app that nobody can start, with small text files where its links were, isn't what was in the archive.
    @MainActor
    func testAnAppStaysAnApp() async throws {
        let app = folder.appendingPathComponent("Tool.app/Contents"), frame = app.appendingPathComponent("Frameworks/Rain.framework"), fm = FileManager.default
        for (file, text) in [app.appendingPathComponent("MacOS/Tool"): "#!/bin/sh\necho hello\n", frame.appendingPathComponent("Versions/A/Rain"): "rain", folder.appendingPathComponent("readme.txt"): "read me"] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        // More than anybody should get from an archive: the rights of its owner for whoever starts it, and that everybody may change it.
        try fm.setAttributes([.posixPermissions: 0o4777], ofItemAtPath: app.appendingPathComponent("MacOS/Tool").path)
        for (link, goal) in [frame.appendingPathComponent("Versions/Current"): "A", frame.appendingPathComponent("Rain"): "Versions/Current/Rain", app.appendingPathComponent("Hosts"): "/etc/hosts", app.appendingPathComponent("Up"): "../../../hosts"] {
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: goal)
        }
        try run("/usr/bin/zip", ["-q", "-r", "-y", "all.zip", "Tool.app", "readme.txt"])
        let site = try PageServer(["/all.zip": .init(type: "application/zip", body: try Data(contentsOf: folder.appendingPathComponent("all.zip")))]), c = DownloadCenter(home: folder.appendingPathComponent("support"))

        let d = try await pick(from: site, with: c) { $0.path != "readme.txt" }, place = d.record.file.appendingPathComponent("Tool.app"), inside = place.appendingPathComponent("Contents/Frameworks/Rain.framework")
        XCTAssertNil(d.record.error)
        func mode(_ file: URL) throws -> Int? { try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int }
        XCTAssertEqual(try mode(place.appendingPathComponent("Contents/MacOS/Tool")), 0o755)
        XCTAssertEqual(try mode(inside.appendingPathComponent("Versions/A/Rain")), 0o644)
        XCTAssertEqual(try? fm.destinationOfSymbolicLink(atPath: inside.appendingPathComponent("Versions/Current").path), "A")
        XCTAssertEqual(try? fm.destinationOfSymbolicLink(atPath: inside.appendingPathComponent("Rain").path), "Versions/Current/Rain")
        XCTAssertEqual(try? String(contentsOf: inside.appendingPathComponent("Rain"), encoding: .utf8), "rain")
        // What leads somewhere else on this Mac doesn't come along, and somebody has to say so.
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: place.appendingPathComponent("Contents").path).sorted(), ["Frameworks", "MacOS"])
        XCTAssertEqual(d.record.note, "2 links lead out of this ZIP, so they were left out.")
        // macOS looks for the mark of a download on the app itself, and that is a folder.
        for marked in [place, place.appendingPathComponent("Contents/MacOS/Tool")] { XCTAssertNotNil(try marked.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties, marked.lastPathComponent) }

        // By itself, a link leads to nothing.
        let alone = try await pick(from: site, with: c) { $0.name == "Rain" && $0.folder.hasSuffix(".framework") }
        XCTAssertEqual(alone.record.error, .unsupported("“Rain” is only a link to “Versions/Current/Rain”. Pick that one instead, or take the whole file."))
    }
}

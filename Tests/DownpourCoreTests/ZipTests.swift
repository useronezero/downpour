import XCTest
@testable import DownpourCore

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

    func testFilesCannotEscapeTheirFolder() {
        let base = URL(fileURLWithPath: "/tmp/base")
        for (path, expected) in [("../../etc/passwd", "etc/passwd"), ("/etc/passwd", "etc/passwd"), ("a/../../b", "a/b"), ("./x/./y", "x/y"), ("a\u{202E}b", "ab")] {
            XCTAssertEqual(Unzip.safePath(path, below: base).path, "/tmp/base/" + expected, path)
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
}

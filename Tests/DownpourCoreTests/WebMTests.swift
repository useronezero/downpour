import XCTest
@testable import DownpourCore

final class WebMTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("webm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    // MARK: - What has to work

    func testJoinsPictureAndSound() throws {
        let picture = Maker.picture(), sound = Maker.sound(), result = try joined(picture.file, sound.file)
        XCTAssertEqual(result.url.lastPathComponent, "output.webm")
        try check(result.film, picture, sound)
        XCTAssertEqual(result.film.seconds, 8, accuracy: 0.001)
        // It doesn't matter which file comes first, or whether both are in one.
        try check(joined(sound.file, picture.file).film, picture, sound, "the other way round")
        try check(joined(Maker.both(picture, sound)).film, picture, sound, "one file")
        try check(joined(sound.file).film, nil, sound, "only sound")
        try check(joined(picture.file).film, picture, nil, "only a picture")
        // One that has both, with better sound in the other file.
        let better = Maker.sound(seed: 9)
        try check(joined(Maker.both(picture, sound), better.file).film, picture, better, "sound of its own")
    }

    func testManyWaysToMakeAFile() throws {
        let shapes: [(String, (inout Maker) -> Void)] = [
            ("unknown lengths", { $0.isOpen = true }), ("groups", { $0.isGrouped = true }), ("padding and checksums", { $0.isPadded = true }), ("index at the front", { $0.indexFirst = true }),
            ("everything", { $0.isGrouped = true; $0.isPadded = true; $0.indexFirst = true }), ("a broadcast", { $0.isOpen = true; $0.isPadded = true; $0.isGrouped = true; $0.seconds = nil }),
            ("long numbers", { $0.width = 8; $0.number = 300 }), ("other track", { $0.number = 2 }), ("a cluster for each", { $0.perCluster = 1 }), ("one cluster", { $0.perCluster = .max }), ("microseconds", { $0.tick = 100_000 }),
        ]
        for (a, shape) in shapes { for (b, other) in shapes where a == b || a == shapes[0].0 || b == shapes[5].0 {
            var picture = Maker.picture(), sound = Maker.sound()
            shape(&picture); other(&sound)
            let film = try joined(picture.file, sound.file).film
            try check(film, picture, sound, "\(a) and \(b)")
            XCTAssertEqual(film.seconds, 8, accuracy: 0.041, "\(a) and \(b)")
        } }
    }

    func testDifferentClocks() throws {
        // A file with only sound can count single samples. Its times have to survive as they are, and so do those of the picture.
        for tick in [20_833, 1_000, 22_675, 333, 1] {
            var picture = Maker.picture(), sound = Maker.sound()
            sound.tick = Int64(tick); sound.isGrouped = true; picture.isGrouped = true
            let film = try joined(picture.file, sound.file).film
            XCTAssertEqual(film.tick, Int64(tick))
            try check(film, picture, sound, "\(tick)")
            // Lengths are counted in the same ticks.
            for (m, old) in zip(film.moments.filter { $0.track == 1 }, picture.moments) {
                let length = try Int64(XCTUnwrap(m.extras[0x9B]).number) * film.tick, reference = m.extras[0xFB].map { $0.signed * film.tick }
                XCTAssertEqual(Double(length), Double(old.length), accuracy: Double(tick) / 2)
                XCTAssertEqual(reference == nil, old.isKey)
                if let reference { XCTAssertEqual(Double(reference), -100e6, accuracy: Double(tick) / 2) }
            }
        }
    }

    func testStartsAndEnds() throws {
        func make(_ picture: Int64, _ sound: Int64, count: Int = 80) -> (Maker, Maker) {
            var p = Maker.picture(), s = Maker.sound(count: count * 5)
            for i in p.moments.indices { p.moments[i].time += picture * 1_000_000 }
            for i in s.moments.indices { s.moments[i].time += sound * 1_000_000 }
            p.seconds = nil; s.seconds = nil
            return (p, s)
        }
        for (late, early, count, seconds) in [(1500, 0, 80, 9.5), (0, 700, 80, 8.7), (0, 0, 200, 20.0), (0, 0, 20, 8.0), (7000, 0, 80, 15.0), (300, 200, 80, 8.1), (8000, 8500, 80, 8.5)] {
            let (picture, sound) = make(Int64(late), Int64(early), count: count), film = try joined(picture.file, sound.file).film
            // Nobody wants to look at nothing until the first of them begins.
            let first = min(late, early), (a, b) = make(Int64(late - first), Int64(early - first), count: count)
            try check(film, a, b, "\(late), \(early)")
            XCTAssertEqual(film.seconds, seconds, accuracy: 0.001)
        }
        // Counted from when the broadcast began. Both move by the same amount, so they stay in step.
        let day: Int64 = 86_400_000, (picture, sound) = make(3 * day + 400, 3 * day), film = try joined(picture.file, sound.file).film
        XCTAssertEqual(film.moments.first { $0.track == 2 }?.time, 0)
        XCTAssertEqual(film.moments.first { $0.track == 1 }?.time, 400_000_000)
        XCTAssertEqual(film.seconds, 8.4, accuracy: 0.001)
    }

    /// One bad piece is no reason to lose what comes after it, and certainly not to lose it without a word.
    func testDamagedPieces() throws {
        var picture = Maker.picture(count: 200)
        picture.isOpen = true; picture.seconds = nil; picture.perCluster = 10
        let whole = picture.file, starts = whole.ranges(of: Data([0x1F, 0x43, 0xB6, 0x75])).map(\.lowerBound) + [whole.count]
        func harmed(_ which: Set<Int>, _ harm: (Data) -> Data) -> Data { (0..<starts.count - 1).reduce(whole[..<starts[0]]) { d, n in let p = Data(whole[starts[n]..<starts[n + 1]]); return d + (which.contains(n) ? harm(p) : p) } }
        let noise: (Data) -> Data = { Data($0.map { $0 ^ 0x5A }) }
        for (name, harm, left) in [("cut short", { $0.prefix($0.count * 3 / 5) }, 193...199), ("the beginning twice", { $0.prefix(700) + $0 }, 199...200), ("so that nobody notices", { $0.prefix(900) + $0 }, 200...200), ("all of it twice", { $0 + $0 }, 200...200), ("noise", noise, 189...191)] as [(String, (Data) -> Data, ClosedRange<Int>)] {
            let film = try joined(harmed([7], harm), Maker.sound(count: 1000).file).film, got = film.moments.filter { $0.track == 1 }
            XCTAssertTrue(left.contains(got.count), "\(name): \(got.count) of 200")
            XCTAssertEqual(got.map(\.time), got.map(\.time).sorted(), name)
            // What comes after it is as it was, at its own time.
            for (m, old) in zip(got.suffix(120), picture.moments.suffix(120)) { XCTAssertEqual(m.data, old.data, name); XCTAssertEqual(m.time, old.time, name) }
        }
        XCTAssertThrowsError(try joined(harmed(Set(10..<20), noise), Maker.sound().file)) { XCTAssertEqual($0 as? DownloadError, .damaged) }
        XCTAssertThrowsError(try joined(harmed([3, 6, 9, 12, 15], noise), Maker.sound().file)) { XCTAssertEqual($0 as? DownloadError, .damaged) }
    }

    /// The damage can also be inside of a block or a group. Files with transparency have every picture in a group.
    func testDamageInsideOfGroups() throws {
        let sound = Maker.sound(count: 1000).file, harms: [(String, (Data, Int) -> Data)] = [("cut short", { $0.prefix($1) }), ("the beginning twice", { $0.prefix($1) + $0 }), ("a hole", { $0.prefix($1) + $0.dropFirst($1 + 90) })]
        var g = Generator(seed: 8)
        for (isGrouped, isOpen) in [(true, true), (true, false), (false, true), (false, false)] {
            var picture = Maker.picture(count: 200)
            picture.isOpen = isOpen; picture.isGrouped = isGrouped; picture.seconds = nil
            // Every cluster has ten pictures, and begins with its time.
            let whole = picture.file, starts = whole.ranges(of: Data([0x1F, 0x43, 0xB6, 0x75])).map(\.lowerBound).filter { whole[$0 + (isOpen ? 12 : 6)] == 0xE7 }
            XCTAssertEqual(starts.count, 20)
            for (name, harm) in harms {
                for _ in 0..<12 {
                    let n = Int.random(in: 1..<18, using: &g), piece = Data(whole[starts[n]..<starts[n + 1]]), at = Int.random(in: 30..<piece.count - 100, using: &g), what = "\(name) at \(at) in \(n), \(isGrouped), \(isOpen)"
                    let film = try joined(Data(whole[..<starts[n]]) + harm(piece, at) + Data(whole[starts[n + 1]...]), sound).film, got = film.moments.filter { $0.track == 1 }
                    let before = picture.moments.prefix(10 * n), after = picture.moments.dropFirst(10 * (n + 1))
                    XCTAssertEqual(got.prefix(before.count).map(\.data), before.map(\.data), what)
                    XCTAssertEqual(got.suffix(after.count).map(\.data), after.map(\.data), what)
                    XCTAssertEqual(got.suffix(after.count).map(\.time), after.map(\.time), what)
                    XCTAssertEqual(film.moments.count { $0.track == 2 }, 1000, what)
                }
            }
        }
    }

    func testDescriptionsStayAsTheyAre() throws {
        // Colours for bright screens, how much silence to skip at the start, and something from the future.
        let colours = el(0xE0, el(0xB0, uint(3840)) + el(0xBA, uint(2160)) + el(0x55B0, el(0x55B1, uint(9)) + el(0x55BA, uint(16)) + el(0x55D0, el(0x55D9, Data([0x44, 0x7A, 0, 0])))))
        var picture = Maker.picture(), sound = Maker.sound()
        picture.about = colours + el(0x55EE, uint(4)) + el(0x41E4, el(0x41F0, uint(4))) + el(0x7FF1, Data("new".utf8))
        sound.about = el(0x56AA, uint(6_500_000)) + el(0x56BB, uint(80_000_000)) + el(0x63A2, Data("OpusHead".utf8) + Data(count: 11)) + el(0x22B59C, Data("de".utf8))
        // Transparency, and silence at the end.
        for i in picture.moments.indices { picture.moments[i].extras = el(0x75A1, el(0xA6, el(0xEE, uint(1)) + el(0xA5, Data(repeating: UInt8(i), count: 300)))) }
        sound.moments[sound.moments.count - 1].extras = el(0x75A2, Data([0x00, 0xCD, 0xFE, 0x60]))
        for padded in [false, true] {
            picture.isPadded = padded; sound.isPadded = padded
            let film = try joined(picture.file, sound.file).film
            try check(film, picture, sound)
            for (entry, maker) in zip(film.tracks, [picture, sound]) {
                let about = try Dictionary(uniqueKeysWithValues: boxes(maker.about).map { ($0.id, $0.body) })
                for (id, body) in about { XCTAssertEqual(entry[id], body, String(id, radix: 16)) }
                XCTAssertNil(entry[0xBF], "a checksum that isn’t right any more")
            }
        }
    }

    func testSharedBlocks() throws {
        // Several moments of sound in a block. Only the file's author knows how they are packed, so they stay that way.
        var sound = Maker.sound(count: 100)
        for i in sound.moments.indices { sound.moments[i].time *= 4; sound.moments[i].flags = [0x02, 0x04, 0x06][i % 3]; sound.moments[i].data = Data([3, 20, 20, 20]) + sound.moments[i].data }
        sound.about = el(0x9C, uint(1)) + el(0x23E383, uint(20_000_000))
        sound.seconds = nil
        let picture = Maker.picture(), film = try joined(picture.file, sound.file).film
        try check(film, picture, sound)
        XCTAssertEqual(film.seconds, 8, accuracy: 0.001)
    }

    func testOtherFormats() async throws {
        var picture = Maker.picture(), sound = Maker.sound()
        picture.type = "matroska"
        XCTAssertEqual(try joined(picture.file, sound.file).url.lastPathComponent, "output.mkv")
        XCTAssertThrowsError(try joined(picture.file, picture.file)) { XCTAssertTrue("\($0)".contains("don’t fit together")) }
        XCTAssertThrowsError(try joined(sound.file, sound.file)) { XCTAssertTrue("\($0)".contains("don’t fit together")) }
        sound.about = el(0x6D80, el(0x6240, el(0x5033, uint(1)) + el(0x5035, el(0x47E1, uint(5)))))
        XCTAssertThrowsError(try joined(picture.file, sound.file)) { XCTAssertEqual($0 as? DownloadError, .protected) }
        // A complete file stays as it is, but not this one.
        let url = folder.appendingPathComponent("whole.webm")
        try sound.file.write(to: url)
        do { let made = try await Muxer.mux([.init(url: url, container: "webm", isVideo: false)], in: folder); XCTFail("made \(made.lastPathComponent)") } catch { XCTAssertEqual(error as? DownloadError, .protected) }
        sound = Maker.sound(); sound.moments = []
        XCTAssertThrowsError(try joined(picture.file, sound.file), "sound without any sound in it")
    }

    // MARK: - What must not hurt

    /// A few thousand damaged files. Each has to give an error or a well-formed file, and quickly.
    func testDamagedFiles() throws {
        var picture = Maker.picture(count: 14, size: 5..<40), sound = Maker.sound(count: 30, size: 5..<20)
        picture.isGrouped = true; picture.isPadded = true; picture.perCluster = 5; sound.perCluster = 10
        var open = sound
        open.isOpen = true
        let files = [picture.file, sound.file, open.file]
        var g = Generator(seed: 5), whole = 0, broken = 0
        func attempt(_ bad: Data, _ n: Int, _ what: @autoclosure () -> String) throws {
            let began = Date()
            do {
                let result = try joined(n == 0 ? bad : files[0], n == 0 ? files[1] : bad).url
                XCTAssertNoThrow(try Film(Data(contentsOf: result)), what())
                whole += 1
            } catch is DownloadError { broken += 1 }
            XCTAssertLessThan(Date().timeIntervalSince(began), 2, what())
        }
        for (n, file) in files.enumerated() {
            for end in stride(from: 0, to: file.count, by: 2) { try attempt(file.prefix(end), n, "file \(n) ends at \(end)") }
            for _ in 0..<400 {
                var bad = file, changes: [String] = []
                for _ in 0..<Int.random(in: 1...4, using: &g) { let i = Int.random(in: 0..<bad.count, using: &g), b = UInt8.random(in: 0...255, using: &g); bad[i] = b; changes.append("\(i)=\(b)") }
                try attempt(bad, n, "file \(n) with \(changes)")
            }
            // Lengths that can't be, everywhere.
            for odd in [Data([0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE]), Data(repeating: 0xFF, count: 8), Data(repeating: 0x80, count: 8), Data(count: 8), Data([0xA0, 0x88, 0xA0, 0x86, 0xA0, 0x84, 0xA0, 0x82])] {
                for i in stride(from: Int.random(in: 0..<9, using: &g), to: file.count - 8, by: 9) { var bad = file; bad.replaceSubrange(i..<i + 8, with: odd); try attempt(bad, n, "file \(n), \(Array(odd)) at \(i)") }
            }
        }
        XCTAssertGreaterThan(whole, 300)
        XCTAssertGreaterThan(broken, 300)
    }

    func testAbsurdNumbers() throws {
        let odd: [UInt64] = [0, 1, 1 << 31, 1 << 40, 1 << 53, 1 << 62, 1 << 63, .max - 1, .max]
        for a in odd {
            var picture = Maker.picture(count: 5), sound = Maker.sound(count: 9)
            picture.about = el(0x23E383, uint(a))
            picture.start = a
            _ = try? joined(picture.file, sound.file)
            for b in odd {
                sound.rawTick = b; sound.start = a; sound.seconds = Double(bitPattern: a); sound.isGrouped = true; sound.rawLength = b
                if let film = try? joined(Maker.picture(count: 5).file, sound.file).film { XCTAssertTrue(film.moments.allSatisfy { $0.time >= 0 } && film.seconds.isFinite) }
                _ = try? joined(picture.file, sound.file)
            }
        }
    }

    /// Lots of nothing, boxes in boxes, and a million tiny pictures.
    func testBottomlessFiles() throws {
        let picture = Maker.picture(count: 5), sound = Maker.sound(count: 5).file, head = Maker.picture(count: 0).file
        let open = Data([0x1F, 0x43, 0xB6, 0x75, 0x01] + [UInt8](repeating: 0xFF, count: 7)), before = peak
        let nothing = Data((0..<2_100_000).map { $0 % 2 == 0 ? 0xEC : 0x80 }), nested = (0..<50_000).reduce(into: Data()) { d, _ in d += [0xA0, 0x01, 0, 0, 0, 0x7F, 0xFF, 0xFF, 0xFF] }
        let began = Date()
        for bad in [head + open + nothing, head + nothing.prefix(9000), head + open + nested, open + nested, nothing.prefix(9000)] { XCTAssertThrowsError(try joined(bad, sound)) }
        // The description of a track can't be endless either.
        XCTAssertThrowsError(try joined(Data(picture.file.prefix(40)) + el(0x1654AE6B, el(0xAE, el(0x83, uint(1)) + nothing.prefix(9000))), sound))
        let tiny = Data([0xE7, 0x81, 0]) + (0..<50_000).reduce(into: Data()) { d, _ in d += [0xA3, 0x84, 0x81, 0, 0, 0x80] }
        XCTAssertEqual(try joined(head + open + tiny, sound).film.moments.count, 50_005)
        XCTAssertLessThan(Date().timeIntervalSince(began), 20)
        XCTAssertLessThan(peak - before, 150 << 20)
    }

    /// Descriptions in descriptions in descriptions. Each of them is a step down, and a hundred thousand steps would end the whole app.
    func testBoxesInBoxes() async throws {
        let n = 100_000, deep = (0..<n).reduce(into: Data()) { $0 += [0xAE] + withUnsafeBytes(of: UInt32(0x1000_0000 | 5 * (n - 1 - $1)).bigEndian) { Data($0) } }, url = folder.appendingPathComponent("deep.webm")
        try (el(0x1A45DFA3, el(0x4282, Data("webm".utf8))) + el(0x18538067, el(0x1654AE6B, deep))).write(to: url)
        XCTAssertFalse(WebMJoiner.isComplete(url))
        XCTAssertThrowsError(try WebMJoiner.join([url], in: folder))
    }

    /// Large files must not end up in memory.
    func testLargeFilesStayOnTheDisk() throws {
        var picture = Maker.picture(count: 0), sound = Maker.sound(count: 0)
        let frame = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        picture.moments = (0..<150).map { .init(time: Int64($0) * 40_000_000, isKey: $0 % 50 == 0, data: frame) }
        sound.moments = (0..<300).map { .init(time: Int64($0) * 20_000_000, isKey: true, data: frame.prefix(20_000)) }
        let files = [folder.appendingPathComponent("a"), folder.appendingPathComponent("b")]
        for (maker, url) in zip([picture, sound], files) { try autoreleasepool { try maker.file.write(to: url) } }
        let before = now
        var most = before
        let watch = DispatchSource.makeTimerSource(queue: .global())
        watch.schedule(deadline: .now(), repeating: .milliseconds(2))
        watch.setEventHandler { most = max(most, self.now) }
        watch.resume()
        let result = try WebMJoiner.join(files, in: folder)
        watch.cancel()
        XCTAssertLessThan(most - before, 40 << 20)
        let size = try XCTUnwrap(result.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertEqual(Double(size), 156e6 + 7.3e6, accuracy: 1e6)
        try check(Film(Data(contentsOf: result, options: .alwaysMapped)), picture, sound)
    }

    private var usage: rusage_info_v4 {
        var info = rusage_info_v4()
        withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
        return info
    }
    private var now: Int { Int(usage.ri_phys_footprint) }
    private var peak: Int { Int(usage.ri_lifetime_max_phys_footprint) }

    // MARK: - Tools

    private func joined(_ files: Data...) throws -> (url: URL, film: Film) {
        let urls = files.indices.map { folder.appendingPathComponent("input\($0)") }
        for (url, data) in zip(urls, files) { try data.write(to: url) }
        let result = try WebMJoiner.join(urls, in: folder)
        return (result, try Film(Data(contentsOf: result)))
    }

    /// Everything that went in has to come out again unchanged, in order, and players have to be able to find it.
    private func check(_ film: Film, _ picture: Maker?, _ sound: Maker?, _ name: String = "", line: UInt = #line) throws {
        let makers = [picture, sound].compactMap { $0 }
        XCTAssertEqual(film.tracks.count, makers.count, name, line: line)
        for (n, maker) in makers.enumerated() {
            let got = film.moments.filter { $0.track == n + 1 }
            XCTAssertEqual(got.map(\.data), maker.moments.map(\.data), name, line: line)
            XCTAssertEqual(got.map(\.isKey), maker.moments.map(\.isKey), name, line: line)
            XCTAssertEqual(got.map { $0.flags & 0x7F }, maker.moments.map(\.flags), name, line: line)
            for (m, old) in zip(got, maker.moments) {
                XCTAssertLessThanOrEqual(abs(m.time - old.time), maker.tick / 2, "\(name): \(old.time) became \(m.time)", line: line)
                for (id, body) in try boxes(old.extras).map({ ($0.id, $0.body) }) { XCTAssertEqual(m.extras[id], body, name, line: line) }
                XCTAssertNil(m.extras[0xBF] ?? m.extras[0xEC], name, line: line)
            }
            XCTAssertEqual(film.tracks[n][0x83]?.number, maker.kind, name, line: line)
        }
        let times = film.moments.map(\.time)
        XCTAssertEqual(times, times.sorted(), name, line: line)

        // What the file says about itself.
        for id: UInt32 in [0x1549A966, 0x1654AE6B, 0x1C53BB6B] { XCTAssertEqual(film.index[id], film.places[id], name, line: line) }
        XCTAssertEqual(film.order.first, 0x114D9B74, name, line: line)
        // Every picture that can stand alone is in the index, and is the first thing in its cluster.
        let keys = film.moments.filter { $0.isKey && $0.track == 1 }.map(\.time)
        if picture != nil { XCTAssertTrue(Set(keys).isSubset(of: film.cues.map(\.time)), name, line: line) }
        XCTAssertFalse(film.cues.isEmpty, name, line: line)
        for cue in film.cues {
            let first = film.moments.first { $0.cluster == cue.place }
            XCTAssertEqual(first?.time, cue.time, name, line: line)
            XCTAssertEqual(first?.track, cue.track, name, line: line)
            XCTAssertEqual(first?.isKey, true, name, line: line)
        }
        for cluster in Set(film.moments.map(\.cluster)) {
            let times = film.moments.filter { $0.cluster == cluster }.map(\.time)
            XCTAssertLessThanOrEqual(times.max()! - times.min()!, 5_000_000_000, name, line: line)
        }
    }
}

// MARK: - A maker and a reader of small WebM files

private func size(_ n: Int, _ width: Int?) -> Data {
    let width = width ?? (1...8).first { UInt64(n) < UInt64(1) << UInt64(7 * $0) - 1 }!
    return withUnsafeBytes(of: (UInt64(n) | UInt64(1) << UInt64(7 * width)).bigEndian) { Data($0.suffix(width)) }
}
private func uint(_ v: UInt64) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0.drop { $0 == 0 }) } }
private func el(_ id: UInt32, _ body: Data, _ width: Int? = nil) -> Data { uint(UInt64(id)) + size(body.count, width) + body }
private extension Data {
    var number: UInt64 { reduce(0) { $0 << 8 | UInt64($1) } }
    var signed: Int64 { reduce(first.map { $0 & 0x80 != 0 } == true ? -1 : 0) { $0 << 8 | Int64($1) } }
}

/// Makes small WebM files in the many ways that real ones are made.
private struct Maker {
    /// A picture, or a moment of sound. Times are in nanoseconds.
    struct Moment { var time: Int64; var isKey: Bool; var data: Data; var flags: UInt8 = 0; var extras = Data(); var length: Int64 = 0 }
    var kind: UInt64
    var moments: [Moment]
    var type = "webm", number = 1, tick: Int64 = 1_000_000, about = Data(), seconds: Double? = 8, perCluster = 10
    /// Segment and clusters don't say how long they are. Blocks are in groups. There are checksums and empty boxes.
    var isOpen = false, isGrouped = false, isPadded = false, indexFirst = false, width: Int?
    /// Nonsense, for the tests with nonsense.
    var rawTick: UInt64?, rawLength: UInt64?, start: UInt64?

    static func picture(count: Int = 80, size: Range<Int> = 20..<400, seed: UInt64 = 1) -> Maker { make(1, count, 100_000_000, size, seed) { $0 % 12 == 0 } }
    static func sound(count: Int = 400, size: Range<Int> = 20..<100, seed: UInt64 = 2) -> Maker { make(2, count, 20_000_000, size, seed) { _ in true } }
    private static func make(_ kind: UInt64, _ count: Int, _ step: Int64, _ size: Range<Int>, _ seed: UInt64, _ isKey: (Int) -> Bool) -> Maker {
        var g = Generator(seed: seed)
        return Maker(kind: kind, moments: (0..<count).map { i in Moment(time: Int64(i) * step, isKey: isKey(i), data: Data((0..<Int.random(in: size, using: &g)).map { _ in UInt8.random(in: 0...255, using: &g) }), length: step) })
    }
    static func both(_ a: Maker, _ b: Maker) -> Data {
        var second = b
        second.number = 2
        let x = (a.clusters + second.clusters).sorted { $0.time < $1.time }.reduce(Data()) { $0 + $1.data }
        return a.header + el(0x18538067, a.info + el(0x1654AE6B, a.entry + second.entry) + x)
    }

    var header: Data { el(0x1A45DFA3, el(0x4286, uint(1)) + el(0x42F7, uint(1)) + el(0x42F2, uint(4)) + el(0x42F3, uint(8)) + el(0x4282, Data(type.utf8)) + el(0x4287, uint(4)) + el(0x4285, uint(2)), width) }
    var info: Data {
        let duration = seconds.map { el(0x4489, withUnsafeBytes(of: ($0 * 1e9 / Double(tick)).bitPattern.bigEndian) { Data($0) }) } ?? Data()
        return full(0x1549A966, el(0x2AD7B1, uint(rawTick ?? UInt64(tick))) + el(0x4D80, Data("test".utf8)) + duration)
    }
    var entry: Data { full(0xAE, el(0xD7, uint(UInt64(number))) + el(0x73C5, uint(77)) + el(0x83, uint(kind)) + el(0x86, Data((kind == 1 ? "V_VP9" : "A_OPUS").utf8)) + about) }

    /// Boxes with others inside can begin with a checksum, and there can be empty space anywhere.
    private func full(_ id: UInt32, _ body: Data) -> Data {
        guard isPadded else { return el(id, body, width) }
        let body = el(0xEC, Data("abc".utf8)) + body + el(0xEC, Data())
        var crc = CRC32()
        crc.add(body)
        return el(id, el(0xBF, withUnsafeBytes(of: crc.value.littleEndian) { Data($0) }) + body, width)
    }

    var clusters: [(time: Int64, data: Data)] {
        var list: [(Int64, Data)] = [], i = 0
        func ticks(_ t: Int64) -> Int64 { (t + tick / 2) / tick }
        while i < moments.count {
            let from = ticks(moments[i].time)
            var body = el(0xE7, uint(start ?? UInt64(from))) + el(0xAB, uint(7)), n = 0
            while i < moments.count, n < perCluster, ticks(moments[i].time) - from <= Int64(Int16.max) {
                let m = moments[i], inGroup = isGrouped || !m.extras.isEmpty, at = Int16(ticks(m.time) - from)
                let block = size(number, number > 126 ? 2 : nil) + withUnsafeBytes(of: at.bigEndian) { Data($0) } + [m.flags | (m.isKey && !inGroup ? 0x80 : 0)] + m.data
                if inGroup {
                    let length = isGrouped ? el(0x9B, uint(rawLength ?? UInt64(ticks(m.time + m.length) - ticks(m.time)))) : Data()
                    let reference = m.isKey ? Data() : el(0xFB, withUnsafeBytes(of: (ticks(moments[i - 1].time) - ticks(m.time)).bigEndian) { Data($0.suffix(tick < 100_000 ? 8 : 2)) })
                    body += full(0xA0, i % 2 == 0 ? el(0xA1, block) + length + reference + m.extras : m.extras + length + el(0xA1, block) + reference)
                } else { body += el(0xA3, block) }
                i += 1; n += 1
            }
            list.append((from * tick, isOpen ? uint(0x1F43B675) + [0x01] + [UInt8](repeating: 0xFF, count: 7) + body : full(0x1F43B675, body)))
        }
        return list
    }

    var file: Data {
        let tracks = full(0x1654AE6B, entry), all = clusters
        func index(_ start: Int) -> Data {
            var at = start
            return full(0x1C53BB6B, all.reduce(Data()) { d, c in defer { at += c.data.count }; return d + el(0xBB, el(0xB3, uint(UInt64(c.time / tick))) + el(0xB7, el(0xF7, uint(UInt64(number))) + el(0xF1, withUnsafeBytes(of: UInt32(at).bigEndian) { Data($0) }))) })
        }
        var body = info + (isPadded ? el(0xEC, Data(count: 200)) : Data()) + tracks
        if indexFirst { body += index(body.count + index(0).count) }
        let start = body.count
        for c in all { body += c.data }
        if !indexFirst, !isOpen { body += index(start) }
        return header + (isOpen ? uint(0x18538067) + [0x01] + [UInt8](repeating: 0xFF, count: 7) + body : el(0x18538067, body, width))
    }
}

private struct Nonsense: Error { var why: String }

private func boxes(_ d: Data) throws -> [(id: UInt32, start: Int, body: Data)] {
    var list: [(UInt32, Int, Data)] = [], i = d.startIndex
    func number(keep: Bool) throws -> UInt64 {
        guard i < d.endIndex, d[i] != 0, i + d[i].leadingZeroBitCount < d.endIndex else { throw Nonsense(why: "no number at \(i)") }
        let n = d[i].leadingZeroBitCount + 1, v = d[i..<i + n].number
        i += n
        return keep ? v : v & (1 << UInt64(7 * n) - 1)
    }
    while i < d.endIndex {
        let start = i, id = try number(keep: true), size = try number(keep: false)
        guard size <= UInt64(d.endIndex - i) else { throw Nonsense(why: "box \(String(id, radix: 16)) at \(start) is too long") }
        list.append((UInt32(id), start, d[i..<i + Int(size)]))
        i += Int(size)
    }
    return list
}

/// Reads a file strictly. It shares nothing with the joiner.
private struct Film {
    struct Moment { var track: Int; var time: Int64; var isKey: Bool; var flags: UInt8; var data: Data; var extras: [UInt32: Data]; var cluster: Int }
    var tick: Int64 = 0, seconds = 0.0, tracks: [[UInt32: Data]] = [], moments: [Moment] = [], cues: [(time: Int64, track: Int, place: Int)] = []
    /// Where things are, and where the file says they are.
    var places: [UInt32: Int] = [:], index: [UInt32: Int] = [:], order: [UInt32] = []

    init(_ file: Data) throws {
        let top = try boxes(file)
        guard top.map(\.id) == [0x1A45DFA3, 0x18538067] else { throw Nonsense(why: "not one header and one segment") }
        let base = top[1].body.startIndex
        for b in try boxes(top[1].body) {
            order.append(b.id)
            places[b.id] = places[b.id] ?? b.start - base
            switch b.id {
            case 0x114D9B74: for s in try boxes(b.body) { let e = try Dictionary(uniqueKeysWithValues: boxes(s.body).map { ($0.id, $0.body) }); index[UInt32(e[0x53AB]!.number)] = Int(e[0x53AC]!.number) }
            case 0x1549A966:
                let e = try Dictionary(uniqueKeysWithValues: boxes(b.body).map { ($0.id, $0.body) })
                tick = Int64(e[0x2AD7B1]!.number)
                seconds = Double(bitPattern: e[0x4489]!.number) * Double(tick) / 1e9
            case 0x1654AE6B: tracks = try boxes(b.body).map { try Dictionary(boxes($0.body).map { ($0.id, $0.body) }) { a, _ in a } }
            case 0x1C53BB6B:
                for c in try boxes(b.body) {
                    let e = try Dictionary(uniqueKeysWithValues: boxes(c.body).map { ($0.id, $0.body) }), p = try Dictionary(uniqueKeysWithValues: boxes(e[0xB7]!).map { ($0.id, $0.body) })
                    cues.append((Int64(e[0xB3]!.number) * tick, Int(p[0xF7]!.number), Int(p[0xF1]!.number)))
                }
            case 0x1F43B675:
                let parts = try boxes(b.body)
                guard parts.first?.id == 0xE7, let time = parts.first.map({ Int64(clamping: $0.body.number) }), time < 1 << 62 else { throw Nonsense(why: "a cluster without a time") }
                for p in parts.dropFirst() {
                    var body = p.body, extras: [UInt32: Data] = [:]
                    if p.id == 0xA0 {
                        let inner = try boxes(p.body)
                        guard inner.first?.id == 0xA1 else { throw Nonsense(why: "a group without a block") }
                        body = inner[0].body
                        for e in inner.dropFirst() { extras[e.id] = extras[e.id] ?? e.body }
                    } else if p.id != 0xA3 { throw Nonsense(why: "\(p.id) in a cluster") }
                    guard body.count >= 4, let head = body.first, head & 0x80 != 0 else { throw Nonsense(why: "a block without a header") }
                    let i = body.startIndex, flags = body[i + 3], at = Int64(Int16(bitPattern: UInt16(body[i + 1]) << 8 | UInt16(body[i + 2])))
                    moments.append(Moment(track: Int(head & 0x7F), time: (time + at) * tick, isKey: p.id == 0xA0 ? extras[0xFB] == nil : flags & 0x80 != 0, flags: flags, data: Data(body.dropFirst(4)), extras: extras, cluster: b.start - base))
                }
            case 0xEC: break
            default: throw Nonsense(why: "\(b.id) isn't expected")
            }
        }
        guard moments.allSatisfy({ (1...tracks.count).contains($0.track) }) else { throw Nonsense(why: "a block of no track") }
    }
}

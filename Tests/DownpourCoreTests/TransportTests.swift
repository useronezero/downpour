import AVFoundation
import XCTest
@testable import DownpourCore

/// Videos that come as transport streams, as most of the web's do, and what macOS makes of the result.
final class TransportTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        setenv("DOWNPOUR_NO_TOOLS", "1", 1)
    }
    override func tearDown() {
        unsetenv("DOWNPOUR_NO_TOOLS")
        try? FileManager.default.removeItem(at: folder)
    }

    private func joined(_ files: Data..., turns: [[Int]] = []) throws -> MP4Film {
        let urls = files.indices.map { folder.appendingPathComponent("input\($0)") }
        for (url, data) in zip(urls, files) { try data.write(to: url) }
        return try MP4Film(Data(contentsOf: MP4Joiner.join(urls, in: folder, turns: Dictionary(uniqueKeysWithValues: zip(urls, turns)))))
    }
    private let silence = MP4Joiner.silence(for: 2)!

    /// Everything has to come out unchanged, and picture and sound have to stay as far apart as they were.
    private func check(_ film: MP4Film, _ clips: [Clip], _ name: String = "", within: Double = 0.0001, edits: [Int] = [1, 1], line: UInt = #line) throws {
        let (picture, sound) = (film.tracks[0], film.tracks[1]), pictures = clips.flatMap(\.pictures), moments = clips.flatMap(\.sounds), heard = sound.data.indices.filter { sound.data[$0] != silence }
        XCTAssertEqual(picture.data, pictures.map(\.inMP4), name, line: line)
        XCTAssertEqual(picture.isKey, pictures.map(\.isKey), name, line: line)
        XCTAssertEqual(heard.map { sound.data[$0] }, moments.map(\.data), name, line: line)
        XCTAssertEqual(film.tracks.map(\.edits.count), edits, "\(name): players don’t agree on what several stretches mean", line: line)
        XCTAssertEqual(picture.shown.min()!, 0, accuracy: 0.0001, name, line: line)
        var p = 0, s = 0, end = 0.0
        for clip in clips {
            // Where this one begins in the film, judging by its first picture.
            let zero = picture.shown[p] - Double(clip.pictures[0].shown) / 90_000
            for m in clip.pictures { XCTAssertEqual(picture.shown[p], zero + Double(m.shown) / 90_000, accuracy: within, name, line: line); p += 1 }
            for m in clip.sounds { XCTAssertEqual(sound.shown[heard[s]], zero + Double(m.time) / 90_000, accuracy: 0.0113, name, line: line); s += 1 }
            let first = zero + Double(min(clip.pictures.map(\.shown).min()!, clip.sounds.first?.time ?? .max)) / 90_000
            if zero != picture.shown[0] - Double(clips[0].pictures[0].shown) / 90_000 { XCTAssertEqual(first, end, accuracy: 0.0003, "\(name): it goes on where the last one ended", line: line) }
            end = zero + Double(max(clip.pictures.map(\.shown).max()! + 3000, (clip.sounds.last?.time ?? 0) + 1920)) / 90_000
        }
    }

    // MARK: - What has to work

    func testPictureAndSound() throws {
        let clip = Clip(), film = try joined(clip.packed())
        XCTAssertEqual(film.boxes, ["ftyp", "moov", "mdat"], "the tables come first")
        try check(film, [clip])
        XCTAssertEqual(film.tracks[0].kinds.count, 1)
        XCTAssertEqual(film.tracks[0].kinds[0].dropFirst(4).prefix(4), Data("avc1".utf8))
        XCTAssertEqual(film.tracks[0].look.suffix(8), Data([2, 128, 0, 0, 1, 104, 0, 0]), "640 by 360")
        XCTAssertEqual(film.tracks[1].kinds[0].dropFirst(4).prefix(4), Data("mp4a".utf8))
        XCTAssertEqual(film.tracks[1].scale, 48000)
        XCTAssertEqual(film.tracks[1].lengths, [Int64](repeating: 1024, count: clip.sounds.count))
        XCTAssertEqual(film.seconds, 6, accuracy: 0.05)
        // Sound and picture lie close together, so that it plays while it is being copied.
        XCTAssertGreaterThan(film.order.count, 50)
        // Only one of them, and with sound of its own.
        let picture = try joined(clip.packed(hasSound: false)), sound = try joined(clip.packed(hasPicture: false))
        XCTAssertEqual(picture.tracks.map(\.data), [film.tracks[0].data])
        XCTAssertEqual(sound.tracks.map(\.data), [film.tracks[1].data])
        try check(joined(clip.packed(hasSound: false), clip.packed(hasPicture: false)), [clip])
        // One that has both, with better sound in the other file.
        var better = clip
        better.sounds = Clip(seed: 77).sounds
        try check(joined(clip.packed(), better.packed(hasPicture: false)), [better])
    }

    func testManyWaysToPack() throws {
        let clip = Clip()
        let shapes: [(String, (inout Clip.Shape) -> Void)] = [
            ("a table longer than a packet", { $0.filler = 400 }), ("other numbers", { $0.numbers = (0x20, 0x1FFE, 0x31) }), ("moments that go on in the next packet", { $0.splitsSound = true }), ("one moment at a time", { $0.perPacket = 1 }),
            ("hidden behind a picture", { $0.disguise = Data([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]) + Data(repeating: 0x47, count: 90) }), ("empty packets", { $0.hasPadding = true }), ("many hours in", { $0.clock = 90_000 * 80_000 }), ("the clock runs over", { $0.clock = 1 << 33 - 90_000 * 3 }),
            ("a clock that is just about to", { $0.clock = 1 << 33 - 500 }), ("no sign where a picture begins", { $0.hasDelimiters = false }), ("sound far ahead", { $0.lead = 90_000 * 4 }), ("a clock of its own for the sound", { $0.soundClock = 90_000 * 5000 }),
        ]
        for (name, shape) in shapes {
            var s = Clip.Shape()
            shape(&s)
            try check(joined(clip.packed(s)), [clip], name)
        }
    }

    func testAdverts() throws {
        // Other numbers, another clock, other settings, another size. And then the film goes on.
        let advert = Clip(seconds: 3, seed: 5, settings: Clip.large), film = Clip(seconds: 10, seed: 6)
        for (name, clocks) in [("each from the start", [0, 0, 0]), ("the film's clock goes on", [90_000 * 600, 90_000, 90_000 * 605]), ("it runs over", [1 << 33 - 90_000, 1 << 33 - 90_000, 5])] as [(String, [Int64])] {
            for others in [false, true] {
                var stream = Packer()
                let parts = [film.cut(0..<5), advert, film.cut(5..<10)]
                for (n, part) in parts.enumerated() {
                    var shape = Clip.Shape()
                    shape.clock = clocks[n]
                    if others, n == 1 { shape.numbers = (0x1100, 0x200, 0x201) }
                    part.pack(shape, into: &stream)
                }
                let result = try joined(stream.data)
                try check(result, parts, "\(name), \(others)")
                XCTAssertEqual(result.seconds, 13, accuracy: 0.4, name) // the last pictures of each part are shown a little later
                XCTAssertEqual(result.tracks[0].kinds.count, 2, name)
                XCTAssertEqual(result.tracks[0].kindOf, [Int](repeating: 0, count: 150) + [Int](repeating: 1, count: 90) + [Int](repeating: 0, count: 150), name)
            }
        }
        // One in front of the film. macOS shows everything in the shape of the first kind.
        var front = Packer()
        advert.pack(.init(), into: &front); film.pack(.init(), into: &front)
        let shaped = try joined(front.data).tracks[0]
        XCTAssertEqual(shaped.kindOf, [Int](repeating: 1, count: 90) + [Int](repeating: 0, count: 300))
        XCTAssertNotNil(shaped.kinds[0].range(of: Clip.usual[0]))
        XCTAssertEqual([UInt8](shaped.look.suffix(8)), [2, 128, 0, 0, 1, 104, 0, 0], "640 by 360")
        // One without sound. After it, both go on together.
        var stream = Packer(), shape = Clip.Shape()
        film.cut(0..<5).pack(shape, into: &stream)
        shape.numbers = (0x1100, 0x200, 0x201)
        advert.pack(shape, hasSound: false, into: &stream)
        shape.clock = 90_000 * 5
        film.cut(5..<10).pack(shape, into: &stream)
        let result = try joined(stream.data)
        var quiet = advert
        quiet.sounds = []
        try check(result, [film.cut(0..<5), quiet, film.cut(5..<10)])
        XCTAssertEqual(result.tracks[1].data.count { $0 == silence }, 152, accuracy: 2) // its last pictures are shown a little later
    }

    /// A playlist with a piece for every second. Nil is a place where it says that something else begins.
    private func replies(_ name: String, _ pieces: [Data?], lost: Int? = nil) -> [String: PageServer.Reply] {
        var all: [String: PageServer.Reply] = [:], list = "#EXTM3U\n#EXT-X-TARGETDURATION:1\n"
        for (n, piece) in pieces.enumerated() {
            guard let piece else { list += "#EXT-X-DISCONTINUITY\n"; continue }
            list += "#EXTINF:1,\n\(n).ts\n"
            if n != lost { all["/\(name)/\(n).ts"] = .init(type: "video/mp2t", body: piece) }
        }
        all["/\(name)/list.m3u8"] = .init(type: "application/vnd.apple.mpegurl", body: Data((list + "#EXT-X-ENDLIST\n").utf8))
        return all
    }
    private func fetch(_ server: PageServer, _ name: String, sound: String? = nil, into work: String? = nil) async throws -> MP4Film {
        func list(_ name: String) -> URL { server.base.appendingPathComponent(name + "/list.m3u8") }
        return try await MP4Film(Data(contentsOf: StreamDownload(spec: RequestSpec(url: list(name)), source: .hls(playlist: list(name), audio: sound.map(list)), work: folder.appendingPathComponent(work ?? name)).run()))
    }

    /// An advert comes early in the film, and after it the film's clock is a few seconds ahead of the advert's. That looks as if a piece were missing. Only the playlist says
    /// that something else begins there.
    func testAnEarlyAdvert() async throws {
        let film = Clip(seconds: 10, seed: 6), advert = Clip(seconds: 3, seed: 5), parts = [film.cut(0..<5), advert, film.cut(5..<10)]
        /// How each second of it is packed. All of them have the same numbers, and the clock is that of the film or that of the advert.
        func pieces(_ clip: Clip, _ range: Range<Int>, _ pack: (Clip, Int64) -> Data) -> [Data?] { range.map { pack(clip.cut($0..<$0 + 1), 90_000 * Int64($0 + 1)) } }
        func stitched(_ pack: (Clip, Int64) -> Data) -> [Data?] { pieces(film, 0..<5, pack) + [nil] + pieces(advert, 0..<3, pack) + [nil] + pieces(film, 5..<10, pack) }
        func packed(_ clip: Clip, _ clock: Int64, _ hasPicture: Bool, _ hasSound: Bool) -> Data { var shape = Clip.Shape(); shape.clock = clock; return clip.packed(shape, hasPicture: hasPicture, hasSound: hasSound) }
        let whole = stitched { packed($0, $1, true, true) }, eye = stitched { packed($0, $1, true, false) }, ear = stitched { packed($0, $1, false, true) }, loose = stitched { $0.loose($1) }
        // Where the clock just goes on, such a place doesn't mean anything.
        let plain = pieces(film, 0..<10) { packed($0, $1, true, true) }, marked: [Data?] = plain.flatMap { [nil, $0] }
        var all = replies("both", whole)
        for (name, list) in [("picture", eye), ("sound", ear), ("loose", loose), ("plain", plain), ("marked", marked)] { all.merge(replies(name, list)) { a, _ in a } }
        all.merge(replies("lost", whole, lost: 2)) { a, _ in a }
        let server = try PageServer(all)
        async let both = fetch(server, "both"), lost = fetch(server, "lost"), apart = fetch(server, "picture", sound: "sound", into: "apart")
        async let tagged = fetch(server, "picture", sound: "loose", into: "tagged"), a = fetch(server, "plain"), b = fetch(server, "marked")
        try await check(both, parts, "both in one")
        try await check(apart, parts, "picture and sound apart")
        try await check(tagged, parts, "sound that says when it plays")
        // What comes before the advert is shorter on the disk than in the playlist. The gap stays where it was.
        var gap = parts
        gap[0].pictures.removeAll { $0.piece == 2 }; gap[0].sounds.removeAll { $0.time / 90_000 == 2 }
        try await check(lost, gap, "a piece isn’t there any more")
        let (one, other) = try await (a, b)
        XCTAssertEqual(one.tracks.map(\.data), other.tracks.map(\.data)); XCTAssertEqual(one.tracks.map(\.shown), other.tracks.map(\.shown))
        // Everything had been fetched, and then somebody quit.
        try await check(fetch(server, "both"), parts, "the next day")
    }

    /// Clips one after the other, each with a clock of its own, and where each of them begins.
    private func stitched(_ clips: [Clip], _ clocks: [Double], hasPicture: Bool = true, hasSound: Bool = true, _ change: (inout Clip.Shape) -> Void = { _ in }) -> (data: Data, turns: [Int]) {
        var stream = Packer(), turns: [Int] = []
        for (clip, clock) in zip(clips, clocks) {
            var shape = Clip.Shape()
            shape.clock = Int64(clock * 90_000)
            change(&shape)
            if !stream.data.isEmpty { turns.append(stream.data.count) }
            clip.pack(shape, hasPicture: hasPicture, hasSound: hasSound, into: &stream)
        }
        return (stream.data, turns)
    }
    /// The same with sound in pieces of its own. Only the first second of a clip has a tag.
    private func loose(_ clips: [Clip], _ clocks: [Double]) -> (data: Data, turns: [Int]) {
        var all = Data(), turns: [Int] = []
        for (clip, clock) in zip(clips, clocks) {
            if !all.isEmpty { turns.append(all.count) }
            all += clip.cut(0..<1).loose(Int64(clock * 90_000))
            let rest = clip.cut(1..<10)
            if !rest.sounds.isEmpty { all += rest.loose(nil) }
        }
        return (all, turns)
    }

    /// However far the clock jumps at a place that the playlist has named, what comes there follows right after what was before.
    func testAnotherClockAtATurn() throws {
        let film = Clip(seconds: 8, seed: 6), parts = [film.cut(0..<4), Clip(seconds: 3, seed: 5), film.cut(4..<8)]
        for jump in [-0.8, 0.7, 2, 11, 19.5, 600] {
            let clocks = [10, 2, 5 + jump], both = stitched(parts, clocks), eye = stitched(parts, clocks, hasSound: false), ear = stitched(parts, clocks, hasPicture: false), tagged = loose(parts, clocks)
            try check(joined(both.data, turns: [both.turns]), parts, "\(jump) s, both in one")
            try check(joined(eye.data, ear.data, turns: [eye.turns, ear.turns]), parts, "\(jump) s, apart")
            try check(joined(eye.data, tagged.data, turns: [eye.turns, tagged.turns]), parts, "\(jump) s, sound that says when it plays")
            // If only one of them knows, both go by their clocks, as if nobody had said anything. They have to stay together.
            let one = try joined(eye.data, ear.data, turns: [eye.turns]), none = try joined(eye.data, ear.data)
            XCTAssertEqual(one.tracks.map(\.shown), none.tracks.map(\.shown), "\(jump) s")
        }
    }

    /// The same with an advert that has no sound. The film's sound can come first after it, and isn't part of the advert.
    func testASilentAdvertAtATurn() throws {
        let film = Clip(seconds: 6, seed: 6)
        var quiet = Clip(seconds: 3, seed: 5)
        quiet.sounds = []
        for lead in [0, 90_000] as [Int64] {
            for jump in [-0.8, 2, 11, 600] {
                let parts = [film.cut(0..<3), quiet, film.cut(3..<6)], both = stitched(parts, [10, 2, 5 + jump]) { $0.lead = lead }
                try check(joined(both.data, turns: [both.turns]), parts, "\(jump) s, \(lead)")
            }
            let front = stitched([quiet, film], [1, 1]) { $0.lead = lead }
            try check(joined(front.data, turns: [front.turns]), [quiet, film], "in front, \(lead)", edits: [1, 2]) // nothing at all until it begins
        }
    }

    /// Any clips one after the other, each with a clock of its own. Whoever watches it must not notice where one ends.
    func testAnyClipsInAnyOrder() throws {
        var g = Generator(seed: 23)
        for round in 0..<30 {
            var clips: [Clip] = [], clocks: [Double] = [], clock = 20.0
            for n in 0..<Int.random(in: 2...5, using: &g) {
                let seconds = Int.random(in: 1...3, using: &g)
                clips.append(Clip(seconds: seconds, seed: UInt64(round * 10 + n), settings: Bool.random(using: &g) ? Clip.usual : Clip.large))
                clocks.append(clock)
                clock = max(1, clock + Double(seconds) + [-0.9, -0.6, 0.6, 3, 12, 19, 25, 4000, -8, -90].randomElement(using: &g)!)
            }
            let eye = stitched(clips, clocks, hasSound: false), ear = stitched(clips, clocks, hasPicture: false), tagged = loose(clips, clocks), what = "\(clips.map { $0.pictures.count / 30 }) at \(clocks)"
            for sound in [ear, tagged] { try check(joined(eye.data, sound.data, turns: [eye.turns, sound.turns]), clips, what) }
            for n in clips.indices.dropFirst() where Bool.random(using: &g) { clips[n].sounds = [] }
            let both = stitched(clips, clocks) { $0.lead = Int64(round % 2) * 90_000 }
            try check(joined(both.data, turns: [both.turns]), clips, what)
        }
    }

    /// The playlist can name places where the clock just goes on, and nothing may move there. Not even if the pictures or the sound come in large steps.
    func testATurnThatIsNone() throws {
        var slides = Clip(seconds: 8)
        slides.pictures = slides.pictures.filter(\.isKey)
        for i in slides.pictures.indices { slides.pictures[i].shown = slides.pictures[i].time }
        for clip in [Clip(seconds: 8), slides] {
            let parts = [0..<2, 2..<3, 3..<8].map(clip.cut), clocks = [5, 7, 8.0], large: (inout Clip.Shape) -> Void = { $0.perPacket = 40 }
            let both = stitched(parts, clocks, large), eye = stitched(parts, clocks, hasSound: false), ear = stitched(parts, clocks, hasPicture: false, large), tagged = loose(parts, clocks)
            XCTAssertEqual(try joined(both.data, turns: [both.turns]).tracks.map(\.shown), try joined(both.data).tracks.map(\.shown))
            for sound in [ear, tagged] { XCTAssertEqual(try joined(eye.data, sound.data, turns: [eye.turns, sound.turns]).tracks.map(\.shown), try joined(eye.data, sound.data).tracks.map(\.shown)) }
            // A piece of the picture is missing right there, and the sound goes on. So that is a gap after all.
            let hole = stitched([parts[0], parts[2]], [5, 8], hasSound: false), film = try joined(hole.data, ear.data, turns: [hole.turns, [ear.turns[1]]])
            XCTAssertEqual(film.tracks.map(\.shown), try joined(hole.data, ear.data).tracks.map(\.shown))
            XCTAssertEqual(film.tracks[1].data, clip.sounds.map(\.data))
        }
    }

    /// Sound in pieces of its own tells the time only once for each of them, and they can be long. What counts is when a piece ends, not when it has begun.
    func testSoundInLongPieces() throws {
        let advert = Clip(seconds: 4, seed: 5), film = Clip(seconds: 8, seed: 6)
        // An advert of a single piece, and then the clock begins anew.
        let front = [advert, film.cut(0..<4), film.cut(4..<8)]
        try check(joined(stitched(front, [1, 1, 5], hasSound: false).data, loose(front, [1, 1, 5]).data), [advert, film])
        // A long hole stays a hole, in both of them.
        let halves = [film.cut(0..<4), film.cut(4..<8)], eye = stitched(halves, [1, 23], hasSound: false), apart = try joined(eye.data, loose(halves, [1, 23]).data), both = try joined(stitched(halves, [1, 23]).data)
        XCTAssertEqual(apart.tracks[0].shown, both.tracks[0].shown)
        XCTAssertEqual(apart.tracks[1].shown.last!, both.tracks[1].shown.last!, accuracy: 0.0113)
    }

    /// A loop hardly ever has a whole number of moments of sound. What is too much or too little adds up, and after an hour
    /// nobody would speak in step any more. The sound may never be further off than one moment.
    func testLoops() throws {
        for count in [22, 23, 24, 25] { // in half a second, where there is room for 23.4
            var clip = Clip(seconds: 60), shape = Clip.Shape(), n = 0
            clip.sounds = (0..<120).flatMap { loop in (0..<count).map { i in n += 1; return Clip.Sound(time: Int64(loop) * 45_000 + Int64(i) * 1920, data: Data([1, UInt8(n >> 7 & 127 | 1 << 7), UInt8(n & 127 | 1 << 7)]) + Data(repeating: 9, count: 60)) } }
            shape.perPacket = 1
            let film = try joined(clip.packed(shape)), sound = film.tracks[1], times = Dictionary(uniqueKeysWithValues: clip.sounds.map { ($0.data, Double($0.time - clip.pictures[0].shown) / 90_000) })
            let late = sound.data.indices.compactMap { i in times[sound.data[i]].map { sound.shown[i] - film.tracks[0].shown[0] - $0 } }
            XCTAssertLessThan(late.map(abs).max()!, 0.0214, "\(count)")
            XCTAssertGreaterThan(late.count, min(n - 1, 2811), "\(count): no more is left out than has to be")
        }
    }

    /// Some servers note when something has arrived instead of when it plays. To fill and to cut each time would crackle.
    func testAClockThatTrembles() throws {
        for much in [15.0, 30] {
            var clip = Clip(seconds: 30), g = Generator(seed: 3)
            for i in stride(from: 5, to: clip.sounds.count, by: 5) { clip.sounds[i].time += Int64(Double.random(in: -much...much, using: &g) * 90) }
            XCTAssertEqual(try joined(clip.packed()).tracks[1].data, clip.sounds.map(\.data), "\(much) ms")
        }
        // A single time that makes no sense doesn't cost more than that.
        var clip = Clip()
        clip.sounds[100].time += 90_000 / 2
        XCTAssertEqual(try joined(clip.packed()).tracks[1].data, clip.sounds.map(\.data))
    }

    func testMissingPieces() throws {
        for missing in [[2], [2, 3, 7], [9]] as [Set<Int>] {
            var shape = Clip.Shape()
            shape.missing = missing
            let clip = Clip(seconds: 10), film = try joined(clip.packed(shape))
            var left = clip
            left.pictures.removeAll { missing.contains($0.piece) }; left.sounds.removeAll { missing.contains(Int($0.time / 90_000)) }
            try check(film, [left], "\(missing)")
            XCTAssertEqual(film.seconds, missing == [9] ? 9 : 10, accuracy: 0.2)
        }
    }

    /// Every one of them has to be there, under a name that macOS knows.
    func testOtherSound() async throws {
        let clip = Clip()
        func frames(_ head: [UInt8], _ size: Int) -> [Data] { (0..<250).map { n in Data(head) + Data((0..<size - head.count).map { UInt8(truncatingIfNeeded: $0 * 7 + n) | 1 }) } }
        for (type, name, step, all, box) in [
            (0x03, ".mp3", 1152, frames([0xFF, 0xFB, 0x94, 0x44], 384), nil), (0x04, ".mp2", 1152, frames([0xFF, 0xFD, 0x84, 0x04], 384), nil),
            (0x81, "ac-3", 1536, frames([0x0B, 0x77, 0, 0, 0x14, 0x40, 0x43, 0xE1], 768), "dac3"), (0x87, "ec-3", 1536, frames([0x0B, 0x77, 0x01, 0x7F, 0x34, 0x87, 0xC0, 0x03], 768), nil),
        ] as [(UInt8, String, Int64, [Data], String?)] {
            var stream = Packer()
            stream.tables(map: 0x1000, [(0x1B, 0x100, Data()), (type, 0x101, Data())])
            for m in clip.pictures { stream.packet(of: 0x100, 0xE0, clip.annexB(m, true), shown: m.shown, decoded: m.time) }
            for (n, f) in all.enumerated() { stream.packet(of: 0x101, 0xC0, f, shown: Int64(n) * step * 15 / 8) }
            let film = try joined(stream.data), sound = film.tracks[1]
            XCTAssertEqual(sound.kinds[0].dropFirst(4).prefix(4), Data(name.utf8))
            XCTAssertEqual(sound.data, all, name)
            XCTAssertEqual(sound.lengths, [Int64](repeating: step, count: 250), name)
            if let box { XCTAssertEqual(sound.kinds[0].range(of: Data(box.utf8)).map { sound.kinds[0][$0.upperBound...] }, Data([0x10, 0x11, 0x40]), "what ffmpeg writes for it") }
        }
    }

    /// After an advert, the sound can be of another kind, whose moments last longer or shorter. Silence is one of those that follow.
    func testAnotherKindOfSoundAfterAnAdvert() throws {
        let clip = Clip(seconds: 4), frame = Data([0x0B, 0x77, 0, 0, 0x14, 0x40, 0x43, 0xE1]) + Data(repeating: 1, count: 760)
        var stream = Packer(), shape = Clip.Shape()
        stream.tables(map: 0x1000, [(0x1B, 0x100, Data()), (0x81, 0x101, Data())])
        for m in clip.pictures { stream.packet(of: 0x100, 0xE0, clip.annexB(m, true), shown: m.shown, decoded: m.time) }
        for n in 0..<110 { stream.packet(of: 0x101, 0xBD, frame, shown: Int64(n) * 2880) } // half a second less than the picture
        shape.numbers = (0x1100, 0x200, 0x201)
        clip.pack(shape, into: &stream)
        let film = try joined(stream.data), sound = film.tracks[1], first = try XCTUnwrap(sound.data.firstIndex(of: clip.sounds[0].data))
        XCTAssertGreaterThan(first, 110 + 20)
        XCTAssertEqual(Set(sound.lengths[110..<first]), [1024])
        XCTAssertEqual(sound.shown[first] - film.tracks[0].shown[120], Double(clip.sounds[0].time - clip.pictures[0].shown) / 90_000, accuracy: 0.0113)
    }

    /// Sound in pieces of its own, which say in a tag when they play.
    func testSoundInPiecesOfItsOwn() throws {
        let clip = Clip(seconds: 8)
        for clock in [0, 90_000 * 10, 1 << 33 - 90_000 * 2] as [Int64] {
            var shape = Clip.Shape()
            shape.clock = clock
            try check(joined(clip.packed(shape, hasSound: false), clip.loose(clock)), [clip], "\(clock)")
            // One of them is missing.
            var left = clip
            left.sounds.removeAll { $0.time / 90_000 == 3 }
            try check(joined(clip.packed(shape, hasSound: false), clip.loose(clock, missing: [3])), [left], "\(clock)")
        }
        // The clock jumps ahead by a few seconds, and only the picture's table says that something is new. Both have to agree on what that means.
        var stream = Packer(), shape = Clip.Shape()
        clip.cut(0..<4).pack(shape, hasSound: false, into: &stream)
        (shape.numbers, shape.clock) = ((0x1100, 0x200, 0x201), 90_000 * 11)
        clip.cut(4..<8).pack(shape, hasSound: false, into: &stream)
        let jumped = try joined(stream.data, clip.cut(0..<4).loose(90_000) + clip.cut(4..<8).loose(90_000 * 11)), sound = jumped.tracks[1], heard = sound.data.indices.filter { sound.data[$0] != silence }
        XCTAssertEqual(heard.count, clip.sounds.count)
        for (i, second) in [(130, 4), (229, 7)] {
            let apart = Double(clip.sounds[clip.sounds.firstIndex { $0.time >= second * 90_000 }!].time - clip.pictures[i].shown) / 90_000
            XCTAssertEqual(sound.shown[heard[clip.sounds.firstIndex { $0.time >= second * 90_000 }!]] - jumped.tracks[0].shown[i], apart, accuracy: 0.0113, "second \(second)")
        }
        // The picture can be in pieces of the newer kind. They share the clock.
        var reel = Reel.picture()
        reel.start = 15360 * 10
        let film = try joined(reel.inPieces, clip.loose(90_000 * 10 + 45_000))
        XCTAssertEqual(film.tracks[1].shown[0] - film.tracks[0].shown[0], 0.5 + 4000.0 / 90_000, accuracy: 0.0001)
        // Without a tag, nobody knows. Then it begins with the picture.
        let plain = try joined(reel.inPieces, clip.loose(nil))
        XCTAssertEqual(plain.tracks[1].shown[0], 0, accuracy: 0.0001)
        XCTAssertEqual(plain.tracks[1].data, clip.sounds.map(\.data))
    }

    func testSeveralLanguages() throws {
        let clip = Clip(), other = Clip(seed: 44)
        var stream = Packer()
        stream.tables(map: 0x1000, [(0x1B, 0x100, Data()), (0x0F, 0x101, Data([0x0A, 4]) + Data("eng".utf8) + Data([0])), (0x0F, 0x102, Data([0x0A, 4]) + Data("deu".utf8) + Data([0]))])
        for m in clip.pictures { stream.packet(of: 0x100, 0xE0, clip.annexB(m, true), shown: m.shown, decoded: m.time) }
        for (a, b) in zip(clip.sounds, other.sounds) { stream.packet(of: 0x101, 0xC0, Clip.adts(a.data), shown: a.time); stream.packet(of: 0x102, 0xC1, Clip.adts(b.data), shown: b.time) }
        let film = try joined(stream.data)
        XCTAssertEqual(film.tracks.map(\.data), [clip.pictures.map(\.inMP4), clip.sounds.map(\.data), other.sounds.map(\.data)])
        XCTAssertEqual(film.tracks.map(\.language), [0x55C4, 0x15C7, 0x10B5])
    }

    /// A recording can begin anywhere, and what is left of a moment of sound can look like the head of another.
    func testBeginsInTheMiddle() throws {
        let clip = Clip()
        var stream = Packer()
        stream.tables(map: 0x1000, [(0x1B, 0x100, Data()), (0x0F, 0x101, Data())])
        stream.packet(of: 0x101, 0xC0, Data([1, 2, 3, 0xFF, 0xF1, 0x4C, 0x80, 0x7F, 0xFF, 0xFE]) + Data(repeating: 5, count: 90), shown: clip.sounds[0].time)
        for m in clip.sounds { stream.packet(of: 0x101, 0xC0, Clip.adts(m.data), shown: m.time) }
        for m in clip.pictures[17...] { stream.packet(of: 0x100, 0xE0, clip.annexB(m, true), shown: m.shown, decoded: m.time) }
        let film = try joined(stream.data)
        // Nobody can decode a picture without the one it is made from.
        XCTAssertEqual(film.tracks[0].data, clip.pictures[30...].map(\.inMP4))
        XCTAssertEqual(film.tracks[1].data.suffix(clip.sounds.count - 1), clip.sounds.dropFirst().map(\.data)[...])
    }

    /// Settings can come in more than one unit, and in a later picture.
    func testSeveralSettings() throws {
        var clip = Clip()
        clip.extra = Data([0x68, 0x5A, 0x4E, 0x3C, 0xB2, 0x2C]) // the same as the one that is there, with the number 1
        let film = try joined(clip.packed())
        try check(film, [clip])
        XCTAssertEqual(film.tracks[0].kinds.count, 1)
        XCTAssertNotNil(film.tracks[0].kinds[0].range(of: clip.extra!))
        XCTAssertNotNil(film.tracks[0].kinds[0].range(of: Clip.usual[1]))
    }

    /// A server that gets the checksums of its tables wrong is odd, but its video is fine. Among good ones, a bad one is damaged.
    func testChecksumsOfTables() throws {
        let clip = Clip()
        var odd = Packer()
        odd.hasBadSums = true
        clip.pack(.init(), into: &odd)
        try check(joined(odd.data), [clip])
        var stream = Packer(), shape = Clip.Shape()
        clip.cut(0..<3).pack(shape, into: &stream)
        stream.hasBadSums = true
        stream.tables(map: shape.numbers.map, [(0x02, 0x300, Data()), (0x11, 0x301, Data())])
        stream.hasBadSums = false
        shape.clock += 90_000 * 3
        clip.cut(3..<6).pack(shape, into: &stream)
        try check(joined(stream.data), [clip])
    }

    /// What can happen to a packet on its way. One bad one must not cost more than the picture it belongs to.
    func testDamagedPackets() throws {
        var clip = Clip()
        clip.pictures[70].units = [Data([0x41, 0x9A]) + Data(repeating: 7, count: 900)] // several packets with the same in them
        let file = clip.packed(), packets = stride(from: 0, to: file.count, by: 188).map { file[$0..<$0 + 188] }
        func number(_ p: Data) -> Int { Int(p[p.startIndex + 1] & 31) << 8 | Int(p[p.startIndex + 2]) }
        /// One in the middle of a large packet, and which one that is.
        func victim(_ stream: Int, _ from: Int) throws -> (packet: Int, large: Int) {
            let ours = packets.indices.filter { number(packets[$0]) == stream }, isFirst = ours.map { packets[$0][packets[$0].startIndex + 1] & 0x40 != 0 }
            let i = try XCTUnwrap(ours.indices.dropLast().first { i in isFirst[...i].count { $0 } > from && !isFirst[i] && !isFirst[i + 1] })
            return (ours[i], isFirst[...i].count { $0 } - 1)
        }
        let picture = try victim(0x100, 40), sound = try victim(0x101, 20)
        XCTAssertFalse(clip.pictures[picture.large].isKey)
        var left = clip
        left.pictures.remove(at: picture.large)
        let rest = packets.indices.filter { number(packets[$0]) == 0x101 && $0 != sound.packet }.reduce(Data()) { d, i in d + packets[i].dropFirst(packets[i][packets[i].startIndex + 3] & 0x20 == 0 ? 4 : 5 + Int(packets[i][packets[i].startIndex + 4])) }
        let whole = clip.sounds.filter { rest.range(of: Clip.adts($0.data)) != nil }
        XCTAssertTrue([1, 2].contains(clip.sounds.count - whole.count), "\(clip.sounds.count) \(whole.count)")
        func stream(_ change: (Int, Data) -> [Data]) -> Data { packets.enumerated().reduce(Data()) { d, p in change(p.offset, p.element).reduce(d, +) } }
        func with(_ p: Data, _ at: Int, _ change: (inout UInt8) -> Void) -> Data { var p = p; change(&p[p.startIndex + at]); return p }

        // The standard allows to send some twice.
        try check(joined(stream { i, p in i % 5 == 2 ? [p, p] : [p] }), [clip], "some twice")
        for (name, change) in [("missing", { _ in [] }), ("scrambled", { [with($0, 3) { $0 |= 0x80 }] })] as [(String, (Data) -> [Data])] {
            let film = try joined(stream { i, p in i == picture.packet ? change(p) : [p] })
            XCTAssertEqual(film.tracks[0].data, left.pictures.map(\.inMP4), name)
            XCTAssertEqual(film.tracks[1].data, clip.sounds.map(\.data), name)
            XCTAssertEqual(film.tracks[0].shown.last!, clip.pictures.last.map { Double($0.shown - clip.pictures[0].shown) / 90_000 }!, accuracy: 0.0001, name)
            // A moment of sound that has lost a part would be a crack.
            let other = try joined(stream { i, p in i == sound.packet ? change(p) : [p] })
            XCTAssertEqual(other.tracks[0].data, clip.pictures.map(\.inMP4), name)
            XCTAssertEqual(other.tracks[1].data.filter { $0 != silence }, whole.map(\.data), name)
        }
        // A server that doesn't count at all isn't damaged, nor is one that also counts packets with nothing but a clock.
        try check(joined(stream { _, p in [with(p, 3) { $0 &= 0xF0 }] }), [clip], "always zero")
        var counts: [Int: UInt8] = [:]
        func next(_ p: Data) -> Data { counts[number(p), default: 0] &+= 1; return with(p, 3) { $0 = $0 & 0xF0 | counts[number(p)]! & 15 } }
        try check(joined(stream { i, p in [next(p)] + (i % 7 == 0 ? [next(Data([0x47, p[p.startIndex + 1] & 31, p[p.startIndex + 2], 0x20, 183, 0] + [UInt8](repeating: 0xFF, count: 182)))] : []) }), [clip], "clocks")
        // Whoever watches it should know why something is missing.
        for (data, isDamaged) in [(file, false), (stream { i, p in i == picture.packet ? [] : [p] }, true)] {
            var said: [String] = []
            try data.write(to: folder.appendingPathComponent("a.ts"))
            _ = try MP4Joiner.join([folder.appendingPathComponent("a.ts")], in: folder) { said.append($0) }
            XCTAssertEqual(said, isDamaged ? [JoinInput.damage] : [])
        }
        // Everything is protected, or only the sound. An MP4 without it would be a bad surprise.
        for ours in [[0x100, 0x101], [0x101]] { XCTAssertThrowsError(try joined(stream { _, p in ours.contains(number(p)) ? [with(p, 3) { $0 |= 0x80 }] : [p] })) { XCTAssertEqual($0 as? DownloadError, .protected) } }
    }

    // MARK: - Pictures that need a closer look

    /// As television sends them: the group before is still needed for some pictures that come after a key picture.
    func testOpenGroups() throws {
        var clip = Clip(seconds: 8)
        for i in clip.pictures.indices {
            clip.pictures[i].shown = Int64(i + (i % 30 == 0 ? 4 : i % 30 < 4 ? 0 : 1)) * 3000
            // Only the very first one stands alone in every respect. The others just say that they need nobody.
            if i % 30 == 0, i > 0 { clip.pictures[i].units[0].replaceSubrange(0..<2, with: [0x41, 0x88]) }
        }
        func leads(_ i: Int) -> Bool { (1...3).contains(i % 30) }
        let whole = try joined(clip.packed()), roles = clip.pictures.indices.map { $0 % 30 == 0 ? 0x60 : leads($0) ? 0x18 : 0x10 } as [UInt8]
        // Nothing is there before the first one, so nobody can decode those three.
        XCTAssertEqual(whole.tracks[0].data, clip.pictures.indices.filter { !(1...3).contains($0) }.map { clip.pictures[$0].inMP4 })
        XCTAssertEqual(whole.tracks[0].roles, [0x20] + roles.dropFirst(4))
        XCTAssertEqual(whole.tracks[0].isKey, clip.pictures.indices.filter { !(1...3).contains($0) }.map { $0 % 30 == 0 })
        // The same after an advert, and after a missing piece.
        var stream = Packer(), shape = Clip.Shape()
        Clip(seconds: 2, seed: 5, settings: Clip.large).pack(shape, into: &stream)
        shape.numbers = (0x1100, 0x200, 0x201); shape.missing = [4]
        clip.pack(shape, into: &stream)
        let film = try joined(stream.data).tracks[0], left = clip.pictures.indices.filter { $0 / 30 != 4 && !(1...3).contains($0) && !(151...153).contains($0) }
        XCTAssertEqual(film.data.dropFirst(60), left.map { clip.pictures[$0].inMP4 }[...])
        XCTAssertEqual(film.roles?.dropFirst(60), left.map { $0 == 0 || $0 == 150 ? 0x20 : roles[$0] }[...])
    }

    /// Some encoders send their settings with every picture. That doesn't make all of them key pictures.
    func testSettingsInFrontOfEveryPicture() throws {
        var clip = Clip()
        clip.settingsEverywhere = true
        let film = try joined(clip.packed())
        try check(film, [clip])
        XCTAssertEqual(film.tracks[0].isKey.filter { $0 }.count, 6)
    }

    /// Interlaced pictures can come as two fields, one with the odd lines and one with the even ones. An MP4 has both in one sample.
    func testPicturesOfTwoFields() throws {
        // When the first group is open, three pictures come after the key picture but are shown before it. Without the group before, both halves are useless.
        for (name, isApart, hasTime, isOpen) in [false, true].flatMap({ [("one packet", false, false, $0), ("two packets", true, true, $0), ("two packets, one time", true, false, $0)] }) {
            var stream = Packer(), expected: [Data] = [], clip = Clip(seconds: 4)
            clip.sounds.removeAll { $0.time > 90_000 * 4 }
            stream.tables(map: 0x1000, [(0x1B, 0x100, Data()), (0x0F, 0x101, Data())])
            for i in 0..<100 {
                let isKey = i % 25 == 0, time = Int64(i) * 3600, noise = { (seed: Int) in Data((0..<60).map { UInt8(truncatingIfNeeded: $0 * seed + i) | 1 }) }
                let a = Clip.field(isBottom: false, isKey: isKey, number: i % 25) + noise(3), b = Clip.field(isBottom: true, isKey: false, number: i % 25) + noise(5), mark = Data([0, 0, 0, 1])
                let one = mark + [9, 0xF0] + (isKey ? mark + Clip.interlaced[0] + mark + Clip.interlaced[1] : Data()) + mark + a, two = mark + [9, 0xF0] + mark + b
                let shown = isOpen ? time + (i == 0 ? 4 : i < 4 ? 0 : 1) * 3600 : time
                if isApart { stream.packet(of: 0x100, 0xE0, one, shown: shown, decoded: time); stream.packet(of: 0x100, 0xE0, two, shown: hasTime ? shown + 1800 : nil, decoded: hasTime ? time + 1800 : nil) } else { stream.packet(of: 0x100, 0xE0, one + two, shown: shown, decoded: time) }
                expected.append([a, b].reduce(Data()) { d, u in d + withUnsafeBytes(of: UInt32(u.count).bigEndian) { Data($0) } + u })
            }
            for m in clip.sounds { stream.packet(of: 0x101, 0xC0, Clip.adts(m.data), shown: m.time) }
            let film = try joined(stream.data)
            if isOpen {
                XCTAssertEqual(film.tracks[0].data, [expected[0]] + expected[4...], "\(name), open")
                continue
            }
            XCTAssertEqual(film.tracks[0].data, expected, name)
            XCTAssertEqual(film.tracks[0].lengths.dropLast(), [Int64](repeating: 3600, count: 99)[...], name)
            XCTAssertEqual(film.tracks[0].isKey, (0..<100).map { $0 % 25 == 0 }, name)
        }
    }

    /// Nobody can tell in which order pictures without a time are shown, if that isn't the order in which they come.
    func testPicturesWithoutATime() async throws {
        for isShuffled in [false, true] {
            var clip = Clip(), stream = Packer()
            if !isShuffled {
                for i in clip.pictures.indices { clip.pictures[i].shown = clip.pictures[i].time }
                for i in clip.sounds.indices { clip.sounds[i].time -= 4000 }
            }
            stream.tables(map: 0x1000, [(0x1B, 0x100, Data()), (0x0F, 0x101, Data())])
            for (i, m) in clip.pictures.enumerated() { stream.packet(of: 0x100, 0xE0, clip.annexB(m, true), shown: i % 5 == 0 ? m.shown : nil, decoded: i % 5 == 0 ? m.time : nil) }
            for m in clip.sounds { stream.packet(of: 0x101, 0xC0, Clip.adts(m.data), shown: m.time) }
            let url = folder.appendingPathComponent("a.ts")
            try stream.data.write(to: url)
            let result = try await Muxer.mux([.init(url: url, container: "ts", isVideo: true)], in: folder)
            XCTAssertEqual(result.lastPathComponent, isShuffled ? "output.ts" : "output.mp4")
            // The first few are guessed before anybody knows how far they are apart.
            if !isShuffled { try check(MP4Film(Data(contentsOf: result)), [clip], within: 0.0002) } else { XCTAssertEqual(try Data(contentsOf: result), stream.data) }
        }
    }

    // MARK: - What stays a stream

    /// Better a stream that VLC plays than an MP4 without its sound.
    func testWhatDoesNotFit() async throws {
        let clip = Clip()
        func stream(_ type: UInt8, _ about: Data = Data(), isLate: Bool = false) -> Data {
            var s = Packer()
            if isLate { clip.pack(.init(), into: &s) }
            s.tables(map: 0x1000, [(0x1B, 0x100, Data()), (0x0F, 0x101, Data()), (type, 0x102, about)])
            for m in clip.pictures { s.packet(of: 0x100, 0xE0, clip.annexB(m, true), shown: m.shown, decoded: m.time); s.packet(of: 0x102, 0xBD, Data(repeating: 9, count: 200), shown: m.time) }
            for m in clip.sounds { s.packet(of: 0x101, 0xC0, Clip.adts(m.data), shown: m.time) }
            return s.data
        }
        var said: [String] = []
        func mux(_ data: Data) async throws -> URL { let url = folder.appendingPathComponent("a.ts"); try data.write(to: url); said = []; return try await Muxer.mux([.init(url: url, container: "ts", isVideo: true)], in: folder) { said.append($0) } }
        // Loudspeakers that the head of each moment doesn't name, but something inside.
        let odd = clip.sounds.reduce(into: Packer()) { p, m in if m.time == clip.sounds[0].time { p.tables(map: 0x1000, [(0x0F, 0x101, Data())]) }; var a = Clip.adts(m.data); a[3] &= 0x3F; p.packet(of: 0x101, 0xC0, a, shown: m.time) }.data
        for (name, data) in [("MPEG-2", stream(0x02)), ("loudspeakers of its own", odd), ("LATM", stream(0x11)), ("DTS", stream(0x82)), ("Opus", stream(0x06, Data([5, 4]) + Data("Opus".utf8))), ("after an advert", stream(0x02, isLate: true))] {
            let result = try await mux(data)
            XCTAssertEqual(result.lastPathComponent, "output.ts", name)
            XCTAssertEqual(try Data(contentsOf: result), data, name)
            XCTAssertEqual(said, ["Not everything in this video fits into an MP4, so it stays a .ts file. VLC and IINA play it."], name)
        }
        // Subtitles and notes for the player aren't worth that.
        for (name, data) in [("ID3", stream(0x15)), ("subtitles", stream(0x06, Data([0x59, 0]))), ("where adverts go", stream(0x86))] {
            let result = try await mux(data)
            XCTAssertEqual(result.lastPathComponent, "output.mp4", name)
            try check(MP4Film(Data(contentsOf: result)), [clip], name)
            XCTAssertEqual(said, [], name)
        }
        // It can also be silent. Notes don't make sound, but something without a name might be some.
        func silent(_ type: UInt8) -> Data {
            var s = Packer()
            s.tables(map: 0x1000, [(0x1B, 0x100, Data()), (type, 0x102, Data())])
            for m in clip.pictures { s.packet(of: 0x100, 0xE0, clip.annexB(m, true), shown: m.shown, decoded: m.time); s.packet(of: 0x102, 0xBD, Data(repeating: 9, count: 20), shown: m.time) }
            return s.data
        }
        let quiet = try await mux(silent(0x15)), unsure = try await mux(silent(0x06))
        XCTAssertEqual([quiet.lastPathComponent, unsure.lastPathComponent], ["output.mp4", "output.ts"])
        // Most of it is something else, so an MP4 would be much shorter than the video.
        var rest = clip.packed()
        rest += Data((0..<rest.count / 4).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let half = try await mux(rest)
        XCTAssertEqual(half.lastPathComponent, "output.ts")
    }

    // MARK: - What must not hurt

    func testDamagedStreams() throws {
        var shape = Clip.Shape()
        shape.filler = 200
        let clip = Clip(seconds: 2), files = [clip.packed(shape), clip.packed(shape) + Clip(seconds: 1, settings: Clip.large).packed(), clip.loose(5)]
        var g = Generator(seed: 9), whole = 0, broken = 0
        func attempt(_ bad: Data, _ what: @autoclosure () -> String) throws {
            let began = Date()
            do { let film = try joined(bad); XCTAssertFalse(film.tracks.isEmpty, what()); whole += 1 } catch is DownloadError { broken += 1 }
            XCTAssertLessThan(Date().timeIntervalSince(began), 3, what())
        }
        for (n, file) in files.enumerated() {
            for end in stride(from: 0, to: file.count, by: file.count / 60) { try attempt(file.prefix(end), "file \(n) ends at \(end)") }
            for _ in 0..<250 {
                var bad = file, changes: [String] = []
                // Heads are where it hurts.
                for _ in 0..<Int.random(in: 1...30, using: &g) { let i = Int.random(in: 0..<bad.count / 188, using: &g) * 188 + Int.random(in: 0..<40, using: &g), b = UInt8.random(in: 0...255, using: &g); if i < bad.count { bad[i] = b; changes.append("\(i)=\(b)") } }
                try attempt(bad, "file \(n) with \(changes)")
            }
        }
        for _ in 0..<20 { try attempt(Data((0..<20_000).map { _ in UInt8.random(in: 0...255, using: &g) }), "noise") }
        XCTAssertGreaterThan(whole, 300)
        XCTAssertGreaterThan(broken, 20)
    }

    /// The decoder's settings come from outside, too. Whatever they claim, there has to be an error or a file.
    func testAbsurdSettings() throws {
        var g = Generator(seed: 12), whole = 0, clip = Clip(seconds: 1)
        clip.pictures = Array(clip.pictures[..<3]); clip.sounds = Array(clip.sounds[..<3])
        for n in 0..<1500 {
            clip.settings = n % 2 == 0 ? Clip.usual : Clip.large
            for _ in 0..<Int.random(in: 1...6, using: &g) { let i = Int.random(in: 1..<clip.settings[0].count, using: &g); clip.settings[0][i] = UInt8.random(in: 0...255, using: &g) }
            if (try? joined(clip.packed())) != nil { whole += 1 }
        }
        XCTAssertGreaterThan(whole, 100)
        // Pixels that are 65535 times as wide as they are high. They count as square, or there would be nothing to see.
        clip = Clip(seconds: 1, settings: [Clip.wide, Data([0x68, 0xCE, 0x0F, 0xC8])])
        let wide = try joined(clip.packed()).tracks[0]
        XCTAssertEqual([UInt8](wide.look.suffix(8)), [1, 64, 0, 0, 0, 180, 0, 0], "320 by 180")
        XCTAssertNotNil(wide.kinds[0].range(of: Data("pasp".utf8) + [0, 0, 0, 1, 0, 0, 0, 1]))
        // Settings that never get complete must not fill the memory.
        var stream = Packer()
        stream.tables(map: 0x1000, [(0x1B, 0x100, Data())])
        for i in 0..<2000 { stream.packet(of: 0x100, 0xE0, Data([0, 0, 1, 0x67, 0x64, 0, 0x1E]) + Data(repeating: UInt8(1 + i % 250), count: 100) + Data([UInt8(1 + i / 250)]), shown: Int64(i) * 3000) }
        XCTAssertThrowsError(try joined(stream.data))
    }

    // MARK: - What macOS makes of it

    /// Real pictures and real sound: a flash and a beep at every full second. After an advert and a missing piece, they still have to come together.
    func testMacOSPlaysItInStep() async throws {
        let advert = try await Clip.encoded(seconds: 3, width: 160, height: 120, in: folder), film = try await Clip.encoded(seconds: 9, width: 320, height: 180, in: folder)
        var stream = Packer(), shape = Clip.Shape()
        shape.clock = 90_000 * 20_000
        advert.pack(shape, into: &stream)
        shape = .init()
        shape.numbers = (0x1100, 0x200, 0x201); shape.clock = 1 << 33 - 90_000 * 2; shape.missing = [4]
        film.pack(shape, into: &stream)
        let input = folder.appendingPathComponent("input.ts")
        try stream.data.write(to: input)
        let result = try MP4Joiner.join([input], in: folder), (flashes, beeps, pictures) = try await Self.watch(result)
        XCTAssertEqual(pictures, advert.pictures.count + film.pictures.count { $0.piece != 4 })
        let shown = try await AVAssetImageGenerator(asset: AVURLAsset(url: result)).image(at: .zero).image
        XCTAssertEqual([shown.width, shown.height], [320, 180], "the shape of the film, not that of the advert")
        XCTAssertEqual(flashes.count, 11, "\(flashes)")
        for (n, second) in [0, 1, 2, 3, 4, 5, 6, 8, 9, 10, 11].enumerated() where n < flashes.count {
            XCTAssertEqual(flashes[n], Double(second), accuracy: 0.08)
            let beep = try XCTUnwrap(beeps.min { abs($0 - flashes[n]) < abs($1 - flashes[n]) })
            XCTAssertEqual(beep, flashes[n], accuracy: 0.03, "the beep at \(second)")
        }
        // Where a piece is missing, it is quiet. (The one before it has the first moment of the beep.)
        XCTAssertFalse(beeps.contains { $0 > 7.02 && $0 < 7.9 }, "\(beeps)")
        XCTAssertLessThanOrEqual(beeps.count, 12, "\(beeps)")
    }

    /// Sound that calls itself plain and at half the rate, as streams with few bytes to spare have it.
    func testTheUpperHalfOfTheSound() async throws {
        let clip = try await Clip.encoded(seconds: 3, width: 160, height: 120, format: kAudioFormatMPEG4AAC_HE, in: folder), film = try joined(clip.packed()), sound = film.tracks[1]
        XCTAssertEqual(sound.scale, 24000)
        // "There is more", the way Apple's own files say it.
        XCTAssertNotNil(sound.kinds[0].range(of: Data([0x56, 0xE5])), "it would sound as if behind a curtain")
    }

    /// What somebody sees and hears who plays it: when it gets bright, when it gets loud, and how many pictures there are.
    private static func watch(_ file: URL) async throws -> ([Double], [Double], Int) {
        let asset = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]), video = try await asset.loadTracks(withMediaType: .video), audio = try await asset.loadTracks(withMediaType: .audio)
        let isPlayable = try await asset.load(.isPlayable)
        XCTAssertTrue(isPlayable)
        var flashes: [Double] = [], beeps: [Double] = [], pictures = 0, was = false
        let eye = try AVAssetReader(asset: asset), seen = AVAssetReaderTrackOutput(track: video[0], outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        eye.add(seen); eye.startReading()
        while let s = seen.copyNextSampleBuffer() {
            guard let image = CMSampleBufferGetImageBuffer(s) else { continue }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            let isBright = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.load(fromByteOffset: CVPixelBufferGetBytesPerRowOfPlane(image, 0) * 40 + 40, as: UInt8.self) > 120
            CVPixelBufferUnlockBaseAddress(image, .readOnly)
            if isBright, !was { flashes.append(CMSampleBufferGetPresentationTimeStamp(s).seconds) }
            (was, pictures) = (isBright, pictures + 1)
        }
        XCTAssertEqual(eye.status, .completed, "\(String(describing: eye.error))")
        let ear = try AVAssetReader(asset: asset), heard = AVAssetReaderAudioMixOutput(audioTracks: audio, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true])
        ear.add(heard); ear.startReading()
        var last = -1.0
        while let s = heard.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(s) else { continue }
            let at = CMSampleBufferGetPresentationTimeStamp(s).seconds
            try block.dataBytes().withUnsafeBytes { for (i, v) in $0.bindMemory(to: Float.self).enumerated() where abs(v) > 0.2 { let t = at + Double(i) / 48000; if t - last > 0.3 { beeps.append(t) }; last = t } }
        }
        XCTAssertEqual(ear.status, .completed, "\(String(describing: ear.error))")
        return (flashes, beeps, pictures)
    }
}

// MARK: - A maker of transport streams

/// Puts large packets into small ones.
struct Packer {
    private(set) var data = Data()
    private var counters: [Int: UInt8] = [:]
    var hasBadSums = false

    mutating func add(_ d: Data) { data += d }

    private mutating func write(_ number: Int, _ all: Data) {
        var at = 0
        repeat {
            let n = min(184, all.count - at), room = 184 - n
            data += [0x47, (at == 0 ? 0x40 : 0) | UInt8(number >> 8), UInt8(number & 255), (room > 0 ? 0x30 : 0x10) | counters[number, default: 0] & 15]
            if room > 0 { data.append(UInt8(room - 1)); if room > 1 { data.append(0); data += Data(repeating: 0xFF, count: room - 2) } }
            data += all[(all.startIndex + at)..<(all.startIndex + at + n)]
            counters[number, default: 0] &+= 1
            at += n
        } while at < all.count
    }

    private func table(_ kind: UInt8, _ body: Data) -> Data {
        let n = body.count + 9, all = Data([kind, 0xB0 | UInt8(n >> 8), UInt8(n & 255), 0, 1, 0xC1, 0, 0]) + body
        let sum = all.reduce(UInt32.max) { sum, b in (0..<8).reduce(sum ^ UInt32(b) << 24) { s, _ in s & 1 << 31 != 0 ? s << 1 ^ 0x04C1_1DB7 : s << 1 } }
        return Data([0]) + all + withUnsafeBytes(of: (hasBadSums ? sum &+ 1 : sum).bigEndian) { Data($0) }
    }

    /// The table that says where the other one is, and the one that says what the numbers mean.
    mutating func tables(map: Int, _ streams: [(type: UInt8, number: Int, about: Data)], filler: Int = 0) {
        write(0, table(0, Data([0, 1, 0xE0 | UInt8(map >> 8), UInt8(map & 255)])))
        let about = filler == 0 ? Data() : (0..<filler / 100).reduce(Data()) { d, _ in d + [0x80, 98] + Data(repeating: 7, count: 98) }
        write(map, table(2, Data([0xE1, 0, 0xF0 | UInt8(about.count >> 8), UInt8(about.count & 255)]) + about + streams.reduce(Data()) { $0 + [$1.type, 0xE0 | UInt8($1.number >> 8), UInt8($1.number & 255), 0xF0 | UInt8($1.about.count >> 8), UInt8($1.about.count & 255)] + $1.about }))
    }

    mutating func packet(of number: Int, _ id: UInt8, _ body: Data, shown: Int64?, decoded: Int64? = nil) {
        func time(_ mark: UInt8, _ t: Int64) -> Data { let t = t & 0x1_FFFF_FFFF; return Data([mark << 4 | UInt8(t >> 30) << 1 | 1, UInt8(t >> 22 & 255), UInt8(t >> 15 & 127) << 1 | 1, UInt8(t >> 7 & 255), UInt8(t & 127) << 1 | 1]) }
        let head = shown.map { s in decoded == nil || decoded == s ? time(2, s) : time(3, s) + time(1, decoded!) } ?? Data(), n = body.count + head.count + 3
        write(number, Data([0, 0, 1, id]) + (id == 0xE0 || n > 65535 ? Data([0, 0]) : Data([UInt8(n >> 8), UInt8(n & 255)])) + Data([0x80, head.isEmpty ? 0 : head.count == 5 ? 0x80 : 0xC0, UInt8(head.count)]) + head + body)
    }

    mutating func padding() { data += [0x47, 0x1F, 0xFF, 0x10] + Data(repeating: 0xFF, count: 184) }
}

/// A picture and a sound that belong together, as an encoder hands them out.
struct Clip {
    struct Picture {
        /// In 90,000ths of a second. Servers cut a video where a picture stands on its own, which is about every second here.
        var time: Int64, shown: Int64, isKey: Bool, units: [Data], piece: Int
        var inMP4: Data { units.reduce(Data()) { d, u in d + withUnsafeBytes(of: UInt32(u.count).bigEndian) { Data($0) } + u } }
    }
    struct Sound { var time: Int64; var data: Data }
    /// How it is packed.
    struct Shape {
        var numbers = (map: 0x1000, picture: 0x100, sound: 0x101), clock: Int64 = 90_000, soundClock: Int64?, perPacket = 5, missing: Set<Int> = [], filler = 0, lead: Int64 = 0
        var splitsSound = false, hasPadding = false, hasDelimiters = true, disguise = Data()
    }
    var pictures: [Picture] = [], sounds: [Sound] = [], settings: [Data], extra: Data?, rate = 48000, settingsEverywhere = false
    /// What it is encrypted with, if it is.
    var lock: Lock?

    /// Made by a real encoder: 640 by 360, and 1280 by 720.
    static let usual = [hex("6764001eacd940a02ff970110000030001000003003c0f162d96"), hex("68e938f2c8b0")], large = [hex("6764001facd9405005bb0110000003001000000303c0f1831960"), hex("68ebe3cb22c0")]
    /// 320 by 180, but nobody has seen such pixels.
    static let wide = hex("674d400deca0a0cfcfffffff800088000003000800000301e078a14cb000")
    /// 320 by 384, whose pictures can come as two fields.
    static let interlaced = [hex("674d001ee560a0c284000003000400000300ca10"), hex("68ce3880")]
    /// The beginning of a slice that is a field. Those settings give its number four bits.
    static func field(isBottom: Bool, isKey: Bool, number: Int) -> Data {
        // The first block, what kind of slice it is, which settings it has, its number, that it is a field, and which one.
        let bits = "1" + (isKey ? "0001000" : "00110") + "1" + String(String(16 + number % 16, radix: 2).dropFirst()) + "1" + (isBottom ? "1" : "0") + "1111111"
        return Data([isKey ? 0x65 : 0x41]) + stride(from: 0, to: bits.count / 8 * 8, by: 8).map { UInt8(bits.dropFirst($0).prefix(8), radix: 2)! }
    }
    private static func hex(_ s: String) -> Data { Data(stride(from: 0, to: s.count, by: 2).map { UInt8(s.dropFirst($0).prefix(2), radix: 16)! }) }

    /// Thirty pictures in a second, some of which are shown later than they are decoded, and sound that begins a moment earlier.
    init(seconds: Int = 6, seed: UInt64 = 1, settings: [Data] = usual) {
        var g = Generator(seed: seed)
        self.settings = settings
        // No zeros, so that nothing looks like the mark between two units.
        func noise(_ range: Range<Int>) -> Data { Data((0..<Int.random(in: range, using: &g)).map { _ in UInt8.random(in: 1...255, using: &g) }) }
        for i in 0..<seconds * 30 {
            let isKey = i % 30 == 0
            pictures.append(Picture(time: Int64(i) * 3000, shown: Int64(i + [2, 5, 1, 0][i % 4]) * 3000, isKey: isKey, units: [Data(isKey ? [0x65, 0x88] : [0x41, 0x9A]) + noise(100..<900)] + (i % 7 == 0 ? [Data([0x41]) + noise(5..<50)] : []), piece: i / 30))
        }
        for time in stride(from: 4000, to: Int64(seconds) * 90_000, by: 1920) { sounds.append(Sound(time: time, data: noise(60..<300))) }
    }

    private init(_ pictures: [Picture], _ sounds: [Sound], _ settings: [Data], rate: Int) { (self.pictures, self.sounds, self.settings, self.rate) = (pictures, sounds, settings, rate) }

    func cut(_ seconds: Range<Int>) -> Clip {
        var c = self
        c.pictures = pictures.filter { seconds.contains($0.piece) }.map { var p = $0; p.piece -= seconds.lowerBound; p.time -= Int64(seconds.lowerBound) * 90_000; p.shown -= Int64(seconds.lowerBound) * 90_000; return p }
        c.sounds = sounds.filter { seconds.contains(Int($0.time / 90_000)) }.map { var s = $0; s.time -= Int64(seconds.lowerBound) * 90_000; return s }
        return c
    }

    func annexB(_ p: Picture, _ hasDelimiter: Bool) -> Data {
        let units = (hasDelimiter ? [Data([0x09, 0xF0])] : []) + (p.isKey || settingsEverywhere ? settings + [extra].compactMap { p.time > 0 ? $0 : nil } : []) + p.units.map { lock?.unit($0) ?? $0 }
        return units.enumerated().reduce(Data()) { $0 + ($1.offset < 2 ? [0, 0, 0, 1] : [0, 0, 1]) + $1.element }
    }

    static func adts(_ d: Data, rate: Int = 48000) -> Data {
        let n = d.count + 7, index: UInt8 = rate == 48000 ? 3 : 6
        return Data([0xFF, 0xF1, 0x40 | index << 2, 0x80 | UInt8(n >> 11), UInt8(n >> 3 & 255), UInt8(n & 7) << 5 | 0x1F, 0xFC]) + d
    }

    private func moment(_ d: Data) -> Data { let a = Self.adts(d, rate: rate); return lock?.sound(a, clear: 23) ?? a }

    func packed(_ shape: Shape = .init(), hasPicture: Bool = true, hasSound: Bool = true) -> Data {
        var p = Packer()
        pack(shape, hasPicture: hasPicture, hasSound: hasSound, into: &p)
        return p.data
    }

    /// In pieces of a second, each with its own tables, as servers do it.
    func pack(_ shape: Shape, hasPicture: Bool = true, hasSound: Bool = true, into p: inout Packer) {
        var left = Data()
        for second in 0...max(pictures.last!.piece, Int((sounds.last?.time ?? 0) / 90_000)) where !shape.missing.contains(second) {
            p.add(shape.disguise)
            let picture: (type: UInt8, number: Int, about: Data) = (lock == nil ? 0x1B : 0xDB, shape.numbers.picture, Data()), sound: (type: UInt8, number: Int, about: Data) = (lock == nil ? 0x0F : 0xCF, shape.numbers.sound, Data())
            p.tables(map: shape.numbers.map, (hasPicture ? [picture] : []) + (hasSound ? [sound] : []), filler: shape.filler)
            var all: [(at: Int64, write: (inout Packer) -> Void)] = []
            if hasPicture { for m in pictures where m.piece == second { all.append((m.time, { $0.packet(of: shape.numbers.picture, 0xE0, annexB(m, shape.hasDelimiters), shown: m.shown + shape.clock, decoded: m.time + shape.clock) })) } }
            let list = hasSound ? sounds.filter { Int($0.time / 90_000) == second } : []
            for i in stride(from: 0, to: list.count, by: shape.perPacket) {
                let some = list[i..<min(list.count, i + shape.perPacket)]
                var body = left + some.reduce(Data()) { $0 + moment($1.data) }
                left = Data()
                if shape.splitsSound, i + shape.perPacket < list.count { left = body.suffix(33); body = body.dropLast(33) }
                all.append((some.first!.time - shape.lead, { [body] in $0.packet(of: shape.numbers.sound, 0xC0, body, shown: some.first!.time + (shape.soundClock ?? shape.clock)) }))
            }
            for one in all.sorted(by: { $0.at < $1.at }) { one.write(&p); if shape.hasPadding { p.padding() } }
        }
    }

    /// Just the sound, in pieces of a second with a tag in front that says when they play.
    func loose(_ clock: Int64?, missing: Set<Int> = []) -> Data {
        (0...Int(sounds.last!.time / 90_000)).filter { !missing.contains($0) }.reduce(into: Data()) { d, second in
            let list = sounds.filter { Int($0.time / 90_000) == second }
            if let clock {
                let time = (list[0].time + clock) & 0x1_FFFF_FFFF, frame = Data("com.apple.streaming.transportStreamTimestamp\0".utf8) + withUnsafeBytes(of: time.bigEndian) { Data($0) }
                d += Data("ID3".utf8) + Data([4, 0, 0, 0, 0, 0, UInt8(frame.count + 10)])
                d += Data("PRIV".utf8) + Data([0, 0, 0, UInt8(frame.count), 0, 0]) + frame
            }
            d += list.reduce(Data()) { $0 + moment($1.data) }
        }
    }

    /// Made by this Mac's own encoder: a flash and a beep of a tenth of a second at every full second.
    static func encoded(seconds: Int, width: Int, height: Int, format: AudioFormatID = kAudioFormatMPEG4AAC, isNoisy: Bool = false, in folder: URL) async throws -> Clip {
        let file = folder.appendingPathComponent(UUID().uuidString + ".mp4"), writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let eye = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 30]])
        let ear = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: format, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: format == kAudioFormatMPEG4AAC ? 128_000 : 48_000])
        let pictures = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: eye, sourcePixelBufferAttributes: nil)
        writer.add(eye); writer.add(ear)
        guard writer.startWriting() else { throw XCTSkip("this Mac can't encode") }
        writer.startSession(atSourceTime: .zero)
        var pcm = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0), about: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &pcm, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &about)
        // The writer lets one of them wait until the other has caught up.
        var p = 0, a = 0, noise = Generator(seed: 17)
        while p < seconds * 30 || a < seconds * 30 {
            var isBusy = false
            if p < seconds * 30, eye.isReadyForMoreMediaData {
                var buffer: CVPixelBuffer?
                CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
                CVPixelBufferLockBaseAddress(buffer!, [])
                memset(CVPixelBufferGetBaseAddress(buffer!)!, p % 30 < 3 ? 235 : 20, CVPixelBufferGetDataSize(buffer!))
                if isNoisy { for i in stride(from: 0, to: CVPixelBufferGetDataSize(buffer!) - 8, by: 8) { CVPixelBufferGetBaseAddress(buffer!)!.storeBytes(of: noise.next(), toByteOffset: i, as: UInt64.self) } }
                CVPixelBufferUnlockBaseAddress(buffer!, [])
                pictures.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(p), timescale: 30))
                (p, isBusy) = (p + 1, true)
                if p == seconds * 30 { eye.markAsFinished() }
            }
            if a < seconds * 30, ear.isReadyForMoreMediaData {
                var tone = [Float](repeating: 0, count: 3200), block: CMBlockBuffer?, sample: CMSampleBuffer?
                if a % 30 < 3 { for n in 0..<1600 { let v = 0.6 * sin(Float(a * 1600 + n) * 2 * .pi * 1000 / 48000); tone[2 * n] = v; tone[2 * n + 1] = v } }
                CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 12800, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: 12800, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
                tone.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: 12800) }
                CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: about!, sampleCount: 1600, presentationTimeStamp: CMTime(value: CMTimeValue(a * 1600), timescale: 48000), packetDescriptions: nil, sampleBufferOut: &sample)
                ear.append(sample!)
                (a, isBusy) = (a + 1, true)
                if a == seconds * 30 { ear.markAsFinished() }
            }
            if !isBusy { try await Task.sleep(for: .milliseconds(2)) }
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw XCTSkip("this Mac can't encode") }

        // Out of the MP4 again, into what goes into a stream.
        let film = try MP4Film(moovFirst(Data(contentsOf: file))), video = film.tracks.first { $0.isPicture }!, audio = film.tracks.first { !$0.isPicture }!
        let kind = [UInt8](video.kinds[0]), at = video.kinds[0].range(of: Data("avcC".utf8))!.upperBound, one = Int(kind[at + 6]) << 8 | Int(kind[at + 7]), two = Int(kind[at + 9 + one]) << 8 | Int(kind[at + 10 + one])
        let settings = [Data(kind[(at + 8)..<(at + 8 + one)]), Data(kind[(at + 11 + one)..<(at + 11 + one + two)])]
        var clock = 0.0
        let decoded = video.lengths.map { l in defer { clock += Double(l) / Double(video.scale) }; return clock }, early = zip(video.shown, decoded).map { $0 - $1 }.min()!
        var piece = -1
        let list = zip(video.data, zip(video.shown, decoded)).enumerated().map { i, m -> Picture in
            if video.isKey[i] { piece += 1 }
            var units: [Data] = [], d = m.0[...]
            while d.count > 4 { let n = d.prefix(4).reduce(0) { $0 << 8 | Int($1) }; units.append(Data(d.dropFirst(4).prefix(n))); d = d.dropFirst(4 + n) }
            return Picture(time: Int64(((m.1.1 + early) * 90_000).rounded()), shown: Int64((m.1.0 * 90_000).rounded()), isKey: video.isKey[i], units: units, piece: piece)
        }
        return Clip(list, zip(audio.data, audio.shown).filter { $1 >= 0 }.map { Sound(time: Int64(($1 * 90_000).rounded()), data: $0) }, settings, rate: audio.scale == 48000 && format != kAudioFormatMPEG4AAC ? 24000 : audio.scale)
    }

    /// The strict reader wants the tables first, and nothing else in between.
    private static func moovFirst(_ d: Data) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), folder = url.appendingPathExtension("d")
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try d.write(to: url)
        return try Data(contentsOf: MP4Joiner.join([url], in: folder))
    }
}

private func XCTAssertEqual(_ a: Int, _ b: Int, accuracy: Int, line: UInt = #line) { XCTAssertTrue(abs(a - b) <= accuracy, "\(a) is not \(b)", line: line) }

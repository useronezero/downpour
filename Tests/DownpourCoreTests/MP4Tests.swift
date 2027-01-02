import AVFoundation
import XCTest
@testable import DownpourCore

final class MP4Tests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("mp4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    // MARK: - What has to work

    func testJoinsPictureAndSound() throws {
        let picture = Reel.picture(), sound = Reel.sound()
        for (a, x) in [("ordinary", picture.ordinary), ("in pieces", picture.inPieces)] { for (b, y) in [("ordinary", sound.ordinary), ("in pieces", sound.inPieces)] {
            let film = try joined(x, y)
            XCTAssertEqual(film.tracks.count, 2)
            try check(film.tracks[0], picture, "picture \(a), sound \(b)")
            try check(film.tracks[1], sound, "picture \(a), sound \(b)")
            XCTAssertEqual(film.seconds, 12, accuracy: 0.03)
        } }
        // It doesn't matter which comes first, or whether both are in one file.
        try check(joined(sound.inPieces, picture.ordinary).tracks[0], picture)
        try check(joined(sound.inPieces).tracks[0], sound)
        try check(joined(picture.inPieces).tracks[0], picture)
        let both = try joined(Reel.both(picture, sound))
        try check(both.tracks[0], picture); try check(both.tracks[1], sound)
        // Sound and picture lie close together, so that it plays while it is being copied.
        let film = try joined(picture.inPieces, sound.inPieces), order = film.order
        XCTAssertGreaterThan(order.count, 40)
        XCTAssertTrue(zip(order, order.dropFirst()).allSatisfy { $0 != $1 }, "\(order)")
        XCTAssertEqual(film.boxes, ["ftyp", "moov", "mdat"], "the tables come first")
    }

    func testManyWaysToMakeAFile() throws {
        let shapes: [(String, (inout Reel) -> Void)] = [
            ("numbers of eight bytes", { $0.isLong = true }), ("tables at the end", { $0.tablesLast = true }), ("a chunk for each", { $0.perPiece = 1 }), ("one large chunk", { $0.perPiece = 1000 }), ("only what differs", { $0.isTerse = true }),
            ("defaults in the header", { $0.isTerse = true; $0.usualInHeader = true }), ("counted from the start of the file", { $0.usesOldPlaces = true }), ("other boxes in between", { $0.isPadded = true }), ("some other track first", { $0.id = 7; $0.hasOther = true }), ("without times", { $0.hasTimes = false }),
        ]
        for (name, shape) in shapes {
            var picture = Reel.picture(), sound = Reel.sound()
            shape(&picture); shape(&sound)
            for (x, y) in [(picture.ordinary, sound.ordinary), (picture.inPieces, sound.inPieces)] {
                let film = try joined(x, y)
                try check(film.tracks[0], picture, name); try check(film.tracks[1], sound, name)
            }
        }
    }

    func testSoundAndPictureStayInStep() throws {
        // Pictures that are decoded in another order than they are shown, as H.264 does it.
        var picture = Reel.picture(), sound = Reel.sound()
        for i in picture.moments.indices { picture.moments[i].shift = [2, 5, 1, 0][i % 4] * 512 }
        // The first picture comes a blink after the sound. Nobody should see a black one before it.
        let plain = try joined(picture.inPieces, sound.inPieces)
        try check(plain.tracks[0], picture, moved: -2.0 / 30); try check(plain.tracks[1], sound, moved: -2.0 / 30)
        XCTAssertEqual(try XCTUnwrap(plain.tracks[0].shown.min()), 0, accuracy: 0.0001)
        // The usual way to make up for that, and for the silence that encoders put in front of sound.
        picture.edits = [(12_000, 1024)]; sound.edits = [(12_000, 1024)]
        for (x, y) in [(picture.ordinary, sound.ordinary), (picture.inPieces, sound.inPieces)] {
            let film = try joined(x, y)
            try check(film.tracks[0], picture); try check(film.tracks[1], sound)
            XCTAssertEqual(film.tracks[1].shown[1], 0, accuracy: 0.0001, "sound begins with its second moment")
            XCTAssertEqual(try XCTUnwrap(film.tracks[0].shown.min()), 0, accuracy: 0.0001)
        }
        // One of them starts later. An edit list can say so, and so can the first piece.
        for late in [0.5, 7.25] {
            for isPicture in [true, false] {
                var a = Reel.picture(), b = Reel.sound()
                if isPicture { a.edits = [(Int64(late * 1000), -1), (0, 0)] } else { b.edits = [(Int64(late * 1000), -1), (0, 0)] }
                for (x, y) in [(a.ordinary, b.ordinary), (a.inPieces, b.inPieces)] { let film = try joined(x, y); try check(film.tracks[0], a); try check(film.tracks[1], b) }
                a.edits = []; b.edits = []
                if isPicture { a.start = Int64(late * 15360) } else { b.start = Int64(late * 48000) }
                let film = try joined(a.inPieces, b.inPieces)
                try check(film.tracks[0], a); try check(film.tracks[1], b)
                XCTAssertEqual(film.tracks[isPicture ? 0 : 1].shown[0], late, accuracy: 0.0001)
                XCTAssertEqual(film.tracks[isPicture ? 1 : 0].shown[0], 0, accuracy: 0.0001)
            }
        }
        // Counted from when the broadcast began. Both move by the same amount.
        var a = Reel.picture(), b = Reel.sound()
        a.start = 15360 * 1_700_000_000 + 7680; b.start = 48000 * 1_700_000_000
        for from in [[], [(Int64(0), Int64(1024))]] {
            b.edits = from
            let film = try joined(a.inPieces, b.inPieces)
            XCTAssertEqual(film.tracks[0].shown[0] - film.tracks[1].shown[0], 0.5 + (from.isEmpty ? 0 : 1024.0 / 48000), accuracy: 0.0001)
            XCTAssertEqual(film.seconds, 12.5, accuracy: 0.03)
        }
    }

    /// Nobody wants to look at nothing for as long as a stream had been running when it was recorded.
    func testBothBeginLate() throws {
        for late in [3, 8, 100_000] as [Int64] {
            var picture = Reel.picture(), sound = Reel.sound()
            picture.start = late * 15360 + 7680; sound.start = late * 48000
            let film = try joined(picture.inPieces, sound.inPieces)
            XCTAssertEqual(film.tracks[1].shown[0], 0, accuracy: 0.0001)
            XCTAssertEqual(film.tracks[0].shown[0], 0.5, accuracy: 0.0001)
            XCTAssertEqual(film.seconds, 12.5, accuracy: 0.03)
        }
    }

    /// Picture and sound in the same pieces. A table that doesn't say where its data begins means: after that of the table before.
    func testTwoTablesInFrontOfAPiece() throws {
        for (usesOffsets, isOldStyle) in [(true, false), (false, true), (false, false)] {
            for isTerse in [false, true] {
                var picture = Reel.picture(), sound = Reel.sound(count: 720)
                sound.moments = sound.moments.map { var m = $0; m.data = Data(repeating: 7, count: 40); return m }
                (picture.isTerse, sound.isTerse) = (isTerse, isTerse)
                for (a, b) in [(picture, sound), (sound, picture)] {
                    let film = try joined(Reel.together(a, b, usesOffsets: usesOffsets, isOldStyle: isOldStyle))
                    try check(film.tracks[0], picture, "\(usesOffsets) \(isOldStyle)"); try check(film.tracks[1], sound, "\(usesOffsets) \(isOldStyle)")
                }
            }
        }
    }

    /// As Microsoft's packagers count: ten million ticks in a second. After four minutes, that takes more than 32 bits.
    func testAGapOnAFineClock() throws {
        var picture = Reel.picture(count: 2000), sound = Reel.sound(count: 2000)
        for i in picture.moments.indices { picture.moments[i].time = Int64(i) * 3072; picture.moments[i].length = 3072 }
        sound.scale = 10_000_000; sound.missing = [70]
        for i in sound.moments.indices { sound.moments[i].time = Int64(i) * 2_000_000; sound.moments[i].length = 2_000_000 }
        let film = try joined(picture.inPieces, sound.inPieces)
        try check(film.tracks[1], sound)
        XCTAssertEqual(film.tracks[1].edits.map(\.from), [0, -1, 70 * 20 * 2_000_000])
        XCTAssertEqual(film.seconds, 400, accuracy: 0.03)
    }

    func testMissingPieces() throws {
        // What comes after the gap stays where it was. The last picture remains, and sound pauses.
        for isPicture in [true, false] {
            var picture = Reel.picture(), sound = Reel.sound()
            if isPicture { picture.missing = [3, 4, 9] } else { sound.missing = [2, 20, 21] }
            let film = try joined(picture.inPieces, sound.inPieces)
            try check(film.tracks[0], picture); try check(film.tracks[1], sound)
            XCTAssertEqual(film.seconds, 12, accuracy: 0.03)
            XCTAssertEqual(film.tracks[1].edits.filter { $0.from < 0 }.count, isPicture ? 0 : 2, "macOS only keeps silent when an edit list says so")
        }
        // At the end, there is nothing left to wait for.
        var picture = Reel.picture()
        picture.missing = [35]
        try check(joined(picture.inPieces, Reel.sound().inPieces).tracks[0], picture)
    }

    /// One bad piece is no reason to lose what comes after it, and certainly not to lose it without a word.
    func testDamagedPieces() throws {
        let picture = Reel.picture(size: 100..<400), whole = picture.inPieces, starts = whole.ranges(of: Data("moof".utf8)).map { $0.lowerBound - 4 } + [whole.count]
        func harmed(_ which: Set<Int>, _ harm: (Data) -> Data) -> Data { (0..<starts.count - 1).reduce(whole[..<starts[0]]) { d, n in let p = Data(whole[starts[n]..<starts[n + 1]]); return d + (which.contains(n) ? harm(p) : p) } }
        let noise: (Data) -> Data = { Data($0.enumerated().map { $0.offset > 3 ? $0.element ^ 0x5A : $0.element }) }
        for (name, harm, isLost) in [("cut short", { $0.prefix($0.count * 3 / 5) }, true), ("the beginning twice", { $0.prefix(900) + $0 }, false), ("noise", noise, true), ("nothing but zeros", { Data(count: $0.count) }, true)] as [(String, (Data) -> Data, Bool)] {
            var left = picture
            if isLost { left.missing = [7] }
            let film = try joined(harmed([7], harm), Reel.sound().inPieces)
            try check(film.tracks[0], left, name)
            XCTAssertEqual(film.seconds, 12, accuracy: 0.03, name)
        }
        // The user gets to know, and nothing is said when all is well.
        var said: [String] = []
        for bad in [[], [7]] as [Set<Int>] {
            let file = folder.appendingPathComponent("said.mp4")
            try harmed(bad, noise).write(to: file)
            _ = try MP4Joiner.join([file], in: folder) { said.append($0) }
        }
        XCTAssertEqual(said, ["Some pieces of this video are damaged, so there are short gaps."])
        // If it is a lot, that isn't a video any more.
        XCTAssertThrowsError(try joined(harmed(Set(18..<36), noise), Reel.sound().inPieces)) { XCTAssertEqual($0 as? DownloadError, .damaged) }
        XCTAssertThrowsError(try joined(harmed(Set(stride(from: 3, to: 36, by: 5)), noise), Reel.sound().inPieces)) { XCTAssertEqual($0 as? DownloadError, .damaged) }
    }

    func testAdvertsInBetween() throws {
        // Another size, another clock that starts anew, and then the video goes on.
        let film = Reel.picture()
        var advert = Reel.picture(count: 50, seed: 7), rest = Reel.picture(count: 60, seed: 8)
        advert.scale = 25_000; advert.kind = Reel.entry("avc1", Data("other".utf8))
        for i in advert.moments.indices { advert.moments[i].time = Int64(i) * 1000; advert.moments[i].length = 1000 }
        rest.start = 15360 * 12
        let track = try joined(film.inPieces + advert.inPieces + rest.inPieces, Reel.sound().inPieces).tracks[0]
        XCTAssertEqual(track.data, (film.moments + advert.moments + rest.moments).map(\.data))
        XCTAssertEqual(track.kinds, [film.kind, advert.kind])
        XCTAssertEqual(track.kindOf, [Int](repeating: 0, count: 360) + [Int](repeating: 1, count: 50) + [Int](repeating: 0, count: 60))
        XCTAssertEqual(track.shown[360], 12, accuracy: 0.001)
        XCTAssertEqual(track.shown[410], 14, accuracy: 0.001)
        XCTAssertEqual(track.shown[411] - track.shown[410], 1.0 / 30, accuracy: 0.001)
        // An advert in front of it. Everything is shown in the shape of the first kind, so that has to be the film's.
        advert.size = (640, 480)
        let late = try joined(advert.inPieces + film.inPieces, Reel.sound().inPieces).tracks[0]
        XCTAssertEqual(late.kinds, [film.kind, advert.kind])
        XCTAssertEqual(late.kindOf, [Int](repeating: 1, count: 50) + [Int](repeating: 0, count: 360))
        XCTAssertEqual(late.look.suffix(8), be([1920 << 16, 1080 << 16] as [UInt32]))
        // Many players can only open a file whose first description fits to its first picture.
        advert.kind = Reel.entry("hev1", Data("other".utf8))
        XCTAssertEqual(try joined(advert.inPieces + film.inPieces, Reel.sound().inPieces).tracks[0].kinds, [advert.kind, film.kind])
        // Pieces that overlap a little: time never goes backwards, and what follows is in its place.
        var second = Reel.picture(count: 60, seed: 9)
        second.start = 15360 * 12 - 1024
        let overlapping = try joined(film.inPieces + second.inPieces.dropFirst(second.head.count), Reel.sound().inPieces).tracks[0]
        XCTAssertEqual(overlapping.data.count, 420)
        XCTAssertEqual(overlapping.shown[419], 12 + 57.0 / 30, accuracy: 0.001)
    }

    /// Sound with real settings. For this kind, the joiner knows what silence looks like.
    private let aac: Data = { let settings = Data([3, 25, 0, 0, 0, 4, 17, 0x40, 0x15]) + Data(count: 11) + Data([5, 2, 0x11, 0x90, 6, 1, 2]); return Reel.entry("mp4a", el("esds", Data(count: 4), settings)) }()

    /// Picture and sound in the same pieces, and somewhere a stretch that only has a picture: a logo, or an advert without sound.
    private struct Stretch {
        var picture: Reel, sound: Reel? = nil, pieces: Data

        /// Six seconds with both.
        static func film(_ seed: UInt64, clock: Int64 = 0, kind: Data? = nil) -> Stretch {
            var picture = Reel.picture(count: 180, seed: seed), sound = Reel.sound(count: 282, seed: seed + 50)
            picture.start = clock * 15360; sound.start = clock * 48000
            if let kind { sound.kind = kind }
            return Stretch(picture: picture, sound: sound, pieces: Reel.together(picture, sound, usesOffsets: true, isOldStyle: false))
        }
        /// Three seconds without sound.
        static func silent(_ seed: UInt64, clock: Int64 = 0, id: UInt32 = 1) -> Stretch {
            var picture = Reel.picture(count: 90, seed: seed)
            picture.start = clock * 15360; picture.id = id; picture.kind = Reel.entry("avc1", Data("other".utf8))
            return Stretch(picture: picture, pieces: picture.inPieces)
        }
        /// The same, but the front says that there is sound.
        static func empty(_ seed: UInt64) -> Stretch {
            var s = silent(seed), nothing = Reel.sound(count: 1)
            nothing.moments = []
            s.pieces = Reel.together(s.picture, nothing, usesOffsets: true, isOldStyle: false)
            return s
        }
        /// Its clock begins anew, and nothing else says so.
        var again: Stretch { var s = self; s.pieces = Data(pieces.dropFirst(picture.head.count)); return s }
        var seconds: Double { max(Self.end(picture), sound.map(Self.end) ?? 0) }
        private static func end(_ r: Reel) -> Double { let last = r.moments.last!; return Double(last.time + last.length) / Double(r.scale) }
    }

    /// What belongs together has to stay together, and one stretch comes after the other.
    private func check(_ all: [Stretch], _ name: String, line: UInt = #line) throws {
        let film = try joined(all.reduce(Data()) { $0 + $1.pieces }), picture = film.tracks[0], sound = film.tracks[1], silence = MP4Joiner.silence(for: 2)!
        let heard = sound.data.indices.filter { sound.data[$0] != silence }
        XCTAssertEqual(picture.data, all.flatMap { $0.picture.moments.map(\.data) }, name, line: line)
        XCTAssertEqual(heard.map { sound.data[$0] }, all.flatMap { ($0.sound?.moments ?? []).map(\.data) }, name, line: line)
        var p = 0, s = 0, begin = 0.0, late = 0.0, other = 0.0
        for stretch in all {
            for m in stretch.picture.moments { late = max(late, abs(picture.shown[p] - begin - Double(m.time) / 15360)); p += 1 }
            for m in stretch.sound?.moments ?? [] { other = max(other, abs(sound.shown[heard[s]] - begin - Double(m.time) / 48000)); s += 1 }
            begin += stretch.seconds
        }
        XCTAssertLessThan(late, 0.0001, "\(name): the picture", line: line)
        // Silence can only be as long as a whole number of moments.
        XCTAssertLessThan(other, heard.count < sound.data.count ? 0.0113 : 0.0001, "\(name): the sound", line: line)
        XCTAssertEqual(film.seconds, begin, accuracy: 0.03, name, line: line)
    }

    func testStretchesWithoutSound() throws {
        let one = Stretch.film(1), two = Stretch.film(2), three = Stretch.film(3), logo = Stretch.silent(7), other = Stretch.silent(8)
        try check([logo, one], "in front")
        try check([one, logo, two], "in the middle")
        try check([one, logo], "at the end")
        try check([logo, other, one], "two in front")
        try check([one, logo, other, two, logo, three], "two of them, and one more")
        try check([one, logo, logo.again, logo.again, two], "the same again and again")
        try check([logo, logo.again, one], "the same again, in front")
        try check([one, Stretch.silent(7, id: 2), two], "the number of the sound is that of a picture now")
        try check([one, logo, Stretch.film(2, clock: 6)], "the film’s clock goes on")
        try check([one, Stretch.silent(7, clock: 6), Stretch.film(2, clock: 9)], "all clocks go on")
        try check([Stretch.empty(7), one, Stretch.empty(8), two], "sound that never comes")
        try check([Stretch.film(1, kind: aac), logo, Stretch.film(2, kind: aac)], "silence that is filled in")
    }

    /// Stretches of every kind in any order, with a picture, with sound or with both, and clocks that go on, jump or begin anew. Where everything belongs is easy to say:
    /// a header, or a clock that is another one, begins a part, and that comes right after what was there before.
    func testAnyStretchesInAnyOrder() throws {
        let silence = MP4Joiner.silence(for: 2)!
        var g = Generator(seed: 11)
        for round in 0..<120 {
            var file = Data(), turns: [Int] = [], eye: [Data: Double] = [:], ear: [Data: Double] = [:], last = (hasPicture: false, hasSound: false), form = 0, clock = 0.0, base = 0.0, end = 0.0, story = ""
            for n in 0..<Int.random(in: 2...7, using: &g) {
                var picture = Reel.picture(count: 30 * Int.random(in: 1...3, using: &g), seed: UInt64(round * 100 + n)), sound = Reel.sound(count: 47 * picture.moments.count / 30, seed: UInt64(round * 100 + n + 50))
                let now = [(true, true), (true, false), (true, true), (false, true)].randomElement(using: &g)!, isSaid = Bool.random(using: &g), isMarked = n > 0 && Bool.random(using: &g)
                // The first stretch has a picture, and the last one both.
                let (hasPicture, hasSound) = n == 0 ? (true, now.1) : now, step = [0, 0, -clock, 3, 40, 90, 5000].randomElement(using: &g)!, hasFront = n == 0 || last != (hasPicture, hasSound) || Bool.random(using: &g)
                clock += n == 0 ? 7 : step
                sound.kind = aac
                picture.start = Int64((clock * 15360).rounded()); sound.start = Int64((clock * 48000).rounded())
                if !hasPicture { picture.moments = [] }
                if !hasSound { sound.moments = [] }
                // A header can also name what doesn't come. Without one, the numbers of the tracks stay the same.
                if hasFront { form = hasPicture && hasSound || isSaid ? 0 : hasPicture ? 1 : 2 }
                let all = form == 0 ? Reel.together(picture, sound, usesOffsets: true, isOldStyle: false) : form == 1 ? picture.inPieces : sound.inPieces
                if isMarked { turns.append(file.count) }
                file += hasFront ? all : all[(all.range(of: Data("moof".utf8))!.lowerBound - 4)...]
                let isNew = hasFront || step < -1 || step > (isMarked ? 0.5 : 60)
                if isNew { base = end - clock }
                for m in picture.moments { eye[m.data] = base + clock + Double(m.time) / 15360 }
                for m in sound.moments { ear[m.data] = base + clock + Double(m.time) / 48000 }
                let length = max(Double(picture.moments.count) / 30, Double(sound.moments.count) * 1024 / 48000)
                story += " \(hasPicture ? "p" : "")\(hasSound ? "s" : "")\(hasFront ? " with a front" : "")\(isMarked ? " at a turn" : "") at \(clock),"
                end = max(isNew ? 0 : end, base + clock + length)
                // It goes on with its picture, if it has one.
                clock += hasPicture ? Double(picture.moments.count) / 30 : length
                last = (hasPicture, hasSound)
            }
            guard !ear.isEmpty else { continue }
            let url = folder.appendingPathComponent("any.mp4")
            try file.write(to: url)
            let film = try Film(Data(contentsOf: MP4Joiner.join([url], in: folder, turns: [url: turns]))), (a, b) = (film.tracks[0], film.tracks[1])
            XCTAssertEqual(a.data.count, eye.count, story)
            XCTAssertLessThan(a.data.indices.map { abs(a.shown[$0] - (eye[a.data[$0]] ?? .infinity)) }.max()!, 0.001, "round \(round), the picture:\(story)")
            let heard = b.data.indices.filter { b.data[$0] != silence }
            XCTAssertLessThan(heard.map { abs(b.shown[$0] - (ear[b.data[$0]] ?? .infinity)) }.max()!, 0.022, "round \(round), the sound:\(story)")
            XCTAssertGreaterThan(heard.count, ear.count - 8, "nearly nothing is left out:\(story)")
        }
    }

    /// The first piece after such a stretch is damaged, and with it goes what it has said about the clock. Picture and sound have to notice the same.
    func testADamagedPieceAfterAStretchWithoutSound() throws {
        var picture = Reel.picture(count: 180, seed: 1), sound = Reel.sound(count: 282, seed: 2), silent = Reel.picture(count: 90, seed: 7)
        picture.perPiece = 30; sound.perPiece = 47; silent.perPiece = 30
        let film = Reel.together(picture, sound, usesOffsets: true, isOldStyle: false), starts = film.ranges(of: Data("moof".utf8)).map { $0.lowerBound - 4 }
        let front = Data(film[..<starts[0]]), first = Data(film[starts[0]..<starts[1]]), rest = Data(film[starts[1]...])
        let harmed: [(String, Data, Int)] = [("cut short", first.prefix(first.count * 3 / 5), 1), ("the beginning twice", first.prefix(900) + first, 0), ("noise", Data(first.map { $0 ^ 0x5A }), 1)]
        for (name, piece, lost) in harmed {
            let result = try joined(film + silent.inPieces + front + piece + rest), a = result.tracks[0], b = result.tracks[1]
            XCTAssertEqual(a.data.count, 180 + 90 + 180 - 30 * lost, name)
            XCTAssertEqual(b.data.count, 282 + 282 - 47 * lost, name)
            let apart = lost == 0 ? 0 : 1 - 47 * 1024.0 / 48000, atTheEnd = 179.0 / 30 - 281 * 1024.0 / 48000
            XCTAssertEqual(a.shown[270] - b.shown[282], apart, accuracy: 0.0001, name)
            XCTAssertEqual(a.shown.last! - b.shown.last!, atTheEnd, accuracy: 0.0001, name)
            XCTAssertEqual(a.shown[270], 6.016 + 3, accuracy: 0.03, name)
        }
    }

    /// Encoders leave something out at the beginning: silence in front of the sound, or the time that it takes until the first picture can be shown. How much
    /// that is, every header says for what comes after it.
    func testEveryStretchBeginsInItsOwnWay() throws {
        var picture = Reel.picture(count: 180, seed: 1), sound = Reel.sound(count: 282, seed: 2)
        sound.kind = aac
        let advert = (picture: picture, sound: sound)
        for i in picture.moments.indices { picture.moments[i].shift = [2, 5, 1, 0][i % 4] * 512 }
        picture.edits = [(6000, 1024)]; sound.edits = [(6000, 2112)]
        let film = (picture: picture, sound: sound), silence = MP4Joiner.silence(for: 2)!
        for (name, all) in [("the advert first", [advert, film]), ("the film first", [film, advert, film])] {
            let result = try joined(all.reduce(Data()) { $0 + Reel.together($1.picture, $1.sound, usesOffsets: true, isOldStyle: false) }), heard = result.tracks[1].data.indices.filter { result.tracks[1].data[$0] != silence }
            for (n, stretch) in all.enumerated() {
                // When its first picture is shown, and when its first moment of sound plays.
                func begin(_ r: Reel) -> Double { Double(Int64(r.moments[0].shift) - (r.edits.first?.1 ?? 0)) / Double(r.scale) }
                let apart = result.tracks[0].shown[n * 180] - result.tracks[1].shown[heard[n * 282]]
                XCTAssertEqual(apart, begin(stretch.picture) - begin(stretch.sound), accuracy: n == 0 ? 0.0001 : 0.0113, "\(name), stretch \(n)")
            }
        }
        // A header that makes no sense there.
        sound.edits = [(6000, 48000 * 60)]
        let odd = try joined(Reel.together(advert.picture, advert.sound, usesOffsets: true, isOldStyle: false) + Reel.together(picture, sound, usesOffsets: true, isOldStyle: false))
        XCTAssertEqual(odd.seconds, 12, accuracy: 0.2)
    }

    /// A recorder that was told to expect sound, but there was none. The film is whole, so nobody should read that it is damaged.
    func testATrackWithoutAnythingInIt() async throws {
        setenv("DOWNPOUR_NO_TOOLS", "1", 1)
        defer { unsetenv("DOWNPOUR_NO_TOOLS") }
        var said: [String] = []
        func mux(_ files: [Data], soundOnly: Bool = false) async throws -> Data {
            var inputs: [Muxer.Input] = []
            for d in files { let url = folder.appendingPathComponent(UUID().uuidString); try d.write(to: url); inputs.append(.init(url: url, container: "mp4", isVideo: inputs.isEmpty)) }
            said = []
            let result = try await Muxer.mux(inputs, in: folder, soundOnly: soundOnly) { said.append($0) }
            return try Data(contentsOf: result)
        }
        let picture = Reel.picture(), sound = Reel.sound()
        var nothing = sound, black = picture
        nothing.moments = []; black.moments = []
        let quiet = Reel.together(picture, nothing, usesOffsets: true, isOldStyle: false), blind = Reel.together(black, sound, usesOffsets: true, isOldStyle: false)
        let film = try await Film(mux([quiet]))
        XCTAssertEqual(film.tracks.count, 1)
        try check(film.tracks[0], picture)
        XCTAssertEqual(said, [])
        for file in [quiet, Reel.both(picture, nothing)] { do { _ = try await mux([file], soundOnly: true); XCTFail("there is no sound") } catch { XCTAssertEqual(error as? DownloadError, .unsupported("This video has no sound.")) } }
        // The other way round, as a radio station may have it.
        let radio = try await Film(mux([blind]))
        XCTAssertEqual(radio.tracks.count, 1)
        try check(radio.tracks[0], sound)
        XCTAssertEqual(said, [])
        // Where the sound has a file of its own, there has to be some. Nobody wants to find out after the download.
        for silent in [quiet, Reel.together(nothing, nothing, usesOffsets: true, isOldStyle: false), sound.head] {
            do { _ = try await mux([picture.inPieces, silent]); XCTFail("made a film without its sound") } catch { XCTAssertTrue(error is DownloadError, "\(error)") }
        }
        // A front without anything behind it is only the beginning of a file.
        for front in [picture.head, sound.head] { XCTAssertThrowsError(try joined(front)) { XCTAssertEqual($0 as? DownloadError, .damaged) } }
    }

    /// An encoder that makes each piece on its own begins it with a little of what was in the one before.
    func testSoundThatOverlaps() throws {
        for overlap in 1...5 {
            var sound = Reel.sound(count: 500)
            for i in sound.moments.indices { sound.moments[i].time = Int64(i / 20 * (20 - overlap) + i % 20) * 1024 }
            let track = try joined(Reel.picture().inPieces, sound.inPieces).tracks[1], times = Dictionary(uniqueKeysWithValues: sound.moments.map { ($0.data, $0.time) })
            // macOS runs through them without a break, whatever the table says.
            XCTAssertEqual(track.data.map { times[$0] }, track.data.indices.map { Int64($0) * 1024 }, "\(overlap)")
            XCTAssertEqual(Set(track.lengths), [1024], "\(overlap)")
        }
    }

    /// Recorders that write down every moment at once can't tell yet how long it is, and some say: for no time at all. That is no reason to fill every blink with a thousand
    /// moments of silence, each as long as nothing.
    func testSoundThatLastsForNoTime() throws {
        let silence = MP4Joiner.silence(for: 2)!
        var sound = Reel.sound(count: 301)
        sound.kind = aac
        /// What is heard, when every moment begins at this time and says that it is this long.
        func heard(_ perPiece: Int = 1, _ moment: (Int) -> (Int64, Int64)) throws -> [Data] {
            sound.perPiece = perPiece
            for i in sound.moments.indices { (sound.moments[i].time, sound.moments[i].length) = moment(i) }
            return try joined(Reel.picture().inPieces, sound.inPieces).tracks[1].data
        }
        let all = sound.moments.map(\.data)
        // This is how ffmpeg writes them: always two at the same time, and only one of them knows how long it is.
        func pair(_ i: Int) -> (Int64, Int64) { i == 0 ? (0, 3840) : (4864 + Int64((i - 1) / 2) * 2048, i % 2 == 1 ? 0 : 1024) }
        XCTAssertEqual(try heard(1, pair), all)
        XCTAssertEqual(try heard { (Int64($0 / 2) * 2048, $0 % 2 == 0 ? 1024 : 0) }, all)
        // Nobody knows it, or only the first one, or only the last one of a piece doesn't.
        for first in [0, 3840] as [Int64] { XCTAssertEqual(try heard { $0 == 0 ? (0, first) : (max(first, 1024) + Int64($0 - 1) * 1024, 0) }, all, "\(first)") }
        for none in [0, 1] as [Int64] { XCTAssertEqual(try heard(20) { (Int64($0) * 1024, $0 % 20 == 19 ? none : 1024) }, all, "\(none)") }
        // Where something is really missing, there is silence, and as much of it as always.
        sound.missing = Set(100..<194)
        for (name, moment) in [("pairs", pair), ("none", { (Int64($0) * 1024, 0) }), ("all", { (Int64($0) * 1024, 1024) })] as [(String, (Int) -> (Int64, Int64))] {
            let data = try heard(1, moment)
            XCTAssertEqual(data.filter { $0 != silence }, sound.left.map(\.data), name)
            XCTAssertEqual(data.count { $0 == silence }, 94, name)
        }
    }

    func testDescriptionsStayAsTheyAre() throws {
        var picture = Reel.picture(), sound = Reel.sound()
        picture.kind = Reel.entry("av01", el("av1C", Data([0x81, 9, 0x4C, 0])) + el("colr", Data("nclx".utf8) + Data([0, 9, 0, 16, 0, 9, 0])) + el("mdcv", Data(repeating: 3, count: 24)))
        picture.matrix = be([UInt32(0), 0x10000, 0, 0xFFFF_0000, 0, 0, 0x0438_0000, 0, 0x4000_0000]) // held upright
        sound.language = 0x10B2 // German
        let film = try joined(picture.inPieces, sound.inPieces)
        XCTAssertEqual(film.tracks[0].kinds, [picture.kind])
        XCTAssertEqual(film.tracks[0].look, picture.matrix + be([1920 << 16, 1080 << 16] as [UInt32]))
        XCTAssertEqual(film.tracks[1].language, 0x10B2)
        XCTAssertEqual(film.tracks[1].kinds, [sound.kind])
        XCTAssertTrue(film.brands.contains("av01"))
        // The size of the picture isn't always where players look for it.
        picture.size = (0, 0)
        XCTAssertEqual(try joined(picture.inPieces, sound.inPieces).tracks[0].look.suffix(8), be([1920 << 16, 1080 << 16] as [UInt32]))
        // Apple's encoder has its own way to tell how much silence there is at the front.
        sound.remark = " 00000000 00000840 000001CA 00000000003F31F6"
        XCTAssertEqual(try joined(picture.ordinary, sound.ordinary).tracks[1].shown[0], -2112.0 / 48000, accuracy: 0.0001)

        sound.kind = Reel.entry("enca", el("sinf", Data(count: 8)))
        for y in [sound.ordinary, sound.inPieces] { XCTAssertThrowsError(try joined(picture.ordinary, y)) { XCTAssertEqual($0 as? DownloadError, .protected) } }
        XCTAssertThrowsError(try joined(picture.ordinary, picture.inPieces)) { XCTAssertTrue("\($0)".contains("don’t fit together")) }
        XCTAssertThrowsError(try joined(picture.head, Reel.sound().inPieces), "a header without pieces")
    }

    /// The choice between the ways to join, from the outside.
    func testMuxer() async throws {
        func mux(_ files: (Data, String)...) async throws -> URL {
            let inputs = try files.enumerated().map { n, f in let url = folder.appendingPathComponent("track\(n).\(f.1)"); try f.0.write(to: url); return Muxer.Input(url: url, container: f.1, isVideo: n == 0) }
            return try await Muxer.mux(inputs, in: folder)
        }
        let picture = Reel.picture(), sound = Reel.sound()
        // What it is called doesn't matter.
        let pair = try await mux((picture.inPieces, "webm"), (sound.inPieces, "m4a"))
        XCTAssertEqual(pair.lastPathComponent, "output.mp4")
        try check(Film(Data(contentsOf: pair)).tracks[1], sound)
        // A complete file stays exactly as it is, with everything in it.
        let whole = Reel.both(picture, sound) + el("free", Data("something else".utf8)), kept = try await mux((whole, "mov"))
        XCTAssertEqual(kept.lastPathComponent, "output.mp4")
        XCTAssertEqual(try Data(contentsOf: kept), whole)
        // One in pieces becomes ordinary.
        let one = try await mux((sound.inPieces, "mp4"))
        XCTAssertEqual(try Film(Data(contentsOf: one)).boxes, ["ftyp", "moov", "mdat"])
        // There must never be a video that has lost its sound.
        do { let r = try await mux((picture.inPieces, "mp4"), (picture.inPieces, "mp4")); XCTFail("made \(r)") } catch {}
        do { let r = try await mux((picture.inPieces, "mp4"), (Data("nonsense, but long enough".utf8), "mp4")); XCTFail("made \(r)") } catch {}
        // Nor one that isn't a video at all, however friendly the server was about it.
        setenv("DOWNPOUR_NO_TOOLS", "1", 1)
        defer { unsetenv("DOWNPOUR_NO_TOOLS") }
        let binary = Data((0..<4000).map { UInt8(truncatingIfNeeded: $0 * 7 + 1) }), noise = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 31 / 7) })
        for (what, name) in [(Data("{\"error\":\"token expired\",\"code\":4031}".utf8), "ts"), (Data(), "ts"), (binary, "ts"), (binary, "mp4"), (Data("<html><body>Please log in</body></html>".utf8), "mp3"), (Data("Not found, sorry about that".utf8), "avi"), (Data(), "avi")] {
            do { let r = try await mux((what, name)); XCTFail("made \(r.lastPathComponent) of \(what.prefix(20))") } catch { XCTAssertTrue(error is DownloadError, "\(error)") }
        }
        // Most of it is noise. It is kept, but not without a word.
        let bad = picture.inPieces.prefix(4000) + noise, file = folder.appendingPathComponent("bad.mp4")
        try bad.write(to: file)
        var said: [String] = []
        let result = try await Muxer.mux([.init(url: file, container: "mp4", isVideo: true)], in: folder) { said.append($0) }
        XCTAssertEqual(try Data(contentsOf: result), bad)
        XCTAssertEqual(said, ["Much of this video is damaged, so it may not play to the end."])
        // What Downpour doesn't know, but the site calls by a name of its own, is worth keeping.
        for (what, name) in [(Data("ID3".utf8) + binary, "mp3"), (Data("RIFF....AVI LIST".utf8) + binary, "avi"), (Data([0x2E, 0x52, 0x4D, 0x46]) + binary, "rm")] {
            let r = try await mux((what, name))
            XCTAssertEqual(r.lastPathComponent, "output." + name)
        }
    }

    /// How many pictures macOS can decode.
    private func count(_ url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable), let track = try await asset.loadTracks(withMediaType: .video).first else { return 0 }
        let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output); reader.startReading()
        var n = 0
        while let s = output.copyNextSampleBuffer() { if CMSampleBufferGetImageBuffer(s) != nil { n += 1 } }
        return n
    }

    /// The decoder's settings are at the front of the file in any case, but macOS goes by the name.
    func testHEVCGetsTheNameThatMacOSPlays() async throws {
        let file = folder.appendingPathComponent("a.mp4"), writer = try AVAssetWriter(outputURL: file, fileType: .mp4), size = (width: 320, height: 240)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height]), pictures = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw XCTSkip("this Mac can't encode HEVC") }
        writer.startSession(atSourceTime: .zero)
        for i in 0..<30 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA, nil, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            memset(CVPixelBufferGetBaseAddress(buffer!)!, Int32(i * 8), CVPixelBufferGetDataSize(buffer!))
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            pictures.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw XCTSkip("this Mac can't encode HEVC") }

        let plain = try Data(contentsOf: file), other = plain.replacing("hvc1", "hev1")
        try other.write(to: file)
        let before = try await count(file)
        XCTAssertEqual(before, 0, "macOS plays both names now, so this could go")
        for whole in [true, false] {
            let result = whole ? try await Muxer.mux([.init(url: file, container: "mp4", isVideo: true)], in: folder) : try MP4Joiner.join([folder.appendingPathComponent("output.mp4")], in: try sub("again")), n = try await count(result)
            XCTAssertEqual(n, 30, whole ? "as it is" : "joined")
            if whole { try other.write(to: folder.appendingPathComponent("output.mp4")) }
        }
        // Without the settings, the other name would be a lie.
        let empty = Reel.entry("hev1", el("hvcC", Data(count: 23)))
        var picture = Reel.picture(); picture.kind = empty
        XCTAssertEqual(try joined(picture.inPieces).tracks[0].kinds, [empty])
    }

    /// H.264 has two names as well. With the one that macOS doesn't play, the decoder's settings can also be in the pictures, or only there.
    func testH264GetsTheNameThatMacOSPlays() async throws {
        let clip = try await Clip.encoded(seconds: 2, width: 320, height: 180, in: folder), kind = try joined(clip.packed()).tracks[0].kinds[0], empty = el("avcC", Data([1, 0x64, 0, 0x1E, 0xFF, 0xE0, 0]))
        func inMP4(_ units: [Data]) -> Data { units.reduce(Data()) { $0 + be(UInt32($1.count)) + $1 } }
        func reel(_ kind: Data, _ data: (Clip.Picture) -> Data) -> Reel { Reel(isPicture: true, scale: 90_000, moments: clip.pictures.map { .init(time: $0.time, length: 3000, shift: Int32($0.shown - $0.time), isKey: $0.isKey, data: data($0)) }, kind: kind, perPiece: 30, start: 90_000) }
        let front = reel(kind) { $0.inMP4 }.inPieces, whole = try Data(contentsOf: join(front)), inside = reel(be(UInt32(86 + empty.count)) + Data("avc3".utf8) + kind[8..<86] + empty) { ($0.isKey ? inMP4(clip.settings) : Data()) + $0.inMP4 }
        for (name, file) in [("at the front", front.replacing("avc1", "avc3")), ("at the front of a complete file", whole.replacing("avc1", "avc3")), ("only in the pictures", inside.inPieces)] {
            let url = folder.appendingPathComponent("a.mp4")
            try file.write(to: url)
            let result = try await Muxer.mux([.init(url: url, container: "mp4", isVideo: true)], in: folder), n = try await count(result)
            XCTAssertEqual(n, clip.pictures.count, name)
        }
        // Nobody knows the settings. The other name would be a lie.
        var picture = Reel.picture()
        picture.kind = inside.kind
        XCTAssertEqual(try joined(picture.inPieces).tracks[0].kinds, [inside.kind])
    }
    private func sub(_ name: String) throws -> URL { let url = folder.appendingPathComponent(name); try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url }

    func testOnlyTheSound() throws {
        let sound = Reel.sound(), file = folder.appendingPathComponent("both.mp4")
        try Reel.both(Reel.picture(), sound).write(to: file)
        let film = try Film(Data(contentsOf: MP4Joiner.join([file], in: folder, soundOnly: true)))
        XCTAssertEqual(film.tracks.count, 1)
        try check(film.tracks[0], sound)
        try Reel.picture().ordinary.write(to: file)
        XCTAssertThrowsError(try MP4Joiner.join([file], in: folder, soundOnly: true))
    }

    // MARK: - What must not hurt

    /// A few thousand damaged files. Each has to give an error or a well-formed file, and quickly.
    func testDamagedFiles() throws {
        var picture = Reel.picture(count: 12, size: 5..<30), sound = Reel.sound(count: 12, size: 5..<30)
        picture.perPiece = 4; sound.perPiece = 6
        picture.edits = [(100, -1), (0, 0)]; sound.edits = [(0, 1024)]
        for i in picture.moments.indices { picture.moments[i].shift = [2, 5, 1, 0][i % 4] * 512 }
        let files = [picture.ordinary, picture.inPieces, sound.ordinary, sound.inPieces]
        var g = Generator(seed: 6), whole = 0, broken = 0
        func attempt(_ bad: Data, _ n: Int, _ what: @autoclosure () -> String) throws {
            let began = Date()
            do {
                let result = try n < 2 ? join(bad, files[3]) : join(files[1], bad)
                XCTAssertNoThrow(try Film(Data(contentsOf: result)), what())
                whole += 1
            } catch is DownloadError { broken += 1 }
            XCTAssertLessThan(Date().timeIntervalSince(began), 2, what())
        }
        for (n, file) in files.enumerated() {
            for end in stride(from: 0, to: file.count, by: 3) { try attempt(file.prefix(end), n, "file \(n) ends at \(end)") }
            for _ in 0..<250 {
                var bad = file, changes: [String] = []
                for _ in 0..<Int.random(in: 1...4, using: &g) { let i = Int.random(in: 0..<bad.count, using: &g), b = UInt8.random(in: 0...255, using: &g); bad[i] = b; changes.append("\(i)=\(b)") }
                try attempt(bad, n, "file \(n) with \(changes)")
            }
            for odd in [0, 1, 0x7FFF_FFFF, 0xFFFF_FFFF] as [UInt32] {
                for i in stride(from: Int.random(in: 0..<11, using: &g), to: file.count - 4, by: 11) { var bad = file; bad.replaceSubrange(i..<i + 4, with: be([odd])); try attempt(bad, n, "file \(n), \(odd) at \(i)") }
            }
        }
        XCTAssertGreaterThan(whole, 300)
        XCTAssertGreaterThan(broken, 300)
    }

    func testAbsurdNumbers() throws {
        let sound = Reel.sound(count: 5).inPieces, before = peak, began = Date()
        for a in [0, 1, 1 << 31, 1 << 40, 1 << 62, 1 << 63, UInt64.max] {
            // Four billion samples of no size, that begin at the end of time.
            for (count, size) in [(UInt32.max, UInt32(0)), (.max, 1), (.max, .max), (1000, 0)] {
                var picture = Reel.picture(count: 5)
                picture.nonsense = (a, count, size)
                _ = try? joined(picture.inPieces, sound)
                _ = try? joined(picture.ordinary, sound)
            }
        }
        // Boxes in boxes, and lots of nothing.
        let nothing = (0..<200_000).reduce(into: Data()) { d, _ in d += [0, 0, 0, 8, 0x6D, 0x6F, 0x6F, 0x66] }
        for bad in [nothing, Reel.picture().head + nothing, el("moov", nothing), el("moov", el("trak", nothing))] { XCTAssertThrowsError(try joined(bad, sound)) }
        XCTAssertLessThan(Date().timeIntervalSince(began), 20)
        XCTAssertLessThan(peak - before, 300 << 20)
    }

    /// Some pictures come after a key picture, but are shown before it. After a jump, macOS has to know that it can't decode them.
    func testOpenGroups() throws {
        var picture = Reel.picture()
        // Every group begins with the key picture and three others that belong between the groups.
        for i in picture.moments.indices { picture.moments[i].shift = (i % 30 == 0 ? 4 : i % 30 < 4 ? 0 : 1) * 512 }
        let film = try joined(picture.inPieces, Reel.sound().inPieces)
        XCTAssertEqual(film.tracks[0].roles, picture.moments.indices.map { $0 % 30 == 0 ? 0x60 : $0 % 30 < 4 ? 0x18 : 0x10 })
        XCTAssertNil(film.tracks[1].roles)
        XCTAssertNil(try joined(Reel.picture().inPieces).tracks[0].roles, "closed groups need no explanation")
    }

    /// Sums and products of numbers that are only just possible. None of them may stop the app.
    func testNumbersAtTheEndOfTheRange() throws {
        let sound = Reel.sound(count: 40).inPieces
        // A list of what is played that goes on until the end of time, again and again.
        for entry in [(Int64.max, Int64(0)), (.max, -1), (.max, .max), (1 << 60, 1 << 60), (0, .max), (-1, .min), (.min, 5)] {
            for count in [1, 9, 1000] {
                var picture = Reel.picture(count: 40)
                (picture.isLong, picture.edits) = (true, [(Int64, Int64)](repeating: entry, count: count))
                for i in picture.moments.indices { picture.moments[i].shift = [2, 5, 1, 0][i % 4] * 512 - 600 }
                for file in [picture.ordinary, picture.inPieces] { _ = try? joined(file, sound) }
            }
        }
        // One tick in a second, and pictures that stay for thirty years, on a clock that keeps beginning anew.
        for scale in [1, 7, 90_000] as [Int64] {
            var picture = Reel.picture(count: 400)
            (picture.scale, picture.perPiece, picture.isLong) = (scale, 2, true)
            for i in picture.moments.indices { picture.moments[i].time = i / 2 % 2 == 0 ? 0 : 1 << 58; picture.moments[i].length = 1 << 30 }
            _ = try? joined(picture.inPieces, sound)
            var other = Reel.sound(count: 400)
            (other.scale, other.perPiece, other.isLong) = (scale, 2, true)
            for i in other.moments.indices { other.moments[i].time = Int64(i / 2) << 50; other.moments[i].length = 1 << 30 }
            _ = try? joined(Reel.picture(count: 40).inPieces, other.inPieces)
        }
        // Four billion samples of four billion bytes, in the table of the other track in front of ours.
        var file = Reel.together(Reel.sound(count: 40), Reel.picture(count: 40), usesOffsets: true, isOldStyle: false)
        for (n, at) in file.ranges(of: Data("trun".utf8)).map(\.upperBound).enumerated() where n % 2 == 0 { file.replaceSubrange(at..<at + 8, with: be([0, .max] as [UInt32])) }
        for at in file.ranges(of: Data("trex".utf8)).map(\.upperBound) { file.replaceSubrange(at + 8..<at + 24, with: be([1, .max, .max, 0] as [UInt32])) }
        _ = try? joined(file)
    }

    /// A small file whose table names the same megabyte again and again.
    func testTheSameBytesAgainAndAgain() throws {
        var picture = Reel.picture(count: 1, size: 1 << 20..<1 << 20 + 1)
        picture.repeats = 3000
        XCTAssertThrowsError(try joined(picture.ordinary, Reel.sound().inPieces)) { XCTAssertEqual($0 as? DownloadError, .damaged) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("output.mp4").path))
    }

    private var peak: Int {
        var info = rusage_info_v4()
        withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
        return Int(info.ri_lifetime_max_phys_footprint)
    }

    // MARK: - Tools

    private func join(_ files: Data...) throws -> URL {
        let urls = files.indices.map { folder.appendingPathComponent("input\($0)") }
        for (url, data) in zip(urls, files) { try data.write(to: url) }
        return try MP4Joiner.join(urls, in: folder)
    }
    private func joined(_ files: Data...) throws -> Film { try files.count == 1 ? Film(Data(contentsOf: join(files[0]))) : Film(Data(contentsOf: join(files[0], files[1]))) }

    /// Everything that went in has to come out unchanged, at the right time.
    private func check(_ track: Film.Track, _ reel: Reel, _ name: String = "", moved: Double = 0, line: UInt = #line) throws {
        let moments = reel.left
        XCTAssertEqual(track.isPicture, reel.isPicture, name, line: line)
        XCTAssertEqual(track.data, moments.map(\.data), name, line: line)
        XCTAssertEqual(track.isKey, moments.map(\.isKey), name, line: line)
        XCTAssertEqual(track.kinds, [reel.kind], name, line: line)
        // Where the file says that it plays, in seconds.
        let wait = Double(reel.edits.first.map { $0.1 < 0 ? $0.0 : 0 } ?? 0) / 1000, from = reel.edits.first { $0.1 >= 0 }?.1 ?? 0
        for (i, (shown, m)) in zip(track.shown, moments).enumerated() {
            let expected = moved + wait + Double(reel.start + m.time + Int64(m.shift) - from) / Double(reel.scale)
            guard abs(shown - expected) < 0.0001 else { return XCTFail("\(name): number \(i) plays at \(shown) instead of \(expected)", line: line) }
        }
        // A picture stays until the next one. Sound doesn't, so where a piece is missing, the list of what is played has to tell.
        for (i, length) in track.lengths.enumerated() where i + 1 < moments.count { XCTAssertEqual(length, reel.isPicture ? moments[i + 1].time - moments[i].time : moments[i].length, name, line: line) }
        XCTAssertEqual(track.lengths.last, moments.last?.length, name, line: line)
    }
}

// MARK: - A maker and a reader of small MP4 files

func be<T: FixedWidthInteger>(_ list: [T]) -> Data { list.reduce(into: Data()) { d, v in withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) } } }
func be<T: FixedWidthInteger>(_ v: T) -> Data { be([v]) }
func el(_ type: String, _ body: Data...) -> Data { let all = body.reduce(Data(), +); return be(UInt32(all.count + 8)) + Data(type.utf8) + all }

/// Makes small MP4 files, either with one table for everything, or in pieces with a table each.
struct Reel {
    /// In ticks of the track.
    struct Moment { var time: Int64; var length: Int64; var shift: Int32 = 0; var isKey: Bool; var data: Data }
    var isPicture: Bool, scale: Int64, moments: [Moment], kind: Data, perPiece: Int
    var id: UInt32 = 1, start: Int64 = 0, missing: Set<Int> = [], edits: [(Int64, Int64)] = [], language: UInt16 = 0x55C4, size: (UInt32, UInt32) = (1920, 1080), remark: String?
    var matrix = be([0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000] as [UInt32])
    var isLong = false, tablesLast = false, isTerse = false, usualInHeader = false, usesOldPlaces = false, isPadded = false, hasOther = false, hasTimes = true
    /// How often the table of an ordinary file names its first piece.
    var repeats = 1
    /// Nonsense for the time of a piece, and for the number and the size of its samples.
    var nonsense: (time: UInt64, count: UInt32, size: UInt32)?
    /// How its samples are encrypted, if it is in pieces.
    var cover: Cover?

    static func entry(_ type: String, _ inside: Data) -> Data {
        el(type, Data(count: 6), be(UInt16(1)), ["avc1", "av01", "encv", "hev1"].contains(type) ? Data(count: 16) + be([1920, 1080] as [UInt16]) + Data(count: 50) : Data(count: 8) + be([2, 16, 0, 0] as [UInt16]) + be(UInt32(48000 << 16)), inside)
    }
    static func picture(count: Int = 360, size: Range<Int> = 20..<200, seed: UInt64 = 3) -> Reel { make(true, 15360, 512, count, size, seed, entry("avc1", el("avcC", Data("settings".utf8))), 10) { $0 % 30 == 0 } }
    static func sound(count: Int = 563, size: Range<Int> = 20..<90, seed: UInt64 = 4) -> Reel { make(false, 48000, 1024, count, size, seed, entry("mp4a", el("esds", Data("settings".utf8))), 20) { _ in true } }
    private static func make(_ isPicture: Bool, _ scale: Int64, _ step: Int64, _ count: Int, _ size: Range<Int>, _ seed: UInt64, _ kind: Data, _ perPiece: Int, _ isKey: (Int) -> Bool) -> Reel {
        var g = Generator(seed: seed)
        return Reel(isPicture: isPicture, scale: scale, moments: (0..<count).map { i in Moment(time: Int64(i) * step, length: step, isKey: isKey(i), data: Data((0..<Int.random(in: size, using: &g)).map { _ in UInt8.random(in: 0...255, using: &g) })) }, kind: kind, perPiece: perPiece)
    }

    private var pieces: [Range<Int>] { stride(from: 0, to: moments.count, by: perPiece).map { $0..<min(moments.count, $0 + perPiece) } }
    /// What arrives.
    var left: [Moment] { pieces.enumerated().filter { !missing.contains($0.offset) }.flatMap { moments[$0.element] } }

    private func trak(_ stbl: Data) -> Data {
        func time(_ v: Int) -> Data { isLong ? be(UInt64(v)) : be(UInt32(v)) }
        let head = be(UInt32(isLong ? 1 << 24 : 0)), list = edits.reduce(into: Data()) { $0 += isLong ? be([$1.0, $1.1]) : be([Int32($1.0), Int32($1.1)]); $0 += be(UInt32(0x10000)) }
        return el("trak", el("tkhd", head, time(0), time(0), be([id, 0]), time(0), Data(count: 16), matrix, be([size.0 << 16, size.1 << 16])),
                  edits.isEmpty ? Data() : el("edts", el("elst", head, be(UInt32(edits.count)), list)),
                  el("mdia", el("mdhd", head, time(0), time(0), be(UInt32(scale)), time(0), be([language, 0])), el("hdlr", Data(count: 8), Data((isPicture ? "vide" : "soun").utf8), Data(count: 13)), el("minf", el("stbl", stbl))))
    }
    private func moov(_ trak: Data, _ more: Data = Data()) -> Data {
        let other = hasOther ? Reel(isPicture: isPicture, scale: 1, moments: [], kind: kind, perPiece: 1).trak(Data()).replacing("vide", "text").replacing("soun", "text") : Data()
        let note = remark.map { el("udta", el("meta", Data(count: 4), el("ilst", el("----", el("mean", Data(count: 4), Data("com.apple.iTunes".utf8)), el("name", Data(count: 4), Data("iTunSMPB".utf8)), el("data", be([1, 0] as [UInt32]), Data($0.utf8)))))) } ?? Data()
        return el("moov", el("mvhd", isLong ? be(UInt32(1 << 24)) + Data(count: 16) + be(UInt32(1000)) + Data(count: 88) : Data(count: 12) + be(UInt32(1000)) + Data(count: 84)), other, trak, more, note)
    }
    private func flags(_ m: Moment) -> UInt32 { m.isKey ? 0x0200_0000 : 0x0101_0000 }
    /// Neighbours with the same value share a row.
    private func rows(_ values: [UInt32]) -> Data {
        var list: [UInt32] = []
        for v in values { if list.last == v { list[list.count - 2] += 1 } else { list += [1, v] } }
        return be([0, UInt32(list.count / 2)] + list)
    }

    var head: Data {
        return el("ftyp", Data("iso6".utf8), be(UInt32(0)), Data("iso6".utf8)) + moov(emptyTrak, el("mvex", trex))
    }
    private var trex: Data { el("trex", be([0, id] + (usualInHeader ? [1, UInt32(moments[0].length), 0, flags(moments.last!)] : [1, 0, 0, 0]))) }
    private var emptyTrak: Data {
        let kinds = cover?.kinds(kind, isPicture) ?? [kind]
        return trak(el("stsd", be([0, UInt32(kinds.count)]), kinds.reduce(Data(), +)) + el("stts", Data(count: 8)) + el("stsc", Data(count: 8)) + el("stsz", Data(count: 12)) + el("stco", Data(count: 8)) + (cover?.groupsAtTheFront == true ? cover!.groups(isPicture) : Data()))
    }

    /// Both in the same pieces, each with a table of its own in front of it.
    /// - Parameters:
    ///   - usesOffsets: the tables say where their data is, counted from the beginning of the piece.
    ///   - isOldStyle: the second says that its data begins 0 bytes after that of the first.
    static func together(_ a: Reel, _ b: Reel, usesOffsets: Bool, isOldStyle: Bool) -> Data {
        var b = b
        b.id = 2
        var file = el("ftyp", Data("iso6".utf8), be(UInt32(0)), Data("iso6".utf8)) + a.moov(a.emptyTrak + b.emptyTrak, el("mvex", a.trex, b.trex))
        for n in 0..<max(a.pieces.count, b.pieces.count) {
            let lists = [a, b].map { r in n < r.pieces.count ? Array(r.moments[r.pieces[n]]) : [] }, closed = zip([a, b], lists).map { r, list in r.closed(list, n) }, data = closed.map { $0.reduce(Data()) { $0 + $1.data } }
            func moof(_ size: Int) -> Data {
                var at = size + 8, trafs = Data()
                for (i, (r, list)) in zip([a, b], lists).enumerated() where !list.isEmpty {
                    let isFirst = trafs.isEmpty, isEven = r.isTerse && Set(list.map(\.data.count)).count == 1
                    var flags: UInt32 = 0x100 | 0x400 | (isEven ? 0 : 0x200), place = Data()
                    if usesOffsets || isFirst { flags |= 1; place = be(UInt32(at)) } else if isOldStyle { flags |= 1; place = be(UInt32(0)) }
                    if list.contains(where: { $0.shift != 0 }) { flags |= 0x800 }
                    let rows = list.reduce(into: Data()) { $0 += be(UInt32($1.length)) + (isEven ? Data() : be(UInt32($1.data.count))) + be(r.flags($1)) + (flags & 0x800 == 0 ? Data() : be($1.shift)) }
                    trafs += el("traf", el("tfhd", be([(usesOffsets ? 0x20000 : 0) | (isEven ? 0x10 : 0), r.id]), isEven ? be(UInt32(list[0].data.count)) : Data()), el("tfdt", be([0, UInt32(r.start + list[0].time)])), el("trun", be([flags, UInt32(list.count)]), place, rows), r.cover?.boxes(closed[i].map(\.about), r.isPicture, piece: n, at: 0) ?? Data())
                    at += data[i].count
                }
                return el("moof", el("mfhd", be([0, UInt32(n)])), trafs)
            }
            file += moof(moof(0).count) + el("mdat", data[0], data[1])
        }
        return file
    }

    private func closed(_ list: [Moment], _ piece: Int) -> [(data: Data, about: Data)] { list.enumerated().map { cover?.close($1.data, isPicture: isPicture, piece: piece, $0) ?? ($1.data, Data()) } }

    var inPieces: Data {
        var file = head
        for (n, p) in pieces.enumerated() where !missing.contains(n) {
            let list = Array(moments[p]), shifts = list.contains { $0.shift != 0 }, closed = closed(list, n)
            if isPadded { file += el("styp", Data("msdh".utf8)) + el("sidx", Data(count: 24)) + el("emsg", Data("hello".utf8)) }
            func moof(_ size: Int) -> Data {
                var given: UInt32 = 0x01 | 0x200 | (shifts ? 0x800 : 0), rows = Data(), extra = Data(), usual = Data(), header: UInt32 = usesOldPlaces ? 0x01 : 0x20000
                if usesOldPlaces { usual += be(UInt64(file.count)) }
                if let cover, cover.hasTwo, cover.clear.contains(n) { header |= 0x02; usual += be(UInt32(2)) }
                if isTerse {
                    // The same length for all, and only the first one can stand alone.
                    if !usualInHeader { header |= 0x28; usual += be([UInt32(list[0].length), flags(list.last!)]) }
                    if flags(list[0]) != flags(list.last!) { given |= 0x04; extra = be(flags(list[0])) }
                } else { given |= 0x500 }
                for m in list { rows += isTerse ? Data() : be(UInt32(m.length)); rows += be(nonsense?.size ?? UInt32(m.data.count)); rows += isTerse ? Data() : be(flags(m)); rows += shifts ? be(m.shift) : Data() }
                let time = nonsense?.time ?? UInt64(start + list[0].time)
                let tfdt = !hasTimes ? Data() : nonsense != nil || isLong || time > UInt32.max ? el("tfdt", be(UInt32(1 << 24)), be(time)) : el("tfdt", be([0, UInt32(time)]))
                let tables = el("tfhd", be([header, id]), usual) + tfdt + el("trun", be([given, nonsense?.count ?? UInt32(list.count), UInt32(size + 8)]), extra, rows)
                return el("moof", el("mfhd", be([0, UInt32(n)])), el("traf", tables, cover?.boxes(closed.map(\.about), isPicture, piece: n, at: 32 + tables.count) ?? Data()))
            }
            file += moof(moof(0).count) + el("mdat", closed.reduce(Data()) { $0 + $1.data })
        }
        return file
    }

    /// The tables of an ordinary file whose data begins at `at`.
    private func tables(_ at: Int) -> Data {
        if repeats > 1 { return el("stsd", be([0, 1] as [UInt32]), kind) + el("stts", be([0, 1, UInt32(repeats), 512] as [UInt32])) + el("stsc", be([0, 1, 1, 1, 1] as [UInt32])) + el("stsz", be([0, UInt32(moments[0].data.count), UInt32(repeats)] as [UInt32])) + el("stco", be([0, UInt32(repeats)] + [UInt32](repeating: UInt32(at), count: repeats))) }
        var places: [Int] = [], at = at, runs: [UInt32] = []
        for (n, p) in pieces.enumerated() {
            places.append(at)
            at += moments[p].reduce(0) { $0 + $1.data.count }
            if runs.isEmpty || runs[runs.count - 2] != UInt32(p.count) { runs += [UInt32(n + 1), UInt32(p.count), 1] }
        }
        var t = el("stsd", be([0, 1] as [UInt32]), kind) + el("stts", rows(moments.map { UInt32($0.length) })) + el("stsc", be([0, UInt32(runs.count / 3)] + runs))
        t += el("stsz", be([0, nonsense?.size ?? 0, nonsense?.count ?? UInt32(moments.count)]), be(moments.map { UInt32($0.data.count) })) + (isLong ? el("co64", be([0, UInt32(places.count)]), be(places.map { UInt64($0) })) : el("stco", be([0, UInt32(places.count)] + places.map { UInt32($0) })))
        if moments.contains(where: { $0.shift != 0 }) { t += el("ctts", rows(moments.map { UInt32(bitPattern: $0.shift) })) }
        if moments.contains(where: { !$0.isKey }) { let keys = moments.indices.filter { moments[$0].isKey }.map { UInt32($0 + 1) }; t += el("stss", be([0, UInt32(keys.count)] + keys)) }
        return t
    }
    var ordinary: Data { Self.file([self]) }
    static func both(_ a: Reel, _ b: Reel) -> Data { var b = b; b.id = 2; return file([a, b]) }
    private static func file(_ reels: [Reel]) -> Data {
        let type = el("ftyp", Data("mp42".utf8), be(UInt32(0)), Data("mp42".utf8)), datas = reels.map { $0.moments.reduce(Data()) { $0 + $1.data } }, data = el("mdat", datas.reduce(Data(), +))
        func moov(_ at: Int) -> Data {
            var at = at, traks = Data()
            for (r, d) in zip(reels, datas) { traks += r.trak(r.tables(at)); at += d.count }
            return reels[0].remark == nil ? reels[0].moov(traks) : reels[0].moov(traks)
        }
        return reels[0].tablesLast ? type + data + moov(type.count + 8) : type + moov(type.count + moov(0).count + 8) + data
    }
}

private extension Data {
    func replacing(_ a: String, _ b: String) -> Data { var d = self; while let r = d.range(of: Data(a.utf8)) { d.replaceSubrange(r, with: Data(b.utf8)) }; return d }
    func number(_ at: Int, _ size: Int = 4) throws -> Int {
        guard at >= 0, at + size <= count else { throw Nonsense(why: "nothing at \(at)") }
        return self[startIndex + at..<startIndex + at + size].reduce(0) { $0 << 8 | Int($1) }
    }
    func signed(_ at: Int, _ size: Int = 4) throws -> Int { let v = try number(at, size); return size == 4 ? Int(Int32(truncatingIfNeeded: v)) : v }
}

private struct Nonsense: Error { var why: String }
private typealias Film = MP4Film

private func boxes(_ d: Data) throws -> [(type: String, start: Int, body: Data)] {
    var list: [(String, Int, Data)] = [], i = 0
    while i < d.count {
        var size = try d.number(i), head = 8
        if size == 1 { size = try d.number(i + 8, 8); head = 16 }
        guard size >= head, size <= d.count - i else { throw Nonsense(why: "a box of \(size) bytes at \(i) of \(d.count)") }
        list.append((String(decoding: d[d.startIndex + i + 4..<d.startIndex + i + 8], as: UTF8.self), d.startIndex + i, d[d.startIndex + i + head..<d.startIndex + i + size]))
        i += size
    }
    return list
}

/// Reads a file strictly. It shares nothing with the joiner.
struct MP4Film {
    struct Track {
        var isPicture = false, scale = 0, look = Data(), language = 0, kinds: [Data] = []
        var data: [Data] = [], places: [Int] = [], kindOf: [Int] = [], lengths: [Int64] = [], isKey: [Bool] = []
        /// What each picture depends on, if the file says so.
        var roles: [UInt8]?
        /// When each of them plays, in seconds. What is in front of the first edit has negative times.
        var shown: [Double] = []
        var edits: [(length: Int, from: Int)] = []
    }
    var tracks: [Track] = [], seconds = 0.0, boxes: [String] = [], brands = ""
    /// The tracks in the order in which their chunks lie in the file.
    var order: [Int] = []

    init(_ file: Data) throws {
        let top = try DownpourCoreTests.boxes(file)
        boxes = top.map(\.type)
        guard boxes == ["ftyp", "moov", "mdat"] else { throw Nonsense(why: "\(boxes)") }
        brands = String(decoding: top[0].body, as: UTF8.self)
        let inside = top[2].body.startIndex..<top[2].body.endIndex, movie = try DownpourCoreTests.boxes(top[1].body)
        func find(_ type: String, _ list: [(type: String, start: Int, body: Data)]) throws -> Data {
            guard let b = list.first(where: { $0.type == type }) else { throw Nonsense(why: "no \(type)") }
            return b.body
        }
        let mvhd = try find("mvhd", movie), isLong = mvhd.first == 1, unit = try mvhd.number(isLong ? 20 : 12)
        seconds = Double(try mvhd.number(isLong ? 24 : 16, isLong ? 8 : 4)) / Double(unit)
        var chunks: [(Int, Int)] = [], used = 0
        for (n, trak) in movie.filter({ $0.type == "trak" }).enumerated() {
            var t = Track()
            let parts = try DownpourCoreTests.boxes(trak.body), mdia = try DownpourCoreTests.boxes(find("mdia", parts)), minf = try DownpourCoreTests.boxes(find("minf", mdia)), stbl = try DownpourCoreTests.boxes(find("stbl", minf))
            let tkhd = try find("tkhd", parts), mdhd = try find("mdhd", mdia), long = mdhd.first == 1
            t.look = Data(tkhd.suffix(44))
            t.scale = try mdhd.number(long ? 20 : 12)
            t.language = try mdhd.number(long ? 32 : 20, 2)
            t.isPicture = try find("hdlr", mdia).number(8) == 0x7669_6465
            _ = try find("dinf", minf); _ = try find(t.isPicture ? "vmhd" : "smhd", minf)
            let stsd = try find("stsd", stbl)
            t.kinds = try DownpourCoreTests.boxes(stsd.dropFirst(8)).map { stsd[$0.start..<$0.body.endIndex] }.map { Data($0) }
            guard try stsd.number(4) == t.kinds.count else { throw Nonsense(why: "stsd") }

            func pairs(_ type: String) throws -> [(Int, Int)] { let b = try find(type, stbl); guard try b.count == 8 + 8 * b.number(4) else { throw Nonsense(why: type) }; return try (0..<b.number(4)).map { (try b.number(8 + 8 * $0), try b.signed(12 + 8 * $0)) } }
            t.lengths = try pairs("stts").flatMap { [Int64](repeating: Int64($0.1), count: $0.0) }
            let shifts = stbl.contains { $0.type == "ctts" } ? try pairs("ctts").flatMap { [Int](repeating: $0.1, count: $0.0) } : [Int](repeating: 0, count: t.lengths.count)
            let stsz = try find("stsz", stbl), count = try stsz.number(8), sizes = try (0..<count).map { try stsz.number(4) == 0 ? stsz.number(12 + 4 * $0) : stsz.number(4) }
            guard sizes.count == t.lengths.count, shifts.count == count, try Int64(mdhd.number(long ? 24 : 16, long ? 8 : 4)) == t.lengths.reduce(0, +) else { throw Nonsense(why: "the tables disagree") }
            let isWide = stbl.contains { $0.type == "co64" }, stco = try find(isWide ? "co64" : "stco", stbl), stsc = try find("stsc", stbl), w = isWide ? 8 : 4
            var row = 0, i = 0
            for c in 0..<(try stco.number(4)) {
                while try row + 1 < stsc.number(4), try stsc.number(8 + 12 * (row + 1)) <= c + 1 { row += 1 }
                var at = try stco.number(8 + w * c, w)
                chunks.append((at, n))
                for _ in 0..<(try stsc.number(12 + 12 * row)) {
                    guard i < count, at >= inside.lowerBound, at + sizes[i] <= inside.upperBound else { throw Nonsense(why: "sample \(i) isn't in the data") }
                    t.data.append(Data(file[at..<at + sizes[i]])); t.places.append(at); t.kindOf.append(try stsc.number(16 + 12 * row) - 1)
                    guard t.kinds.indices.contains(t.kindOf[i]) else { throw Nonsense(why: "no such description") }
                    at += sizes[i]; used += sizes[i]; i += 1
                }
            }
            guard i == count, count > 0 else { throw Nonsense(why: "\(i) of \(count) samples are in chunks") }
            t.isKey = [Bool](repeating: !stbl.contains { $0.type == "stss" }, count: count)
            if let stss = stbl.first(where: { $0.type == "stss" })?.body { for k in 0..<(try stss.number(4)) { t.isKey[try stss.number(8 + 4 * k) - 1] = true } }

            if let sdtp = stbl.first(where: { $0.type == "sdtp" })?.body { t.roles = [UInt8](sdtp.dropFirst(4)); guard t.roles?.count == count else { throw Nonsense(why: "sdtp") } }

            let elst = try find("elst", DownpourCoreTests.boxes(find("edts", parts))), e = elst.first == 1 ? 8 : 4
            t.edits = try (0..<elst.number(4)).map { (try elst.number(8 + $0 * (2 * e + 4), e), try elst.signed(8 + e + $0 * (2 * e + 4), e)) }
            // Follow the edits: which one a sample belongs to says when it plays.
            var time = 0, starts: [(from: Double, at: Double)] = [], at = 0.0
            for edit in t.edits { if edit.from >= 0 { starts.append((Double(edit.from) / Double(t.scale), at)) }; at += Double(edit.length) / Double(unit) }
            guard !starts.isEmpty else { throw Nonsense(why: "nothing is played") }
            for i in 0..<count {
                let media = Double(time + shifts[i]) / Double(t.scale), s = starts.last { $0.from <= media + 0.00001 } ?? starts[0]
                t.shown.append(s.at + media - s.from)
                time += Int(t.lengths[i])
            }
            tracks.append(t)
        }
        guard used == inside.count, !tracks.isEmpty else { throw Nonsense(why: "\(used) of \(inside.count) bytes are used") }
        order = chunks.sorted { $0.0 < $1.0 }.map(\.1)
    }
}

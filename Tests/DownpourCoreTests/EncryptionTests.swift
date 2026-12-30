import AVFoundation
import CommonCrypto
import CryptoKit
import XCTest
@testable import DownpourCore

// MARK: - A maker of encrypted videos

/// Encrypts the way Apple and ISO have written it down, block by block. It shares nothing with what it is there to test.
struct Lock {
    var key = Data((0..<16).map { $0 * 13 + 5 }), iv = Data((0..<16).map { 251 - $0 * 7 })

    private func aes(_ block: Data) -> Data {
        var out = [UInt8](repeating: 0, count: 16), n = 0
        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), [UInt8](key), key.count, nil, [UInt8](block), 16, &out, 16, &n)
        return Data(out)
    }

    /// Whole blocks. Each is mixed with the one before it, and the first with `last`, which ends up as the last one.
    func chain(_ d: Data, _ last: inout Data) -> Data {
        stride(from: 0, to: d.count, by: 16).reduce(into: Data()) { all, i in
            last = aes(Data(zip(d.dropFirst(i), last).map { $0 ^ $1 }))
            all += last
        }
    }

    /// Any number of bytes, each mixed with one from the numbers that `first` begins with.
    func count(_ d: Data, from first: Data, at start: Int = 0) -> Data {
        var pad = Data()
        for n in start / 16...(start + d.count) / 16 { pad += aes(first.prefix(8) + be(first.suffix(8).reduce(0) { $0 << 8 | UInt64($1) } &+ UInt64(n))) }
        return Data(zip(d, pad.dropFirst(start % 16)).map { $0 ^ $1 })
    }

    /// All of a piece.
    func whole(_ d: Data, _ method: String, _ iv: Data? = nil) throws -> Data {
        let first = iv ?? self.iv
        switch method {
        case "AES-256-GCM": let box = try AES.GCM.seal(d, using: SymmetricKey(data: key), nonce: .init(data: first)); return first + box.ciphertext + box.tag
        case "AES-256-CTR": return count(d, from: first)
        default: var last = first; return chain(d + Data(repeating: UInt8(16 - d.count % 16), count: 16 - d.count % 16), &last)
        }
    }

    /// What has to be in the picture for `block` to come out.
    func origin(of block: Data, after last: Data) -> Data {
        var out = [UInt8](repeating: 0, count: 16), n = 0
        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), [UInt8](key), key.count, nil, [UInt8](block), 16, &out, 16, &n)
        return Data(zip(out, last).map { $0 ^ $1 })
    }

    /// A unit of a picture in a stream. After 32 bytes, every tenth block of a slice is encrypted, but never the end.
    func unit(_ u: Data) -> Data {
        guard [1, 5].contains(u[u.startIndex] & 31), u.count > 48 else { return u }
        var out = u.prefix(32), rest = u.dropFirst(32), last = iv
        while !rest.isEmpty {
            if rest.count > 16 { out += chain(Data(rest.prefix(16)), &last); rest = rest.dropFirst(16) }
            out += rest.prefix(144)
            rest = rest.dropFirst(144)
        }
        // Nothing in there may look like the mark between two units.
        var zeros = 0
        return out.reduce(into: Data()) { d, b in
            if zeros == 2, b <= 3 { d.append(3); zeros = 0 }
            d.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
    }

    /// A moment of sound in a stream. What is in front of its first whole block, and what is left at the end, stays as it is.
    func sound(_ d: Data, clear: Int, _ last: inout Data) -> Data {
        let n = max(0, d.count - clear) / 16 * 16
        return d.prefix(clear) + chain(Data(d.dropFirst(clear).prefix(n)), &last) + d.dropFirst(clear + n)
    }
    func sound(_ d: Data, clear: Int) -> Data { var last = iv; return sound(d, clear: clear, &last) }
}

/// How the samples of a reel are encrypted, and how its file says so.
struct Cover {
    var lock = Lock(), scheme = "cbcs"
    /// So many blocks are encrypted, and then so many aren't.
    var pattern = (closed: 1, open: 9)
    /// How much of its beginning each sample has for itself. If that is nothing, they all have the lock's.
    var own = 0
    /// Which boxes tell about the samples, and whether they need eight bytes to say where.
    var says: Set<String> = ["senc"], isFar = false
    /// The pieces that aren't encrypted, and those that have another beginning. Either a group says so, or for the former, a second description.
    var clear: Set<Int> = [], others: Set<Int> = [], hasTwo = false, groupsAtTheFront = false
    var otherIV: Data { Data(lock.iv.reversed()) }
    /// Cuts a picture into parts: first some bytes that are clear, then some that aren't. Without any, and with sound, all is encrypted.
    var cut: (Data) -> [(clear: Int, closed: Int)] = { d in
        let a = min(d.count, 9), b = (d.count - a) / 3
        return [(a, b), (min(5, d.count - a - b), max(0, d.count - a - b - 5))]
    }
    /// The real slices of an H.264 picture, without their beginning.
    static func slices(_ d: Data) -> [(clear: Int, closed: Int)] {
        var list: [(Int, Int)] = [], at = 0, clear = 0
        while at < d.count {
            let n = 4 + d[(d.startIndex + at)..<(d.startIndex + at + 4)].reduce(0) { $0 << 8 | Int($1) }
            if [1, 5].contains(d[d.startIndex + at + 4] & 31), n > 60 { list.append((clear + 40, n - 40)); clear = 0 } else { clear += n }
            at += n
        }
        return clear > 0 ? list + [(clear, 0)] : list
    }

    private func beginning(_ piece: Int, _ n: Int) -> Data {
        if own == 0 { return others.contains(piece) ? otherIV : lock.iv }
        return Data(SHA256.hash(data: lock.key + be([piece, n])).prefix(own))
    }

    /// - Returns: the sample, and what has to be known about it.
    func close(_ d: Data, isPicture: Bool, piece: Int, _ n: Int) -> (data: Data, about: Data) {
        if clear.contains(piece) { return (d, hasTwo || !isPicture ? Data() : be(UInt16(0))) }
        let first = beginning(piece, n), whole = first + Data(count: 16 - first.count), told = isPicture ? cut(d) : [], parts = told.isEmpty ? [(0, d.count)] : told
        var out = Data(), at = 0, counted = 0
        for p in parts {
            out += d.dropFirst(at).prefix(p.clear)
            var rest = d.dropFirst(at + p.clear).prefix(p.closed), last = whole
            if scheme == "cenc" { out += lock.count(Data(rest), from: whole, at: counted); counted += p.closed } else {
                let (closed, open) = isPicture ? pattern : (0, 0)
                while !rest.isEmpty {
                    let n = closed == 0 ? rest.count / 16 * 16 : rest.count < 16 * closed ? 0 : 16 * closed
                    out += lock.chain(Data(rest.prefix(n)), &last)
                    out += rest.dropFirst(n).prefix(n == 0 || closed == 0 ? rest.count : 16 * open)
                    rest = rest.dropFirst(n == 0 || closed == 0 ? rest.count : n + 16 * open)
                }
            }
            at += p.clear + p.closed
        }
        return (out, (own > 0 ? first : Data()) + (isPicture ? be(UInt16(told.count)) + told.reduce(Data()) { $0 + be(UInt16($1.clear)) + be(UInt32($1.closed)) } : Data()))
    }

    /// What goes for a track or a group.
    private func settings(_ isPicture: Bool, isOn: Bool = true, _ iv: Data) -> Data {
        Data([0, scheme == "cbcs" && isPicture ? UInt8(pattern.closed << 4 | pattern.open) : 0, isOn ? 1 : 0, isOn ? UInt8(own) : 0]) + Data(repeating: 0xAB, count: 16) + (isOn && own == 0 ? Data([UInt8(iv.count)]) + iv : Data())
    }
    /// The descriptions of the track, in place of the one that it has.
    func kinds(_ kind: Data, _ isPicture: Bool) -> [Data] {
        let sinf = el("sinf", el("frma", kind.dropFirst(4).prefix(4)), el("schm", Data(count: 4), Data(scheme.utf8), be(UInt32(0x10000))), el("schi", el("tenc", be(UInt32(scheme == "cbcs" ? 1 << 24 : 0)), settings(isPicture, lock.iv))))
        return [el(isPicture ? "encv" : "enca", kind.dropFirst(8), sinf)] + (hasTwo ? [kind] : [])
    }
    /// The groups there are: without encryption, and with another beginning.
    func groups(_ isPicture: Bool) -> Data {
        let a = settings(isPicture, isOn: false, lock.iv), b = settings(isPicture, otherIV)
        return el("sgpd", be(UInt32(1 << 24)), Data("seig".utf8), be([0, 2, UInt32(a.count)] as [UInt32]), a, be(UInt32(b.count)), b)
    }
    /// What comes after the table of a piece.
    /// - Parameter at: where that is, counted from the beginning of the piece.
    func boxes(_ about: [Data], _ isPicture: Bool, piece: Int, at: Int) -> Data {
        var d = Data()
        if !hasTwo, clear.contains(piece) || others.contains(piece) {
            let group = (groupsAtTheFront ? 0 : 0x10000) + (clear.contains(piece) ? 1 : 2)
            d += el("sbgp", Data(count: 4), Data("seig".utf8), be([1, UInt32(about.count), UInt32(group)] as [UInt32])) + (groupsAtTheFront ? Data() : groups(isPicture))
        }
        guard about.contains(where: { !$0.isEmpty }) else { return d }
        let isEven = Set(about.map(\.count)).count == 1, all = about.reduce(Data(), +)
        if says.contains("saiz") {
            d += el("saiz", Data(count: 4), Data([isEven ? UInt8(about[0].count) : 0]), be(UInt32(about.count)), isEven ? Data() : Data(about.map { UInt8($0.count) }))
            let place = at + d.count + (isFar ? 24 : 20) + (says.contains("senc") ? 16 : 8)
            d += isFar ? el("saio", be([1 << 24, 1] as [UInt32]), be(UInt64(place))) : el("saio", be([0, 1, UInt32(place)] as [UInt32]))
        }
        return d + (says.contains("senc") ? el("senc", be([isPicture ? 2 : 0, UInt32(about.count)] as [UInt32]), all) : el("skip", all))
    }
}

/// A playlist and everything that it names.
private struct Site {
    var list = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:2\n", files: [String: Data] = [:]

    /// - Parameter inside: the key is written into the playlist.
    mutating func key(_ method: String, _ key: Data, iv: Data? = nil, inside: Bool = false) {
        let name = "key\(files.count)"
        if !inside { files[name] = key }
        list += "#EXT-X-KEY:METHOD=\(method),URI=\"\(inside ? "data:text/plain;base64," + key.base64EncodedString() : name)\"" + (iv.map { ",IV=0x" + $0.map { String(format: "%02x", $0) }.joined() } ?? "") + "\n"
    }
    mutating func front(_ d: Data) { list += "#EXT-X-MAP:URI=\"\(add(d))\"\n" }
    mutating func piece(_ d: Data) { list += "#EXTINF:1,\n\(add(d))\n" }
    private mutating func add(_ d: Data) -> String { let name = "\(files.count)." + (d.first == 0x47 ? "ts" : d.first == 0xFF || d.starts(with: Data("ID3".utf8)) ? "aac" : "mp4"); files[name] = d; return name }

    func replies(_ folder: String) -> [String: PageServer.Reply] {
        Dictionary(uniqueKeysWithValues: files.map { ("/\(folder)/\($0)", PageServer.Reply(type: "application/octet-stream", body: $1)) } + [("/\(folder)/list.m3u8", PageServer.Reply(type: "application/vnd.apple.mpegurl", body: Data((list + "#EXT-X-ENDLIST\n").utf8)))])
    }
}

// MARK: - The tests

/// Videos that are encrypted in the ways that belong to HLS itself, and those that have to stay closed.
final class EncryptionTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        setenv("DOWNPOUR_NO_TOOLS", "1", 1)
    }
    override func tearDown() {
        unsetenv("DOWNPOUR_NO_TOOLS")
        try? FileManager.default.removeItem(at: folder)
    }

    private func cipher(_ method: PieceCipher.Method = .samples, _ lock: Lock = Lock()) -> PieceCipher { PieceCipher(.init(url: folder, iv: lock.iv, method: method), key: lock.key) }
    private func file(_ d: Data) throws -> URL { let url = folder.appendingPathComponent(UUID().uuidString); try d.write(to: url); return url }
    /// The joiner makes the same of the same film, byte by byte.
    private func joined(_ files: Data...) throws -> Data {
        let work = folder.appendingPathComponent("joined")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        return try Data(contentsOf: MP4Joiner.join(files.map(file), in: work))
    }
    private func opened(stream d: Data, _ c: PieceCipher? = nil) throws -> Data { let url = try file(d); try (c ?? cipher()).openStream(url); return try Data(contentsOf: url) }
    private func opened(_ d: Data, _ c: PieceCipher?) throws -> Data { let url = try file(d); _ = try MP4Joiner.open(url, with: c); return try Data(contentsOf: url) }
    private func refuses(_ why: DownloadError, _ what: String = "", line: UInt = #line, _ body: () throws -> Any) { XCTAssertThrowsError(try body(), what, line: line) { XCTAssertEqual($0 as? DownloadError, why, what, line: line) } }

    /// The opening of an MP4 and its pieces, as they are served.
    private func cut(_ d: Data) -> [Data] {
        var list = [Data()], at = 0
        while at < d.count { let n = d[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }; if d[(at + 4)..<(at + 8)] == Data("moof".utf8) { list.append(Data()) }; list[list.count - 1] += d[at..<at + n]; at += n }
        return list
    }
    /// The same film in MP4: its picture and its sound.
    private func reels(_ clip: Clip) throws -> (picture: Reel, sound: Reel) {
        let film = try MP4Film(joined(clip.packed()))
        let picture = Reel(isPicture: true, scale: 90_000, moments: clip.pictures.map { .init(time: $0.time, length: 3000, shift: Int32($0.shown - $0.time), isKey: $0.isKey, data: $0.inMP4) }, kind: film.tracks[0].kinds[0], perPiece: 30, start: 90_000)
        return (picture, Reel(isPicture: false, scale: 48_000, moments: clip.sounds.enumerated().map { .init(time: Int64($0.offset) * 1024, length: 1024, isKey: true, data: $0.element.data) }, kind: film.tracks[1].kinds[0], perPiece: 47, start: 48_000))
    }

    /// A second of it, as servers cut it.
    private func second(_ n: Int, of clip: Clip) -> Data { var shape = Clip.Shape(); shape.clock = 90_000 * Int64(n + 1); return clip.cut(n..<n + 1).packed(shape) }

    // MARK: - What has to work

    /// Whether the maker is right, others have to say. Here it is ffmpeg, which has read the same papers. When this was written,
    /// Apple's own player was asked as well: it agrees on streams, and doesn't play MP4 with a key that everybody gets.
    func testTheMakerIsRight() async throws {
        unsetenv("DOWNPOUR_NO_TOOLS")
        guard let ffmpeg = Tool.find("ffmpeg") else { throw XCTSkip("needs ffmpeg") }
        /// A sum for every picture and every moment of sound that it gets out of this.
        func decode(_ arguments: String...) async throws -> [String] {
            let r = try await Tool.run(ffmpeg, ["-v", "error"] + arguments + ["-f", "framemd5", "-"])
            return String(decoding: r.output, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("#") }.map { String($0.prefix(1)) + $0.split(separator: ",").last! }
        }
        let lock = Lock(), hex = lock.key.map { String(format: "%02x", $0) }.joined()
        func play(_ pieces: [Data], _ lock: Lock?) async throws -> [String] {
            var site = Site()
            if let lock { site.key("SAMPLE-AES", lock.key, iv: lock.iv) }
            pieces.forEach { site.piece($0) }
            for (name, d) in site.files { try d.write(to: folder.appendingPathComponent(name)) }
            let list = folder.appendingPathComponent("list.m3u8")
            try (site.list + "#EXT-X-ENDLIST\n").write(to: list, atomically: true, encoding: .utf8)
            return try await decode("-allowed_extensions", "ALL", "-i", list.path)
        }
        var clip = try await Clip.encoded(seconds: 3, width: 320, height: 180, isNoisy: true, in: folder)
        let (picture, sound) = try reels(clip), clear = try await play((0...clip.pictures.last!.piece).map { second($0, of: clip) }, nil)
        clip.lock = lock
        let closed = try await play((0...clip.pictures.last!.piece).map { second($0, of: clip) }, lock)
        // What is left when the last piece has been read, it doesn't decrypt any more. Others are made from the last picture.
        XCTAssertGreaterThan(clear.filter { $0.hasPrefix("0") }.count, 80); XCTAssertGreaterThan(clear.filter { $0.hasPrefix("1") }.count, 130)
        XCTAssertEqual(closed.filter { $0.hasPrefix("0") }.dropLast(4), clear.filter { $0.hasPrefix("0") }.dropLast(4))
        XCTAssertEqual(closed.filter { $0.hasPrefix("1") }, clear.filter { $0.hasPrefix("1") })
        // Dolby's sound. At this rate, each moment has 768 bytes.
        for (name, plain, other) in [("ac3", 0x81, 0xC1), ("eac3", 0x87, 0xC2)] as [(String, UInt8, UInt8)] {
            let file = folder.appendingPathComponent("sound." + name)
            _ = try await Tool.run(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:duration=3:sample_rate=48000", "-c:a", name, "-b:a", "192k", "-f", name, file.path])
            let all = try Data(contentsOf: file)
            func pack(_ type: UInt8, _ change: (Data) -> Data) -> Data {
                var p = Packer()
                p.tables(map: 0x1000, [(type, 0x101, Data())])
                for i in stride(from: 0, to: all.count, by: 768) { p.packet(of: 0x101, 0xBD, change(all[i..<i + 768]), shown: Int64(i / 768) * 2880) }
                return p.data
            }
            let clear = try await play([pack(plain) { $0 }], nil), closed = try await play([pack(other) { lock.sound($0, clear: 16) }], lock)
            XCTAssertGreaterThan(clear.count, 90, name)
            XCTAssertEqual(closed.dropLast(), clear.dropLast(), name)
        }

        for var reel in [picture, sound] {
            let clear = try await decode("-i", file(reel.inPieces).path)
            XCTAssertGreaterThan(clear.count, 80)
            for (name, change) in [
                ("the same for all", { _ in }), ("its own for each", { $0.own = 16 }), ("somewhere in the file", { $0.own = 16; $0.says = ["saiz"] }), ("told twice", { $0.own = 8; $0.says = ["saiz", "senc"] }),
                ("numbered", { $0.scheme = "cenc"; $0.own = 8 }), ("numbered, with all of it", { $0.scheme = "cenc"; $0.own = 16 }), ("numbered, somewhere in the file", { $0.scheme = "cenc"; $0.own = 8; $0.says = ["saiz"] }),
                ("numbered beyond the largest number", { $0.scheme = "cenc"; $0.lock.iv = Data([1, 2, 3, 4, 5, 6, 7, 8] + [UInt8](repeating: 255, count: 7) + [250]) }),
            ] as [(String, (inout Cover) -> Void)] {
                reel.cover = Cover(lock: lock)
                reel.cover!.cut = Cover.slices
                change(&reel.cover!)
                let result = try await decode("-decryption_key", hex, "-i", file(reel.inPieces).path)
                XCTAssertEqual(result, clear, name)
            }
        }
    }

    /// They are read a megabyte at a time. Not all of them are filled up at the end, and the last block can be missing a few bytes.
    func testLongPieces() throws {
        let noise = Data((0..<2_100_000).map { UInt8(truncatingIfNeeded: $0 &* 37 >> 3) }), long = Lock(key: Data((0..<32).map { 255 - $0 }))
        for (method, lock) in [(PieceCipher.Method.aes128, Lock()), (.aes256, long), (.numbered, long), (.sealed, long)] { for size in [1 << 20 - 1, 1 << 20, noise.count, 15, 1] {
            let plain = noise.prefix(size), url = try file(lock.whole(plain, method.rawValue))
            XCTAssertTrue(try cipher(method, lock).openAll(url))
            XCTAssertEqual(try Data(contentsOf: url), plain, "\(method), \(size) bytes")
        } }
        var last = Lock().iv
        let bare = Lock().chain(noise.prefix(1 << 20 + 32), &last)
        for more in [0, 5] {
            let url = try file(bare + Data(count: more))
            XCTAssertFalse(try cipher(.aes128).openAll(url))
            XCTAssertEqual(try Data(contentsOf: url), noise.prefix(1 << 20 + 32))
        }
    }

    func testStreams() throws {
        let lock = Lock()
        var clip = Clip()
        // What is encrypted can look like the mark between two units, and what isn't can have been changed for that reason before.
        for (i, block) in [[9, 9, 9, 9, 9, 9, 0, 0, 1, 7, 7, 7, 7, 7, 7, 7], [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], [5, 0, 0, 3, 0, 0, 3, 0, 0, 2, 4, 4, 4, 4, 0, 0]].enumerated() as EnumeratedSequence<[[UInt8]]> {
            clip.pictures[i * 5 + 1].units[0].replaceSubrange(32..<48, with: lock.origin(of: Data(block), after: lock.iv))
            clip.pictures[i * 5 + 2].units[0].replaceSubrange(60..<68, with: [0, 0, 3, 1, 0, 0, 3, 0])
        }
        // The shortest one that has something encrypted in it, the longest without, and those around the next step.
        for (i, size) in [48, 49, 64, 65, 208, 209, 224].enumerated() { clip.pictures[20 + i].units = [clip.pictures[20 + i].units[0].prefix(2) + Data(repeating: 0x5A, count: size - 2)] }
        for (i, size) in [15, 16, 31, 32, 33].enumerated() { clip.sounds[20 + i].data = Data((0..<size).map { UInt8($0 + 1) }) }
        let shapes: [(String, (inout Clip.Shape) -> Void)] = [
            ("plain", { _ in }), ("other numbers", { $0.numbers = (0x20, 0x1FFE, 0x31) }), ("moments that go on in the next packet", { $0.splitsSound = true }), ("one moment at a time", { $0.perPacket = 1 }), ("empty packets", { $0.hasPadding = true }),
            ("hidden behind a picture", { $0.disguise = Data([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]) + Data(repeating: 0x47, count: 90) }), ("no sign where a picture begins", { $0.hasDelimiters = false }), ("a missing piece", { $0.missing = [2] }),
        ]
        for (name, change) in shapes {
            var shape = Clip.Shape(), closed = clip
            change(&shape)
            closed.lock = lock
            let plain = clip.packed(shape), stream = try opened(stream: closed.packed(shape))
            XCTAssertEqual(stream.count, closed.packed(shape).count, "nothing moves")
            XCTAssertEqual(try joined(stream), try joined(plain), name)
            // Only one of them.
            XCTAssertEqual(try joined(opened(stream: closed.packed(shape, hasSound: false)), clip.loose(shape.clock)), try joined(clip.packed(shape, hasSound: false), clip.loose(shape.clock)), name)
        }
        // Some send every packet twice, and some don't encrypt what they say they do.
        var closed = clip
        closed.lock = lock
        let packets = closed.packed(), twice = stride(from: 0, to: packets.count, by: 188).reduce(into: Data()) { $0 += packets[$1..<$1 + 188] + packets[$1..<$1 + 188] }
        XCTAssertEqual(try joined(opened(stream: twice)), try joined(clip.packed()))
        XCTAssertEqual(try opened(stream: clip.packed()), clip.packed())
        // Sound in pieces of its own, one of them so long that it isn't read at once.
        for var song in [clip, Clip(seconds: 200)] {
            let plain = song.loose(90_000)
            song.lock = lock
            XCTAssertGreaterThan(plain.count, song.sounds.count > 1000 ? 3 << 19 : 0)
            XCTAssertEqual(try opened(stream: song.loose(90_000)), plain)
        }
    }

    /// Dolby's sound. With more than six loudspeakers, what is for the others comes right behind each moment, and the chain goes on in there.
    func testOtherSound() throws {
        let lock = Lock(), plain: [UInt8] = [0x0B, 0x77, 0, 0, 0x14, 0x40, 0x43, 0xE1], better: [UInt8] = [0x0B, 0x77, 0x01, 0x7F, 0x34, 0x87, 0xC0, 0x03], more: [UInt8] = [0x0B, 0x77, 0x40, 0x3F, 0x34, 0x87, 0xC0, 0x03]
        func part(_ head: [UInt8], _ size: Int, _ n: Int) -> Data { Data(head) + Data((0..<size - 8).map { UInt8(truncatingIfNeeded: $0 * 7 + n) | 1 }) }
        for (name, types, moments) in [("AC-3", (0x81, 0xC1), (0..<90).map { [part(plain, 768, $0)] }), ("E-AC-3", (0x87, 0xC2), (0..<90).map { [part(better, 768, $0)] }), ("E-AC-3 for eight", (0x87, 0xC2), (0..<4000).map { [part(better, 768, $0), part(more, 128, $0)] })] as [(String, (UInt8, UInt8), [[Data]])] {
            func pack(_ type: UInt8, _ change: ([Data]) -> Data) -> (stream: Data, loose: Data) {
                let all = moments.map(change)
                var p = Packer()
                p.tables(map: 0x1000, [(type, 0x101, Data())])
                for (n, d) in all.prefix(90).enumerated() { p.packet(of: 0x101, 0xBD, d, shown: Int64(n) * 2880) }
                return (p.data, all.reduce(Data(), +))
            }
            let clear = pack(types.0) { $0.reduce(Data(), +) }, closed = pack(types.1) { var last = lock.iv; return $0.reduce(into: Data()) { $0 += lock.sound($1, clear: 16, &last) } }
            XCTAssertEqual(try opened(stream: closed.stream), clear.stream, name)
            XCTAssertEqual(try opened(stream: closed.loose), clear.loose, name)
        }
    }

    func testMP4() throws {
        let shapes: [(String, (inout Cover) -> Void)] = [
            ("the same for all", { _ in }), ("its own for each", { $0.own = 16 }), ("half of its own", { $0.own = 8 }), ("somewhere in the file", { $0.own = 16; $0.says = ["saiz"] }), ("told twice", { $0.own = 16; $0.says = ["saiz", "senc"] }), ("five by five", { $0.pattern = (5, 5) }), ("all blocks", { $0.pattern = (0, 0) }),
            ("numbered", { $0.scheme = "cenc"; $0.own = 8 }), ("numbered to the end", { $0.scheme = "cenc"; $0.own = 16 }), ("numbered, somewhere far away", { $0.scheme = "cenc"; $0.own = 8; $0.says = ["saiz"]; $0.isFar = true }), ("no parts", { $0.scheme = "cenc"; $0.own = 8; $0.cut = { _ in [] } }),
            ("a clear beginning", { $0.clear = [0, 1, 2] }), ("a clear beginning, told at the front", { $0.clear = [0, 1, 2]; $0.groupsAtTheFront = true }), ("a clear end with a description of its own", { $0.clear = [30, 31, 32, 33, 34, 35]; $0.hasTwo = true }), ("another one in between", { $0.others = [4, 5]; $0.clear = [6] }), ("numbered, and clear in between", { $0.scheme = "cenc"; $0.own = 8; $0.clear = [3] }),
        ]
        let ways: [(String, (inout Reel) -> Void)] = [("", { _ in }), ("only what differs", { $0.isTerse = true }), ("counted from the start of the file", { $0.usesOldPlaces = true }), ("other boxes in between", { $0.isPadded = true }), ("some other track first", { $0.id = 7; $0.hasOther = true }), ("long numbers", { $0.isLong = true })]
        for clear in [Reel.picture(count: 360, size: 20..<900), Reel.sound()] {
            for (name, change) in shapes { for (way, shape) in ways where way == "" || name == shapes[0].0 || name == shapes[7].0 || name == shapes[3].0 {
                var plain = clear, closed: Reel
                shape(&plain)
                closed = plain
                closed.cover = Cover()
                change(&closed.cover!)
                let numbers = PieceCipher.Method.numberedSamples, d = closed.inPieces, result = try opened(d, cipher(closed.cover!.scheme == "cenc" ? numbers : .samples))
                XCTAssertEqual(result.count, d.count, "nothing moves")
                XCTAssertEqual(try joined(result), try joined(plain.inPieces), "\(name), \(way)")
                for word in ["encv", "enca", "sinf", "senc", "saiz", "saio", "seig"] { XCTAssertNil(result.range(of: Data(word.utf8)), "\(name), \(way): \(word) is still there") }
            } }
        }
        // Picture and sound in the same pieces, each with its own way.
        var picture = Reel.picture(count: 120, size: 20..<900), sound = Reel.sound(count: 200)
        let plain = try joined(Reel.together(picture, sound, usesOffsets: true, isOldStyle: false))
        picture.cover = Cover(); sound.cover = Cover(own: 16)
        XCTAssertEqual(try joined(opened(Reel.together(picture, sound, usesOffsets: true, isOldStyle: false), cipher())), plain)
        // After the largest number comes the smallest, and what is in front of it doesn't change.
        picture.cover = Cover(lock: Lock(iv: Data([1, 2, 3, 4, 5, 6, 7, 8] + [UInt8](repeating: 255, count: 7) + [250])), scheme: "cenc")
        XCTAssertEqual(try joined(opened(picture.inPieces, cipher(.numberedSamples, picture.cover!.lock))), try joined(Reel.picture(count: 120, size: 20..<900).inPieces))
        // The file doesn't say what the first block is mixed with. Then what the playlist says has to do.
        picture.cover = Cover()
        var silent = picture.inPieces
        while let r = silent.range(of: Data([16]) + Lock().iv) { silent.replaceSubrange(r, with: Data(count: 17)) }
        XCTAssertNotEqual(silent, picture.inPieces)
        XCTAssertEqual(try joined(opened(silent, cipher())), try joined(Reel.picture(count: 120, size: 20..<900).inPieces))
    }

    /// What somebody sees and hears who plays it: a sum for every picture, and one for the sound.
    private func decoded(_ url: URL) async throws -> [String] {
        let asset = AVURLAsset(url: url)
        var sums: [String] = []
        for type in [AVMediaType.video, .audio] {
            guard let track = try await asset.loadTracks(withMediaType: type).first else { continue }
            let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: track, outputSettings: type == .video ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] : [AVFormatIDKey: kAudioFormatLinearPCM])
            var all = SHA256()
            reader.add(output); reader.startReading()
            while let sample = output.copyNextSampleBuffer() {
                if let image = CMSampleBufferGetImageBuffer(sample) {
                    var one = SHA256()
                    CVPixelBufferLockBaseAddress(image, .readOnly)
                    for p in 0..<2 { for y in 0..<CVPixelBufferGetHeightOfPlane(image, p) { one.update(bufferPointer: UnsafeRawBufferPointer(start: CVPixelBufferGetBaseAddressOfPlane(image, p)! + y * CVPixelBufferGetBytesPerRowOfPlane(image, p), count: 320)) } }
                    CVPixelBufferUnlockBaseAddress(image, .readOnly)
                    sums.append("\(CMSampleBufferGetPresentationTimeStamp(sample).seconds) \(one.finalize())")
                } else if let block = CMSampleBufferGetDataBuffer(sample) { all.update(data: try block.dataBytes()) }
            }
            XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
            if type == .audio { sums.append("\(all.finalize())") }
        }
        return sums
    }

    /// Downloads a video from its playlist, as the app does it.
    private func fetch(_ server: PageServer, _ folder: String = "film", sound: String? = nil, into work: String = UUID().uuidString) async throws -> URL {
        func list(_ name: String) -> URL { server.base.appendingPathComponent(name + "/list.m3u8") }
        return try await StreamDownload(spec: RequestSpec(url: list(folder)), source: .hls(playlist: list(folder), audio: sound.map(list)), work: self.folder.appendingPathComponent(work)).run()
    }

    /// Real pictures and real sound, in every way there is, from the playlist to the finished file.
    func testTheWholeWay() async throws {
        let clear = try await Clip.encoded(seconds: 4, width: 320, height: 180, isNoisy: true, in: folder), last = clear.pictures.last!.piece, lock = Lock(), long = Lock(key: Data((0..<32).map { $0 * 5 + 3 }))
        var closed = clear, sites: [String: Site] = [:]
        closed.lock = lock
        func numbered(_ n: Int) -> Data { Data(count: 15) + [UInt8(n)] }

        sites["clear"] = Site()
        for n in 0...last { sites["clear"]!.piece(second(n, of: clear)) }
        // All of a piece. If the playlist says nothing about it, the first block is mixed with the number of the piece.
        for (method, lock) in [("AES-128", lock), ("AES-256", long), ("AES-256-CTR", long), ("AES-256-GCM", long)] {
            for isSaid in [true, false] where method != "AES-256-GCM" || !isSaid {
                var site = Site()
                site.list += "#EXT-X-MEDIA-SEQUENCE:7\n"
                site.key(method, lock.key, iv: isSaid ? lock.iv : nil, inside: isSaid)
                for n in 0...last { site.piece(try lock.whole(second(n, of: clear), method, isSaid ? nil : numbered(7 + n))) }
                sites["\(method) \(isSaid ? "with" : "without") a beginning"] = site
            }
        }
        // Only what is inside, and then everything mixed: from clear to encrypted and back, with other keys and methods.
        var inside = Site(), loose = Site(), mixed = Site()
        inside.key("SAMPLE-AES", lock.key, iv: lock.iv)
        for n in 0...last { inside.piece(second(n, of: closed)) }
        sites["SAMPLE-AES"] = inside
        loose.key("SAMPLE-AES", lock.key, iv: lock.iv)
        for n in 0...3 { loose.piece(closed.cut(n..<n + 1).loose(90_000 * Int64(n + 1))) }
        var picture = Site()
        for n in 0...last { var shape = Clip.Shape(); shape.clock = 90_000 * Int64(n + 1); picture.piece(clear.cut(n..<n + 1).packed(shape, hasSound: false)) }
        closed.lock!.iv = numbered(1)
        mixed.piece(second(0, of: clear))
        mixed.key("SAMPLE-AES", lock.key)
        mixed.piece(second(1, of: closed))
        mixed.key("AES-256", long.key, iv: long.iv, inside: true)
        mixed.piece(try long.whole(second(2, of: clear), "AES-256"))
        mixed.list += "#EXT-X-KEY:METHOD=NONE\n"
        for n in 3...last { mixed.piece(second(n, of: clear)) }
        sites["mixed"] = mixed

        var replies = picture.replies("picture").merging(loose.replies("loose")) { a, _ in a }
        for (name, site) in sites { replies.merge(site.replies(name.replacingOccurrences(of: " ", with: "_"))) { a, _ in a } }
        // The same film in MP4, where the sound comes on its own.
        let (eye, ear) = try reels(clear)
        for (name, change) in [("mp4", nil), ("cbcs", { $0.own = 0 }), ("cenc", { $0.scheme = "cenc"; $0.own = 8 })] as [(String, ((inout Cover) -> Void)?)] {
            for (kind, reel) in [("eye", eye), ("ear", ear)] {
                var reel = reel, site = Site()
                if let change { reel.cover = Cover(lock: lock); reel.cover!.cut = Cover.slices; change(&reel.cover!); site.key(name == "cenc" ? "SAMPLE-AES-CTR" : "SAMPLE-AES", lock.key) }
                let pieces = cut(reel.inPieces)
                site.front(pieces[0])
                pieces.dropFirst().forEach { site.piece($0) }
                replies.merge(site.replies("\(name)-\(kind)")) { a, _ in a }
            }
        }
        let server = try PageServer(replies), original = try await fetch(server, "clear"), seen = try await decoded(original)
        XCTAssertGreaterThan(seen.count, 80); XCTAssertEqual(Set(seen.map { $0.suffix(64) }).count, seen.count, "every picture is another one")
        for name in sites.keys.sorted() {
            let result = try await fetch(server, name.replacingOccurrences(of: " ", with: "_")), now = try await decoded(result)
            XCTAssertEqual(now, seen, name)
            XCTAssertEqual(try Data(contentsOf: result), try Data(contentsOf: original), name)
        }
        let parts = try await fetch(server, "picture", sound: "loose")
        XCTAssertEqual(try MP4Film(Data(contentsOf: parts)).tracks.map(\.data), try MP4Film(Data(contentsOf: original)).tracks.map(\.data), "sound on its own")
        let plain = try await fetch(server, "mp4-eye", sound: "mp4-ear"), shown = try await decoded(plain)
        for name in ["cbcs", "cenc"] {
            let result = try await fetch(server, name + "-eye", sound: name + "-ear"), now = try await decoded(result)
            XCTAssertEqual(now, shown, name)
            XCTAssertEqual(try Data(contentsOf: result), try Data(contentsOf: plain), name)
        }
        // The same pictures as in the stream, whatever they are packed in.
        XCTAssertEqual(shown.dropLast().map { $0.split(separator: " ").last }, seen.dropLast().map { $0.split(separator: " ").last })
    }

    /// The front of a video can be encrypted like its pieces, or not at all. And there can be several.
    func testFronts() async throws {
        let film = Reel.picture(count: 60, size: 20..<900), pieces = cut(film.inPieces), lock = Lock(), whole = try joined(film.inPieces)
        func site(_ make: (inout Site) throws -> Void) rethrows -> Site { var s = Site(); try make(&s); return s }
        func closed(_ change: (inout Cover) -> Void) -> [Data] { var r = film; r.cover = Cover(); change(&r.cover!); return cut(r.inPieces) }
        let half = closed { $0.clear = [0, 1, 2] }, two = closed { $0.clear = [0, 1, 2]; $0.hasTwo = true }, all = closed { _ in }
        let sites: [(String, Site)] = [
            ("encrypted", try site { s in s.key("AES-128", lock.key, iv: lock.iv); s.front(try lock.whole(pieces[0], "AES-128")); for p in pieces.dropFirst() { s.piece(try lock.whole(p, "AES-128")) } }),
            ("encrypted, and nothing is said about the beginning", try site { s in s.list += "#EXT-X-MEDIA-SEQUENCE:3\n"; s.key("AES-128", lock.key); s.front(try lock.whole(pieces[0], "AES-128", Data(count: 15) + [3])); for (n, p) in pieces.dropFirst().enumerated() { s.piece(try lock.whole(p, "AES-128", Data(count: 15) + [UInt8(3 + n)])) } }),
            ("said to be encrypted, but it isn't", try site { s in s.key("AES-128", lock.key, iv: lock.iv); s.front(pieces[0]); for p in pieces.dropFirst() { s.piece(try lock.whole(p, "AES-128")) } }),
            ("before the key", try site { s in s.front(pieces[0]); s.key("AES-128", lock.key, iv: lock.iv); for p in pieces.dropFirst() { s.piece(try lock.whole(p, "AES-128")) } }),
            ("encrypted, but not the pieces", try site { s in s.key("AES-128", lock.key, iv: lock.iv); s.front(try lock.whole(pieces[0], "AES-128")); s.list += "#EXT-X-KEY:METHOD=NONE\n"; pieces.dropFirst().forEach { s.piece($0) } }),
            ("a clear beginning in a group of its own", site { s in s.front(half[0]); half[1...3].forEach { s.piece($0) }; s.key("SAMPLE-AES", lock.key); half[4...].forEach { s.piece($0) } }),
            ("a clear beginning with a description of its own", site { s in s.front(two[0]); two[1...3].forEach { s.piece($0) }; s.key("SAMPLE-AES", lock.key); two[4...].forEach { s.piece($0) } }),
        ]
        var replies: [String: PageServer.Reply] = [:]
        for (n, (_, s)) in sites.enumerated() { replies.merge(s.replies("\(n)")) { a, _ in a } }
        // The front of a stream has its tables, and nobody has to encrypt them.
        let clip = Clip(seconds: 2), tables = clip.packed().prefix(376)
        replies.merge(try site { s in s.key("AES-128", lock.key); s.front(tables); for n in 0...1 { s.piece(try lock.whole(second(n, of: clip), "AES-128", Data(count: 15) + [UInt8(n)])) } }.replies("tables")) { a, _ in a }
        // Another front in the middle, first without encryption and then with it. The joiner then counts anew, so this is compared with the same in clear.
        for (name, first, rest, lines) in [("a", pieces, pieces, false), ("b", pieces, all, true), ("c", all, pieces, true)] {
            replies.merge(site { s in
                if lines, first == all { s.key("SAMPLE-AES", lock.key) }
                s.front(first[0]); first[1...3].forEach { s.piece($0) }
                if lines { if rest == all { s.key("SAMPLE-AES", lock.key) } else { s.list += "#EXT-X-KEY:METHOD=NONE\n" } }
                s.front(rest[0]); rest[4...].forEach { s.piece($0) }
            }.replies(name)) { a, _ in a }
        }
        let server = try PageServer(replies)
        for (n, (name, _)) in sites.enumerated() { let result = try await fetch(server, "\(n)"); XCTAssertEqual(try Data(contentsOf: result), whole, name) }
        let stream = try await fetch(server, "tables")
        XCTAssertEqual(try Data(contentsOf: stream), try joined(tables + second(0, of: clip) + second(1, of: clip)))
        let a = try await fetch(server, "a"), b = try await fetch(server, "b"), c = try await fetch(server, "c")
        XCTAssertEqual(try Data(contentsOf: b), try Data(contentsOf: a)); XCTAssertEqual(try Data(contentsOf: c), try Data(contentsOf: a))
    }

    /// What an earlier run has left behind doesn't say any more that it was encrypted. The site can also have another key by now.
    func testGoingOnTheNextDay() async throws {
        let film = Reel.picture(count: 480, size: 3000..<5000)
        /// - Parameter end: what comes after this one is refused.
        func replies(_ lock: Lock, until end: Int = .max) -> [String: PageServer.Reply] {
            var reel = film, site = Site()
            reel.cover = Cover(lock: lock, own: 16)
            let pieces = cut(reel.inPieces)
            site.key("SAMPLE-AES", lock.key)
            site.front(pieces[0])
            pieces.dropFirst().forEach { site.piece($0) }
            var all = site.replies("film")
            for name in all.keys { if let n = Int(name.dropFirst(6).prefix { $0.isNumber }), n > end { all[name]!.status = 403 } }
            return all
        }
        let first = try PageServer(replies(Lock(), until: 20)), second = try PageServer(replies(Lock(key: Data((0..<16).map { $0 * 9 + 2 }))))
        do { _ = try await fetch(first, into: "work"); XCTFail("most of it was refused") } catch { XCTAssertEqual(DownloadError(error), .linkExpired(403)) }
        let result = try await fetch(second, into: "work")
        XCTAssertEqual(try Data(contentsOf: result), try joined(film.inPieces))
        XCTAssertEqual(second.requests.filter { $0.hasSuffix(".mp4") }.count, 29 + 1 + 1, "what was missing, one to compare, and the front")
    }

    // MARK: - What stays closed

    /// Whatever the playlist says about it, a video that says it is encrypted is only joined once it has been opened.
    func testWhatStaysClosed() async throws {
        var clip = Clip(seconds: 2), picture = Reel.picture(count: 60), sound = Reel.sound(count: 90)
        clip.lock = Lock(); picture.cover = Cover(); sound.cover = Cover()
        // Nobody has named a key.
        refuses(.protected) { try joined(clip.packed()) }
        refuses(.protected) { try joined(clip.packed(hasSound: false)) }
        refuses(.protected) { try joined(clip.packed(hasPicture: false)) }
        for d in [picture.inPieces, sound.inPieces] { refuses(.protected) { try joined(d) }; refuses(.protected) { try opened(d, nil) } }
        // A key alone doesn't help if it is encrypted in a way that HLS doesn't have.
        refuses(.protected) { try opened(stream: clip.packed(), cipher(.numberedSamples)) }
        for scheme in ["cens", "cbc1", "piff", "adkm"] { refuses(.protected, scheme) { try opened(picture.inPieces.replacing("cbcs", scheme), cipher()) } }
        refuses(.protected, "without a word about how") { try opened(picture.inPieces.replacing("tenc", "tenx"), cipher()) }
        // An ordinary file, not in pieces. HLS doesn't have that, and there it is nobody's key.
        for (kind, reel) in [("encv", Reel.picture()), ("enca", Reel.sound()), ("drmi", Reel.picture()), ("drms", Reel.sound())] {
            var reel = reel
            reel.kind = Data(Cover().kinds(reel.kind, reel.isPicture)[0].enumerated().map { (4..<8).contains($0.offset) ? [UInt8](kind.utf8)[$0.offset - 4] : $0.element })
            for d in [reel.ordinary, Reel.both(Reel.picture(), reel)] where kind.hasPrefix("enc") { refuses(.protected, kind) { try opened(d, cipher()) } }
            let url = try file(reel.ordinary)
            do { let made = try await Muxer.mux([.init(url: url, container: "mp4", isVideo: true)], in: folder); XCTFail("\(kind): made \(made.lastPathComponent)") } catch { XCTAssertEqual(error as? DownloadError, .protected, kind) }
        }

        // The same from the playlist on. What has no key of its own isn't opened with that of its neighbours.
        let pieces = cut(picture.inPieces), clear = cut(Reel.picture(count: 60).inPieces)
        func site(_ make: (inout Site) -> Void) -> [String: PageServer.Reply] { var s = Site(); make(&s); return s.replies("film") }
        for (name, replies) in [
            ("no key", site { s in s.front(pieces[0]); pieces.dropFirst().forEach { s.piece($0) } }),
            ("no key for the end", site { s in s.key("SAMPLE-AES", Lock().key); s.front(pieces[0]); s.piece(pieces[1]); s.list += "#EXT-X-KEY:METHOD=NONE\n"; pieces.dropFirst(2).forEach { s.piece($0) } }),
            ("a key for something else", site { s in s.key("AES-128", Lock().key, iv: Lock().iv); s.front(pieces[0]); for p in pieces.dropFirst() { s.piece((try? Lock().whole(p, "AES-128")) ?? p) } }),
            ("a DRM system", site { s in s.list += "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\",KEYFORMAT=\"com.apple.streamingkeydelivery\"\n"; s.front(pieces[0]); pieces.dropFirst().forEach { s.piece($0) } }),
            ("a DRM system for the beginning", site { s in s.list += "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\",KEYFORMAT=\"com.apple.streamingkeydelivery\"\n"; s.front(pieces[0]); s.piece(pieces[1]); s.key("AES-128", Lock().key, iv: Lock().iv); s.front(clear[0]); s.piece((try? Lock().whole(clear[2], "AES-128")) ?? clear[2]) }),
            ("an address for something else", site { s in s.list += "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\"\n"; s.front(pieces[0]); pieces.dropFirst().forEach { s.piece($0) } }),
        ] {
            let server = try PageServer(replies)
            do { let made = try await fetch(server); XCTFail("\(name): made \(made.lastPathComponent)") } catch { XCTAssertEqual(error as? DownloadError, .protected, name) }
        }
    }

    // MARK: - What must not hurt

    /// The address of a key can lead to anything.
    func testWhatIsNoKey() async throws {
        let film = Reel.picture(count: 60), pieces = cut(film.inPieces), lock = Lock()
        for (method, size) in [("AES-128", 16), ("SAMPLE-AES", 16), ("AES-256", 32), ("AES-256-GCM", 32)] {
            let page = Data("<!DOCTYPE html><title>Log in</title><p>Please log in first.".utf8)
            for (name, key, why) in [("nothing", Data(), DownloadError.linkExpired(403)), ("a page", page, .linkExpired(403)), ("a message", Data("{\"error\":\"expired\",\"code\":4031}".utf8), .linkExpired(403)), ("too short", Data(repeating: 0xE3, count: size - 1), .protected), ("too long", Data(repeating: 0xE3, count: size + 1), .protected), ("twice", Data(repeating: 0xE3, count: 2 * size), .protected)] {
                for inside in [false, true] where !inside || name == "too short" {
                    var site = Site()
                    site.key(method, key, iv: method == "AES-256-GCM" ? nil : lock.iv, inside: inside)
                    site.front(pieces[0])
                    pieces.dropFirst().forEach { site.piece($0) }
                    let server = try PageServer(site.replies("film"))
                    do { _ = try await fetch(server); XCTFail("\(method), \(name)") } catch { XCTAssertEqual(error as? DownloadError, why, "\(method), \(name)") }
                    XCTAssertLessThan(Set(server.requests.filter { $0.hasSuffix(".mp4") }).count, 2, "\(method), \(name): nothing but the front is fetched for nothing")
                }
            }
        }
    }

    /// What lies on the server damaged comes the same every time. Nobody should fetch all of it ten times to find that out.
    func testPiecesThatNobodyCanOpen() async throws {
        var site = Site()
        site.key("SAMPLE-AES", Lock().key, iv: Lock().iv)
        // Packets of a stream without the table that says what is in them.
        for n in 0..<60 { site.piece(Data((0..<400).flatMap { [0x47, 0x01, 0x00, 0x10] + [UInt8](repeating: UInt8(($0 + n) % 251), count: 184) })) }
        let server = try PageServer(site.replies("film")), began = Date()
        do { _ = try await fetch(server); XCTFail("that is no film") } catch { XCTAssertEqual(error as? DownloadError, .wrongKey) }
        XCTAssertLessThan(server.requests.count { $0.hasSuffix(".ts") }, 120)
        XCTAssertLessThan(Date().timeIntervalSince(began), 30)
    }

    /// Some sites give everybody a key, but the right one only to those who are signed in. The film looks as it should from the outside, and
    /// is nothing but noise.
    func testAnotherKey() async throws {
        var clear = try await Clip.encoded(seconds: 4, width: 320, height: 180, isNoisy: true, in: folder)
        // Moments of silence are so small that there is nothing to encrypt in them.
        let loud = clear.sounds.filter { $0.data.count > 100 }, last = clear.pictures.last!.piece, lock = Lock(), long = Lock(key: Data(repeating: 7, count: 32))
        for i in clear.sounds.indices { clear.sounds[i].data = loud[i % loud.count].data }
        let (eye, ear) = try reels(clear)
        var closed = clear
        closed.lock = lock
        /// - Parameter key: what the server says. Nil if that is right.
        func sites(_ key: Data?) throws -> [String: Site] {
            var all: [String: Site] = [:]
            func add(_ name: String, _ method: String, _ lock: Lock, _ pieces: [Data], front: Data? = nil) { var s = Site(); s.key(method, key.map { Data($0.prefix(lock.key.count)) } ?? lock.key, iv: lock.iv); front.map { s.front($0) }; pieces.forEach { s.piece($0) }; all[name] = s }
            let seconds = (0...last).map { second($0, of: clear) }, film = cut(eye.inPieces)
            add("stream", "SAMPLE-AES", lock, (0...last).map { second($0, of: closed) })
            for (method, lock) in [("AES-128", lock), ("AES-256", long), ("AES-256-CTR", long)] {
                add(method, method, lock, try seconds.map { try lock.whole($0, method) })
                add(method + " in MP4", method, lock, try film.dropFirst().map { try lock.whole($0, method) }, front: film[0])
            }
            // Some call every picture one that can stand alone. That is wrong, but no reason to refuse the film.
            var bold = eye
            for i in bold.moments.indices { bold.moments[i].isKey = true }
            for (name, reel) in [("picture", eye), ("sound", ear), ("bold picture", bold)] { for scheme in ["cbcs", "cenc"] {
                var reel = reel
                reel.cover = Cover(lock: lock, scheme: scheme, own: scheme == "cenc" ? 8 : 0, cut: Cover.slices)
                let pieces = cut(reel.inPieces)
                add("\(scheme) \(name)", scheme == "cenc" ? "SAMPLE-AES-CTR" : "SAMPLE-AES", lock, Array(pieces.dropFirst()), front: pieces[0])
            } }
            return all
        }
        func server(_ key: Data?) throws -> PageServer { try PageServer(sites(key).reduce(into: [:]) { $0.merge($1.value.replies($1.key.replacingOccurrences(of: " ", with: "_"))) { a, _ in a } }) }
        let wrong = try server(Data((0..<32).map { $0 * 3 + 1 })), right = try server(nil)
        for name in try sites(nil).keys.sorted() {
            let folder = name.replacingOccurrences(of: " ", with: "_")
            do { _ = try await fetch(wrong, folder, into: folder); XCTFail("\(name): that is no film") } catch { XCTAssertEqual(error as? DownloadError, .wrongKey, name) }
            // Now the user has signed in, and tries again.
            let film = try await fetch(right, folder, into: folder), seen = try await decoded(film)
            XCTAssertGreaterThan(seen.count, name.hasSuffix("sound") ? 0 : 80, name)
        }
    }

    /// Numbers that don't fit together.
    func testLies() throws {
        var picture = Reel.picture(count: 20, size: 100..<200)
        func patched(_ d: Data, _ word: String, _ at: Int, _ bytes: [UInt8]) -> Data { var d = d; let from = d.range(of: Data(word.utf8))!.upperBound + at; d.replaceSubrange(from..<from + bytes.count, with: bytes); return d }
        // Parts that are longer than the sample.
        let cuts: [(Data) -> [(clear: Int, closed: Int)]] = [{ [(9, $0.count)] }, { [($0.count, 1)] }, { [($0.count + 1, 0)] }, { _ in [(60_000, 4_000_000_000)] }, { [(0, $0.count), (0, 1)] }]
        for (n, cut) in cuts.enumerated() { for scheme in ["cbcs", "cenc"] { for says in ["senc", "saiz"] {
            picture.cover = Cover(scheme: scheme, own: 16, says: [says], cut: cut)
            refuses(.damaged, "\(n) \(scheme) \(says)") { try opened(picture.inPieces, cipher()) }
        } } }
        // Tables that end too early, that lead elsewhere, or that never end.
        picture.cover = Cover(own: 16)
        let whole = picture.inPieces, most: [UInt8] = [255, 255, 255, 255]
        XCTAssertNoThrow(try opened(whole, cipher()))
        refuses(.damaged, "65535 parts") { try opened(patched(whole, "senc", 24, [255, 255]), cipher()) }
        refuses(.damaged, "any number of samples of no size") { try opened(patched(whole, "trun", 0, [0, 0, 0, 1] + most), cipher()) }
        refuses(.damaged, "a sample of four billion bytes") { try opened(patched(whole, "trun", 16, most), cipher()) }
        refuses(.damaged, "a description that isn't there") { try opened(patched(whole, "trex", 8, [0, 0, 0, 9]), cipher()) }
        refuses(.protected, "seven bytes of each") { try opened(patched(whole, "tenc", 7, [7]), cipher()) }
        picture.cover = Cover(own: 16, says: ["saiz"])
        refuses(.damaged, "behind the end") { try opened(patched(picture.inPieces, "saio", 8, [127, 255, 255, 255]), cipher()) }
        picture.cover = Cover(own: 16, says: ["saiz"], isFar: true)
        for far in [[127, 255, 255, 255, 255, 255, 255, 255], [128, 0, 0, 0, 0, 0, 0, 0], [255, 255, 255, 255, 255, 255, 255, 255]] as [[UInt8]] { refuses(.damaged, "behind all numbers") { try opened(patched(picture.inPieces, "saio", 8, far), cipher()) } }
        picture.cover = Cover(own: 16, says: ["saiz"])
        refuses(.damaged, "other sizes than it takes") { try opened(patched(picture.inPieces, "saiz", 4, [19]), cipher()) }
        picture.cover = Cover(others: [0])
        refuses(.damaged, "four billion groups") { try opened(patched(picture.inPieces, "sgpd", 12, most), cipher()) }
        refuses(.damaged, "a group that isn't there") { try opened(patched(picture.inPieces, "sbgp", 16, [0, 1, 0, 3]), cipher()) }
        refuses(.damaged, "a group at the front, where there is none") { try opened(patched(picture.inPieces, "sbgp", 16, [0, 0, 0, 1]), cipher()) }
        // A checksum that doesn't fit, and a piece that isn't one.
        let long = Lock(key: Data(repeating: 3, count: 32)), sealed = try long.whole(whole, "AES-256-GCM")
        XCTAssertNoThrow(try cipher(.sealed, long).openAll(file(sealed)))
        for bad in [sealed.dropLast(), sealed.prefix(31), sealed.prefix(1), Data(), sealed.prefix(500) + [sealed[500] ^ 1] + sealed.dropFirst(501)] { refuses(.damaged) { try cipher(.sealed, long).openAll(file(bad)) } }
        for size in 0..<40 { for method in [PieceCipher.Method.aes128, .numbered] { XCTAssertNoThrow(try cipher(method, method == .aes128 ? Lock() : long).openAll(file(Data(repeating: 7, count: size)))) } }
        refuses(.damaged, "no table") { try opened(stream: Clip(seconds: 1).packed().dropFirst(376) + Data()) }
        for bad in [Data(), Data([0x47]), Data(repeating: 0x47, count: 187), Data("ID3".utf8), Data("ID3".utf8) + Data(repeating: 127, count: 40), Data("nothing that anybody knows".utf8)] { XCTAssertThrowsError(try opened(stream: bad)) { XCTAssertTrue($0 is DownloadError) } }
    }

    /// Boxes in boxes in boxes. Each of them is a step down, and a hundred thousand steps would end the whole app.
    func testBoxesInBoxes() throws {
        func nested(_ type: String, _ n: Int = 100_000) -> Data { (0..<n).reduce(into: Data()) { $0 += be(UInt32(8 * (n - $1))) + Data(type.utf8) } }
        var picture = Reel.picture(count: 20)
        picture.cover = Cover()
        let front = cut(picture.inPieces)[0], at = front.range(of: Data("moov".utf8))!, opening = try MP4Joiner.open(file(front), with: nil)
        refuses(.damaged, "in a piece") { try MP4Joiner.open(file(el("moof", nested("traf"))), with: cipher(), after: opening) }
        refuses(.damaged, "at the front") { try MP4Joiner.open(file(front[..<(at.lowerBound - 4)] + el("moov", front[at.upperBound...], nested("trak"))), with: nil) }
    }

    /// A few thousand damaged pieces. Each has to give an error or a file, and quickly.
    func testDamagedPieces() throws {
        var g = Generator(seed: 21), whole = 0, broken = 0
        func attempt(_ d: Data, _ what: @autoclosure () -> String, _ open: (URL) throws -> Void) throws {
            let url = try file(d), began = Date()
            defer { try? FileManager.default.removeItem(at: url) }
            do { try open(url); whole += 1 } catch is DownloadError { broken += 1 }
            XCTAssertLessThan(Date().timeIntervalSince(began), 3, what())
        }
        let covers = [Cover(), Cover(scheme: "cenc", own: 8, says: ["saiz"]), Cover(own: 16, clear: [0], others: [1]), Cover(clear: [1], others: [0], groupsAtTheFront: true), Cover(scheme: "cenc", own: 16, clear: [1], hasTwo: true)]
        for (n, cover) in covers.enumerated() {
            var reel = n == 2 ? Reel.sound(count: 40, size: 5..<60) : Reel.picture(count: 20, size: 5..<60)
            reel.cover = cover
            let d = reel.inPieces, c = cipher(cover.scheme == "cenc" ? .numberedSamples : .samples)
            func open(_ url: URL) throws { _ = try MP4Joiner.open(url, with: c) }
            for end in stride(from: 0, to: d.count, by: 13) { try attempt(d.prefix(end), "\(n) ends at \(end)", open) }
            for _ in 0..<150 {
                var bad = d, changes: [String] = []
                for _ in 0..<Int.random(in: 1...4, using: &g) { let i = Int.random(in: 0..<bad.count, using: &g), b = UInt8.random(in: 0...255, using: &g); bad[i] = b; changes.append("\(i)=\(b)") }
                try attempt(bad, "\(n) with \(changes)", open)
            }
            for odd in [0, 1, 0x7FFF_FFFF, 0xFFFF_FFFF] as [UInt32] { for i in stride(from: Int.random(in: 0..<19, using: &g), to: d.count - 4, by: 19) { var bad = d; bad.replaceSubrange(i..<i + 4, with: be([odd])); try attempt(bad, "\(n), \(odd) at \(i)", open) } }
        }
        var clip = Clip(seconds: 2), shape = Clip.Shape()
        clip.lock = Lock(); shape.filler = 100
        for (n, d) in [clip.packed(shape), clip.loose(5)].enumerated() {
            for end in stride(from: 0, to: d.count, by: d.count / 60) { try attempt(d.prefix(end), "stream \(n) ends at \(end)") { try cipher().openStream($0) } }
            for _ in 0..<250 {
                var bad = d, changes: [String] = []
                for _ in 0..<Int.random(in: 1...30, using: &g) { let i = Int.random(in: 0..<bad.count / 188, using: &g) * 188 + Int.random(in: 0..<40, using: &g), b = UInt8.random(in: 0...255, using: &g); if i < bad.count { bad[i] = b; changes.append("\(i)=\(b)") } }
                try attempt(bad, "stream \(n) with \(changes)") { try cipher().openStream($0) }
            }
        }
        for _ in 0..<20 { try attempt(Data((0..<20_000).map { _ in UInt8.random(in: 0...255, using: &g) }), "noise") { try cipher().openStream($0) } }
        XCTAssertGreaterThan(whole, 500)
        XCTAssertGreaterThan(broken, 500)
    }

    /// A moment of sound that never ends, a picture of nothing but marks, and any number of pictures without a size. None of them may fill
    /// up the memory, or keep the Mac busy for hours.
    func testWhatNeverEnds() throws {
        func peak() -> Int {
            var info = rusage_info_v4()
            withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
            return Int(info.ri_lifetime_max_phys_footprint)
        }
        func part(_ head: [UInt8], _ size: Int) -> Data { Data([0x0B, 0x77] + head + [0x34, 0x87, 0xC0, 0x03]) + Data(repeating: 1, count: size - 8) }
        let first = part([0x01, 0x8F], 800), more = part([0x46, 0xD5], 3500) // its parts for more loudspeakers
        var sound = first, stream = Packer(), picture = Packer(), film = Reel.sound(count: 10)
        for _ in 0..<4000 { sound += more }
        stream.tables(map: 0x1000, [(0xC2, 0x101, Data())])
        for i in stride(from: 0, to: 2_000_000, by: 175) { stream.packet(of: 0x101, 0xBD, sound[i..<i + 175], shown: nil) }
        picture.tables(map: 0x1000, [(0xDB, 0x100, Data())])
        picture.packet(of: 0x100, 0xE0, Data((0..<9_000_000).map { $0 % 3 == 2 ? 1 : 0 }), shown: 0)
        film.cover = Cover()
        var piece = film.inPieces
        let table = piece.range(of: Data("trun".utf8))!.upperBound
        piece.replaceSubrange(table..<table + 8, with: be([1, 4_000_000_000] as [UInt32])) // it only says how many there are
        let files = try [sound, stream.data, picture.data].map(file), before = peak(), began = Date()
        for f in files { try cipher().openStream(f) }
        XCTAssertLessThan(peak() - before, 60 << 20)
        refuses(.unsupported("This video is too long to be joined.")) { try opened(piece + el("mdat", Data(count: 4_000_000)), cipher()) }
        XCTAssertLessThan(Date().timeIntervalSince(began), 20)
    }

    /// Whoever pauses a film that comes as a single piece doesn't have to wait for the end of it.
    func testPausing() async throws {
        let url = try file(Clip(seconds: 1).packed()), ways: [(URL) throws -> Void] = [{ [c = cipher(.aes128)] in _ = try c.openAll($0) }, { [c = cipher(.numbered)] in _ = try c.openAll($0) }, { [c = cipher()] in try c.openStream($0) }, { [c = cipher()] in _ = try MP4Joiner.open($0, with: c) }]
        for (n, open) in ways.enumerated() {
            let paused = Task { withUnsafeCurrentTask { $0?.cancel() }; try open(n == 3 ? file(Reel.picture(count: 10).inPieces) : url) }
            do { try await paused.value; XCTFail("\(n) went on") } catch { XCTAssertTrue(error is CancellationError, "\(n): \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: url), Clip(seconds: 1).packed())
    }

    /// A film can come as a single piece. It must not be in memory as a whole.
    func testAFilmInOnePiece() throws {
        func peak() -> Int {
            var info = rusage_info_v4()
            withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
            return Int(info.ri_lifetime_max_phys_footprint)
        }
        /// Writes the same again and again.
        func long(_ d: Data, _ count: Int) throws -> URL { let url = try file(Data()), h = try FileHandle(forWritingTo: url); for _ in 0..<count { try h.write(contentsOf: d) }; try h.close(); return url }
        var clip = Clip(seconds: 4), picture = Reel.picture(count: 60, size: 30_000..<40_000)
        clip.lock = Lock(); picture.cover = Cover()
        let stream = clip.packed(), pieces = cut(picture.inPieces), noise = Data((0..<1 << 20).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let films = try [long(noise, 60), long(stream, 48_000_000 / stream.count), long(pieces.dropFirst().reduce(Data(), +), 40)], before = peak()
        XCTAssertTrue(films.allSatisfy { PartFile.size(of: [$0]) > 45_000_000 })
        _ = try cipher(.numbered, Lock(key: Data(count: 32))).openAll(films[0])
        XCTAssertFalse(try cipher(.aes128).openAll(films[0]))
        try cipher().openStream(films[1])
        _ = try MP4Joiner.open(films[2], with: cipher(), after: MP4Joiner.open(file(pieces[0]), with: nil))
        XCTAssertLessThan(peak() - before, 24 << 20)
    }
}

private extension Data {
    func replacing(_ a: String, _ b: String) -> Data { var d = self; while let r = d.range(of: Data(a.utf8)) { d.replaceSubrange(r, with: Data(b.utf8)) }; return d }
}

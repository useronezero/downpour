import CommonCrypto
import CryptoKit
import Foundation

/// Takes the encryption off pieces of a video, in the ways that belong to HLS itself. The key has a few bytes, and the
/// playlist says where everybody gets it. DRM is something else: there, a system of its own hands out the keys, and what it
/// protects stays as it is.
///
/// This happens in the file that has just come, and nothing in there changes its place. A film can be a single piece, so
/// not much more than a picture is in memory at a time.
struct PieceCipher {
    enum Method: String {
        /// All of a piece. The standard has the first and the last of these. The players on most sites know the others as well.
        case aes128 = "AES-128", aes256 = "AES-256", numbered = "AES-256-CTR", sealed = "AES-256-GCM"
        /// Only the pictures and the sound in it.
        case samples = "SAMPLE-AES", numberedSamples = "SAMPLE-AES-CTR"

        var isInside: Bool { self == .samples || self == .numberedSamples }
        var keySize: Int { [.aes256, .numbered, .sealed].contains(self) ? 32 : 16 }
    }

    let method: Method, key: [UInt8]
    /// What the first block is mixed with: 16 bytes.
    let iv: [UInt8]

    init(_ k: StreamPlan.Key, key: Data) { (method, self.key, iv) = (k.method, [UInt8](key), [UInt8](k.iv)) }

    // MARK: - Blocks

    /// Opens a chain, in which every block is mixed with the one before it.
    /// - Parameter stretches: whole blocks, which are read as if they lay in a row.
    func openChain(_ b: inout [UInt8], _ stretches: [Range<Int>], from iv: [UInt8]) throws {
        let plain = try aes(kCCDecrypt, 0, stretches.flatMap { b[$0] }, iv)
        var i = 0
        for s in stretches { b.replaceSubrange(s, with: plain[i..<i + s.count]); i += s.count }
    }

    /// Opens blocks that are mixed with their encrypted numbers, of which the first is `iv`. Only the second half of it counts,
    /// and after the largest number it begins anew. CommonCrypto would go on in the first half, so it doesn't get to count.
    /// - Parameter skip: how many blocks came before these.
    func openNumbered(_ b: inout [UInt8], _ stretches: [Range<Int>], from iv: [UInt8], after skip: Int = 0) throws {
        let count = (stretches.reduce(0) { $0 + $1.count } + 15) / 16, halves = iv.withUnsafeBytes { [$0.loadUnaligned(as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)] }
        var numbers = [UInt64](repeating: halves[0], count: 2 * count), i = 0
        for n in 0..<count { numbers[2 * n + 1] = (halves[1].bigEndian &+ UInt64(skip + n)).bigEndian }
        let pad = try aes(kCCEncrypt, kCCOptionECBMode, numbers.withUnsafeBytes { [UInt8]($0) }, iv)
        b.withUnsafeMutableBytes { b in pad.withUnsafeBytes { pad in
            for s in stretches {
                var at = s.lowerBound
                while s.upperBound - at >= 8 { b.storeBytes(of: b.loadUnaligned(fromByteOffset: at, as: UInt64.self) ^ pad.loadUnaligned(fromByteOffset: i, as: UInt64.self), toByteOffset: at, as: UInt64.self); (at, i) = (at + 8, i + 8) }
                while at < s.upperBound { b[at] ^= pad[i]; (at, i) = (at + 1, i + 1) }
            }
        } }
    }

    private func aes(_ operation: Int, _ options: Int, _ input: [UInt8], _ iv: [UInt8]) throws -> [UInt8] {
        let output = [UInt8](unsafeUninitializedCapacity: input.count) {
            if CCCrypt(CCOperation(operation), CCAlgorithm(kCCAlgorithmAES), CCOptions(options), key, key.count, iv, input, input.count, $0.baseAddress, input.count, &$1) != kCCSuccess { $1 = 0 }
        }
        guard output.count == input.count else { throw DownloadError.damaged }
        return output
    }

    // MARK: - All of a piece

    /// - Returns: whether it ends as it should. A chain is filled up with bytes that all say how many they are.
    func openAll(_ url: URL) throws -> Bool {
        let file = try PartFile(url: url, size: nil, startOver: false), size = Int(PartFile.size(of: [url])), step = 1 << 20
        switch method {
        case .sealed:
            // It has its own beginning at the front, and at the end a checksum. That takes all of it at once, so there is a limit.
            guard size <= 256 << 20 else { throw DownloadError.unsupported("This video is encrypted in pieces that are too large.") }
            let all = try Data(contentsOf: url, options: .mappedIfSafe)
            guard size >= 32, let box = try? AES.GCM.SealedBox(nonce: .init(data: all[..<16]), ciphertext: all[16..<(size - 16)], tag: all[(size - 16)...]), let plain = try? AES.GCM.open(box, using: SymmetricKey(data: key)) else { throw DownloadError.damaged }
            try file.write(plain, count: plain.count, at: 0)
            file.truncate(to: Int64(plain.count))
        case .numbered:
            for at in stride(from: 0, to: size, by: step) {
                try Task.checkCancellation()
                var some = try file.read(at..<min(size, at + step))
                try openNumbered(&some, [0..<some.count], from: iv, after: at / 16)
                try file.replace(at: at, with: some)
            }
        default:
            let end = size / 16 * 16
            var last = iv, plain: [UInt8] = []
            for at in stride(from: 0, to: end, by: step) {
                try Task.checkCancellation()
                let some = try file.read(at..<min(end, at + step))
                plain = try aes(kCCDecrypt, 0, some, last)
                try file.replace(at: at, with: plain)
                last = Array(some.suffix(16))
            }
            let n = Int(plain.last ?? 0), isWhole = size == end && (1...16).contains(n) && plain.suffix(n).allSatisfy { $0 == n }
            file.truncate(to: Int64(isWhole ? end - n : end))
            return isWhole
        }
        return true
    }

    // MARK: - Pictures and sound in a stream

    /// What comes with one number in a transport stream.
    private final class Stream {
        let format: StreamReader.Format
        /// Where the bytes of the present picture are, or of the sound that is still encrypted.
        var places: [Range<Int>] = []
        /// How much of its head is still to come. And what was in the last packet, with its number.
        var head = 0, isOpen = false, last: ArraySlice<UInt8> = [], counter: UInt8 = 0
        init(_ format: StreamReader.Format) { self.format = format }
    }

    /// Streams with something encrypted in them have types that nothing else has. These are the usual ones.
    private static let types: [UInt8: (type: UInt8, format: StreamReader.Format)] = [0xDB: (0x1B, .h264), 0xCF: (0x0F, .aac), 0xC1: (0x81, .ac3), 0xC2: (0x87, .ac3)]

    /// Opens a transport stream, or sound that comes on its own, as Apple has written it down in "MPEG-2 Stream Encryption
    /// Format for HTTP Live Streaming". Afterwards, it is like any other.
    func openStream(_ url: URL) throws {
        // For the other method, nobody has said what it would mean here.
        guard method == .samples else { throw DownloadError.protected }
        let file = try PartFile(url: url, size: nil, startOver: false), size = Int(PartFile.size(of: [url]))
        if try openSound(file, size) { return }
        var at = 0, map: Int?, streams: [Int: Stream] = [:], isInStep = false, isKnown = false

        /// The table that tells what the numbers stand for. In there, everything that is encrypted gets its usual type.
        /// - Parameter end: where its checksum is.
        func follow(_ t: inout [UInt8], _ end: Int) throws {
            var now: [Int: Stream] = [:], i = 12 + (Int(t[10] & 15) << 8 | Int(t[11]))
            while i + 5 <= end {
                let number = Int(t[i + 1] & 31) << 8 | Int(t[i + 2])
                if let (type, format) = Self.types[t[i]] {
                    t[i] = type
                    now[number] = streams[number].flatMap { $0.format == format ? $0 : nil } ?? Stream(format)
                }
                i += 5 + (Int(t[i + 3] & 15) << 8 | Int(t[i + 4]))
            }
            for (number, s) in streams where now[number] !== s { try open(s, in: file) }
            (streams, isKnown) = (now, true)
            withUnsafeBytes(of: StreamReader.checksum(t[..<end]).bigEndian) { t.replaceSubrange(end..<end + 4, with: $0) }
        }

        while size - at >= 188 {
            try Task.checkCancellation()
            let some = try file.read(at..<min(size, at + 188 << 12))
            var i = 0
            while some.count - i >= 188 {
                // Something else can be in front of it, as `StreamReader` knows.
                guard some[i] == 0x47, isInStep || [188, 376].allSatisfy({ i + $0 >= some.count || some[i + $0] == 0x47 }) else { (i, isInStep) = (i + 1, false); continue }
                isInStep = true
                defer { i += 188 }
                let number = Int(some[i + 1] & 31) << 8 | Int(some[i + 2]), begins = some[i + 1] & 0x40 != 0, from = i + (some[i + 3] & 0x20 != 0 ? 5 + Int(some[i + 4]) : 4)
                guard some[i + 1] & 0x80 == 0, some[i + 3] & 0x10 != 0, from < i + 188 else { continue }
                let body = some[from..<i + 188]

                if number == 0 || number == map {
                    // Where something is encrypted, each of them has to fit into a packet.
                    var t = Array(body.dropFirst(1 + Int(some[from])))
                    guard begins, t.count >= 12, case let end = (Int(t[1] & 15) << 8 | Int(t[2])) - 1, end >= 8, t.count >= end + 4, t[5] & 1 == 1, StreamReader.checksum(t[..<(end + 4)]) == 0 else { continue }
                    if number == 0 { map = stride(from: 8, to: end - 3, by: 4).first { t[$0] | t[$0 + 1] != 0 }.map { Int(t[$0 + 2] & 31) << 8 | Int(t[$0 + 3]) } } else if t[0] == 2, end >= 12 {
                        try follow(&t, end)
                        try file.replace(at: at + from + 1 + Int(some[from]), with: t)
                    }
                    continue
                }
                guard let s = streams[number] else { continue }
                // They can be sent twice. The second would stay encrypted, so it becomes an empty one.
                if some[i + 3] & 15 == s.counter, body == s.last { try file.replace(at: at + i + 1, with: [0x1F, 0xFF]); continue }
                (s.counter, s.last) = (some[i + 3] & 15, body)
                if begins {
                    try open(s, in: file)
                    s.isOpen = body.count >= 9 && body.starts(with: [0, 0, 1])
                    s.head = s.isOpen ? 9 + Int(some[from + 8]) : 0
                }
                let skip = min(s.head, body.count)
                s.head -= skip
                guard s.isOpen, skip < body.count else { continue }
                s.places.append(at + from + skip..<at + i + 188)
                // No picture takes up as much of a file, and half a moment of sound from long ago isn't worth keeping.
                if at + i - s.places[0].lowerBound > 64 << 20 { s.places.removeFirst(s.places.count - 1) }
            }
            at += i
        }
        for s in streams.values { try open(s, in: file) }
        // Every piece has that table. Without it, something could have stayed encrypted, and nobody would notice.
        guard isKnown else { throw DownloadError.damaged }
    }

    /// - Returns: false if this isn't sound on its own.
    private func openSound(_ file: PartFile, _ size: Int) throws -> Bool {
        var at = 0
        // It begins right away, or with a tag that tells when it plays.
        while size - at >= 16, case let tag = try file.read(at..<at + 10), tag.starts(with: "ID3".utf8) { at += 10 + tag[6...].reduce(0) { $0 << 7 | Int($1 & 127) } }
        guard size - at >= 16, let format = try file.read(at..<at + 16).withUnsafeBytes({ StreamReader.format(of: $0, 0) }) else { return false }
        guard format != .mpeg else { throw DownloadError.protected } // nobody has said how that would be done
        let sound = Stream(format)
        for i in stride(from: at, to: size, by: 1 << 20) {
            try Task.checkCancellation()
            sound.places.append(i..<min(size, i + 1 << 20))
            try open(sound, in: file, isLast: i + 1 << 20 >= size)
        }
        return true
    }

    /// Opens a picture, or all moments of sound that are whole.
    private func open(_ s: Stream, in file: PartFile, isLast: Bool = true) throws {
        guard let start = s.places.first?.lowerBound, let end = s.places.last?.upperBound else { return }
        var stretch = try file.read(start..<end), data: [UInt8] = [], i = 0
        data.reserveCapacity(stretch.count)
        for p in s.places { data += stretch[p.lowerBound - start..<p.upperBound - start] }
        var left = try s.format.isPicture ? openUnits(&data) : openMoments(&data, s.format, isLast)
        for p in s.places { stretch.replaceSubrange(p.lowerBound - start..<p.upperBound - start, with: data[i..<i + p.count]); i += p.count }
        try file.replace(at: start, with: stretch)
        // The last moment of sound can go on in the next packet.
        s.places = s.places.compactMap { p in defer { left -= min(left, p.count) }; return left < p.count ? p.lowerBound + left..<p.upperBound : nil }
    }

    /// The slices of a picture: after 32 bytes, every tenth block is encrypted, but never the end.
    private func openUnits(_ d: inout [UInt8]) throws -> Int {
        // What is encrypted could look like the mark between two units. Where it would, there is a 3 that doesn't belong to it.
        var units: [(from: Int, to: Int, hasThrees: Bool)] = []
        d.withUnsafeBytes { b in
            var i = 2
            while i < b.count {
                if b[i] < 4, b[i - 1] == 0, b[i - 2] == 0 {
                    if b[i] == 1 {
                        // Nothing is encrypted in short ones, and a picture that is made to cause trouble can have millions of them.
                        if let n = units.indices.last { units[n].to = i - 2; if i - 2 - units[n].from <= 48 { units.removeLast() } }
                        units.append((i + 1, b.count, false))
                    }
                    if b[i] == 3, let n = units.indices.last { units[n].hasThrees = true }
                }
                i += b[i] > 3 ? 3 : 1
            }
        }
        for u in units {
            var end = u.to
            while end > u.from, d[end - 1] == 0 { end -= 1 }
            guard end - u.from > 48, [1, 5].contains(d[u.from] & 31) else { continue }
            func blocks(_ from: Int, _ to: Int) -> [Range<Int>] { stride(from: from + 32, to: to - 16, by: 160).map { $0..<$0 + 16 } }
            guard u.hasThrees else { try openChain(&d, blocks(u.from, end), from: iv); continue }
            var unit = StreamReader.contents(of: d[u.from..<end])
            try openChain(&unit, blocks(0, unit.count), from: iv)
            // Zeros between two units don't mean anything.
            d.replaceSubrange(u.from..<end, with: unit + [UInt8](repeating: 0, count: end - u.from - unit.count))
        }
        return d.count
    }

    /// Every moment of sound has a chain of its own. Its head and 16 more bytes stay as they are, and so does what doesn't fill
    /// a block at the end.
    /// - Returns: how much is done. The last one can be cut off.
    private func openMoments(_ d: inout [UInt8], _ format: StreamReader.Format, _ isLast: Bool) throws -> Int {
        func frame(_ i: Int) -> StreamReader.Frame? { d.withUnsafeBytes { StreamReader.frame($0, i, format) } }
        var i = 0, isInStep = true
        while d.count - i >= 10 {
            // As in `StreamReader`: any two bytes can look like the beginning of a moment.
            guard let first = frame(i), isInStep || i + first.length + 10 > d.count || frame(i + first.length) != nil else { (i, isInStep) = (i + 1, false); continue }
            var end = i, next: StreamReader.Frame? = first, stretches: [Range<Int>] = [], count = 0
            // Parts for more loudspeakers come right behind it, and the chain goes on in them. There are never more than eight. All of
            // a moment is in memory, so without an end to them, that would be the whole film.
            while let f = next {
                let from = end + f.head + 16
                end += f.length
                count += 1
                if end > from { stretches.append(from..<from + (end - from) / 16 * 16) }
                next = count > 8 ? nil : frame(end).flatMap { $0.isMore ? $0 : nil }
            }
            guard end <= d.count, isLast || end + 10 <= d.count else { break }
            try openChain(&d, stretches, from: iv)
            (i, isInStep) = (end, true)
        }
        return i
    }
}

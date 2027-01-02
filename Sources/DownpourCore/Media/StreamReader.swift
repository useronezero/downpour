import AudioToolbox
import CoreMedia
import Foundation

/// Takes apart what most videos on the web come in: transport streams, and sound in pieces of its own. Hardly any program
/// on a Mac plays those, so Downpour puts what is in them into an ordinary MP4.
///
/// A transport stream is made of packets of 188 bytes, each with a bit of a picture or of sound. Those that belong together
/// have the same number, and tables in between tell what the numbers stand for. After an advert the numbers can be others,
/// and so can the clock and the way everything is encoded.
final class StreamReader {
    enum Format {
        case h264, hevc, aac, mpeg, ac3
        var isPicture: Bool { self == .h264 || self == .hevc }
        /// What a decoder has to know before the first picture, by the numbers of the units that say it.
        var settings: Set<UInt8> { self == .hevc ? [32, 33, 34] : self == .h264 ? [7, 8] : [] }
    }

    /// A picture, or a moment of sound.
    struct Moment {
        /// The first is the picture, the others are sound.
        var track: Int, data: [UInt8]
        /// When it is decoded, how long it lasts, and how much later it is shown, in ticks of its track.
        var time: Int64, length: Int64, shift: Int64 = 0
        /// Which of the track's kinds it is, and in which part of the stream. Every part has a clock of its own.
        var kind: Int, part: Int, isKey = true
    }

    /// One way in which samples are encoded.
    struct Kind {
        var format: Format
        /// The settings of a picture's decoder, and what they tell about the beginning of its slices.
        var sets: [[UInt8]] = []
        fileprivate var layout = Layout()
        /// What the heads of all moments of sound have in common, and the first few of them.
        var mark: [UInt8] = [], start: [UInt8] = [], rate = 0, channels = 0
    }

    /// A track, whatever its number is at the moment.
    final class Lane {
        let index: Int
        fileprivate(set) var kinds: [Kind] = [], scale: Int64 = 0, language: [UInt8] = [], hasClock = false
        fileprivate var kind: Int?
        /// The part it is in, and its last time there. If its clock has nothing to do with that of the others, by how much it is moved.
        fileprivate var part = -1, last: Int64 = 0, bias: Int64 = 0
        /// When the last picture was decoded, the last one that said so, how many have come since, and how far apart they are.
        fileprivate var place = Stamp(time: 0, part: -1), timed = Stamp(time: 0, part: -1), since: Int64 = 0, step: Int64 = 3003
        /// Sound is counted from here on.
        fileprivate var anchor = Stamp(time: 0, part: -1), done: Int64 = 0, end = Int64.min
        /// Settings that belong to the next picture.
        fileprivate var sets: [[UInt8]] = []
        /// When the key picture is shown that everything begins with. Those that are shown before it need others that aren't there.
        fileprivate var first: Int64?
        /// A picture of which only one half has come. Nil if nobody needs it, and so not the other half either.
        fileprivate var half: (moment: Moment?, slice: Slice, kind: Int)?
        /// Whether pictures are shown in another order than they come, and whether some didn't say when they are shown.
        fileprivate var isShuffled = false, isGuessed = false
        /// How many small packets there were, and how many of them are encrypted.
        fileprivate var packets = 0, scrambled = 0
        fileprivate init(_ index: Int) { self.index = index }
    }

    fileprivate struct Stamp { var time: Int64, shift: Int64 = 0, part: Int }

    /// What comes with one number.
    private final class Stream {
        let lane: Lane
        var format: Format?
        /// The encoder's packets are large. This is what has come of one, and with sound, what the one before has left.
        var data: [UInt8] = [], stamp: Stamp?, isOpen = false
        /// How much of its head is still to come, how many bytes in front belong to the packet before, and whether something is missing.
        var head = 0, old = 0, isInStep = false, hasHole = false
        /// The small packets are counted. This is what was in the last one, its number, and how many have come one after the other.
        var last: [UInt8] = [], counter: UInt8 = 0, steps = 0
        init(_ lane: Lane, _ format: Format?) { self.lane = lane; self.format = format }
    }

    /// What nobody could make anything of, in bytes, and whether pictures or sound had holes.
    private(set) var lost = 0, hasHoles = false
    /// Something came that isn't described. It could be sound.
    private(set) var hasDoubts = false
    /// How many moments have been read.
    private(set) var count = 0
    private(set) var lanes = [Lane(0)]
    let size: Int

    private let file: JoinInput, only: Bool?, isBare: Bool
    private var at = 0, isInStep = false, isOver = false
    private var streams: [Int: Stream] = [:], strange = Set<Int>()
    /// What can be left out, and whether nobody knows what it is.
    private var others: [Int: Bool] = [:]
    private var map: Int?, tables: [Int: [UInt8]] = [:], known: [UInt8] = []
    /// The part that is being read, the last time in it, and whether something in the stream says that another one begins, or the playlist does.
    private var part = 0, now: Int64?, isTurn = false, isMarked = false
    /// Where the playlist says so, and how many of these places are behind.
    private let turns: [Int]
    private var passed = 0
    private var ready: [Moment] = [], next = 0

    /// - Parameters:
    ///   - isPicture: leaves out the sound, or the picture.
    ///   - turns: where the playlist says that something else begins.
    init(_ url: URL, only isPicture: Bool? = nil, turns: [Int] = []) throws {
        file = try JoinInput(url)
        size = file.count
        only = isPicture
        self.turns = turns
        // Sound of its own begins right away, or with a tag that tells when it plays.
        let start = try file.view(0, min(size, 16))
        isBare = start.starts(with: Data("ID3".utf8)) || Self.format(of: start, 0) != nil
        if isBare, only != true { streams[0] = Stream(lane(1), nil) }
    }

    /// In the order of the file. Nil at the end.
    func read() throws -> Moment? {
        while next == ready.count {
            ready.removeAll(keepingCapacity: true)
            next = 0
            guard !isOver else { return nil }
            if isBare ? at < size : size - at >= 188 { try isBare ? readSound() : readPacket() } else {
                isOver = true
                try streams.sorted { $0.key < $1.key }.forEach { try finish($0.value) }
                if let moment = lanes[0].half?.moment { ready.append(moment) }
            }
        }
        next += 1
        count += 1
        return ready[next - 1]
    }

    private func lane(_ n: Int) -> Lane {
        while lanes.count <= n { lanes.append(Lane(lanes.count)) }
        return lanes[n]
    }

    // MARK: - Packets

    private func readPacket() throws {
        let p = try file.view(at, 188)
        guard isInStep, p[0] == 0x47 else { return try findStep() }
        pass(at)
        at += 188
        let number = Int(p[1] & 0x1F) << 8 | Int(p[2]), begins = p[1] & 0x40 != 0, counter = p[3] & 15
        // Damaged on the way, or nothing but a clock. Some servers count that as well.
        guard p[1] & 0x80 == 0 else { return }
        guard p[3] & 0x10 != 0 else { streams[number]?.counter = counter; return }
        let start = p[3] & 0x20 != 0 ? 5 + Int(p[4]) : 4
        guard start < 188 else { return }
        let body = UnsafeRawBufferPointer(rebasing: p[start...])
        if number == 0 || number == map { return try read(table: number, body, begins) }
        if strange.contains(number), begins { throw DownloadError.unsupported("Downpour can’t join a video of this kind.") }
        guard let s = streams[number] else {
            if let isUnknown = others[number] { hasDoubts = hasDoubts || isUnknown } else if number >= 0x20, number < 0x1FF0 { lost += 188 }
            return
        }
        s.lane.packets += 1
        // A single one that says it is encrypted is only damaged.
        guard p[3] & 0xC0 == 0 else {
            (s.lane.scrambled, lost) = (s.lane.scrambled + 1, lost + 188)
            if begins { try finish(s) } else { s.hasHole = true }
            return
        }
        // They can be sent twice. When one is missing in between, there is a hole. But not every server counts, and then two in a
        // row can well be the same.
        let isNext = counter == (s.counter + 1) & 15
        if counter == s.counter, begins || s.steps > 0, body.elementsEqual(s.last) { return }
        if !begins, !isNext, s.steps > 3 { s.hasHole = true }
        (s.counter, s.steps) = (counter, isNext ? s.steps + 1 : 0)
        s.last.removeAll(keepingCapacity: true)
        s.last.append(contentsOf: body)
        if start > 5, p[5] & 0x80 != 0 { isTurn = true } // careful servers mark where the clock changes
        if begins {
            try finish(s)
            s.hasHole = false
            guard body.count >= 9, body[0] == 0, body[1] == 0, body[2] == 1 else { return }
            s.isOpen = true
            s.head = 9 + Int(body[8])
            if body[7] & 0x80 != 0, body.count >= 14 {
                let shown = Self.time(body, 9), decoded = body[7] & 0x40 != 0 && body.count >= 19 ? Self.time(body, 14) : shown
                s.stamp = stamp(decoded, shown, for: s.lane)
            }
        }
        guard s.isOpen else { return }
        guard s.data.count < 32 << 20 else { throw DownloadError.damaged }
        let skip = min(s.head, body.count)
        s.head -= skip
        s.data.append(contentsOf: body[skip...])
    }

    /// Something else can be in between. Some sites hide every piece behind a small picture.
    private func findStep() throws {
        isInStep = false
        let some = try file.view(at, min(size - at, 1 << 16)), isLast = at + some.count == size
        for i in 0..<some.count - (isLast ? 187 : 376) where some[i] == 0x47 && (i + 188 >= some.count || some[i + 188] == 0x47) && (i + 376 >= some.count || some[i + 376] == 0x47) {
            isInStep = true
            lost += i
            at += i
            return
        }
        let skip = isLast ? some.count : some.count - 376
        lost += skip
        at += skip
    }

    private static func time(_ b: UnsafeRawBufferPointer, _ i: Int) -> Int64 {
        Int64(b[i] >> 1 & 7) << 30 | Int64(b[i + 1]) << 22 | Int64(b[i + 2] >> 1) << 15 | Int64(b[i + 3]) << 7 | Int64(b[i + 4] >> 1)
    }

    private func pass(_ place: Int) { while passed < turns.count, turns[passed] <= place { (passed, isMarked) = (passed + 1, true) } }

    /// When something should come next. What came with the last time can be a whole piece.
    private func due(_ l: Lane) -> Int64 {
        if l.index == 0 { return l.place.part == part ? max(l.last, l.place.time + l.step) : l.last }
        return l.anchor.part == part ? max(l.last, MP4Joiner.convert(l.anchor.time + count(l), from: l.scale, to: 90_000)) : l.last
    }

    /// Puts a time on a clock that doesn't jump. The one in the stream has 33 bits, which last for 26 hours, and after an
    /// advert it can begin anywhere. A few seconds are just a missing piece, unless something else has changed as well.
    private func stamp(_ decoded: Int64, _ shown: Int64, for l: Lane) -> Stamp {
        /// The same time with all its bits, as close to the other one as possible.
        func near(_ t: Int64, _ v: Int64) -> Int64 { t + (((v - t) << 31) >> 31) }
        var time = decoded
        if l.part == part {
            time = near(l.last, decoded + l.bias)
            // Picture and sound from two files have to agree on this. Only one of them has the table that changed, but a playlist says it for both.
            let due = due(l), most: Int64 = isMarked || isTurn && only == nil ? 45_000 : 20 * 90_000
            if time < due - min(most, 90_000) || time > due + most { (part, l.bias, time) = (part + 1, 0, decoded) }
            (isTurn, isMarked) = (false, false)
        } else if let now {
            time = near(now, decoded)
            l.bias = 0
            // After a silent advert, the sound of the film can come before its picture.
            if isMarked, abs(time - now) > 45_000 { (part, time, isMarked) = (part + 1, decoded, false) }
            // Nobody sends picture and sound so far apart. Their clocks have nothing to do with each other.
            else if abs(time - now) > 20 * 90_000 { (l.bias, time) = (now - decoded, now) }
        }
        (l.part, l.last, l.hasClock, now) = (part, time, true, time)
        let shift = near(0, shown - decoded)
        return Stamp(time: time, shift: abs(shift) < 10 * 90_000 ? shift : 0, part: part)
    }

    // MARK: - Tables

    /// The first table tells the number of the second, and that one tells what the others are. They can be longer than a packet.
    private func read(table number: Int, _ body: UnsafeRawBufferPointer, _ begins: Bool) throws {
        var t = tables[number] ?? []
        if begins { t = Array(body.dropFirst(1 + Int(body[0]))) } else if !t.isEmpty, t.count < 5000 { t += body }
        tables[number] = t
        guard t.count >= 12 else { return }
        let end = (Int(t[1] & 15) << 8 | Int(t[2])) - 1 // without its checksum
        // It can also be one for later.
        guard end >= 8, t.count >= end + 4, t[5] & 1 == 1 else { return }
        tables[number] = []
        // A damaged table would send everything in the wrong direction. But a server that always gets the checksum wrong is only odd.
        let isIntact = Self.checksum(t[..<(end + 4)]) == 0
        guard isIntact || (number == 0 ? map == nil : known.isEmpty) else { return }
        if number == 0, t[0] == 0 {
            map = stride(from: 8, to: end - 3, by: 4).first { t[$0] | t[$0 + 1] != 0 }.map { Int(t[$0 + 2] & 31) << 8 | Int(t[$0 + 3]) }
        } else if t[0] == 2, end >= 12, known != Array(t[..<end]) {
            known = Array(t[..<end])
            try follow(known)
        }
    }

    /// Zero for a whole table, which has it at the end.
    static func checksum(_ t: ArraySlice<UInt8>) -> UInt32 { t.reduce(UInt32.max) { sum, b in (0..<8).reduce(sum ^ UInt32(b) << 24) { s, _ in s >> 31 == 1 ? s << 1 ^ 0x04C1_1DB7 : s << 1 } } }

    private func follow(_ t: [UInt8]) throws {
        var now: [Int: Stream] = [:], pictures = 0, sounds = 0, i = 12 + (Int(t[10] & 15) << 8 | Int(t[11]))
        (others, strange) = ([:], [])
        while i + 5 <= t.count {
            let number = Int(t[i + 1] & 31) << 8 | Int(t[i + 2]), end = min(t.count, i + 5 + (Int(t[i + 3] & 15) << 8 | Int(t[i + 4]))), type = t[i]
            var name = "", language: [UInt8] = [], j = i + 5
            while j + 2 <= end {
                let about = t[(j + 2)..<max(j + 2, min(end, j + 2 + Int(t[j + 1])))]
                switch t[j] {
                case 0x05: name = String(decoding: about.prefix(4), as: UTF8.self)
                case 0x0A: language = Array(about.prefix(3))
                case 0x6A, 0x7A: name = "AC-3"
                case 0x56, 0x59: name = "text"
                default: break
                }
                j += 2 + Int(t[j + 1])
            }
            i = end
            var format: Format?
            switch type {
            case 0x1B: format = .h264
            case 0x24: format = .hevc
            case 0x0F: format = .aac
            case 0x03, 0x04: format = .mpeg
            case 0x81, 0x87: format = .ac3
            case 0xC1, 0xC2, 0xCF, 0xDB: throw DownloadError.protected // Apple's names for the same, encrypted
            // Anything can be called private.
            case 0x06: format = ["AC-3": .ac3, "EAC3": .ac3, "HEVC": .hevc][name]
            default: break
            }
            if let format, only ?? format.isPicture == format.isPicture, !format.isPicture || pictures == 0 {
                if format.isPicture { pictures += 1 } else { sounds += 1 }
                let lane = lane(format.isPicture ? 0 : sounds)
                lane.language = language
                // The table can change while a packet is on its way.
                if let old = streams[number], old.lane === lane, old.format == format { now[number] = old } else { now[number] = Stream(lane, format) }
            } else if only != nil || name == "text" || [0x05, 0x15, 0x86].contains(type) || (0x0A...0x0E).contains(type) || (0x16...0x19).contains(type) || (0x90...0x92).contains(type) {
                others[number] = false // subtitles, notes for the player and the like
            } else if type == 0x06, !["Opus", "AV01", "AC-4", "DTS1", "DTS2", "DTS3", "VC-1"].contains(name) { others[number] = true } else { strange.insert(number) }
        }
        for (number, old) in streams.sorted(by: { $0.key < $1.key }) where now[number] !== old { try finish(old) }
        isTurn = true
        streams = now
    }

    private func finish(_ s: Stream) throws {
        guard s.isOpen else { return }
        s.isOpen = false
        hasHoles = hasHoles || s.hasHole
        if s.lane.index == 0 { try readPicture(s) } else { try cut(s) }
        s.stamp = nil
    }

    // MARK: - Pictures

    /// Usually it is one picture. It consists of units, with a mark in front of each. An MP4 has their length there instead.
    private func readPicture(_ s: Stream) throws {
        let l = s.lane, isHEVC = s.format == .hevc
        defer { s.data.removeAll(keepingCapacity: true) }
        // After a missing picture, macOS goes on. At one with a hole, it stands still until the next key picture.
        if s.hasHole { lost += s.data.count; return }
        guard var stamp = s.stamp ?? (l.place.part >= 0 ? Stamp(time: l.place.time + l.step, part: l.place.part) : nil) else { return }
        l.scale = 90_000
        var body: [UInt8] = [], head: [UInt8] = [], isKey = false, isTimed = s.stamp != nil
        func end() throws {
            guard !body.isEmpty else { return }
            defer { (body, head, isKey, isTimed) = ([], [], false, false); stamp.time += l.step; stamp.shift = 0 }
            // A key picture says so, or it needs no other and brings the decoder's settings along. Some encoders send those with every picture.
            if !l.sets.isEmpty {
                if !isHEVC, !isKey, l.sets.contains(where: { $0[0] & 31 == 7 }) { isKey = Slice(head, Layout()).isAlone }
                try settle(l, isHEVC ? .hevc : .h264, isKey)
            }
            // Without one of those in front, nobody can make sense of the others.
            guard let kind = l.kind, l.place.part >= 0 || isKey else { return }
            let slice = isHEVC || !l.kinds[kind].layout.canBeFields ? Slice() : Slice(head, l.kinds[kind].layout)
            if let half = l.half {
                l.half = nil
                let isRest = slice.field == 1 - (half.slice.field ?? 0) && slice.number == half.slice.number && half.kind == kind
                if var moment = half.moment {
                    if isRest { moment.data += body }
                    ready.append(moment)
                }
                if isRest { return }
            }
            // Without a time, it can only be guessed: right after the one before. But not if they are shown in another order.
            if isTimed { l.isShuffled = l.isShuffled || stamp.shift != 0 } else { l.isGuessed = true }
            if l.isShuffled, l.isGuessed { throw DownloadError.unsupported("This video doesn’t say when all of its pictures are shown.") }
            // The film can begin with it, or it comes after an advert or a missing piece.
            if isKey { l.first = stamp.part != l.place.part || stamp.time > l.place.time + l.step + 45_000 ? stamp.time + stamp.shift : nil }
            else if let first = l.first {
                if stamp.part == l.place.part, stamp.time + stamp.shift < first {
                    if slice.field != nil { l.half = (nil, slice, kind) }
                    return
                }
                l.first = nil
            }
            // Pictures that all come at once have no times that anybody could use.
            if stamp.part == l.place.part, stamp.time <= l.place.time { lost += body.count }
            l.since += 1
            if isTimed {
                if stamp.part == l.timed.part, stamp.time > l.timed.time { l.step = min((stamp.time - l.timed.time) / l.since, 90_000) }
                (l.timed, l.since) = (stamp, 0)
            }
            l.place = stamp
            let moment = Moment(track: 0, data: body, time: stamp.time, length: l.step, shift: stamp.shift, kind: kind, part: stamp.part, isKey: isKey)
            if slice.field != nil { l.half = (moment, slice, kind) } else { ready.append(moment) }
        }
        try s.data.withUnsafeBytes { b in
            var start: Int?, i = 2
            func unit(_ to: Int) throws {
                guard let from = start else { return }
                var to = to
                while to > from, b[to - 1] == 0 { to -= 1 }
                guard to - from > (isHEVC ? 2 : 1) else { return }
                let type = isHEVC ? b[from] >> 1 & 63 : b[from] & 31
                switch (isHEVC, type) {
                case (true, 32...34), (false, 7...8): l.sets.append(Array(b[from..<to]))
                case (true, 35), (false, 9): try end() // the beginning of a picture
                case (true, 38), (false, 12): break // padding
                default:
                    if isHEVC ? (16...21).contains(type) : type == 5 { isKey = true }
                    if head.isEmpty, !isHEVC, type == 1 || type == 5 { head = Array(b[from..<min(to, from + 32)]) }
                    withUnsafeBytes(of: UInt32(to - from).bigEndian) { body.append(contentsOf: $0) }
                    body.append(contentsOf: b[from..<to])
                }
            }
            while i < b.count, let found = memchr(b.baseAddress! + i, 1, b.count - i) {
                i = b.baseAddress!.distance(to: found)
                if b[i - 1] == 0, b[i - 2] == 0 { try unit(i - 2); start = i + 1 }
                i += 1
            }
            try unit(b.count)
        }
        try end()
    }

    /// Finds out which kind the next picture is.
    private func settle(_ l: Lane, _ format: Format, _ isKey: Bool) throws {
        func type(_ s: [UInt8]) -> UInt8 { format == .hevc ? s[0] >> 1 & 63 : s[0] & 31 }
        /// There can be several of a type. Then a number follows their head.
        func name(_ s: [UInt8]) -> [UInt8] {
            let bits = s.dropFirst(format == .hevc ? 2 : type(s) == 7 ? 4 : 1).prefix(3).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } << 8, zeros = min(bits.leadingZeroBitCount, 11)
            return [type(s), format == .hevc && type(s) != 34 ? 0 : UInt8(truncatingIfNeeded: bits >> (31 - 2 * zeros))]
        }
        var sets = l.sets
        let main: UInt8 = format == .hevc ? 33 : 7, current = l.kind.flatMap { l.kinds[$0].format == format ? $0 : nil }
        if let current {
            let known = l.kinds[current].sets, new = sets.filter { !known.contains($0) }
            // Another one beside those that are there doesn't change what they mean.
            if !new.contains(where: { s in type(s) == main || known.contains { name($0) == name(s) } }) { l.kinds[current].sets += new; l.sets = []; return }
            sets += known.filter { k in !sets.contains { name($0) == name(k) } && type(k) != main }
        }
        guard Set(sets.map(type)).isSuperset(of: format.settings) || l.sets.count > 500 else { return } // the rest is still to come
        guard isKey, l.kinds.count < 200, l.sets.count < 500 else { throw DownloadError.unsupported("The pictures of this video change in a way that can’t be joined.") }
        l.kind = l.kinds.firstIndex { k in k.format == format && l.sets.allSatisfy(k.sets.contains) } ?? l.kinds.count
        if l.kind == l.kinds.count {
            var new = Kind(format: format, sets: current == nil || Set(l.sets.map(type)).count > 1 ? l.sets : sets)
            if format == .h264, let main = new.sets.first(where: { type($0) == main }) { new.layout = Layout(main) }
            l.kinds.append(new)
        }
        l.sets = []
    }

    /// Where the data would look like the mark between two units, there is a 3 that doesn't belong to it.
    static func contents(of unit: ArraySlice<UInt8>) -> [UInt8] {
        var bytes: [UInt8] = [], zeros = 0
        for b in unit {
            if zeros > 1, b == 3 { zeros = 0; continue }
            bytes.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return bytes
    }

    /// Reads numbers that are only as long as they need to be, the way H.264 packs them.
    private struct Bits {
        private let bytes: [UInt8]
        private var at = 0

        init(_ unit: [UInt8]) { bytes = StreamReader.contents(of: unit.dropFirst()) }

        /// After the end, there are only zeros.
        mutating func bits(_ n: Int) -> Int {
            (0..<n).reduce(0) { v, _ in defer { at += 1 }; return v << 1 | (at / 8 < bytes.count ? Int(bytes[at / 8] >> (7 - at % 8) & 1) : 0) }
        }
        mutating func number() -> Int {
            var zeros = 0
            while zeros < 32, bits(1) == 0 { zeros += 1 }
            return zeros < 32 ? 1 << zeros - 1 + bits(zeros) : 0
        }
        mutating func signed() -> Int { let v = number(); return v % 2 == 1 ? (v + 1) / 2 : -(v / 2) }
    }

    /// What the settings tell about the beginning of a slice.
    fileprivate struct Layout {
        var numberBits = 0, hasPlanes = false
        /// Interlaced pictures can come as two fields, first one half of the lines and then the other.
        var canBeFields = false

        init() {}
        init(_ settings: [UInt8]) {
            var b = Bits(settings)
            let profile = b.bits(8)
            _ = (b.bits(16), b.number())
            // The better ones have more to say about colours.
            if [100, 110, 122, 244, 44, 83, 86, 118, 128, 134, 135, 138, 139].contains(profile) {
                let colours = b.number()
                if colours == 3 { hasPlanes = b.bits(1) == 1 }
                _ = (b.number(), b.number(), b.bits(1))
                if b.bits(1) == 1 {
                    for i in 0..<(colours == 3 ? 12 : 8) where b.bits(1) == 1 {
                        var last = 8, next = 8
                        for _ in 0..<(i < 6 ? 16 : 64) where next != 0 { next = (last + b.signed()) & 255; if next != 0 { last = next } }
                    }
                }
            }
            numberBits = min(b.number() + 4, 16)
            let order = b.number()
            if order == 0 { _ = b.number() }
            if order == 1 { _ = (b.bits(1), b.signed(), b.signed()); for _ in 0..<min(b.number(), 255) { _ = b.signed() } }
            _ = (b.number(), b.bits(1), b.number(), b.number())
            canBeFields = b.bits(1) == 0
        }
    }

    /// The beginning of a slice, of which a picture has one or more.
    fileprivate struct Slice {
        /// It needs no other picture.
        var isAlone = false
        /// Which half of the lines it is, if it isn't all of them. Both halves have the same number.
        var field: Int?, number = 0

        init() {}
        init(_ unit: [UInt8], _ layout: Layout) {
            var b = Bits(unit)
            _ = b.number()
            isAlone = [2, 4].contains(b.number() % 5)
            _ = (b.number(), layout.hasPlanes ? b.bits(2) : 0)
            number = b.bits(layout.numberBits)
            if layout.canBeFields, b.bits(1) == 1 { field = b.bits(1) }
        }
    }

    // MARK: - Sound

    /// A moment of sound, with a head that says how long it is and how it is encoded.
    struct Frame { var length: Int, head = 0, samples: Int, rate: Int, channels: Int, mark: [UInt8], isMore = false }

    private func readSound() throws {
        guard let s = streams[0] else { at = size; return }
        let some = try file.view(at, min(size - at, 1 << 16))
        at += some.count
        s.data.append(contentsOf: some)
        s.isOpen = true
        guard s.data.count < 8 << 20 else { throw DownloadError.damaged }
        try cut(s)
    }

    /// Cuts sound into its moments. The last one can go on in the next packet.
    private func cut(_ s: Stream) throws {
        let l = s.lane, data = s.data
        if s.hasHole { s.isInStep = false }
        // What was left over before an advert has nothing to do with what comes now.
        var i = s.stamp.map { $0.part != l.anchor.part } == true ? s.old : 0
        try data.withUnsafeBytes { b in
            while b.count - i >= 10 {
                if isBare, b[i] == 0x49, b[i + 1] == 0x44, b[i + 2] == 0x33 {
                    let size = 10 + (Int(b[i + 6] & 127) << 21 | Int(b[i + 7] & 127) << 14 | Int(b[i + 8] & 127) << 7 | Int(b[i + 9] & 127))
                    guard i + size <= b.count else { break }
                    if let time = Self.time(inTag: Data(b[i..<i + size])) { pass(at - b.count + i); s.stamp = stamp(time, time, for: l); s.old = i }
                    i += size
                    continue
                }
                if s.format == nil { s.format = Self.format(of: b, i) }
                // Any two bytes can look like the beginning of a moment, but not when another one follows right behind it.
                guard let format = s.format, let f = Self.frame(b, i, format), s.isInStep || f.samples > 0 && (i + f.length + 10 > b.count || Self.frame(b, i + f.length, format) != nil || isBare && b[i + f.length] == 0x49) else {
                    s.isInStep = false
                    lost += 1
                    i += 1
                    continue
                }
                // Some have parts for more loudspeakers, which come right after it.
                var end = i + f.length
                while end + 10 <= b.count, let more = Self.frame(b, end, format), more.isMore { end += more.length }
                guard end <= b.count else { break }
                guard f.samples > 0 else { throw DownloadError.unsupported("Downpour can’t join sound of this kind.") }
                s.isInStep = !s.hasHole
                defer { i = end }
                if l.scale == 0 { l.scale = Int64(f.rate) }

                if let t = s.stamp, i >= s.old {
                    s.stamp = nil
                    let time = MP4Joiner.convert(t.time, from: 90_000, to: l.scale), expected = l.anchor.time + count(l)
                    if t.part != l.anchor.part { (l.anchor, l.done, l.end) = (Stamp(time: time, part: t.part), 0, .min) }
                    // Some clocks tremble a little. Everything else is for the joiner to make good, or it would add up.
                    else if abs(time - expected) > l.scale / 200 { (l.anchor.time, l.done) = (time, 0) }
                } else if l.anchor.part < 0 { l.anchor.part = 0 }

                if l.kind.map({ l.kinds[$0].mark != f.mark || l.kinds[$0].format != format }) ?? true {
                    // From here on, it can be counted in other steps.
                    (l.anchor.time, l.done) = (l.anchor.time + count(l), 0)
                    let kind = l.kinds.firstIndex { $0.mark == f.mark && $0.format == format } ?? l.kinds.count
                    guard kind < 200 else { throw DownloadError.unsupported("Downpour can’t join sound of this kind.") }
                    if kind == l.kinds.count { l.kinds.append(Kind(format: format, mark: f.mark, rate: f.rate, channels: f.channels)) }
                    l.kind = kind
                }
                let kind = l.kind!, time = l.anchor.time + count(l)
                l.done += Int64(f.samples)
                let stop = l.anchor.time + count(l)
                // Pieces can overlap. What has been there long ago isn't needed twice. The rest is for the joiner to decide.
                guard stop + l.scale / 10 > l.end else { lost += end - i; continue }
                l.end = max(l.end, stop)
                if l.kinds[kind].start.count < 4096 { l.kinds[kind].start += b[i..<end] }
                ready.append(Moment(track: l.index, data: Array(b[i + f.head..<end]), time: time, length: stop - time, kind: kind, part: l.anchor.part))
            }
        }
        s.data.removeFirst(min(i, s.data.count))
        s.old = s.data.count
    }

    /// What has been counted since the anchor.
    private func count(_ l: Lane) -> Int64 { l.kind.map { MP4Joiner.convert(l.done, from: Int64(l.kinds[$0].rate), to: l.scale) } ?? 0 }

    /// Pieces of sound tell in a tag when they play.
    private static func time(inTag tag: Data) -> Int64? {
        guard let i = tag.range(of: Data("com.apple.streaming.transportStreamTimestamp\0".utf8))?.upperBound, i + 8 <= tag.endIndex else { return nil }
        return tag[i..<i + 8].reduce(Int64(0)) { $0 << 8 | Int64($1) } & 0x1_FFFF_FFFF
    }

    static func format(of b: UnsafeRawBufferPointer, _ i: Int) -> Format? { b.count - i < 10 ? nil : [.aac, .mpeg, .ac3].first { frame(b, i, $0) != nil } }

    /// Nil if there is none at `i`. It needs ten bytes.
    static func frame(_ b: UnsafeRawBufferPointer, _ i: Int, _ format: Format) -> Frame? {
        guard i + 10 <= b.count else { return nil }
        let b = UnsafeRawBufferPointer(rebasing: b[i...])
        switch format {
        case .aac:
            let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350], rate = Int(b[2] >> 2 & 15)
            let length = Int(b[3] & 3) << 11 | Int(b[4]) << 3 | Int(b[5] >> 5), head = b[1] & 1 == 1 ? 7 : 9
            guard b[0] == 0xFF, b[1] & 0xF6 == 0xF0, rate < rates.count, length > head else { return nil }
            // Several moments behind one head are allowed, but nobody does that.
            return Frame(length: length, head: head, samples: b[6] & 3 == 0 ? 1024 : 0, rate: rates[rate], channels: Int(b[2] & 1) << 2 | Int(b[3] >> 6), mark: [b[2] & 0xFD, b[3] & 0xC0])
        case .mpeg:
            let version = Int(b[1] >> 3 & 3), layer = 4 - Int(b[1] >> 1 & 3), speed = Int(b[2] >> 4), rate = Int(b[2] >> 2 & 3)
            guard b[0] == 0xFF, b[1] & 0xE0 == 0xE0, version != 1, layer == 2 || layer == 3, (1...14).contains(speed), rate < 3 else { return nil }
            let speeds = version != 3 ? [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160] : layer == 2 ? [32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384] : [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
            let hertz = [44100, 48000, 32000][rate] >> (version == 3 ? 0 : version == 2 ? 1 : 2), samples = layer == 3 && version != 3 ? 576 : 1152, isMono = b[3] >> 6 == 3
            return Frame(length: samples / 8 * speeds[speed - 1] * 1000 / hertz + Int(b[2] >> 1 & 1), samples: samples, rate: hertz, channels: isMono ? 1 : 2, mark: [b[1] & 0xFE, b[2] & 0x0C, isMono ? 1 : 2])
        case .ac3:
            guard b[0] == 0x0B, b[1] == 0x77 else { return nil }
            let version = b[5] >> 3, rate = Int(b[4] >> 6), speakers = [2, 1, 2, 3, 3, 4, 4, 5]
            if version > 10 {
                guard version <= 16, rate < 3 || b[4] >> 4 & 3 < 3 else { return nil }
                let isWhole = rate == 3 || b[4] >> 4 & 3 == 3 // or it is only a part of a moment
                return Frame(length: ((Int(b[2] & 7) << 8 | Int(b[3])) + 1) * 2, samples: isWhole ? 1536 : 0, rate: rate < 3 ? [48000, 44100, 32000][rate] : [24000, 22050, 16000][Int(b[4] >> 4 & 3)],
                             channels: speakers[Int(b[4] >> 1 & 7)] + Int(b[4] & 1), mark: [b[4], b[5] & 0xF8], isMore: b[2] >> 6 == 1)
            }
            let code = Int(b[4] & 63), mode = b[6] >> 5
            guard rate < 3, code < 38 else { return nil }
            let speed = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640][code >> 1]
            // Where the deep one is told depends on the others.
            let skip = (mode & 1 == 1 && mode != 1 ? 2 : 0) + (mode & 4 != 0 ? 2 : 0) + (mode == 2 ? 2 : 0), deep = (UInt16(b[6]) << 8 | UInt16(b[7])) >> UInt16(12 - skip) & 1
            return Frame(length: rate == 0 ? speed * 4 : rate == 2 ? speed * 6 : (speed * 96_000 / 44_100 + code & 1) * 2, samples: 1536, rate: [48000, 44100, 32000][rate] >> max(0, Int(version) - 8),
                         channels: speakers[Int(mode)] + Int(deep), mark: [b[4], b[5], mode << 1 | UInt8(deep)])
        case .h264, .hevc: return nil
        }
    }
}

/// A track that is taken out of a stream. Reading that once tells what is in there. The pictures and the sound themselves are
/// only taken when the new file is written, by reading it once more. So nothing large stays in memory, nor on the disk.
final class StreamTrack: MP4Joiner.Track {
    private final class Source {
        let url: URL, only: Bool?, turns: [Int]
        var hasSeveral = false
        lazy var reader = Result { try StreamReader(url, only: only, turns: turns) }
        init(_ url: URL, _ only: Bool?, _ turns: [Int]) { self.url = url; self.only = only; self.turns = turns }
    }
    private let source: Source, lane: Int

    private init(_ source: Source, _ lane: Int) {
        self.source = source
        self.lane = lane
        super.init(isPicture: lane == 0)
        isInPieces = true
    }

    /// - Parameters:
    ///   - isPicture: leaves out the sound, or the picture.
    ///   - turns: where the playlist says that something else begins.
    /// - Returns: the picture if there is one, and then the sounds.
    static func open(_ url: URL, only isPicture: Bool? = nil, turns: [Int] = []) throws -> [MP4Joiner.Track] {
        let source = Source(url, isPicture, turns), reader = try StreamReader(url, only: isPicture, turns: turns)
        var all: [StreamTrack] = [], n = 0
        while let m = try reader.read() {
            try Task.checkCancellation()
            n += 1
            while all.count <= m.track { all.append(StreamTrack(source, all.count)) }
            let track = all[m.track]
            track.scale = reader.lanes[m.track].scale
            track.begin(m.time, part: m.part)
            try track.add(at: n, m.data.count, for: m.length, shift: m.shift, kind: UInt8(m.kind), isKey: m.isKey)
        }
        guard reader.lanes.allSatisfy({ $0.scrambled <= 1 + $0.packets / 10 }) else { throw DownloadError.protected }
        let used = all.filter { !$0.samples.isEmpty }
        guard !used.isEmpty else { throw DownloadError.damaged }
        used[0].isDamaged = reader.hasHoles
        // Better no MP4 at all than one that has lost something without a word.
        guard reader.lost <= reader.size / 10, isPicture != nil || !reader.hasDoubts || used.contains(where: { !$0.isPicture }) else { throw DownloadError.unsupported("Downpour can’t make sense of some parts of this video.") }
        source.hasSeveral = used.count > 1
        for t in used {
            let lane = reader.lanes[t.lane]
            t.silences = lane.kinds.map(\.silence)
            // Every track is as long as the longest.
            t.begin(t.clock, part: reader.lanes.map { $0.lastPart }.max()!)
            t.hasClock = lane.hasClock
            if let l = MP4Joiner.language(lane.language) { t.language = l }
            t.kinds = try lane.kinds.map { kind in
                guard let made = kind.format.isPicture ? kind.pictureEntry : kind.soundEntry.map({ ($0, .zero) }) else { throw DownloadError.unsupported("Downpour can’t join a video of this kind.") }
                // Not turned, and as large as the stream says. That can be anything.
                func side(_ v: CGFloat) -> Int32 { Int32(clamping: Int64(checked: v * 65536) ?? 0) }
                t.looks.append([0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 1 << 30, side(made.1.width), side(made.1.height)].reduce(Data()) { $0 + MP4Joiner.be($1 as Int32) })
                return made.0
            }
        }
        return used
    }

    override var isInOrder: Bool { source.hasSeveral }

    override func copy(_ range: Range<Int>, to out: JoinOutput) throws {
        let reader = try source.reader.get()
        for s in samples[range] {
            if s.at < 0 { try out.write(silences[Int(s.kind)] ?? Data()); continue }
            var m: StreamReader.Moment?
            repeat { m = try reader.read() } while m != nil && reader.count < s.at
            // It says the same as the first time, unless somebody has changed the file.
            guard let m, reader.count == s.at, m.track == lane, m.data.count == Int(s.size) else { throw DownloadError.damaged }
            try out.write(m.data)
        }
    }
}

private extension StreamReader.Lane { var lastPart: Int { max(place.part, anchor.part) } }

extension StreamReader {
    /// How an MP4 describes pictures with these settings. Nil if they aren't complete.
    static func entry(_ format: Format, _ sets: [[UInt8]]) -> Data? { Kind(format: format, sets: sets).pictureEntry?.0 }
}

private extension StreamReader.Kind {
    /// How the pictures are encoded, the way an MP4 has it, and how large they are. macOS knows how to write that.
    var pictureEntry: (Data, CGSize)? {
        let ordered = sets.enumerated().sorted { ($0.element[0] & 126, $0.offset) < ($1.element[0] & 126, $1.offset) }.map(\.element)
        let copies = ordered.map { set in let p = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count); p.initialize(from: set, count: set.count); return UnsafePointer(p) }
        defer { copies.forEach { $0.deallocate() } }
        var made: CMFormatDescription?, block: CMBlockBuffer?
        if format == .hevc { CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: copies.count, parameterSetPointers: copies, parameterSetSizes: ordered.map(\.count), nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &made) }
        else { CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: copies.count, parameterSetPointers: copies, parameterSetSizes: ordered.map(\.count), nalUnitHeaderLength: 4, formatDescriptionOut: &made) }
        guard let made else { return nil }
        CMVideoFormatDescriptionCopyAsBigEndianImageDescriptionBlockBuffer(allocator: nil, videoFormatDescription: made, stringEncoding: CFStringGetSystemEncoding(), flavor: .isoFamily, blockBufferOut: &block)
        guard let block, CMBlockBufferGetDataLength(block) > 86 else { return nil }
        var entry = Data(count: CMBlockBufferGetDataLength(block))
        entry.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        // It leaves open which file the pictures are in: this one.
        entry.replaceSubrange(14..<16, with: [0, 1])
        let size = CMVideoFormatDescriptionGetPresentationDimensions(made, usePixelAspectRatio: true, useCleanAperture: true), square = CMVideoFormatDescriptionGetPresentationDimensions(made, usePixelAspectRatio: false, useCleanAperture: true)
        if size.width * 10 >= square.width, size.width <= square.width * 10 { return (entry, size) }
        // Nobody has pixels that are so wide or so narrow. The picture would be a thin line.
        if let at = entry.range(of: Data("pasp".utf8), options: .backwards)?.upperBound, at + 8 <= entry.count { entry.replaceSubrange(at..<at + 8, with: [0, 0, 0, 1, 0, 0, 0, 1]) }
        return (entry, square)
    }

    /// A moment of silence, if there is a simple one.
    var silence: Data? {
        if format == .aac { return MP4Joiner.silence(for: channels) }
        guard format == .mpeg, start.count > 10 else { return nil }
        // An MP3 is silent when there is nothing behind its head.
        let head = [start[0], start[1] | 1, start[2] & 0xFD, start[3]] + [UInt8](repeating: 0, count: 6)
        return head.withUnsafeBytes { StreamReader.frame($0, 0, .mpeg) }.map { Data(head[..<4]) + Data(count: $0.length - 4) }
    }

    /// The same for sound.
    var soundEntry: Data? {
        func entry(_ type: String, _ more: Data = Data()) -> Data {
            MP4Joiner.box(type, Data(count: 6), MP4Joiner.be(UInt16(1)), Data(count: 8), MP4Joiner.be(UInt16(channels)), MP4Joiner.be(UInt16(16)), Data(count: 4), MP4Joiner.be(UInt16(clamping: rate)), Data(count: 2), more)
        }
        switch format {
        // macOS goes by these names. It doesn't notice a sound that calls itself "mp4a" and turns out to be an MP3.
        case .mpeg: return entry(mark[0] >> 1 & 3 == 1 ? ".mp3" : ".mp2")
        case .aac:
            // Zero means that the loudspeakers are named inside the sound. An MP4 would have to repeat that.
            guard channels > 0 else { return nil }
            // Without a word from the parser, what the head of each moment says has to do.
            let index = mark[0] >> 2 & 15, plain = [3, 25, 0, 0, 0, 4, 17, 0x40, 0x15] + [UInt8](repeating: 0, count: 11) + [5, 2, ((mark[0] >> 6) + 1) << 3 | index >> 1, index << 7 | UInt8(channels) << 3, 6, 1, 2]
            return entry("mp4a", MP4Joiner.box("esds", Data(count: 4), told ?? Data(plain)))
        case .ac3 where mark[1] >> 3 > 10: return told.map { entry("ec-3", $0) }
        default:
            let bits = UInt32(mark[0] >> 6) << 22 | UInt32(mark[1]) << 14 | UInt32(mark[2]) << 10 | (UInt32(mark[0] & 63) >> 1) << 5
            return entry("ac-3", MP4Joiner.box("dac3", MP4Joiner.be(bits).dropFirst()))
        }
    }

    /// What the decoder has to know. Apple's own parser finds it in the first moments: sound that calls itself plain can have
    /// an upper half, which nobody would hear if the file didn't say so.
    private var told: Data? {
        final class Box { var data: Data? }
        let box = Box()
        var parser: AudioFileStreamID?
        AudioFileStreamOpen(Unmanaged.passUnretained(box).toOpaque(), { me, parser, property, _ in
            var size: UInt32 = 0
            guard property == kAudioFileStreamProperty_MagicCookieData, AudioFileStreamGetPropertyInfo(parser, property, &size, nil) == noErr, size > 0, size < 4096 else { return }
            var data = Data(count: Int(size))
            if data.withUnsafeMutableBytes({ AudioFileStreamGetProperty(parser, property, &size, $0.baseAddress!) }) == noErr { Unmanaged<Box>.fromOpaque(me).takeUnretainedValue().data = data }
        }, { _, _, _, _, _ in }, format == .aac ? kAudioFileAAC_ADTSType : kAudioFileAC3Type, &parser)
        guard let parser else { return nil }
        start.withUnsafeBytes { _ = AudioFileStreamParseBytes(parser, UInt32($0.count), $0.baseAddress, []) }
        AudioFileStreamClose(parser)
        return withExtendedLifetime(box) { box.data }
    }
}

private extension MP4Joiner {
    /// Three letters in fifteen bits.
    static func language(_ l: [UInt8]) -> Data? {
        l.count == 3 && l.allSatisfy { (97...122).contains($0) } ? be(l.reduce(UInt16(0)) { $0 << 5 | UInt16($1 - 96) }) : nil
    }
}

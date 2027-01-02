import Foundation

/// Joins a WebM file that only has a picture with one that only has sound. macOS can't, and sites like YouTube
/// have many of their best qualities only like this. Nothing is re-encoded.
///
/// WebM is made of nested boxes: a number that says what it is, its length, and its contents. Pictures and sound are
/// in "blocks", and those are in "clusters" of a few seconds each.
enum WebMJoiner {
    fileprivate enum ID {
        static let header: UInt32 = 0x1A45DFA3, docType: UInt32 = 0x4282, segment: UInt32 = 0x18538067, void: UInt32 = 0xEC, checksum: UInt32 = 0xBF
        static let seekHead: UInt32 = 0x114D9B74, seek: UInt32 = 0x4DBB, seekID: UInt32 = 0x53AB, seekPosition: UInt32 = 0x53AC
        static let info: UInt32 = 0x1549A966, tick: UInt32 = 0x2AD7B1, duration: UInt32 = 0x4489, muxer: UInt32 = 0x4D80, writer: UInt32 = 0x5741
        static let tracks: UInt32 = 0x1654AE6B, track: UInt32 = 0xAE, number: UInt32 = 0xD7, uid: UInt32 = 0x73C5, kind: UInt32 = 0x83, codec: UInt32 = 0x86, pace: UInt32 = 0x23E383
        static let encodings: UInt32 = 0x6D80, encoding: UInt32 = 0x6240, encryption: UInt32 = 0x5035
        static let cluster: UInt32 = 0x1F43B675, time: UInt32 = 0xE7, simpleBlock: UInt32 = 0xA3, group: UInt32 = 0xA0, block: UInt32 = 0xA1, length: UInt32 = 0x9B, reference: UInt32 = 0xFB
        static let tags: UInt32 = 0x1254C367, cues: UInt32 = 0x1C53BB6B, cue: UInt32 = 0xBB, cueTime: UInt32 = 0xB3, cuePlace: UInt32 = 0xB7, cueTrack: UInt32 = 0xF7, cueCluster: UInt32 = 0xF1
    }

    /// - Parameters:
    ///   - inputs: one file with everything, or one with the picture and one with the sound.
    ///   - say: gets a sentence for the user if something is missing.
    /// - Returns: the new file, in the folder `work`.
    static func join(_ inputs: [URL], in work: URL, say: (String) -> Void = { _ in }) throws -> URL {
        let tracks = try JoinInput.pick(inputs) { try Track($0, isPicture: $1) }
        let isWebM = tracks.allSatisfy(\.isWebM), result = work.appendingPathComponent(isWebM ? "output.webm" : "output.mkv")
        let out = try JoinOutput(result, size: 1 << 16 + (inputs.count == 1 ? tracks[0].file.count : tracks.reduce(0) { $0 + $1.file.count }))
        // Times are counted in ticks. The finer ones of the two files can tell the times of both.
        let tick = tracks.map(\.tick).min()!
        try out.write(box(ID.header, number(0x4286, 1) + number(0x42F7, 1) + number(0x42F2, 4) + number(0x42F3, 8) + box(ID.docType, Data((isWebM ? "webm" : "matroska").utf8)) + number(0x4287, 4) + number(0x4285, 2)))
        // How long everything is, in bytes and in seconds, and where the index is gets filled in at the end.
        try out.write(bytes(ID.segment) + length(0, width: 8))
        let start = out.count, room = 128
        try out.write(space(room))
        let infoAt = out.count - start
        try out.write(box(ID.info, number(ID.tick, UInt64(tick)) + box(ID.muxer, Data("Downpour".utf8)) + box(ID.writer, Data("Downpour".utf8)) + box(ID.duration, Data(count: 8))))
        let tracksAt = out.count - start
        try out.write(box(ID.tracks, tracks.enumerated().reduce(Data()) { $0 + box(ID.track, number(ID.number, UInt64($1.offset + 1)) + number(ID.uid, UInt64($1.offset + 1)) + $1.element.entry) }))

        var next = try tracks.map { try $0.next() }
        guard next.allSatisfy({ $0 != nil }) else { throw DownloadError.damaged }
        // The pieces of a stream count from when that began, which can be days ago.
        let zero = next.map { $0!.time }.min()!
        var cues = Data(), cluster: (at: Int, time: Int64)?
        func close() throws { if let c = cluster { try out.fill(length(out.count - c.at - 12, width: 8), at: c.at + 4) } }
        let longest = min(5_000_000_000 / tick, Int64(Int16.max))
        // Whatever comes first. At the same moment that is the picture, so that a cluster can begin with it.
        while let i = next.indices.filter({ next[$0] != nil }).min(by: { next[$0]!.time < next[$1]!.time }) {
            let b = next[i]!, track = tracks[i], time = (max(0, b.time - zero) + tick / 2) / tick
            let isStart = track.isPicture && b.isKey
            if isStart || cluster == nil || time - cluster!.time > longest || time - cluster!.time < Int64(Int16.min) {
                try close()
                try Task.checkCancellation()
                // These are the places that players can jump to. A file that is made to cause trouble can't fill the memory with them.
                if isStart || cluster == nil || !tracks[0].isPicture, cues.count < 32 << 20 {
                    cues += box(ID.cue, number(ID.cueTime, UInt64(time)) + box(ID.cuePlace, number(ID.cueTrack, UInt64(i + 1)) + number(ID.cueCluster, UInt64(out.count - start))))
                }
                cluster = (out.count, time)
                try out.write(bytes(ID.cluster) + length(0, width: 8) + number(ID.time, UInt64(time)))
            }
            // The number of the track and the time within the cluster. The rest stays as it was.
            let head = Data([0x80 | UInt8(i + 1)]) + withUnsafeBytes(of: Int16(time - cluster!.time).bigEndian) { Data($0) }
            if let extras = b.extras {
                let block = bytes(ID.block) + length(head.count + b.rest.count) + head, more = try extras.map { try track.adjusted($0, to: tick) }
                try out.write(bytes(ID.group) + length(block.count + b.rest.count + zip(extras, more).reduce(0) { $0 + ($1.1?.count ?? $1.0.whole.count) }) + block)
                try out.copy(b.rest, of: track.file)
                for (box, new) in zip(extras, more) { if let new { try out.write(new) } else { try out.copy(box.whole, of: track.file) } }
            } else {
                try out.write(bytes(ID.simpleBlock) + length(head.count + b.rest.count) + head)
                try out.copy(b.rest, of: track.file)
            }
            next[i] = try track.next()
        }
        try close()

        let cuesAt = out.count - start
        try out.write(box(ID.cues, cues))
        func entry(_ id: UInt32, _ place: Int) -> Data { box(ID.seek, box(ID.seekID, bytes(id)) + number(ID.seekPosition, UInt64(place))) }
        let index = box(ID.seekHead, entry(ID.info, infoAt) + entry(ID.tracks, tracksAt) + entry(ID.cues, cuesAt)), end = tracks.map { $0.end(from: zero) }.max()!
        try out.fill(length(out.count - start, width: 8) + index + space(room - index.count), at: start - 8)
        try out.fill(withUnsafeBytes(of: (Double(end) / Double(tick)).bitPattern.bigEndian) { Data($0) }, at: start + tracksAt - 8)
        try out.finish()
        if tracks.contains(where: { $0.damaged > 0 }) { say(JoinInput.damage) }
        return result
    }

    /// Whether players can find their way in it: it says how long it is, and it has an index.
    static func isComplete(_ url: URL) -> Bool {
        guard let file = try? JoinInput(url) else { return false }
        var at = 0, start = 0, hasLength = false, hasIndex = false
        for _ in 0..<100 {
            guard let b = try? file.box(at, file.count), b.id != ID.cluster else { break }
            at = b.id == ID.segment ? b.contents.lowerBound : b.contents.upperBound
            if b.id == ID.segment { start = at; if b.isCut { return false } }
            if b.id == ID.tracks, (try? file.isLocked(b)) == true { return false }
            if b.id == ID.info { hasLength = (try? file.boxes(b.contents))?.contains { $0.id == ID.duration } == true }
            if b.id == ID.cues { hasIndex = true }
            // The index can also be at the end. Then something at the front says where.
            for s in b.id == ID.seekHead ? (try? file.boxes(b.contents)) ?? [] : [] where s.id == ID.seek {
                guard let parts = try? file.boxes(s.contents), let id = parts.first(where: { $0.id == ID.seekID }), let place = parts.first(where: { $0.id == ID.seekPosition }) else { continue }
                if (try? file.value(id.contents)) == UInt64(ID.cues), let place = try? file.value(place.contents), place < file.count, (try? file.box(start + Int(place), file.count))?.id == ID.cues { hasIndex = true }
            }
        }
        return hasLength && hasIndex
    }

    // MARK: - Reading

    /// One picture, or a moment of sound.
    private struct Block {
        /// In nanoseconds, like all times here.
        var time: Int64
        var isKey: Bool
        /// Where in the file the block is, without the number of its track and its time.
        var rest: Range<Int>
        /// What comes with it in a group, such as its transparency, or how much silence to skip at the end.
        var extras: [Box]?
    }

    /// The picture or the sound of a file.
    private final class Track {
        let file: JoinInput, isPicture: Bool
        private(set) var isWebM = false, tick: Int64 = 0
        /// Its description, without its number.
        private(set) var entry = Data()
        private var number: UInt64 = 0, pace: Int64 = 0, stated = 0.0
        private var place = 0, segment = 0, cluster: Int?, clusterTime: Int64 = 0
        private var last: Int64?, counted: Int64 = 0, isCut = false
        /// Where the last cluster begins, how many there are, how many of them are damaged, and what is there twice because of that.
        private var good = 0, clusters = 0, lost = 0, seen: Int64?, isFirst = false
        private(set) var damaged = 0
        /// Some codecs decode their pictures in another order than they show them.
        private var isShuffled = false

        /// Nil if there is none of the kind in this file.
        init?(_ url: URL, isPicture: Bool) throws {
            file = try JoinInput(url)
            self.isPicture = isPicture
            guard let header = try file.box(0, file.count), header.id == ID.header else { throw DownloadError.damaged }
            for b in try file.boxes(header.contents) where b.id == ID.docType { isWebM = try file.data(b.contents.prefix(4)) == Data("webm".utf8) }
            place = header.contents.upperBound
            // Everything up to the first cluster describes what is in there.
            for _ in 0..<10_000 {
                guard let b = try file.box(place, file.count), b.id != ID.cluster else { break }
                place = b.contents.upperBound
                switch b.id {
                case ID.segment: (place, segment, isCut) = (b.contents.lowerBound, b.contents.upperBound, b.isCut)
                case ID.info:
                    for i in try file.boxes(b.contents) {
                        if i.id == ID.tick { tick = Int64(clamping: try file.value(i.contents)) }
                        if i.id == ID.duration, i.contents.count == 4 { stated = Double(Float(bitPattern: UInt32(try file.value(i.contents)))) }
                        if i.id == ID.duration, i.contents.count == 8 { stated = Double(bitPattern: try file.value(i.contents)) }
                    }
                case ID.tracks where entry.isEmpty:
                    guard b.contents.count < 16 << 20 else { throw DownloadError.damaged }
                    for t in try file.boxes(b.contents) where t.id == ID.track && entry.isEmpty { try describe(try file.boxes(t.contents)) }
                default: break
                }
            }
            if tick == 0 { tick = 1_000_000 }
            guard tick <= 1_000_000_000_000 else { throw DownloadError.damaged }
            if entry.isEmpty { return nil }
        }

        private func describe(_ parts: [Box]) throws {
            guard let kind = parts.first(where: { $0.id == ID.kind }), try file.value(kind.contents) == (isPicture ? 1 : 2) else { return }
            for p in parts {
                switch p.id {
                case ID.number: number = try file.value(p.contents)
                case ID.uid, ID.void, ID.checksum: break // a checksum would be wrong now
                case ID.codec:
                    isShuffled = try file.data(p.contents.prefix(6)) == Data("V_MPEG".utf8)
                    entry += try file.data(p.whole)
                default:
                    if p.id == ID.encodings, try file.isLocked(p) { throw DownloadError.protected }
                    if p.id == ID.pace { pace = Int64(clamping: try file.value(p.contents)).clamped(to: 0...60_000_000_000) }
                    entry += try file.data(p.whole)
                }
            }
        }

        /// Nil after the last one.
        func next() throws -> Block? {
            for _ in 0..<1_000_000 {
                if let cluster, place >= cluster { self.cluster = nil }
                let start = place
                var isDamaged = false
                do {
                    if let b = try file.box(place, cluster ?? file.count) { if let block = try open(b) { return block }; continue }
                } catch DownloadError.damaged { (place, isDamaged) = (start, true) }
                // What follows a complete video can't do any harm, and the last piece can be cut short. Otherwise it goes on with the next one.
                // That can be behind us by now, because a box that was cut short goes on into it.
                let isOver = place >= segment
                guard !isOver, clusters > 0, let next = try file.find([0x1F, 0x43, 0xB6, 0x75], from: good + 1, { try file.isCluster($0) }) else {
                    if clusters == 0 || !isOver && file.count - max(good, place) > file.count / 8 || damaged > max(1, clusters / 10) { throw DownloadError.damaged }
                    isCut = isCut || !isOver && place < file.count
                    if isDamaged, !isOver { damaged += 1 }
                    return nil
                }
                (damaged, lost, good, place, cluster, seen) = (damaged + 1, lost + max(0, next - place), next, next, nil, nil)
                guard lost <= file.count / 8 else { throw DownloadError.damaged }
            }
            throw DownloadError.damaged // a million boxes without a picture or sound in them
        }

        /// Gives the picture or the moment of sound in it. Others say something about those that follow.
        private func open(_ b: Box) throws -> Block? {
            // A cluster of unknown length goes on until something begins that can't be in one.
            if cluster != nil, b.id > 0xFF_FFFF { cluster = nil; return nil }
            place = b.contents.upperBound
            switch b.id {
            case ID.segment: (place, segment, isCut) = (b.contents.lowerBound, b.contents.upperBound, b.isCut)
            case ID.cluster: (place, cluster, clusterTime, clusters, good) = (b.contents.lowerBound, b.contents.upperBound, 0, clusters + 1, b.start)
                isFirst = true
            case ID.time where cluster != nil:
                let (time, isTooLong) = Int64(clamping: try file.value(b.contents)).multipliedReportingOverflow(by: tick)
                // It is only there once, in front of everything else.
                guard !isTooLong, time < 1 << 61, isFirst else { throw DownloadError.damaged }
                clusterTime = time
            case ID.simpleBlock where cluster != nil: return try block(b.contents, with: nil)
            case ID.group where cluster != nil:
                let parts = try file.boxes(b.contents)
                if let body = parts.first(where: { $0.id == ID.block }) { return try block(body.contents, with: parts.filter { ![ID.block, ID.void, ID.checksum].contains($0.id) }) }
            // None of these is ever outside of a cluster. So a damaged one has led us astray, and its successor has gone by.
            case ID.time, ID.simpleBlock, ID.group: if clusters > 0 { throw DownloadError.damaged }
            default: break
            }
            return nil
        }

        /// Nil if it belongs to another track.
        private func block(_ r: Range<Int>, with extras: [Box]?) throws -> Block? {
            var at = r.lowerBound
            guard let owner = try file.length(&at, r.upperBound), r.upperBound - at >= 3 else { throw DownloadError.damaged }
            guard owner == number else { return nil }
            let time = clusterTime + Int64(Int16(bitPattern: UInt16(try file.number(at, 2)))) * tick, flags = try file.byte(at + 2)
            // What is left of a damaged one can look like this, too, but with any time. Then there is hardly anything behind it that makes sense.
            if extras == nil, let last, time - last > 1_000_000_000, try !isFollowed(r.upperBound) { throw DownloadError.damaged }
            // What jumps back a few seconds has been there before.
            if isFirst || !isShuffled, let last, time < last, last - time < 30_000_000_000 { seen = last }
            isFirst = false
            if let seen { if time <= seen { return nil }; self.seen = nil }
            // Several moments of sound can share a block.
            let shared = flags & 0x06 == 0 || r.upperBound - at < 4 ? 1 : Int64(try file.byte(at + 3)) + 1
            let told = try extras?.first { $0.id == ID.length }.map { try file.value($0.contents) }
            let length = told.map { Int64(clamping: $0).clamped(to: 0...60_000_000_000 / tick) * tick } ?? (pace > 0 ? pace * shared : (time - (last ?? time)).clamped(to: 0...60_000_000_000))
            (last, counted) = (time, max(counted, time + length))
            return Block(time: time, isKey: extras.map { !$0.contains { $0.id == ID.reference } } ?? (flags & 0x80 != 0), rest: (at + 2)..<r.upperBound, extras: extras)
        }

        /// Whether another block begins there, or something else that can come after one. The file can also end.
        private func isFollowed(_ at: Int) throws -> Bool {
            if at == cluster { return true }
            do { return try file.box(at, cluster ?? file.count).map { [ID.simpleBlock, ID.group, ID.void, ID.cluster, ID.cues, ID.tags].contains($0.id) } ?? true } catch DownloadError.damaged { return false }
        }

        /// Lengths and references are counted in ticks too. Nil if this can stay as it is.
        func adjusted(_ b: Box, to other: Int64) throws -> Data? {
            guard tick != other, b.id == ID.length || b.id == ID.reference else { return nil }
            let v = try file.value(b.contents), size = b.contents.count
            // A reference is a number with a sign.
            let ticks = b.id == ID.length || size == 0 ? Int64(clamping: v) : Int64(bitPattern: v << UInt64(64 - 8 * size)) >> Int64(64 - 8 * size)
            let new = Int64(checked: (Double(ticks) * Double(tick) / Double(other)).rounded()) ?? 0
            return WebMJoiner.box(b.id, withUnsafeBytes(of: new.bigEndian) { Data($0) })
        }

        /// How long after `zero` it ends. The file knows best, unless a part of it is missing.
        func end(from zero: Int64) -> Int64 {
            let told = Int64(checked: stated * Double(tick)) ?? 0
            return zero == 0 && !isCut && told > last ?? 0 ? told : counted - zero
        }
    }

    // MARK: - Writing

    private static func bytes(_ id: UInt32) -> Data { withUnsafeBytes(of: id.bigEndian) { Data($0.drop { $0 == 0 }) } }

    private static func length(_ n: Int, width: Int? = nil) -> Data {
        let width = width ?? (1..<8).first { n < 1 << (7 * $0) - 1 } ?? 8
        return withUnsafeBytes(of: (UInt64(n) | 1 << UInt64(7 * width)).bigEndian) { Data($0.suffix(width)) }
    }

    private static func box(_ id: UInt32, _ contents: Data) -> Data { bytes(id) + length(contents.count) + contents }

    private static func number(_ id: UInt32, _ v: UInt64) -> Data {
        box(id, withUnsafeBytes(of: v.bigEndian) { Data($0.suffix(max(1, 8 - v.leadingZeroBitCount / 8))) })
    }

    /// Room for something that gets written later.
    private static func space(_ count: Int) -> Data { bytes(ID.void) + length(count - 9, width: 8) + Data(count: count - 9) }
}

private struct Box {
    var id: UInt32
    var start: Int
    var contents: Range<Int>
    /// The file ends before it does.
    var isCut = false
    var whole: Range<Int> { start..<contents.upperBound }
}

private extension JoinInput {
    /// The box at `at`, or nil if the file ends there or in the middle of it.
    func box(_ at: Int, _ end: Int) throws -> Box? {
        var i = at
        guard at < end else { return nil }
        let width = try byte(at).leadingZeroBitCount + 1
        i += width
        guard width <= 4, i <= end, let size = try length(&i, end) else {
            guard end == count, end - at < 12 else { throw DownloadError.damaged }
            return nil
        }
        let id = UInt32(try number(at, width)), holdsBoxes = id == WebMJoiner.ID.segment || id == WebMJoiner.ID.cluster
        if size <= UInt64(end - i) { return Box(id: id, start: at, contents: i..<i + Int(size)) }
        // One that was being broadcast doesn't know its length.
        if holdsBoxes { return Box(id: id, start: at, contents: i..<end, isCut: size != .max) }
        // The last picture can be cut short. If more is missing than that, something is wrong.
        guard size != .max, end == count, end - at < 64 << 20 else { throw DownloadError.damaged }
        return nil
    }

    func boxes(_ r: Range<Int>) throws -> [Box] {
        var list: [Box] = [], at = r.lowerBound
        while at < r.upperBound {
            guard list.count < 1000, let b = try box(at, r.upperBound) else { throw DownloadError.damaged }
            list.append(b)
            at = b.contents.upperBound
        }
        return list
    }

    /// Whether something in here is encrypted. The tracks tell how they are encoded, and that is one of the ways.
    /// - Parameter depth: so many can be inside each other. In a file that is made to cause trouble, there could be a million.
    func isLocked(_ b: Box, depth: Int = 3) throws -> Bool {
        try boxes(b.contents).contains { try $0.id == WebMJoiner.ID.encryption || depth > 0 && [WebMJoiner.ID.track, WebMJoiner.ID.encodings, WebMJoiner.ID.encoding].contains($0.id) && isLocked($0, depth: depth - 1) }
    }

    /// Numbers say how long they are by how many zeros they begin with. The largest possible one means "unknown".
    func length(_ i: inout Int, _ end: Int) throws -> UInt64? {
        guard i < end else { return nil }
        let width = try byte(i).leadingZeroBitCount + 1
        guard width <= 8, i + width <= end else { return nil }
        let all = (UInt64(1) << UInt64(7 * width)) - 1, v = try number(i, width) & all
        i += width
        return v == all ? .max : v
    }

    /// Whether a cluster really begins there. It does with its time, or something short about itself.
    func isCluster(_ at: Int) throws -> Bool {
        guard let b = try? box(at, count), b.id == WebMJoiner.ID.cluster, let first = try? box(b.contents.lowerBound, b.contents.upperBound) else { return false }
        return [WebMJoiner.ID.time, WebMJoiner.ID.checksum, 0xA7, 0xAB].contains(first.id)
    }

    func value(_ r: Range<Int>) throws -> UInt64 {
        guard r.count <= 8 else { throw DownloadError.damaged }
        return try number(r.lowerBound, r.count)
    }
}

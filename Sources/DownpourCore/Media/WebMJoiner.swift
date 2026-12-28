import Foundation

/// Joins a WebM file that only has a picture with one that only has sound. macOS can't, and sites like YouTube
/// have many of their best qualities only like this. Nothing is re-encoded.
///
/// WebM is made of nested boxes: a number that says what it is, its length, and its contents. Pictures and sound are
/// in "blocks", and those are in "clusters" of a few seconds each.
enum WebMJoiner {
    private enum ID {
        static let header: UInt32 = 0x1A45DFA3, segment: UInt32 = 0x18538067, seekHead: UInt32 = 0x114D9B74, seek: UInt32 = 0x4DBB, seekID: UInt32 = 0x53AB, seekPosition: UInt32 = 0x53AC
        static let info: UInt32 = 0x1549A966, scale: UInt32 = 0x2AD7B1, duration: UInt32 = 0x4489, muxer: UInt32 = 0x4D80, writer: UInt32 = 0x5741
        static let tracks: UInt32 = 0x1654AE6B, track: UInt32 = 0xAE, number: UInt32 = 0xD7, uid: UInt32 = 0x73C5, type: UInt32 = 0x83
        static let cluster: UInt32 = 0x1F43B675, time: UInt32 = 0xE7, simpleBlock: UInt32 = 0xA3, group: UInt32 = 0xA0, block: UInt32 = 0xA1, reference: UInt32 = 0xFB
        static let cues: UInt32 = 0x1C53BB6B, cue: UInt32 = 0xBB, cueTime: UInt32 = 0xB3, cuePlace: UInt32 = 0xB7, cueTrack: UInt32 = 0xF7, cueCluster: UInt32 = 0xF1, void: UInt32 = 0xEC
    }

    /// - Parameter inputs: the picture first.
    static func join(_ inputs: [URL], to output: URL) throws {
        let sources = try inputs.enumerated().map { try Source(Data(contentsOf: $1, options: .alwaysMapped), number: $0 + 1) }
        let scale: UInt64 = 1_000_000 // nanoseconds, so times are in milliseconds
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let file = try FileHandle(forWritingTo: output)
        defer { try? file.close() }
        var written: UInt64 = 0
        func write(_ d: Data) throws {
            do { try file.write(contentsOf: d) } catch { throw DownloadError.diskFull(needed: Int64(d.count)) }
            written += UInt64(d.count)
        }

        let needsMatroska = sources.contains { $0.docType != "webm" }
        try write(box(ID.header, number(0x4286, 1) + number(0x42F7, 1) + number(0x42F2, 4) + number(0x42F3, 8) + box(0x4282, Data((needsMatroska ? "matroska" : "webm").utf8)) + number(0x4287, 4) + number(0x4285, 2)))
        // The length of everything that follows is filled in at the end, and so is where to find the index.
        try write(bytes(ID.segment) + Data([0x01, 0, 0, 0, 0, 0, 0, 0]))
        let start = written, reserved = 128
        try write(space(reserved))
        let length = sources.map { $0.duration * Double($0.scale) / Double(scale) }.max() ?? 0
        let infoAt = written - start
        try write(box(ID.info, number(ID.scale, scale) + box(ID.duration, Data(withUnsafeBytes(of: length.bitPattern.bigEndian, Array.init))) + box(ID.muxer, Data("Downpour".utf8)) + box(ID.writer, Data("Downpour".utf8))))
        let tracksAt = written - start
        try write(box(ID.tracks, sources.reduce(Data()) { $0 + $1.entry }))

        var cues = Data(), cluster = Data(), clusterTime: Int64 = 0, isOpen = false
        func close() throws {
            guard isOpen else { return }
            try write(box(ID.cluster, number(ID.time, UInt64(clusterTime)) + cluster))
            cluster = Data()
            isOpen = false
        }
        var next = try sources.map { try $0.next() }
        while true {
            // Whatever comes first. The picture goes first at the same moment, so that a cluster can start with it.
            guard let i = next.indices.filter({ next[$0] != nil }).min(by: { (next[$0]!.time(scale), $0) < (next[$1]!.time(scale), $1) }) else { break }
            let b = next[i]!, time = max(0, b.time(scale)), isStart = i == 0 && b.isKey
            if !isOpen || isStart && time > clusterTime || time - clusterTime > 5000 || cluster.count > 24 << 20 {
                try close()
                try Task.checkCancellation()
                clusterTime = time
                isOpen = true
                if isStart || sources.count == 1 { cues += box(ID.cue, number(ID.cueTime, UInt64(time)) + box(ID.cuePlace, number(ID.cueTrack, UInt64(i + 1)) + number(ID.cueCluster, written - start))) }
            }
            cluster += b.rewritten(track: i + 1, time: Int16(clamping: time - clusterTime))
            next[i] = try sources[i].next()
        }
        try close()
        guard !cues.isEmpty else { throw DownloadError.unsupported("This video is made in a way that Downpour doesn’t understand.") }
        let cuesAt = written - start
        try write(box(ID.cues, cues))

        let end = written
        func entry(_ id: UInt32, _ place: UInt64) -> Data { box(ID.seek, box(ID.seekID, bytes(id)) + number(ID.seekPosition, place)) }
        let index = box(ID.seekHead, entry(ID.info, infoAt) + entry(ID.tracks, tracksAt) + entry(ID.cues, cuesAt))
        try file.seek(toOffset: start - 8)
        try file.write(contentsOf: Data([0x01]) + withUnsafeBytes(of: (end - start).bigEndian) { Data($0.suffix(7)) } + index + space(reserved - index.count))
    }

    // MARK: - Reading

    private struct Box { var id: UInt32; var contents: Range<Int> }

    /// One picture, or a moment of sound.
    private struct Block {
        var data: Data
        /// Where the block itself is in `data`, after the number of its track.
        var body: Range<Int>
        /// What comes with it in a group, such as how much silence to skip at the end.
        var extras: Data?
        var isKey: Bool
        var ticks: Int64
        var scale: UInt64

        func time(_ out: UInt64) -> Int64 { scale == out ? ticks : Int64((Double(ticks) * Double(scale) / Double(out)).rounded()) }

        func rewritten(track: Int, time: Int16) -> Data {
            // The number of the track, the time within the cluster, and the rest as it was.
            let new = Data([0x80 | UInt8(track)]) + withUnsafeBytes(of: time.bigEndian) { Data($0) } + data[(body.lowerBound + 2)..<body.upperBound]
            if let extras { return WebMJoiner.box(ID.group, WebMJoiner.box(ID.block, new) + extras) }
            return WebMJoiner.box(ID.simpleBlock, new)
        }
    }

    private final class Source {
        private let data: Data
        private let segment: Range<Int>
        private(set) var scale: UInt64 = 1_000_000
        private(set) var duration = 0.0
        private(set) var docType = "webm"
        /// Its description of the track, with a new number.
        private(set) var entry = Data()
        private var original: UInt64 = 1
        private var place: Int
        private var cluster: Range<Int>?
        private var clusterTime: Int64 = 0

        init(_ data: Data, number: Int) throws {
            self.data = data
            let whole = 0..<data.count
            guard let header = try WebMJoiner.box(data, 0, whole.upperBound), header.id == ID.header else { throw DownloadError.damaged }
            for b in try WebMJoiner.boxes(data, header.contents) where b.id == 0x4282 { docType = String(decoding: data[b.contents], as: UTF8.self).trimmingCharacters(in: .controlCharacters) }
            var at = header.contents.upperBound, found: Range<Int>?
            while found == nil, let b = try WebMJoiner.box(data, at, whole.upperBound) { if b.id == ID.segment { found = b.contents }; at = b.contents.upperBound }
            guard let found else { throw DownloadError.damaged }
            segment = found
            place = found.lowerBound
            // Everything up to the first cluster describes what is in there.
            while let b = try WebMJoiner.box(data, place, segment.upperBound), b.id != ID.cluster {
                if b.id == ID.info { for i in try WebMJoiner.boxes(data, b.contents) {
                    if i.id == ID.scale { scale = max(1, WebMJoiner.value(data, i.contents)) }
                    if i.id == ID.duration { duration = WebMJoiner.float(data, i.contents) }
                } }
                if b.id == ID.tracks, let t = try WebMJoiner.boxes(data, b.contents).first(where: { $0.id == ID.track }) {
                    var inner = WebMJoiner.number(ID.number, UInt64(number)) + WebMJoiner.number(ID.uid, UInt64(number))
                    for i in try WebMJoiner.boxes(data, t.contents) {
                        if i.id == ID.number { original = WebMJoiner.value(data, i.contents) } else if i.id != ID.uid { inner += WebMJoiner.box(i.id, data[i.contents]) }
                    }
                    entry = WebMJoiner.box(ID.track, inner)
                }
                place = b.contents.upperBound
            }
            guard !entry.isEmpty else { throw DownloadError.damaged }
        }

        func next() throws -> Block? {
            while true {
                if cluster == nil {
                    guard let b = try WebMJoiner.box(data, place, segment.upperBound) else { return nil }
                    if b.id == ID.cluster { cluster = b.contents; clusterTime = 0; place = b.contents.lowerBound } else { place = b.contents.upperBound; continue }
                }
                // A cluster of unknown length goes on until something begins that can't be in one.
                guard let b = try WebMJoiner.box(data, place, cluster!.upperBound), ![ID.cluster, ID.cues, ID.tracks, ID.info, ID.seekHead].contains(b.id) else { place = min(place, cluster!.upperBound); cluster = nil; continue }
                place = b.contents.upperBound
                switch b.id {
                case ID.time: clusterTime = Int64(clamping: WebMJoiner.value(data, b.contents))
                case ID.simpleBlock: if let block = try block(b.contents, extras: nil, isKey: nil) { return block }
                case ID.group:
                    var body: Range<Int>?, extras = Data(), isKey = true
                    for i in try WebMJoiner.boxes(data, b.contents) {
                        if i.id == ID.block { body = i.contents } else { extras += WebMJoiner.box(i.id, data[i.contents]); if i.id == ID.reference { isKey = false } }
                    }
                    if let body, let block = try block(body, extras: extras, isKey: isKey) { return block }
                default: break
                }
            }
        }

        private func block(_ r: Range<Int>, extras: Data?, isKey: Bool?) throws -> Block? {
            var at = r.lowerBound
            guard let (track, _) = WebMJoiner.length(data, &at, r.upperBound), at + 3 <= r.upperBound else { throw DownloadError.damaged }
            guard track == original else { return nil }
            let offset = Int16(bitPattern: UInt16(data[at]) << 8 | UInt16(data[at + 1])), flags = data[at + 2]
            return Block(data: data, body: at..<r.upperBound, extras: extras, isKey: isKey ?? (flags & 0x80 != 0), ticks: clusterTime + Int64(offset), scale: scale)
        }
    }

    /// The box at `at`, or nil at the end.
    private static func box(_ d: Data, _ at: Int, _ end: Int) throws -> Box? {
        guard at < end else { return nil }
        let first = d[at], width = first.leadingZeroBitCount + 1
        guard width <= 4, at + width < end else { if end - at < 12 { return nil }; throw DownloadError.damaged }
        let id = d[at..<(at + width)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        var i = at + width
        guard let (size, isUnknown) = length(d, &i, end) else { throw DownloadError.damaged }
        // The last one can be cut short, and one that was being broadcast doesn't know its length.
        return Box(id: id, contents: i..<(isUnknown || size > UInt64(end - i) ? end : i + Int(size)))
    }

    private static func boxes(_ d: Data, _ r: Range<Int>) throws -> [Box] {
        var list: [Box] = [], at = r.lowerBound
        while let b = try box(d, at, r.upperBound) { list.append(b); at = b.contents.upperBound }
        return list
    }

    /// Numbers say how long they are by how many zeros they begin with.
    private static func length(_ d: Data, _ i: inout Int, _ end: Int) -> (UInt64, isUnknown: Bool)? {
        guard i < end else { return nil }
        let width = d[i].leadingZeroBitCount + 1
        guard width <= 8, i + width <= end else { return nil }
        var v = UInt64(d[i]) & (0xFF >> UInt64(width))
        for k in 1..<max(1, width) where width > 1 { v = v << 8 | UInt64(d[i + k]) }
        i += width
        return (v, v == (UInt64(1) << UInt64(7 * width)) - 1)
    }

    private static func value(_ d: Data, _ r: Range<Int>) -> UInt64 { d[r].suffix(8).reduce(0) { $0 << 8 | UInt64($1) } }
    private static func float(_ d: Data, _ r: Range<Int>) -> Double {
        let v = value(d, r), f = r.count == 4 ? Double(Float(bitPattern: UInt32(truncatingIfNeeded: v))) : r.count == 8 ? Double(bitPattern: v) : 0
        return f.isFinite && f > 0 ? min(f, 1e12) : 0
    }

    // MARK: - Writing

    private static func bytes(_ id: UInt32) -> Data { withUnsafeBytes(of: id.bigEndian) { Data($0.drop { $0 == 0 }) } }

    private static func box(_ id: UInt32, _ contents: Data) -> Data {
        var width = 1
        while width < 8, UInt64(contents.count) >= (UInt64(1) << UInt64(7 * width)) - 1 { width += 1 }
        let size = UInt64(contents.count) | (UInt64(1) << UInt64(7 * width))
        return bytes(id) + withUnsafeBytes(of: size.bigEndian) { Data($0.suffix(width)) } + contents
    }

    private static func number(_ id: UInt32, _ v: UInt64) -> Data {
        let all = withUnsafeBytes(of: v.bigEndian) { Data($0) }
        return box(id, all.suffix(max(1, 8 - v.leadingZeroBitCount / 8)))
    }

    /// Room to write something later, exactly this many bytes long.
    private static func space(_ count: Int) -> Data { count < 2 ? Data(count: max(0, count)) : count < 100 ? bytes(ID.void) + Data([0x80 | UInt8(count - 2)]) + Data(count: count - 2) : bytes(ID.void) + Data([0x40, UInt8(count - 3)]) + Data(count: count - 3) }
}

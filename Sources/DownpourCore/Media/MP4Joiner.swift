import Foundation

/// Makes one ordinary MP4 file of a picture and a sound that have a file each, or of a video that came in many small
/// pieces. Nothing is re-encoded. macOS can do this too, but it leaves out everything after a missing piece, and it
/// starts sound and picture together even when one of them should come later.
///
/// MP4 is made of nested boxes: a length, four letters that say what it is, and the contents. The pictures and the
/// moments of sound ("samples") lie somewhere in the file, and tables say where. A file in pieces has a small table in
/// front of each of them.
enum MP4Joiner {
    /// Ticks in a second, for the times that sound and picture share.
    private static let second: Int64 = 90_000

    /// - Parameters:
    ///   - inputs: one file with everything, or one with the picture and one with the sound.
    ///   - soundOnly: leaves out the picture.
    /// - Returns: the new file, in the folder `work`.
    static func join(_ inputs: [URL], in work: URL, soundOnly: Bool = false) throws -> URL {
        let tracks = soundOnly ? Array(try inputs.lazy.compactMap { try Track($0, isPicture: false) }.prefix(1)) : try JoinInput.pick(inputs) { try Track($0, isPicture: $1) }
        guard !tracks.isEmpty else { throw DownloadError.unsupported("This video has no sound.") }
        // The pieces of a stream count from when that began, which can be days ago.
        let zero = tracks.map(\.begin).min()!

        // Half a second of the picture, then half a second of the sound, and so on.
        var chunks: [Chunk] = [], next = tracks.map { _ in 0 }
        while let t = tracks.indices.filter({ next[$0] < tracks[$0].samples.count }).min(by: { tracks[$0].due(next[$0]) < tracks[$1].due(next[$1]) }) {
            let track = tracks[t], samples = track.samples, start = next[t]
            var size = 0
            repeat { size += Int(samples[next[t]].size); next[t] += 1 }
            while next[t] < samples.count && samples[next[t]].time - samples[start].time < track.scale / 2 && samples[next[t]].kind == samples[start].kind
            chunks.append(Chunk(track: t, samples: start..<next[t], size: size))
        }

        // A table that names the same bytes again and again could fill the disk.
        let size = chunks.reduce(0) { $0 + $1.size }
        guard size <= PartFile.size(of: inputs) else { throw DownloadError.damaged }
        let isLarge = size > 4_000_000_000, isAV1 = tracks[0].kinds[0].dropFirst(4).starts(with: Data("av01".utf8))
        let type = box("ftyp", Data("isom".utf8), be(UInt32(512)), Data(("isomiso2mp41mp42" + (isAV1 ? "av01" : "")).utf8))
        let data = isLarge ? be(UInt32(1)) + Data("mdat".utf8) + be(UInt64(size + 16)) : be(UInt32(size + 8)) + Data("mdat".utf8)
        // The tables come first. How long they are doesn't depend on the places that they tell.
        let length = tables(tracks, chunks, zero: zero, at: 0, isLarge: isLarge).count
        let tables = tables(tracks, chunks, zero: zero, at: type.count + length + data.count, isLarge: isLarge)

        let result = work.appendingPathComponent("output.mp4"), out = try JoinOutput(result, size: type.count + tables.count + data.count + size)
        for d in [type, tables, data] { try out.write(d) }
        for c in chunks {
            try Task.checkCancellation()
            var stretch = 0..<0
            for s in tracks[c.track].samples[c.samples] {
                if s.at != stretch.upperBound { try out.copy(stretch, of: tracks[c.track].file); stretch = s.at..<s.at }
                stretch = stretch.lowerBound..<s.at + Int(s.size)
            }
            try out.copy(stretch, of: tracks[c.track].file)
        }
        try out.finish()
        return result
    }

    /// Whether it is an ordinary file already, with one table for everything.
    static func isComplete(_ url: URL) -> Bool {
        guard let file = try? JoinInput(url) else { return false }
        var at = 0, hasTable = false
        while let b = try? file.box(at, file.count) {
            if b.type == "moof" || b.isCut { return false }
            if b.type == "moov" { hasTable = true }
            at = b.contents.upperBound
        }
        return hasTable && at == file.count
    }

    /// HEVC video goes by two names. "hvc1" promises that all of the decoder's settings are at the front of the file, and
    /// macOS plays nothing else. In nearly every file that is called "hev1" they are there too, so that the other name is
    /// just as true. Nil if there is nothing to rename.
    private static func renamed(_ kind: Data) -> Data? {
        guard kind.dropFirst(4).starts(with: Data("hev1".utf8)), let start = kind.range(of: Data("hvcC".utf8))?.upperBound, start + 23 <= kind.count else { return nil }
        var at = start + 23, found = Set<UInt8>()
        for _ in 0..<kind[start + 22] {
            guard at + 3 <= kind.count else { return nil }
            let type = kind[at] & 63, count = Int(kind[at + 1]) << 8 | Int(kind[at + 2])
            at += 3
            for _ in 0..<count {
                guard at + 2 <= kind.count else { return nil }
                at += 2 + (Int(kind[at]) << 8 | Int(kind[at + 1]))
                if at <= kind.count { found.insert(type) }
            }
        }
        return found.isSuperset(of: [32, 33, 34]) ? kind.prefix(4) + Data("hvc1".utf8) + kind.dropFirst(8) : nil
    }

    /// The same for a file that otherwise stays as it is.
    static func makePlayable(_ url: URL) {
        guard let file = try? JoinInput(url) else { return }
        var at = 0
        while let b = try? file.box(at, file.count) {
            for trak in b.type == "moov" ? (try? file.boxes(b.contents)) ?? [] : [] where trak.type == "trak" {
                guard let mdia = try? file.find("mdia", in: trak), let minf = try? file.find("minf", in: mdia), let stbl = try? file.find("stbl", in: minf), let stsd = try? file.find("stsd", in: stbl) else { continue }
                for d in (try? file.boxes(stsd.contents.dropFirst(8))) ?? [] {
                    guard d.contents.count < 1 << 20, let kind = try? file.data(d.whole), renamed(kind) != nil, let output = try? FileHandle(forWritingTo: url) else { continue }
                    try? output.seek(toOffset: UInt64(d.start + 4))
                    try? output.write(contentsOf: Data("hvc1".utf8))
                    try? output.close()
                }
            }
            at = b.contents.upperBound
        }
    }

    /// Samples of one track that lie next to each other.
    private struct Chunk { var track: Int; var samples: Range<Int>; var size: Int }

    // MARK: - Reading

    /// One picture, or a moment of sound.
    private struct Sample {
        /// Where it is in the file, and when it is decoded.
        var at: Int, time: Int64
        var size: UInt32
        /// How much later it is shown. Some pictures are made from ones that come after them.
        var shift: Int32
        /// Which of the track's descriptions fits.
        var kind: UInt8
        var isKey: Bool
    }

    private final class Track {
        let file: JoinInput, isPicture: Bool
        private(set) var samples: [Sample] = []
        /// How it is encoded. Usually there is one description.
        private(set) var kinds: [Data] = []
        /// Ticks in a second, for the times of this track.
        private(set) var scale: Int64 = 0
        /// Copied as they are: the language, and the size and rotation of the picture.
        private(set) var language = Data(), look = Data()
        /// Which stretches of it are played, as the file has it. Nothing is played when `from` is negative.
        private var edits: [(length: Int64, from: Int64)] = [], isInPieces = false
        /// When the next sample begins, and how much later that is than the file says.
        private var clock: Int64 = 0, moved: Int64 = 0, seen = 0, isCut = false, isInterrupted = false
        /// Where a piece is missing.
        private var holes: [Range<Int64>] = []
        // What the last header says: which track is ours, its ticks and descriptions, and for each track, what goes for samples
        // that say nothing.
        private var id: UInt64 = 0, ticks: Int64 = 1, known: [UInt8] = [], usual: [UInt64: [UInt64]] = [:]

        /// More than half a day of video. The tables are in memory, so there has to be a limit.
        static let most = 3_000_000

        /// Nil if there is none of the kind in this file.
        init?(_ url: URL, isPicture: Bool) throws {
            file = try JoinInput(url)
            self.isPicture = isPicture
            var at = 0
            while let b = try file.box(at, file.count) {
                try Task.checkCancellation()
                // The end of the file can be missing.
                if b.type == "moov", !b.isCut { try readHeader(b) }
                if b.type == "moof", !b.isCut { try readPiece(b) }
                at = b.contents.upperBound
            }
            if kinds.isEmpty { return nil }
            guard !samples.isEmpty else { throw DownloadError.damaged }
            arrange()
        }

        /// There can be another one later on, when a video that comes in pieces was interrupted by an advert.
        private func readHeader(_ moov: Box) throws {
            let parts = try file.boxes(moov.contents)
            usual = [:]
            for t in try parts.first(where: { $0.type == "mvex" }).map({ try file.boxes($0.contents) }) ?? [] where t.type == "trex" {
                usual[try file.number(t, 4)] = try [8, 12, 16, 20].map { try file.number(t, $0) }
            }
            for trak in parts where trak.type == "trak" {
                guard let mdia = try file.find("mdia", in: trak), let hdlr = try file.find("hdlr", in: mdia), try file.number(hdlr, 8) == (isPicture ? 0x7669_6465 : 0x736F_756E), // "vide", "soun"
                      let tkhd = try file.find("tkhd", in: trak), let mdhd = try file.find("mdhd", in: mdia), let minf = try file.find("minf", in: mdia), let stbl = try file.find("stbl", in: minf), let stsd = try file.find("stsd", in: stbl) else { continue }
                id = try file.number(tkhd, file.isLong(tkhd) ? 20 : 12)
                ticks = try file.ticks(mdhd)
                known = []
                for d in try file.boxes(stsd.contents.dropFirst(8)) {
                    guard d.type != "encv", d.type != "enca" else { throw DownloadError.protected }
                    guard d.contents.count < 1 << 20, kinds.count < 200 else { throw DownloadError.damaged }
                    let said = try file.data(d.whole), kind = MP4Joiner.renamed(said) ?? said, n = kinds.firstIndex(of: kind) ?? kinds.count
                    if n == kinds.count { kinds.append(kind) }
                    known.append(UInt8(n))
                }
                guard scale == 0 else { isInterrupted = true; return }

                scale = ticks
                language = try file.data(mdhd, file.isLong(mdhd) ? 32 : 20, 2)
                look = try file.data(tkhd, tkhd.contents.count - 44, 44)
                // Some files don't say here how large the picture is, but they always do in its description.
                if isPicture, look.suffix(8) == Data(count: 8), let kind = kinds.first, kind.count > 36 { look = look.prefix(36) + kind[32..<34] + Data(count: 2) + kind[34..<36] + Data(count: 2) }
                if let edts = try file.find("edts", in: trak), let elst = try file.find("elst", in: edts), let mvhd = parts.first(where: { $0.type == "mvhd" }) {
                    let isLong = try file.isLong(elst), w = isLong ? 8 : 4, unit = try file.ticks(mvhd), count = Int(try file.number(elst, 4))
                    guard count <= 1000 else { throw DownloadError.damaged }
                    for at in (0..<count).map({ 8 + $0 * (2 * w + 4) }) {
                        let from = try file.number(elst, at + w, w)
                        edits.append((convert(Int64(clamping: try file.number(elst, at, w)), from: unit, to: second), isLong ? Int64(bitPattern: from) : Int64(Int32(bitPattern: UInt32(from)))))
                    }
                } else if !isPicture, let udta = parts.first(where: { $0.type == "udta" }), udta.contents.count < 1 << 20 {
                    // Apple's own encoder tells in a remark how much silence there is in front of the sound.
                    let remarks = try file.data(udta.contents), at = remarks.range(of: Data("iTunSMPB".utf8))?.upperBound ?? remarks.count
                    let words = String(decoding: remarks.dropFirst(at + 16).prefix(40), as: UTF8.self).split(separator: " ")
                    if words.count > 1, let silence = Int64(words[1], radix: 16), silence < 10_000 { edits = [(0, silence)] }
                }
                try readTables(stbl)
                return
            }
        }

        /// The samples of a file that isn't in pieces.
        private func readTables(_ stbl: Box) throws {
            guard let stsz = try file.find("stsz", in: stbl), let count = try Int(exactly: file.number(stsz, 8)), count > 0 else { return }
            func table(_ type: String, columns: Int = 1, width: Int = 4) throws -> [UInt64]? { try file.find(type, in: stbl).map { try file.table($0, 4, columns: columns, width: width) } }
            let same = try file.number(stsz, 4), sizes = same > 0 ? [] : try file.table(stsz, 8), lengths = try table("stts", columns: 2) ?? [], shifts = try table("ctts", columns: 2) ?? [], keys = try table("stss")
            let runs = try table("stsc", columns: 3) ?? []
            // These tables tell things once for several samples: which row it is, and how many of its samples are done.
            var n = 0, run = 0, length = (row: 0, done: 0), shift = (row: 0, done: 0), key = 0
            func value(_ table: [UInt64], _ place: inout (row: Int, done: Int)) -> UInt64 {
                while place.row + 1 < table.count, place.done >= table[place.row] { place = (place.row + 2, 0) }
                place.done += 1
                return place.row + 1 < table.count ? table[place.row + 1] : 0
            }
            for (chunk, position) in (try table("stco") ?? table("co64", width: 8) ?? []).enumerated() {
                while run + 3 < runs.count, runs[run + 3] <= UInt64(chunk + 1) { run += 3 }
                guard run + 2 < runs.count else { throw DownloadError.damaged }
                var at = Int(clamping: position)
                for _ in 0..<runs[run + 1] {
                    guard n < count else { return }
                    n += 1
                    if let keys { while key < keys.count, keys[key] < n { key += 1 } }
                    let size = same > 0 ? same : sizes[n - 1]
                    try add(at, size, for: Int64(value(lengths, &length)), shift: value(shifts, &shift), kind: runs[run + 2], isKey: keys.map { key < $0.count && $0[key] == n } ?? true)
                    at = at.addingReportingOverflow(Int(size)).partialValue
                }
            }
        }

        /// The tables in front of a piece, one for each track, and the samples in it.
        private func readPiece(_ moof: Box) throws {
            isInPieces = true
            // Where the data of the last table ends. If the next one doesn't say where its own is, it begins there.
            var end = moof.start
            for traf in try file.boxes(moof.contents) where traf.type == "traf" {
                let parts = try file.boxes(traf.contents)
                guard let tfhd = parts.first(where: { $0.type == "tfhd" }) else { continue }
                let owner = try file.number(tfhd, 4), isOurs = owner == id && scale > 0, usual = usual[owner] ?? [1, 0, 0, 0], given = try file.number(tfhd, 0)
                /// Tables only have the numbers that are announced at the front.
                func reader(_ b: Box, _ given: UInt64, _ at: Int) -> (UInt64, Int) throws -> UInt64? {
                    var at = at
                    return { [file] flag, width in
                        guard given & flag != 0 else { return nil }
                        defer { at += width }
                        return try file.number(b, at, width)
                    }
                }
                let take = reader(tfhd, given, 8)
                let base = try take(0x01, 8).map { Int(clamping: $0) } ?? (given & 0x2_0000 != 0 ? moof.start : end), kind = try take(0x02, 4) ?? usual[0], length = try take(0x08, 4) ?? usual[1], size = try take(0x10, 4) ?? usual[2], flags = try take(0x20, 4) ?? usual[3]
                if isOurs, let tfdt = parts.first(where: { $0.type == "tfdt" }) { begin(convert(Int64(clamping: try file.number(tfdt, 4, file.isLong(tfdt) ? 8 : 4)), from: ticks, to: scale)) }
                var at = base
                for trun in parts where trun.type == "trun" {
                    let given = try file.number(trun, 0), take = reader(trun, given, 8), count = try file.number(trun, 4)
                    if let offset = try take(0x01, 4) { at = base.addingReportingOverflow(Int(Int32(bitPattern: UInt32(offset)))).partialValue }
                    var first = try take(0x04, 4)
                    if !isOurs, given & 0x200 == 0 { at = at.addingReportingOverflow(Int(count) * Int(size)).partialValue; continue }
                    for _ in 0..<count {
                        let length = try take(0x100, 4) ?? length, size = try take(0x200, 4) ?? size, flags = try take(0x400, 4) ?? first ?? flags, shift = try take(0x800, 4) ?? 0
                        // It can't be the first to be decoded, or it depends on others.
                        let isKey = flags & (isPicture ? 0x101_0000 : 0x1_0000) == 0
                        if isOurs { try add(at, size, for: Int64(length), shift: shift, kind: kind, isKey: isKey) }
                        first = nil
                        at = at.addingReportingOverflow(Int(size)).partialValue
                    }
                }
                end = at
            }
        }

        /// Every piece says when it begins. If one is missing, the last picture stays until the next one. After an advert,
        /// the count can start anew.
        private func begin(_ time: Int64) {
            let step = time + moved - clock
            if samples.isEmpty { clock = time } else if isInterrupted || step < -scale || step > min(60 * scale, 1 << 31) { moved = clock - time } else if !isCut {
                if step > scale / 10 { holes.append(clock..<clock + step) }
                clock += step
            }
            isInterrupted = false
        }

        private func add(_ at: Int, _ size: UInt64, for length: Int64, shift: UInt64, kind: UInt64, isKey: Bool) throws {
            guard seen < file.count, clock < 1 << 60, kind >= 1, kind <= known.count else { throw DownloadError.damaged }
            guard seen < Self.most else { throw DownloadError.unsupported("This video is too long to be joined.") }
            seen += 1
            // The end of the file can be missing.
            if at < 0 || at > file.count || size > UInt64(file.count - at) { isCut = true }
            guard !isCut else { return }
            let late = Int64(Int32(truncatingIfNeeded: shift))
            samples.append(Sample(at: at, time: max(clock, samples.last.map { $0.time + 1 } ?? clock), size: UInt32(size), shift: Int32(clamping: late.signum() * convert(abs(late), from: ticks, to: scale)), kind: known[Int(kind) - 1], isKey: isKey))
            clock += min(convert(length, from: ticks, to: scale), 1 << 30)
        }

        // MARK: What to make of it

        /// When the track begins in the video, and what is played from then on, in the ticks that sound and picture share.
        private(set) var begin: Int64 = 0, stretches: [(length: Int64, from: Int64)] = []

        private func arrange() {
            // Pictures aren't always shown in the order in which they are decoded.
            let start = samples[0].time, shown = samples.map { $0.time + Int64($0.shift) }, first = shown.min()! - start, end = samples.indices.map { shown[$0] + length($0) }.max()! - start
            for e in edits {
                if e.from < 0 { if stretches.isEmpty { begin += e.length } else { stretches.append((e.length, -1)) }; continue }
                // It can begin before there is anything to show. A file in pieces doesn't know yet how long it will be.
                let early = shared(max(0, start + first - e.from)), from = max(first, e.from - start), rest = shared(end - from)
                if stretches.isEmpty { begin += early }
                if rest > 0 { stretches.append((isInPieces || e.length <= early ? rest : min(rest, e.length - early), from)) }
                if isInPieces { break }
            }
            if !stretches.contains(where: { $0.from >= 0 }) { (begin, stretches) = (shared(start + first), [(shared(end - first), first)]) }
            // QuickTime plays sound without a break, unless it is told to be silent for a while.
            for hole in isPicture ? [] : holes.prefix(10_000) {
                let last = stretches[stretches.count - 1], from = shared(hole.lowerBound - start), to = shared(hole.upperBound - start), before = from - shared(last.from)
                guard before > 0, last.length > before + to - from else { continue }
                stretches[stretches.count - 1].length = before
                stretches += [(to - from, -1), (last.length - before - (to - from), hole.upperBound - start)]
            }
        }

        /// How long the sample is there. The last one stays until the end.
        func length(_ i: Int) -> Int64 { (i + 1 < samples.count ? samples[i + 1].time : max(clock, samples[i].time)) - samples[i].time }
        var length: Int64 { samples.last!.time + length(samples.count - 1) - samples[0].time }
        /// When it is needed.
        func due(_ i: Int) -> Int64 { begin + shared(samples[i].time - samples[0].time) - shared(stretches[0].from) }
        private func shared(_ t: Int64) -> Int64 { convert(max(0, t), from: scale, to: second) }
    }

    /// Between two ways of counting time. Nothing real is as long as the limit, which keeps the numbers from overflowing.
    private static func convert(_ t: Int64, from a: Int64, to b: Int64) -> Int64 {
        a == b ? min(t, 1 << 60) : min(t / a, (1 << 60) / b) * b + (t % a * b + a / 2) / a
    }

    // MARK: - Writing

    /// The front of the file: what is in it, and where.
    /// - Parameter at: where the first chunk will be.
    private static func tables(_ tracks: [Track], _ chunks: [Chunk], zero: Int64, at: Int, isLarge: Bool) -> Data {
        var at = at, places = tracks.map { _ in [(at: Int, chunk: Chunk)]() }, all: Int64 = 0
        for c in chunks { places[c.track].append((at, c)); at += c.size }
        /// Times take twice the room when they don't fit.
        func head(_ isLong: Bool, _ flags: UInt32 = 0) -> Data { be(flags | (isLong ? 1 << 24 : 0)) }
        func time(_ v: Int64, _ isLong: Bool) -> Data { isLong ? be(v) : be(UInt32(truncatingIfNeeded: v)) }
        /// Neighbours with the same value become one row.
        func rows(_ values: [UInt32]) -> Data {
            var d = Data(), n: UInt32 = 0, count: UInt32 = 0
            for i in values.indices {
                n += 1
                if i + 1 == values.count || values[i + 1] != values[i] { d += be(n) + be(values[i]); count += 1; n = 0 }
            }
            return be(count) + d
        }
        let traks = tracks.enumerated().map { t, track -> Data in
            let samples = track.samples, count = be(UInt32(samples.count))
            var stbl = box("stsd", be(UInt32(0)), be(UInt32(track.kinds.count)), track.kinds.reduce(Data(), +)) + box("stts", be(UInt32(0)), rows(samples.indices.map { UInt32(clamping: track.length($0)) }))
            if samples.contains(where: { $0.shift != 0 }) { stbl += box("ctts", head(samples.contains { $0.shift < 0 }), rows(samples.map { UInt32(bitPattern: $0.shift) })) }
            if samples.contains(where: { !$0.isKey }) {
                let keys = samples.indices.filter { samples[$0].isKey }
                stbl += box("stss", be(UInt32(0)), be(UInt32(keys.count)), keys.reduce(into: Data()) { $0 += be(UInt32($1 + 1)) })
            }
            var runs = Data(), last: (count: Int, kind: UInt8)?, n: UInt32 = 0
            for (i, c) in places[t].map(\.chunk).enumerated() {
                let now = (c.samples.count, samples[c.samples.lowerBound].kind)
                if last == nil || last! != now { runs += be(UInt32(i + 1)) + be(UInt32(now.0)) + be(UInt32(now.1) + 1); n += 1 }
                last = now
            }
            stbl += box("stsc", be(UInt32(0)), be(n), runs) + box("stsz", be(UInt64(0)), count, samples.reduce(into: Data(capacity: samples.count * 4)) { $0 += be($1.size) })
            stbl += box(isLarge ? "co64" : "stco", be(UInt32(0)), be(UInt32(places[t].count)), places[t].reduce(into: Data()) { $0 += isLarge ? be(UInt64($1.at)) : be(UInt32($1.at)) })
            // To begin somewhere, sound needs a little of what comes before. Without being told, QuickTime assumes that
            // there is a moment of silence at the front, and plays the sound too early.
            let type = track.kinds[0][4..<8], before = type == Data("mp4a".utf8) ? 1 : type == Data("Opus".utf8) ? (track.scale * 80 / 1000 + track.length(0) - 1) / max(1, track.length(0)) : 0
            if !track.isPicture, before > 0 { stbl += box("sgpd", head(true), Data("roll".utf8), be(UInt32(2)), be(UInt32(1)), be(Int16(clamping: -before))) + box("sbgp", be(UInt32(0)), Data("roll".utf8), be(UInt32(1)), count, be(UInt32(1))) }

            var edits = track.stretches
            if track.begin > zero { edits.insert((track.begin - zero, -1), at: 0) }
            // The beginning of a stretch is counted in the track's own ticks, and with a sign.
            let whole = edits.reduce(0) { $0 + $1.length }, isLong = whole > UInt32.max, isLongInside = track.length > UInt32.max, isLongEdit = isLong || edits.contains { $0.from > Int32.max }
            all = max(all, whole)
            return box("trak", box("tkhd", head(isLong, 7), time(0, isLong), time(0, isLong), be(UInt32(t + 1)), be(UInt32(0)), time(whole, isLong), Data(count: 12), be(UInt16(track.isPicture ? 0 : 0x100)), be(UInt16(0)), track.look),
                       box("edts", box("elst", head(isLongEdit), be(UInt32(edits.count)), edits.reduce(into: Data()) { $0 += time($1.length, isLongEdit) + time($1.from, isLongEdit) + be(UInt32(0x10000)) })),
                       box("mdia", box("mdhd", head(isLongInside), time(0, isLongInside), time(0, isLongInside), be(UInt32(track.scale)), time(track.length, isLongInside), track.language, be(UInt16(0))),
                           box("hdlr", be(UInt64(0)), Data((track.isPicture ? "vide" : "soun").utf8), Data(count: 13)),
                           box("minf", track.isPicture ? box("vmhd", be(UInt32(1)), Data(count: 8)) : box("smhd", Data(count: 8)), box("dinf", box("dref", be(UInt32(0)), be(UInt32(1)), box("url ", be(UInt32(1))))), box("stbl", stbl))))
        }
        let isLong = all > UInt32.max, square = [1, 0, 0, 0, 1, 0, 0, 0].reduce(into: Data()) { $0 += be(UInt32($1 << 16)) } + be(UInt32(1 << 30))
        return box("moov", box("mvhd", head(isLong), time(0, isLong), time(0, isLong), be(UInt32(second)), time(all, isLong), be(UInt32(0x10000)), be(UInt16(0x100)), Data(count: 10), square, Data(count: 24), be(UInt32(tracks.count + 1))), traks.reduce(Data(), +))
    }

    private static func be<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }

    private static func box(_ type: String, _ contents: Data...) -> Data { be(UInt32(8 + contents.reduce(0) { $0 + $1.count })) + Data(type.utf8) + contents.reduce(Data(), +) }
}

private struct Box {
    var type: String
    var start: Int
    var contents: Range<Int>
    /// The file ends before it does.
    var isCut = false
    var whole: Range<Int> { start..<contents.upperBound }
}

private extension JoinInput {
    /// The box at `at`, or nil if there is no room for another.
    func box(_ at: Int, _ end: Int) throws -> Box? {
        guard end - at >= 8 else { return nil }
        var size = try number(at, 4), start = at + 8
        if size == 0 { size = UInt64(end - at) } // up to the end
        if size == 1, end - at >= 16 { size = try number(at + 8, 8); start += 8 }
        guard size >= UInt64(start - at), size <= UInt64(end - at) || end == count else { throw DownloadError.damaged }
        return Box(type: String(decoding: try data(at + 4..<at + 8), as: UTF8.self), start: at, contents: start..<at + Int(min(size, UInt64(end - at))), isCut: size > UInt64(end - at))
    }

    func boxes(_ r: Range<Int>) throws -> [Box] {
        var list: [Box] = [], at = r.lowerBound
        while let b = try box(at, r.upperBound) {
            // Only the last one in a file can leave open how long it is.
            guard list.count < 10_000, try number(at, 4) > 0 else { throw DownloadError.damaged }
            list.append(b)
            at = b.contents.upperBound
        }
        return list
    }

    func find(_ type: String, in b: Box) throws -> Box? { try boxes(b.contents).first { $0.type == type } }

    /// A number `at` bytes into the box.
    func number(_ b: Box, _ at: Int, _ size: Int = 4) throws -> UInt64 {
        guard at + size <= b.contents.count else { throw DownloadError.damaged }
        return try number(b.contents.lowerBound + at, size)
    }

    func data(_ b: Box, _ at: Int, _ size: Int) throws -> Data {
        guard at >= 0, at + size <= b.contents.count else { throw DownloadError.damaged }
        return try data(b.contents.lowerBound + at..<b.contents.lowerBound + at + size)
    }

    /// Whether its times take eight bytes instead of four.
    func isLong(_ b: Box) throws -> Bool { try number(b, 0, 1) == 1 }

    /// How many ticks a second has, in the header of a movie or a track.
    func ticks(_ b: Box) throws -> Int64 {
        let n = try number(b, isLong(b) ? 20 : 12)
        guard n > 0, n < 1 << 31 else { throw DownloadError.damaged }
        return Int64(n)
    }

    /// All rows of a table one after the other. How many there are is told at `at`.
    func table(_ b: Box, _ at: Int, columns: Int = 1, width: Int = 4) throws -> [UInt64] {
        let n = Int(try number(b, at)) * columns, start = b.contents.lowerBound + at + 4
        guard start + n * width <= b.contents.upperBound else { throw DownloadError.damaged }
        guard n <= 10_000_000 else { throw DownloadError.unsupported("This video is too long to be joined.") }
        return try (0..<n).map { try number(start + $0 * width, width) }
    }
}

import Foundation

/// Makes one ordinary MP4 file of a picture and a sound that have a file each, or of a video that came in many small
/// pieces, whether those are MP4 themselves or a transport stream. Nothing is re-encoded. macOS can do this too, but it
/// leaves out everything after a missing piece, and it starts sound and picture together even when one of them should
/// come later.
///
/// MP4 is made of nested boxes: a length, four letters that say what it is, and the contents. The pictures and the
/// moments of sound ("samples") lie somewhere in the file, and tables say where. A file in pieces has a small table in
/// front of each of them.
enum MP4Joiner {
    /// Ticks in a second, for the times that sound and picture share.
    static let second: Int64 = 90_000

    /// - Parameters:
    ///   - inputs: one file with everything, or one with the picture and one with the sound.
    ///   - soundOnly: leaves out the picture.
    ///   - turns: the places in these files where the playlist says that something else begins, such as an advert.
    ///   - say: gets a sentence for the user if something is missing.
    /// - Returns: the new file, in the folder `work`.
    static func join(_ inputs: [URL], in work: URL, soundOnly: Bool = false, turns: [URL: [Int]] = [:], say: (String) -> Void = { _ in }) throws -> URL {
        func isStream(_ url: URL) -> Bool { Muxer.container(of: url) != "mp4" }
        func open(_ turns: [URL: [Int]]) throws -> [Track] {
            func track(_ url: URL, _ isPicture: Bool) throws -> Track? {
                try isStream(url) ? StreamTrack.open(url, only: isPicture, turns: turns[url] ?? []).first : FileTrack(url, isPicture: isPicture, turns: turns[url] ?? [])
            }
            if soundOnly { return Array(try inputs.lazy.compactMap { try track($0, false) }.prefix(1)) }
            return inputs.count == 1 && isStream(inputs[0]) ? try StreamTrack.open(inputs[0], turns: turns[inputs[0]] ?? []) : try JoinInput.pick(inputs, track)
        }
        var tracks = try open(turns)
        // A picture and a sound with a file each have to find the same parts, or they couldn't stay together. If they don't, only their clocks count.
        if !turns.isEmpty, Set(tracks.map(\.parts.count)).count > 1 { tracks = try open([:]) }
        guard !tracks.isEmpty else { throw DownloadError.unsupported("This video has no sound.") }
        lineUp(tracks)
        // The pieces of a stream count from when that began, which can be days ago. A video begins with its first picture, not with
        // a black one, even if the sound is a blink ahead. That is where encoders get going.
        let first = tracks.map(\.begin).min()!, zero = tracks[0].begin - first < second / 8 ? tracks[0].begin : first, chunks = plan(tracks)

        // A table that names the same bytes again and again could fill the disk. The silence that fills gaps doesn't come from there.
        let size = chunks.reduce(0) { $0 + $1.size }, taken = tracks.reduce(0) { $0 + $1.samples.reduce(0) { $0 + ($1.at < 0 ? 0 : Int($1.size)) } }
        guard taken <= PartFile.size(of: inputs) else { throw DownloadError.damaged }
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
            try tracks[c.track].copy(c.samples, to: out)
        }
        try out.finish()
        if tracks.contains(where: \.isDamaged) { say(JoinInput.damage) }
        return result
    }

    /// Half a second of the picture, then half a second of the sound, and so on. What comes out of one stream stays in its order.
    private static func plan(_ tracks: [Track]) -> [Chunk] {
        var chunks: [Chunk] = [], next = tracks.map { _ in 0 }
        func left(but not: Int? = nil) -> [Int] { tracks.indices.filter { $0 != not && next[$0] < tracks[$0].samples.count } }
        while let t = left().min(by: { tracks[$0].order(next[$0]) < tracks[$1].order(next[$1]) }) {
            let track = tracks[t], samples = track.samples, start = next[t], end = track.isInOrder ? left(but: t).map { tracks[$0].order(next[$0]) }.min() : nil
            var size = 0
            repeat { size += Int(samples[next[t]].size); next[t] += 1 }
            while next[t] < samples.count && samples[next[t]].time - samples[start].time < track.scale / 2 && samples[next[t]].kind == samples[start].kind && end.map({ track.order(next[t]) < $0 }) ?? true
            chunks.append(Chunk(track: t, samples: start..<next[t], size: size))
        }
        return chunks
    }

    /// After an advert, the clock can be another one. This puts the parts with a clock of their own one after the other.
    /// Picture and sound move by the same amount, so that they stay together.
    private static func lineUp(_ tracks: [Track]) {
        // The clock of a stream has nothing to do with that of an ordinary file.
        let isMixed = Set(tracks.map(\.isInPieces)).count > 1, isOneClock = !isMixed && tracks.allSatisfy(\.hasClock) && Set(tracks.map(\.parts.count)).count == 1
        for group in isOneClock ? [tracks] : tracks.map({ [$0] }) {
            var end: Int64 = 0
            for n in group[0].parts.indices {
                let spans = group.compactMap { $0.span(n) }
                guard let start = spans.map(\.lowerBound).min(), let stop = spans.map(\.upperBound).max() else { continue }
                let move = n == 0 ? 0 : end - start
                group.forEach { $0.move(n, by: move) }
                end = min(stop + move, 1 << 60)
            }
        }
        tracks.forEach { $0.arrange() }
        // Then both begin at the beginning. And some sound doesn't say when it begins. It does that with the picture.
        for t in tracks where isMixed ? t.isInPieces : !t.hasClock { t.begin = isMixed ? 0 : tracks[0].begin }
    }

    /// Whether it is an ordinary file already, with one table for everything. One that is encrypted has to be looked at.
    static func isComplete(_ url: URL) -> Bool {
        guard let file = try? JoinInput(url) else { return false }
        var at = 0, hasTable = false
        while let b = try? file.box(at, file.count) {
            if b.type == "moof" || b.isCut { return false }
            if b.type == "moov" { hasTable = true; if file.descriptions(in: b).contains(where: \.isLocked) { return false } }
            at = b.contents.upperBound
        }
        return hasTable && at == file.count
    }

    /// HEVC video goes by two names, and H.264 does as well. "hvc1" and "avc1" promise that all of the decoder's settings are at the front of
    /// the file, and macOS plays nothing else. In nearly every file that is called "hev1" or "avc3" they are there too, so that the other
    /// name is just as true. Nil if there is nothing to rename.
    private static func renamed(_ kind: Data) -> Data? {
        guard let (format, start) = loose(kind), case let isHEVC = format == .hevc, start + 23 <= kind.count || !isHEVC else { return nil }
        // HEVC says how many lists there are, and what is in each. H.264 always has these two.
        var at = start + (isHEVC ? 23 : 5), found = Set<UInt8>()
        for n in 0..<(isHEVC ? Int(kind[start + 22]) : 2) {
            guard at + (isHEVC ? 3 : 1) <= kind.count else { return nil }
            var type: UInt8 = n == 0 ? 7 : 8, count = Int(n == 0 ? kind[at] & 31 : kind[at])
            if isHEVC { (type, count) = (kind[at] & 63, Int(kind[at + 1]) << 8 | Int(kind[at + 2])) }
            at += isHEVC ? 3 : 1
            for _ in 0..<count {
                guard at + 2 <= kind.count else { return nil }
                at += 2 + (Int(kind[at]) << 8 | Int(kind[at + 1]))
                if at <= kind.count { found.insert(type) }
            }
        }
        return found.isSuperset(of: format.settings) ? kind.prefix(4) + Data((isHEVC ? "hvc1" : "avc1").utf8) + kind.dropFirst(8) : nil
    }

    /// Whether it goes by the name that macOS doesn't play, and where the decoder's settings are in it.
    private static func loose(_ kind: Data) -> (StreamReader.Format, Int)? {
        let names: [String: (StreamReader.Format, String)] = ["hev1": (.hevc, "hvcC"), "avc3": (.h264, "avcC")]
        guard let (format, box) = names[String(decoding: kind.dropFirst(4).prefix(4), as: UTF8.self)] else { return nil }
        return kind.range(of: Data(box.utf8)).map { (format, $0.upperBound) }
    }

    /// Some have the decoder's settings only in their pictures. Then every one that stands alone brings them along, and one is enough to write
    /// the description that macOS wants to see. Nil if there is nothing to do, or nothing to be found.
    private static func settled(_ kind: Data, by picture: () throws -> Data) rethrows -> Data? {
        // Each part of a picture has its length in front, in four bytes.
        guard let (format, start) = loose(kind), case let at = start + (format == .hevc ? 21 : 4), at < kind.count, kind[at] & 3 == 3 else { return nil }
        let d = try picture()
        var sets: [[UInt8]] = [], i = 0
        while i + 4 < d.count {
            let n = d[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }, type = format == .hevc ? d[i + 4] >> 1 & 63 : d[i + 4] & 31
            guard n > 0, n <= d.count - i - 4 else { return nil }
            if format.settings.contains(type), sets.count < 100, case let set = [UInt8](d[i + 4..<i + 4 + n]), !sets.contains(set) { sets.append(set) }
            i += 4 + n
        }
        return StreamReader.entry(format, sets)
    }

    /// A silent moment of AAC for as many loudspeakers. It says what there is for each of them, and that there is nothing in it.
    static func silence(for layout: Int) -> Data? {
        // One loudspeaker, a pair, or the deep one.
        guard let parts = [1: [0], 2: [1], 3: [0, 1], 4: [0, 1, 0], 5: [0, 1, 1], 6: [0, 1, 1, 3], 7: [0, 1, 1, 1, 3]][layout] else { return nil }
        var bits: [Bool] = [], used = [0, 0, 0, 0]
        func add(_ v: Int, _ n: Int) { for i in (0..<n).reversed() { bits.append(v >> i & 1 == 1) } }
        for p in parts {
            add(p, 3)
            add(used[p], 4)
            used[p] += 1
            // Its loudness, a long window without any bands, and no extras.
            add(0, p == 1 ? 45 : 22)
        }
        add(7, 3)
        return Data(stride(from: 0, to: bits.count, by: 8).map { i in (0..<8).reduce(UInt8(0)) { $0 << 1 | (i + $1 < bits.count && bits[i + $1] ? 1 : 0) } })
    }

    /// The same for sound that an MP4 describes like this. Nil if it is something else.
    private static func silence(like kind: Data) -> Data? {
        // Behind a 4, there is what kind of sound it is, and behind a 5, what its decoder has to know.
        guard kind.dropFirst(4).starts(with: Data("mp4a".utf8)), let start = kind.range(of: Data("esds".utf8))?.upperBound else { return nil }
        let about = [UInt8](kind[start...])
        for i in about.indices.dropLast(16) where about[i] == 4 {
            var at = i + 1
            while at < about.count, about[at] & 0x80 != 0 { at += 1 }
            guard at + 16 < about.count, about[at + 1] == 0x40, about[at + 14] == 5 else { continue }
            at += 15
            while at < about.count, about[at] & 0x80 != 0 { at += 1 }
            guard at + 2 < about.count, about[at + 1] >> 3 != 31, (about[at + 1] & 7) << 1 | about[at + 2] >> 7 != 15 else { return nil }
            return silence(for: Int(about[at + 2] >> 3 & 15))
        }
        return nil
    }

    /// The same for a file that otherwise stays as it is.
    static func makePlayable(_ url: URL) {
        guard let file = try? JoinInput(url) else { return }
        var at = 0
        while let b = try? file.box(at, file.count) {
            for d in b.type == "moov" ? file.descriptions(in: b) : [] {
                guard d.contents.count < 1 << 20, let kind = try? file.data(d.whole), let new = renamed(kind), let output = try? FileHandle(forWritingTo: url) else { continue }
                try? output.seek(toOffset: UInt64(d.start + 4))
                try? output.write(contentsOf: new[4..<8])
                try? output.close()
            }
            at = b.contents.upperBound
        }
    }

    /// Samples of one track that lie next to each other.
    struct Chunk { var track: Int; var samples: Range<Int>; var size: Int }

    /// One picture, or a moment of sound.
    struct Sample {
        /// Where it is in its source, and when it is decoded. What fills a gap is nowhere. It has the place of the next one, as a negative number.
        var at: Int, time: Int64
        var size: UInt32
        /// How much later it is shown. Some pictures are made from ones that come after them.
        var shift: Int32
        /// Which of the track's descriptions fits.
        var kind: UInt8
        var isKey: Bool
    }

    // MARK: - A track

    /// The picture or a sound of the new file: its samples, when each of them plays, and how they are encoded.
    class Track {
        let isPicture: Bool
        private(set) var samples: [Sample] = []
        /// How it is encoded. Usually there is one description.
        final var kinds: [Data] = []
        /// For sound: a silent moment of each kind, if there is a simple one.
        final var silences: [Data?] = []
        /// Ticks in a second, for the times of this track.
        final var scale: Int64 = 0
        /// The language, and for each kind, the rotation and the size of the picture, as they are in the tables.
        final var language = Data([0x55, 0xC4]), looks: [Data] = []
        /// Which stretches of it are played, as its source has it. Nothing is played when `from` is negative. A file in pieces doesn't know yet how long they will be.
        final var edits: [(length: Int64, from: Int64)] = [], isInPieces = false
        /// Some sound doesn't say when it begins.
        final var hasClock = true
        /// Whether there were pieces in its source that nobody could make sense of.
        final var isDamaged = false
        /// When the next sample begins.
        private(set) var clock: Int64 = 0
        /// The parts that have a clock of their own: the first sample, and when the last one ends.
        private(set) var parts: [(first: Int, end: Int64)] = []
        /// Moments of sound that don't end when the next one begins, and how long they are.
        private var ends: [(sample: Int, length: Int64)] = []

        /// More than half a day of video. The tables are in memory, so there has to be a limit.
        static let most = 3_000_000

        init(isPicture: Bool) { self.isPicture = isPicture }

        /// Writes these samples. They are asked for in their order.
        func copy(_ range: Range<Int>, to out: JoinOutput) throws { throw DownloadError.damaged }
        /// Whether its samples have to be written in the order of their source, together with those of other tracks.
        var isInOrder: Bool { false }
        /// What has the smallest number is written first.
        final func order(_ i: Int) -> Int64 { isInOrder ? Int64(samples[i].at < 0 ? -samples[i].at : samples[i].at) : due(i) }

        /// What comes next begins at this time.
        /// - Parameter part: another number means that the clock isn't the same as before.
        final func begin(_ time: Int64, part: Int) {
            let isAnew = parts.count <= part
            if !isPicture, let last = samples.last, isAnew || abs(time - clock) > scale / 500 || isNothing(clock - last.time) { ends.append((samples.count - 1, clock - last.time)) }
            while parts.count <= part {
                if !parts.isEmpty { parts[parts.count - 1].end = clock }
                parts.append((samples.count, 0))
            }
            clock = time
        }

        final func add(at: Int = 0, _ size: Int, for length: Int64, shift: Int64, kind: UInt8, isKey: Bool) throws {
            guard samples.count < Self.most else { throw DownloadError.unsupported("This video is too long to be joined.") }
            if parts.isEmpty { parts = [(0, 0)] }
            // Pieces can overlap a little. Time never goes backwards, but what is shown stays in its place. Sound is put in order later.
            let time = !isPicture || parts[parts.count - 1].first == samples.count ? clock : max(clock, samples[samples.count - 1].time + 1)
            samples.append(Sample(at: at, time: time, size: UInt32(size), shift: Int32(clamping: isPicture ? clock + shift - time : shift), kind: kind, isKey: isKey))
            clock += length
        }

        /// What there is so far, to come back to when something turns out to be damaged.
        final var state: (samples: Int, clock: Int64, parts: Int, ends: Int) {
            get { (samples.count, clock, parts.count, ends.count) }
            set {
                samples.removeLast(samples.count - newValue.samples)
                parts.removeLast(parts.count - newValue.parts)
                ends.removeLast(ends.count - newValue.ends)
                clock = newValue.clock
            }
        }

        // MARK: When it plays

        /// When the track begins in the video, and what is played from then on, in the ticks that sound and picture share.
        fileprivate(set) var begin: Int64 = 0, stretches: [(length: Int64, from: Int64)] = []

        /// The samples of a part, and when the last one ends.
        private func content(_ n: Int) -> (samples: Range<Int>, stop: Int64) {
            n + 1 < parts.count ? (parts[n].first..<parts[n + 1].first, parts[n].end) : (parts[n].first..<samples.count, clock)
        }

        /// From when to when this part is shown. Nil if the track has nothing in it.
        fileprivate final func span(_ n: Int) -> Range<Int64>? {
            let (range, stop) = content(n)
            guard !range.isEmpty else { return nil }
            var first = Int64.max, last = Int64.min
            for i in range {
                let shown = samples[i].time + Int64(samples[i].shift)
                first = min(first, shown)
                last = max(last, shown + max(0, (i + 1 < range.upperBound ? samples[i + 1].time : stop) - samples[i].time))
            }
            return shared(first)..<shared(max(first, last))
        }

        fileprivate final func move(_ n: Int, by time: Int64) {
            let by = MP4Joiner.convert(time, from: second, to: scale), (range, stop) = content(n)
            guard let last = range.last else { return }
            let length = max(0, stop - samples[last].time)
            for i in range {
                let time = max(samples[i].time + by, isPicture && i > 0 ? samples[i - 1].time + 1 : .min), late = time - samples[i].time - by
                samples[i].time = time
                // The first pictures of a part can be decoded while the last of the part before are still to be shown.
                if isPicture { samples[i].shift = Int32(clamping: Int64(samples[i].shift) - late) }
            }
            if last == samples.count - 1 { clock = samples[last].time + length }
        }

        /// macOS shows everything in the shape of the first kind. An advert in front can have another one than the film, so the
        /// kind of most pictures goes first. But if that is made by another codec, players that use ffmpeg couldn't open the file.
        private func putFilmFirst() {
            var counts = [Int](repeating: 0, count: 256)
            for s in samples { counts[Int(s.kind)] += 1 }
            guard let film = kinds.indices.filter({ kinds[$0][4..<8] == kinds[0][4..<8] }).max(by: { counts[$0] < counts[$1] }), film > 0 else { return }
            kinds.swapAt(0, film)
            looks.swapAt(0, film)
            for i in samples.indices { samples[i].kind = samples[i].kind == 0 ? UInt8(film) : samples[i].kind == film ? 0 : samples[i].kind }
        }

        /// Works out what is played, once every sample has its time.
        fileprivate final func arrange() {
            if isPicture { putFilmFirst() }
            let breaks = isPicture || ends.isEmpty ? [] : closeGaps()
            // Pictures aren't always shown in the order in which they are decoded.
            let start = samples[0].time
            var shown = samples.map { $0.time + Int64($0.shift) }, first = shown.min()! - start
            let raise = max(0, -first)
            if raise > 0 {
                // Nothing can be shown before it is decoded. Then all of them are said to be shown later, and the track to begin earlier.
                for i in samples.indices { samples[i].shift = Int32(clamping: Int64(samples[i].shift) + raise) }
                shown = samples.map { $0.time + Int64($0.shift) }
                first = max(0, shown.min()! - start)
            }
            let end = samples.indices.map { shown[$0] + length($0) }.max()! - start
            for e in edits {
                if e.from < 0 { if stretches.isEmpty { begin += e.length } else { stretches.append((e.length, -1)) }; continue }
                // It can begin before there is anything to show.
                let early = shared(max(0, start + first - raise - e.from)), from = max(first, e.from - start + raise), rest = shared(max(0, end - from))
                if stretches.isEmpty { begin += early }
                if rest > 0 { stretches.append((isInPieces || e.length <= early ? rest : min(rest, e.length - early), from)) }
                if isInPieces { break }
            }
            if !stretches.contains(where: { $0.from >= 0 }) { (begin, stretches) = (shared(start + first - raise), [(shared(end - first), first)]) }
            for b in breaks {
                let last = stretches[stretches.count - 1], before = shared(b.time - start) - shared(last.from)
                guard last.from >= 0, before > 0, before < last.length else { continue }
                stretches[stretches.count - 1].length = before
                stretches += [(b.length, -1), (last.length - before, b.time - start)]
            }
        }

        /// Recorders that write down every moment at once can't tell yet how long it is, and some say: for no time at all, or for a single tick.
        private func isNothing(_ length: Int64) -> Bool { length <= scale / 1000 }

        /// How long most moments of each kind of sound are. Where they don't say so, it shows in when the next one begins, but that counts for less.
        private func usualLengths() -> [UInt8: Int64] {
            var counts: [UInt8: [Int64: Int]] = [:], next = 0
            for i in samples.indices {
                let isEnd = next < ends.count && ends[next].sample == i, until = (i + 1 < samples.count ? samples[i + 1].time : clock) - samples[i].time, length = isEnd ? ends[next].length : until
                if isEnd { next += 1 }
                if !isNothing(length) { counts[samples[i].kind, default: [:]][length, default: 0] += 4 } else if until > 0 { counts[samples[i].kind, default: [:]][until, default: 0] += 1 }
            }
            return counts.compactMapValues { $0.max { ($0.value, $0.key) < ($1.value, $1.key) }?.key }
        }

        /// Players run through sound without a break. macOS doesn't notice when a moment of it should come later than the one
        /// before ends, and is early from then on. So gaps are filled with silence, and what overlaps is left out.
        /// - Returns: where that doesn't work. There the list of what is played has to say so. macOS does it right then, but ffmpeg
        ///   plays the beginning of the film.
        private func closeGaps() -> [(time: Int64, length: Int64)] {
            let old = samples, end = clock, usual = usualLengths()
            for n in ends.indices where isNothing(ends[n].length) { ends[n].length = usual[old[ends[n].sample].kind] ?? ends[n].length }
            var breaks: [(time: Int64, length: Int64)] = [], next = 0, late: Int64 = 0, skip: Int64 = 0
            /// How much later the next one comes than this one ends.
            func gap(_ n: Int) -> Int64 { let i = ends[n].sample; return i + 1 < old.count ? old[i + 1].time - old[i].time - ends[n].length : 0 }
            samples = []
            clock = old[0].time
            for i in old.indices {
                let isAfterGap = i > 0 && next < ends.count && ends[next].sample == i - 1
                if isAfterGap { (late, next) = (late + gap(next), next + 1) }
                let length = next < ends.count && ends[next].sample == i ? ends[next].length : (i + 1 < old.count ? old[i + 1].time : end) - old[i].time
                if isAfterGap {
                    // Silence is of the same kind as what comes after it, and as long. After an advert, that can be another one than before.
                    let step = max(1, isNothing(length) ? usual[old[i].kind] ?? length : length), silence = old[i].kind < silences.count ? silences[Int(old[i].kind)] : nil, most = max(scale / 50, step * 3 / 4)
                    // Nobody notices a little. And a clock that trembles comes back by itself: making up for that would crackle.
                    var later = late
                    let stays = abs(late) > most && (next..<min(next + 8, ends.count)).allSatisfy { later += gap($0); return (late > 0 ? later : -later) > most || old[ends[$0].sample].time > old[i].time + 5 * scale }
                    // As many moments as come closest to it.
                    let n = stays ? (abs(late) + step / 2) / step : 0
                    skip = late < 0 ? n : 0
                    if n > 0, late > 0, let silence, n < Self.most / 2 - samples.count {
                        for _ in 0..<n { samples.append(Sample(at: -old[i].at, time: clock, size: UInt32(silence.count), shift: 0, kind: old[i].kind, isKey: true)); clock += step; late -= step }
                    } else if n > 0, late > scale / 20, breaks.count < 10_000 {
                        breaks.append((clock, min(shared(late), 1 << 48)))
                        late = 0
                    }
                }
                if skip > 0 { (skip, late) = (skip - 1, late + length); continue }
                samples.append(old[i])
                samples[samples.count - 1].time = clock
                clock += length
            }
            return breaks
        }

        /// What each picture depends on. Only needed when groups of them are open: then some pictures come after a key picture,
        /// but are shown before it, and need others from the group before. macOS stands still after a jump if nobody tells it.
        fileprivate final var roles: Data? {
            var roles = Data(capacity: samples.count), key = Int64.min, isOpen = false
            func shown(_ i: Int) -> Int64 { samples[i].time + Int64(samples[i].shift) }
            for i in samples.indices {
                guard samples[i].isKey else { roles.append(shown(i) < key ? 0x18 : 0x10); continue }
                key = shown(i)
                let isFollowed = i + 1 < samples.count && !samples[i + 1].isKey && shown(i + 1) < key
                isOpen = isOpen || isFollowed
                roles.append(isFollowed ? 0x60 : 0x20)
            }
            return isOpen ? roles : nil
        }

        /// How long the sample is there. The last one stays until the end.
        final func length(_ i: Int) -> Int64 { (i + 1 < samples.count ? samples[i + 1].time : max(clock, samples[i].time)) - samples[i].time }
        final var length: Int64 { samples.last!.time + length(samples.count - 1) - samples[0].time }
        /// When it is needed.
        final func due(_ i: Int) -> Int64 { begin + shared(samples[i].time - samples[0].time) - shared(stretches[0].from) }
        private func shared(_ t: Int64) -> Int64 { MP4Joiner.convert(t, from: scale, to: second) }
    }

    // MARK: - Reading

    /// Tells which part of a video a piece belongs to. Every picture and sound in the file has a say in that, not only the one that is
    /// wanted. So all of them find the same parts, also where one is missing.
    private struct Course {
        private(set) var part = -1
        /// The playlist says that something else begins.
        var isTurn = false
        private var isInterrupted = true
        /// For each track, how many ticks a second has, in which part it was last, and when it goes on there.
        private var clocks: [UInt64: (ticks: Int64, part: Int, next: Int64)] = [:]

        /// What comes after a header is another part.
        mutating func interrupt(_ ticks: [UInt64: Int64]) {
            isInterrupted = true
            clocks = ticks.mapValues { (ticks: $0, part: -1, next: 0) }
        }

        mutating func startPiece() { if isInterrupted { (part, isInterrupted, isTurn) = (part + 1, false, false) } }

        /// Every piece says when it begins. If one is missing, the last picture stays until the next one. After an advert,
        /// the count can start anew.
        mutating func start(_ track: UInt64, at time: Int64) {
            guard let c = clocks[track] else { return }
            let step = time - c.next, most = isTurn ? c.ticks / 2 : min(60 * c.ticks, 1 << 31)
            if c.part == part { if step < -min(c.ticks, most) || step > most { part += 1 }; isTurn = false }
            clocks[track] = (c.ticks, part, time)
        }

        mutating func goOn(_ track: UInt64, for length: Int64) {
            if let c = clocks[track] { clocks[track] = (c.ticks, c.part, min(c.next + length, 1 << 60)) }
        }
    }

    /// A track of an MP4 file.
    private final class FileTrack: Track {
        let file: JoinInput
        private var seen = 0, isCut = false, course = Course()
        // What the last header says: which track is ours, its ticks and descriptions, and for each track, what goes for samples
        // that say nothing.
        private var id: UInt64 = 0, ticks: Int64 = 1, known: [UInt8] = [], usual: [UInt64: [UInt64]] = [:]
        /// How much later than after the first header everything is played.
        private var lag: Int64 = 0

        /// Nil if there is none of the kind in this file.
        init?(_ url: URL, isPicture: Bool, turns: [Int]) throws {
            file = try JoinInput(url)
            super.init(isPicture: isPicture)
            var turns = turns[...]
            // Where the last piece is, and what there was before it. And how much makes no sense, in bytes.
            var at = 0, last = 0, before = (state, course), pieces = 0, damaged = 0, lost = 0
            while at < file.count {
                try Task.checkCancellation()
                do {
                    guard let b = try file.box(at, file.count), !isInPieces || b.isLikely else { throw DownloadError.damaged }
                    // The end of the file can be missing.
                    if b.type == "moov", !b.isCut { try readHeader(b) }
                    while let next = turns.first, next <= at, b.type == "moof" { course.isTurn = true; turns.removeFirst() }
                    if b.type == "moof", !b.isCut { (last, before, pieces, isCut) = (at + 8, (state, course), pieces + 1, false); try readPiece(b) }
                    if b.type == "mdat" { last = b.contents.lowerBound }
                    at = b.contents.upperBound
                } catch DownloadError.damaged where isInPieces {
                    // One bad piece is no reason to lose the others.
                    guard let next = try file.find([UInt8]("moof".utf8), from: last + 8, { try $0 + 16 <= file.count && file.data($0 + 8..<$0 + 12) == Data("mfhd".utf8) }) else { lost += file.count - last; break }
                    // The data of the last one ran into it. So either that was cut short, or something came twice.
                    if next - 4 < at { (state, course) = before }
                    (damaged, lost, last, at) = (damaged + 1, lost + max(0, next - 4 - at), next, next - 4)
                }
            }
            // Some recorders announce a sound that never comes. But a header with nothing at all behind it is only the beginning of a file.
            if kinds.isEmpty || seen == 0 && damaged == 0 && lost == 0 && (isInPieces || usual.isEmpty) { return nil }
            isDamaged = damaged > 0
            guard !samples.isEmpty, samples.count > seen / 10 * 9, damaged <= max(1, pieces / 10), lost <= file.count / 8 else { throw DownloadError.damaged }
            for n in isPicture ? kinds.indices : 0..<0 {
                guard let first = samples.first(where: { Int($0.kind) == n && $0.isKey }), first.size < 64 << 20 else { continue }
                kinds[n] = try MP4Joiner.settled(kinds[n], by: { try file.data(first.at..<first.at + Int(first.size)) }) ?? kinds[n]
            }
            // Every track has as many parts as the others, also if it ends before them.
            if course.part > 0 { begin(clock, part: course.part) }
        }

        override func copy(_ range: Range<Int>, to out: JoinOutput) throws {
            var stretch = 0..<0
            for s in samples[range] {
                if s.at < 0 { try out.copy(stretch, of: file); stretch = 0..<0; try out.write(silences[Int(s.kind)] ?? Data()); continue }
                if s.at != stretch.upperBound { try out.copy(stretch, of: file); stretch = s.at..<s.at }
                stretch = stretch.lowerBound..<s.at + Int(s.size)
            }
            try out.copy(stretch, of: file)
        }

        /// There can be another one later on, when a video that comes in pieces was interrupted by an advert. That can be a silent one.
        private func readHeader(_ moov: Box) throws {
            let parts = try file.boxes(moov.contents)
            usual = try file.usual(parts)
            course.interrupt(file.clocks(in: parts))
            for trak in parts where trak.type == "trak" {
                guard let mdia = try file.find("mdia", in: trak), let hdlr = try file.find("hdlr", in: mdia), try file.number(hdlr, 8) == (isPicture ? 0x7669_6465 : 0x736F_756E), // "vide", "soun"
                      let tkhd = try file.find("tkhd", in: trak), let mdhd = try file.find("mdhd", in: mdia), let minf = try file.find("minf", in: mdia), let stbl = try file.find("stbl", in: minf), let stsd = try file.find("stsd", in: stbl) else { continue }
                id = try file.number(tkhd, file.isLong(tkhd) ? 20 : 12)
                ticks = try file.ticks(mdhd)
                known = []
                let look = try file.data(tkhd, tkhd.contents.count - 44, 44)
                for d in try file.boxes(stsd.contents.dropFirst(8)) {
                    guard !d.isLocked else { throw DownloadError.protected }
                    guard d.contents.count < 1 << 20, kinds.count < 200 else { throw DownloadError.damaged }
                    let said = try file.data(d.whole), kind = MP4Joiner.renamed(said) ?? said, n = kinds.firstIndex(of: kind) ?? kinds.count
                    if n == kinds.count {
                        kinds.append(kind)
                        silences.append(isPicture ? nil : MP4Joiner.silence(like: kind))
                        // Some files don't say at the front how large the picture is, but they always do in its description.
                        looks.append(isPicture && look.suffix(8) == Data(count: 8) && kind.count > 36 ? look.prefix(36) + kind[32..<34] + Data(count: 2) + kind[34..<36] + Data(count: 2) : look)
                    }
                    known.append(UInt8(n))
                }
                guard scale == 0 else {
                    // Every encoder leaves something out at the beginning, but never more than a few seconds.
                    lag = zero((try? readEdits(trak, parts)) ?? [], ticks) - zero(edits, scale)
                    if abs(lag) > 10 * scale { lag = 0 }
                    return
                }

                scale = ticks
                language = try file.data(mdhd, file.isLong(mdhd) ? 32 : 20, 2)
                edits = try readEdits(trak, parts)
                if edits.isEmpty, !isPicture, let udta = parts.first(where: { $0.type == "udta" }), udta.contents.count < 1 << 20 {
                    // Apple's own encoder tells in a remark how much silence there is in front of the sound.
                    let remarks = try file.data(udta.contents), at = remarks.range(of: Data("iTunSMPB".utf8))?.upperBound ?? remarks.count
                    let words = String(decoding: remarks.dropFirst(at + 16).prefix(40), as: UTF8.self).split(separator: " ")
                    if words.count > 1, let silence = Int64(words[1], radix: 16), silence < 10_000 { edits = [(0, silence)] }
                }
                try readTables(stbl)
                return
            }
            // There is nothing of ours. Another track can have its number now.
            (id, known) = (.max, [])
        }

        private func readEdits(_ trak: Box, _ moov: [Box]) throws -> [(length: Int64, from: Int64)] {
            guard let edts = try file.find("edts", in: trak), let elst = try file.find("elst", in: edts), let mvhd = moov.first(where: { $0.type == "mvhd" }) else { return [] }
            let isLong = try file.isLong(elst), w = isLong ? 8 : 4, unit = try file.ticks(mvhd), count = Int(try file.number(elst, 4))
            guard count <= 1000 else { throw DownloadError.damaged }
            return try (0..<count).map { 8 + $0 * (2 * w + 4) }.map { at in
                let from = try file.number(elst, at + w, w)
                // Nothing is longer than a million years, so that the sum of all of them stays a number.
                return (min(convert(Int64(clamping: try file.number(elst, at, w)), from: unit, to: second), 1 << 48), isLong ? min(Int64(bitPattern: from), 1 << 60) : Int64(Int32(bitPattern: UInt32(from))))
            }
        }

        /// When the moment is played from which a track counts, in ticks of ours.
        private func zero(_ edits: [(length: Int64, from: Int64)], _ ticks: Int64) -> Int64 {
            guard let first = edits.firstIndex(where: { $0.from >= 0 }) else { return 0 }
            return convert(edits[..<first].reduce(0) { $0 + $1.length }, from: second, to: scale) - convert(edits[first].from, from: ticks, to: scale)
        }

        /// The samples of a file that isn't in pieces.
        private func readTables(_ stbl: Box) throws {
            guard let stsz = try file.find("stsz", in: stbl), let count = try Int(exactly: file.number(stsz, 8)), count > 0 else { return }
            func table(_ type: String, columns: Int = 1, width: Int = 4) throws -> [UInt64]? { try file.find(type, in: stbl).map { try file.table($0, 4, columns: columns, width: width) } }
            let same = try file.number(stsz, 4), sizes = same > 0 ? [] : try file.table(stsz, 8), lengths = try table("stts", columns: 2) ?? [], shifts = try table("ctts", columns: 2) ?? [], keys = try table("stss")
            let runs = try table("stsc", columns: 3) ?? []
            var n = 0, run = 0, length = (row: 0, done: 0), shift = (row: 0, done: 0), key = 0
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

        private func readPiece(_ moof: Box) throws {
            isInPieces = true
            course.startPiece()
            let lengths = try Self.read(moof, of: file, usual) { owner, kind, _, parts in
                let isOurs = owner == id && scale > 0
                if let tfdt = parts.first(where: { $0.type == "tfdt" }) {
                    let time = min(Int64(clamping: try file.number(tfdt, 4, file.isLong(tfdt) ? 8 : 4)), 1 << 60)
                    course.start(owner, at: time)
                    if isOurs, !isCut { begin(convert(time, from: ticks, to: scale) + lag, part: course.part) }
                }
                guard isOurs else { return nil }
                // It can't be the first to be decoded, or it depends on others.
                return { [self] at, size, length, flags, shift in try add(at, size, for: Int64(length), shift: shift, kind: kind, isKey: flags & (isPicture ? 0x101_0000 : 0x1_0000) == 0) }
            }
            for (owner, length) in lengths { course.goOn(owner, for: length) }
        }

        /// The tables in front of a piece, one for each track, and the samples in it.
        /// - Parameters:
        ///   - usual: for each track, what goes for samples that say nothing.
        ///   - begin: gets the number of a track, the number of its description, the place from which it counts, and its tables. What
        ///     it returns gets each sample: where it is, its size, its length, its flags, and how much later it is shown.
        /// - Returns: for each track, how long its samples last together.
        @discardableResult
        static func read(_ moof: Box, of file: JoinInput, _ usual: [UInt64: [UInt64]], _ begin: (UInt64, UInt64, Int, [Box]) throws -> ((Int, UInt64, UInt64, UInt64, UInt64) throws -> Void)?) throws -> [UInt64: Int64] {
            // Where the data of the last table ends. If the next one doesn't say where its own is, it begins there.
            var end = moof.start, lengths: [UInt64: Int64] = [:]
            for traf in try file.boxes(moof.contents) where traf.type == "traf" {
                let parts = try file.boxes(traf.contents)
                guard let tfhd = parts.first(where: { $0.type == "tfhd" }) else { continue }
                let owner = try file.number(tfhd, 4), usual = usual[owner] ?? [1, 0, 0, 0], given = try file.number(tfhd, 0)
                /// Tables only have the numbers that are announced at the front.
                func reader(_ b: Box, _ given: UInt64, _ at: Int) -> (UInt64, Int) throws -> UInt64? {
                    var at = at
                    return { flag, width in
                        guard given & flag != 0 else { return nil }
                        defer { at += width }
                        return try file.number(b, at, width)
                    }
                }
                let take = reader(tfhd, given, 8)
                let base = try take(0x01, 8).map { Int(clamping: $0) } ?? (given & 0x2_0000 != 0 ? moof.start : end), kind = try take(0x02, 4) ?? usual[0], length = try take(0x08, 4) ?? usual[1], size = try take(0x10, 4) ?? usual[2], flags = try take(0x20, 4) ?? usual[3]
                let use = try begin(owner, kind, base, parts)
                var at = base, whole: UInt64 = 0
                for trun in parts where trun.type == "trun" {
                    let given = try file.number(trun, 0), take = reader(trun, given, 8), count = try file.number(trun, 4)
                    if let offset = try take(0x01, 4) { at = base.addingReportingOverflow(Int(Int32(bitPattern: UInt32(offset)))).partialValue }
                    var first = try take(0x04, 4)
                    if use == nil, given & 0x300 == 0 {
                        at = at.addingReportingOverflow(Int(count).multipliedReportingOverflow(by: Int(size)).partialValue).partialValue
                        whole = min(whole + min(count * length, 1 << 60), 1 << 60)
                        continue
                    }
                    for _ in 0..<count {
                        let length = try take(0x100, 4) ?? length, size = try take(0x200, 4) ?? size, flags = try take(0x400, 4) ?? first ?? flags, shift = try take(0x800, 4) ?? 0
                        try use?(at, size, length, flags, shift)
                        first = nil
                        at = at.addingReportingOverflow(Int(size)).partialValue
                        whole = min(whole + length, 1 << 60)
                    }
                }
                end = at
                lengths[owner] = min((lengths[owner] ?? 0) + Int64(whole), 1 << 60)
            }
            return lengths
        }

        private func add(_ at: Int, _ size: UInt64, for length: Int64, shift: UInt64, kind: UInt64, isKey: Bool) throws {
            guard seen < file.count, clock < 1 << 60, kind >= 1, kind <= known.count else { throw DownloadError.damaged }
            guard seen < Self.most else { throw DownloadError.unsupported("This video is too long to be joined.") }
            seen += 1
            // The end of the file can be missing.
            if at < 0 || at > file.count || size > UInt64(file.count - at) || size > UInt32.max { isCut = true }
            guard !isCut else { return }
            try add(at: at, Int(size), for: min(convert(length, from: ticks, to: scale), 1 << 30), shift: convert(Int64(Int32(truncatingIfNeeded: shift)), from: ticks, to: scale), kind: known[Int(kind) - 1], isKey: isKey)
        }
    }

    /// Between two ways of counting time. Nothing real is as long as the limit, which keeps the numbers from overflowing.
    /// What was later stays later, or becomes the same.
    static func convert(_ t: Int64, from a: Int64, to b: Int64) -> Int64 {
        if t < 0 { return t == .min ? -(1 << 60) : -convert(-t, from: a, to: b) }
        return a == b ? min(t, 1 << 60) : t / a < (1 << 60) / b ? t / a * b + (t % a * b + a / 2) / a : 1 << 60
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
            if track.isPicture, let roles = track.roles { stbl += box("sdtp", be(UInt32(0)), roles) }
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
            let early = zero - track.begin
            if early > 0, edits[0].length > early { edits[0] = (edits[0].length - early, edits[0].from + convert(early, from: second, to: track.scale)) }
            // The beginning of a stretch is counted in the track's own ticks, and with a sign.
            let whole = edits.reduce(0) { $0 + $1.length }, isLong = whole > UInt32.max, isLongInside = track.length > UInt32.max, isLongEdit = isLong || edits.contains { $0.from > Int32.max }
            all = max(all, whole)
            // Of several sounds, such as languages, only the first plays, and a menu has the others.
            let isSpare = !track.isPicture && t > 0 && !tracks[t - 1].isPicture, group = UInt16(!track.isPicture && tracks.count { !$0.isPicture } > 1 ? 1 : 0)
            return box("trak", box("tkhd", head(isLong, isSpare ? 6 : 7), time(0, isLong), time(0, isLong), be(UInt32(t + 1)), be(UInt32(0)), time(whole, isLong), Data(count: 10), be(group), be(UInt16(track.isPicture ? 0 : 0x100)), be(UInt16(0)), track.looks[0]),
                       box("edts", box("elst", head(isLongEdit), be(UInt32(edits.count)), edits.reduce(into: Data()) { $0 += time($1.length, isLongEdit) + time($1.from, isLongEdit) + be(UInt32(0x10000)) })),
                       box("mdia", box("mdhd", head(isLongInside), time(0, isLongInside), time(0, isLongInside), be(UInt32(track.scale)), time(track.length, isLongInside), track.language, be(UInt16(0))),
                           box("hdlr", be(UInt64(0)), Data((track.isPicture ? "vide" : "soun").utf8), Data(count: 13)),
                           box("minf", track.isPicture ? box("vmhd", be(UInt32(1)), Data(count: 8)) : box("smhd", Data(count: 8)), box("dinf", box("dref", be(UInt32(0)), be(UInt32(1)), box("url ", be(UInt32(1))))), box("stbl", stbl))))
        }
        let isLong = all > UInt32.max, square = [1, 0, 0, 0, 1, 0, 0, 0].reduce(into: Data()) { $0 += be(UInt32($1 << 16)) } + be(UInt32(1 << 30))
        return box("moov", box("mvhd", head(isLong), time(0, isLong), time(0, isLong), be(UInt32(second)), time(all, isLong), be(UInt32(0x10000)), be(UInt16(0x100)), Data(count: 10), square, Data(count: 24), be(UInt32(tracks.count + 1))), traks.reduce(Data(), +))
    }

    static func be<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }

    static func box(_ type: String, _ contents: Data...) -> Data { be(UInt32(8 + contents.reduce(0) { $0 + $1.count })) + Data(type.utf8) + contents.reduce(Data(), +) }
}

// MARK: - Encryption

/// In MP4, the samples can be encrypted while the boxes around them aren't. How that is done is told at the front of the
/// video and in the tables of each piece (ISO/IEC 23001-7, "Common Encryption"). Everything is opened where it lies.
/// Afterwards, nothing says any more that there was something to open. What still does was left alone, and isn't joined.
extension MP4Joiner {
    /// What the front says about the pieces that follow.
    struct Opening {
        /// For each description of a track, how its samples are encrypted. Nil if they aren't.
        fileprivate var kinds: [UInt64: [Cover?]] = [:]
        /// Samples can belong to a group for which something else goes.
        fileprivate var groups: [UInt64: [Cover]] = [:]
        fileprivate var usual: [UInt64: [UInt64]] = [:]
    }

    /// One way in which samples are encrypted.
    fileprivate struct Cover {
        /// Whether the blocks are numbered ("cenc") or a chain ("cbcs").
        let isNumbered: Bool, isPicture: Bool
        /// The beginning of a video can be clear.
        let isOn: Bool
        /// In a picture, so many blocks are encrypted, and then so many aren't. Zero if all of them are.
        let closed: Int, open: Int
        /// What the first block is mixed with. Each sample can have its own, of this size. Otherwise all have the same.
        let own: Int
        var iv: [UInt8] = []

        /// - Parameter at: where the file tells it. That looks the same for a track and for a group.
        init(_ file: JoinInput, _ at: Int, isNumbered: Bool, isPicture: Bool) throws {
            let said = try [UInt8](file.data(at..<at + 4))
            (self.isNumbered, self.isPicture, isOn, own) = (isNumbered, isPicture, said[2] == 1, Int(said[3]))
            // Sound is always encrypted as a whole.
            (closed, open) = isPicture && !isNumbered ? (Int(said[1] >> 4), Int(said[1] & 15)) : (0, 0)
            // Between these is the name of the key. The playlist has only one.
            if isOn, own == 0 { iv = try [UInt8](file.data(at + 21..<at + 21 + Int(file.byte(at + 20)))) }
            guard said[2] < 2, [0, 8, 16].contains(own), [0, 8, 16].contains(iv.count) else { throw DownloadError.protected }
        }
    }

    /// - Parameters:
    ///   - url: the front of a video, a piece of it, or both.
    ///   - cipher: nil if the playlist has no key for it. Then nothing in there may be encrypted.
    ///   - opening: what the front has said, if that isn't in the file.
    static func open(_ url: URL, with cipher: PieceCipher?, after opening: Opening = Opening()) throws -> Opening {
        let file = try JoinInput(url), out = try PartFile(url: url, size: nil, startOver: false)
        // Tables can name the same bytes again and again, or any number of samples without a size.
        var opening = opening, at = 0, left = 2 * file.count, room = Track.most
        while let b = try file.box(at, file.count) {
            try Task.checkCancellation()
            guard !b.isCut, b.type == "mdat" || b.whole.count < 64 << 20 else { throw DownloadError.damaged }
            if b.type == "moov" { opening = try readFront(b, of: file, to: out) }
            if b.type == "moof", !opening.kinds.isEmpty {
                try FileTrack.read(b, of: file, opening.usual) { owner, kind, base, parts in
                    guard let kinds = opening.kinds[owner] else { return nil }
                    guard kind >= 1, kind <= kinds.count else { throw DownloadError.damaged }
                    guard let usual = kinds[Int(kind) - 1] else { return nil }
                    let ours = try groups(in: parts, of: file, like: usual), others = opening.groups[owner] ?? []
                    let members = try parts.first(where: { try $0.type == "sbgp" && file.number($0, 4) == seig }).map { try file.table($0, file.number($0, 0, 1) == 1 ? 12 : 8, columns: 2) } ?? []
                    var notes = try Notes(parts, base, file), member = (row: 0, done: 0)
                    return { at, size, _, _, _ in
                        let group = value(members, &member), list = group > 0x1_0000 ? ours : others, n = Int(group & 0xFFFF) - 1
                        guard group == 0 || list.indices.contains(n) else { throw DownloadError.damaged }
                        let cover = group == 0 ? usual : list[n], (iv, parts) = try notes.next(cover.own)
                        (left, room) = (left - Int(size), room - 1)
                        guard room >= 0 else { throw DownloadError.unsupported("This video is too long to be joined.") }
                        guard size < 64 << 20, left >= 0, at >= 0, at <= file.count - Int(size) else { throw DownloadError.damaged }
                        guard cover.isOn, size > 0 else { return }
                        guard let cipher else { throw DownloadError.protected }
                        // The file knows best. What the playlist says is for files that don't.
                        let first = !iv.isEmpty ? iv : !cover.iv.isEmpty ? cover.iv : cover.own == 0 && !cover.isNumbered ? cipher.iv : []
                        guard !first.isEmpty else { throw DownloadError.damaged }
                        var sample = try out.read(at..<at + Int(size))
                        try open(&sample, cover, first + [UInt8](repeating: 0, count: 16 - first.count), parts, with: cipher)
                        try out.replace(at: at, with: sample)
                    }
                }
                try clear(b.contents, of: file, in: out)
            }
            at = b.contents.upperBound
        }
        return opening
    }

    /// - Parameter parts: so much is clear, and then so much is encrypted. Without any, all of it is.
    private static func open(_ d: inout [UInt8], _ cover: Cover, _ iv: [UInt8], _ parts: [(clear: Int, closed: Int)], with cipher: PieceCipher) throws {
        var at = 0, all: [Range<Int>] = []
        for p in parts.isEmpty ? [(0, d.count)] : parts {
            let start = at + p.clear, end = start + p.closed, whole = start + p.closed / 16 * 16
            guard end <= d.count else { throw DownloadError.damaged }
            at = end
            if cover.isNumbered { all.append(start..<end); continue }
            // Every part has a chain of its own. What doesn't fill it up at the end stays as it was.
            let long = 16 * cover.closed
            try cipher.openChain(&d, long == 0 ? [start..<whole] : stride(from: start, through: end - long, by: long + 16 * cover.open).map { $0..<$0 + long }, from: iv)
        }
        if cover.isNumbered { try cipher.openNumbered(&d, all, from: iv) }
    }

    /// What a piece says about each of its samples: what its first block is mixed with, and which parts of it are encrypted.
    private struct Notes {
        let file: JoinInput
        private var at = 0, end = 0, hasParts = false
        /// If they aren't in a box of their own, a table tells how long each of them is. They can all be the same.
        private var sizes: (table: Box, at: Int, all: Int)?, n = 0

        init(_ parts: [Box], _ base: Int, _ file: JoinInput) throws {
            func find(_ type: String) -> Box? { parts.first { $0.type == type } }
            self.file = file
            if let senc = find("senc") { (at, end, hasParts) = (senc.contents.lowerBound + 8, senc.contents.upperBound, try file.number(senc, 0) & 2 != 0) } else if let saiz = find("saiz"), let saio = find("saio") {
                // Two more numbers can come first.
                let a = try file.number(saiz, 0) & 1 == 1 ? 12 : 4, b = try file.number(saio, 0) & 1 == 1 ? 12 : 4
                guard try file.number(saio, b) == 1 else { throw DownloadError.unsupported("Downpour can’t join a video of this kind.") }
                (at, end) = (base.addingReportingOverflow(Int(clamping: try file.number(saio, b + 4, file.isLong(saio) ? 8 : 4))).partialValue, file.count)
                sizes = (saiz, a + 5, Int(try file.number(saiz, a, 1)))
                guard (0..<end).contains(at) else { throw DownloadError.damaged }
            }
        }

        private mutating func number(_ size: Int) throws -> Int {
            guard at <= end - size else { throw DownloadError.damaged }
            defer { at += size }
            return Int(try file.number(at, size))
        }

        /// - Parameter own: how long the first of these is, if it isn't the same for all.
        mutating func next(_ own: Int) throws -> (iv: [UInt8], parts: [(clear: Int, closed: Int)]) {
            var stop: Int?
            if let sizes {
                let size = sizes.all > 0 ? sizes.all : Int(try file.number(sizes.table, sizes.at + n, 1))
                (n, stop, hasParts) = (n + 1, at + size, size > own)
            }
            guard end > 0, stop != at else { return ([], []) }
            let iv = try (0..<own).map { _ in UInt8(try number(1)) }, parts = hasParts ? try (0..<(try number(2))).map { _ in (clear: try number(2), closed: try number(4)) } : []
            guard stop ?? at == at else { throw DownloadError.damaged }
            return (iv, parts)
        }
    }

    /// "seig", the groups that have to do with encryption.
    private static let seig: UInt64 = 0x7365_6967

    private static func groups(in parts: [Box], of file: JoinInput, like c: Cover) throws -> [Cover] {
        guard let sgpd = try parts.first(where: { try $0.type == "sgpd" && file.number($0, 4) == seig }) else { return [] }
        // How long they are can be told once for all of them. The newest version has another number behind that.
        let version = try file.number(sgpd, 0, 1), size = Int(try file.number(sgpd, 8)), count = try file.number(sgpd, version > 1 ? 16 : 12)
        guard version > 0, count < 10_000 else { throw DownloadError.damaged }
        var at = sgpd.contents.lowerBound + (version > 1 ? 20 : 16)
        return try (0..<count).map { _ in
            let head = size == 0 ? 4 : 0, size = size == 0 ? Int(try file.number(at, 4)) : size
            defer { at += head + size }
            return try Cover(file, at + head, isNumbered: c.isNumbered, isPicture: c.isPicture)
        }
    }

    /// Finds out how each track is encrypted, and gives its descriptions the names back that they had before.
    private static func readFront(_ moov: Box, of file: JoinInput, to out: PartFile) throws -> Opening {
        let parts = try file.boxes(moov.contents)
        var opening = Opening(usual: try file.usual(parts))
        for trak in parts where trak.type == "trak" {
            guard let tkhd = try file.find("tkhd", in: trak), let mdia = try file.find("mdia", in: trak), let minf = try file.find("minf", in: mdia), let stbl = try file.find("stbl", in: minf), let stsd = try file.find("stsd", in: stbl) else { continue }
            let id = try file.number(tkhd, file.isLong(tkhd) ? 20 : 12)
            var table = try file.data(stsd, 0, 8), kinds: [Cover?] = []
            for d in try file.boxes(stsd.contents.dropFirst(8)) {
                guard d.type == "encv" || d.type == "enca" else { table += try file.data(d.whole); kinds.append(nil); continue }
                let isPicture = d.type == "encv", inside = try file.boxes(d.contents.dropFirst(isPicture ? 78 : 28))
                guard let sinf = inside.first(where: { $0.type == "sinf" }), let frma = try file.find("frma", in: sinf), let schm = try file.find("schm", in: sinf), let schi = try file.find("schi", in: sinf), let tenc = try file.find("tenc", in: schi),
                      let isNumbered = try [0x6365_6E63: true, 0x6362_6373: false][file.number(schm, 4)] else { throw DownloadError.protected } // "cenc", "cbcs"
                kinds.append(try Cover(file, tenc.contents.lowerBound + 4, isNumbered: isNumbered, isPicture: isPicture))
                table += be(UInt32(8 + d.contents.count - sinf.whole.count))
                for part in [frma.contents.prefix(4), d.contents.lowerBound..<sinf.start, sinf.contents.upperBound..<d.contents.upperBound] { table += try file.data(part) }
            }
            guard let cover = kinds.compactMap({ $0 }).first else { continue }
            // These would be samples that no piece says anything about.
            if let stsz = try file.find("stsz", in: stbl), try file.number(stsz, 8) > 0 { throw DownloadError.protected }
            (opening.kinds[id], opening.groups[id]) = (kinds, try groups(in: file.boxes(stbl.contents), of: file, like: cover))
            // It is shorter now. An empty box fills the gap.
            let gap = stsd.whole.count - 8 - table.count
            try out.replace(at: stsd.start, with: [UInt8](box("stsd", table) + box("free", Data(count: gap - 8))))
        }
        if !opening.kinds.isEmpty { try clear(moov.contents, of: file, in: out) }
        return opening
    }

    /// Empties all boxes that have to do with encryption.
    /// - Parameter depth: so many can be inside each other. In a file that is made to cause trouble, there could be a million.
    private static func clear(_ range: Range<Int>, of file: JoinInput, in out: PartFile, depth: Int = 4) throws {
        for b in try file.boxes(range) {
            switch b.type {
            case "trak", "mdia", "minf", "stbl", "traf":
                guard depth > 0 else { throw DownloadError.damaged }
                try clear(b.contents, of: file, in: out, depth: depth - 1)
            case "sbgp", "sgpd": if try file.number(b, 4) == seig { fallthrough }
            case "senc", "saiz", "saio", "pssh":
                try out.replace(at: b.start + 4, with: [UInt8]("free".utf8))
                try out.replace(at: b.contents.lowerBound, with: [UInt8](repeating: 0, count: b.contents.count))
            default: break
            }
        }
    }
}

/// Some tables tell things once for several samples. This goes from one sample to the next.
/// - Parameter place: which row it is, and how many of its samples are done.
private func value(_ table: [UInt64], _ place: inout (row: Int, done: Int)) -> UInt64 {
    while place.row + 1 < table.count, place.done >= table[place.row] { place = (place.row + 2, 0) }
    place.done += 1
    return place.row + 1 < table.count ? table[place.row + 1] : 0
}

private struct Box {
    var type: String
    var start: Int
    var contents: Range<Int>
    /// The file ends before it does.
    var isCut = false
    var whole: Range<Int> { start..<contents.upperBound }
    /// Describes samples that are encrypted. The last two are from files that Apple once sold.
    var isLocked: Bool { ["encv", "enca", "drmi", "drms"].contains(type) }
    /// Damaged data hardly ever has a name that somebody could have thought of. Only the last piece's data can be cut short.
    var isLikely: Bool { type.utf8.count == 4 && type.utf8.allSatisfy { (97...122).contains($0) || (65...90).contains($0) || (48...57).contains($0) || $0 == 32 } && (!isCut || type == "mdat") }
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

    /// How the samples of all tracks are encoded.
    func descriptions(in moov: Box) -> [Box] {
        ((try? boxes(moov.contents)) ?? []).filter { $0.type == "trak" }.flatMap { trak -> [Box] in
            guard let mdia = try? find("mdia", in: trak), let minf = try? find("minf", in: mdia), let stbl = try? find("stbl", in: minf), let stsd = try? find("stsd", in: stbl) else { return [] }
            return (try? boxes(stsd.contents.dropFirst(8))) ?? []
        }
    }

    /// The tracks with pictures or sound, and how many ticks a second has in each of them.
    func clocks(in moov: [Box]) -> [UInt64: Int64] {
        moov.filter { $0.type == "trak" }.reduce(into: [:]) { clocks, trak in
            guard let tkhd = try? find("tkhd", in: trak), let mdia = try? find("mdia", in: trak), let hdlr = try? find("hdlr", in: mdia), let mdhd = try? find("mdhd", in: mdia),
                  let kind = try? number(hdlr, 8), [0x7669_6465, 0x736F_756E].contains(kind), let id = try? number(tkhd, isLong(tkhd) ? 20 : 12) else { return } // "vide", "soun"
            clocks[id] = try? ticks(mdhd)
        }
    }

    /// For each track, what goes for the samples in pieces that say nothing. This is told at the front.
    func usual(_ moov: [Box]) throws -> [UInt64: [UInt64]] {
        try (moov.first { $0.type == "mvex" }.map { try boxes($0.contents) } ?? []).filter { $0.type == "trex" }.reduce(into: [:]) { usual, t in usual[try number(t, 4)] = try [8, 12, 16, 20].map { try number(t, $0) } }
    }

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

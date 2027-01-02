import Foundation

/// An MPEG-DASH manifest, reduced to what is needed to fetch one video and one audio track.
public struct DASHManifest {
    public struct Representation: Equatable {
        public enum Kind: String { case video, audio, other }
        public var id: String
        public var kind: Kind
        public var mime: String
        public var codecs: String?
        public var bandwidth: Int
        public var width: Int?
        public var height: Int?
        public var frameRate: Double?
        public var language: String?
        /// 2 if the manifest calls it the main one, 1 if it says nothing, and 0 for a dub, a commentary and the like.
        var standing = 1
        var channels = 2
        public var isProtected: Bool
        var parts: [StreamPlan.Part]
        /// The whole track is a single file, so it can be fetched in byte ranges.
        var singleFile: URL?
        /// When it begins, in seconds of its own clock.
        var begin = 0.0
    }

    public var representations: [Representation] = []
    public var duration: Double = 0
    public var isLive = false
    /// A good deal of it isn't in here, because it can't be joined with the rest.
    public var isPartial = false

    public init(_ data: Data, base: URL) throws {
        if data.first(where: { $0 > 32 }) == UInt8(ascii: "{") { try readVimeo(data, base); return }
        guard let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              let mpd = document.rootElement(), mpd.localName == "MPD" else {
            throw DownloadError.unsupported("That isn’t a DASH manifest.")
        }
        isLive = mpd.value("type") == "dynamic"
        let total = Self.seconds(mpd.value("mediaPresentationDuration"))
        let root = Self.base(mpd, base)

        let periods = mpd.all("Period")
        guard !periods.isEmpty else { throw DownloadError.unsupported("This manifest is empty.") }
        let starts = periods.map { Self.seconds($0.value("start")) }
        let lengths = periods.indices.map { i -> Double in
            if let d = Self.seconds(periods[i].value("duration")) { return d }
            let start = starts[i] ?? 0
            if i + 1 < periods.count, let next = starts[i + 1] { return max(0, next - start) }
            return max(0, (total ?? 0) - start)
        }
        var room = 1_000_000
        func read(_ i: Int) -> [Representation] { Self.read(periods[i], lasting: lengths[i], root, &room) }

        // Extra periods are nearly always adverts, so take the main feature.
        let main = lengths.indices.max { lengths[$0] < lengths[$1] }!
        representations = read(main)
        duration = lengths[main]
        guard !representations.isEmpty else { throw DownloadError.unsupported("This manifest has no video in it.") }

        // Then again, it can have been cut up to put adverts in between. What has the same opening, and goes on by the same clock,
        // belongs to it. If the clock has jumped, sound and picture wouldn't fit together any more.
        let clear = representations.indices.filter { !representations[$0].isProtected }, feature = clear.map { representations[$0] }
        guard periods.count > 1, !feature.isEmpty else { return }
        func more(_ i: Int) -> [Representation]? {
            let other = read(i), same = feature.compactMap { r in other.first { $0.id == r.id && $0.kind == r.kind && $0.parts.first?.isHead == true && $0.parts.first == r.parts.first } }
            return same.count == feature.count ? same : nil
        }
        var line = [feature], start = feature[0].begin, end = start + duration
        for i in periods.indices.dropFirst(main + 1) {
            guard let next = more(i), abs(next[0].begin - end) < 1 else { continue }
            line.append(next); end = next[0].begin + lengths[i]; duration += lengths[i]
        }
        for i in (0..<main).reversed() {
            guard let before = more(i), abs(before[0].begin + lengths[i] - start) < 1 else { continue }
            line.insert(before, at: 0); start = before[0].begin; duration += lengths[i]
        }
        for (n, i) in clear.enumerated() where line.count > 1 {
            var parts = Array(feature[n].parts.prefix(1))
            // A piece at the border can be in both. What one of them only guesses, the next one knows.
            for period in line {
                let next = period[n].parts.dropFirst()
                if let a = parts.last, let b = next.first, (a.url, a.isHead) == (b.url, b.isHead), a.range == b.range { parts.removeLast() }
                parts += next
            }
            representations[i].parts = parts
        }
        isPartial = lengths.reduce(0, +) * 0.9 > duration
        duration = duration.within(0...Self.longest)
    }

    /// What there is in one period.
    /// - Parameter room: for how many pieces. A manifest that is made to cause trouble must not fill up the memory.
    private static func read(_ period: XMLElement, lasting duration: Double, _ root: URL, _ room: inout Int) -> [Representation] {
        var representations: [Representation] = []
        let periodBase = Self.base(period, root)
        for set in period.all("AdaptationSet") {
            let setBase = Self.base(set, periodBase), roles = Set((set.all("Role") + set.all("Accessibility")).compactMap { $0.value("value")?.lowercased() })
            for r in set.all("Representation") where room > 0 {
                func inherited(_ name: String) -> String? { r.value(name) ?? set.value(name) }
                let mime = inherited("mimeType") ?? ""
                let type = set.value("contentType") ?? mime
                let codecs = inherited("codecs")
                let kind: Representation.Kind = type.hasPrefix("video") ? .video : type.hasPrefix("audio") ? .audio : .other
                guard kind != .other else { continue }
                var item = Representation(
                    id: r.value("id") ?? "\(representations.count)", kind: kind, mime: mime, codecs: codecs,
                    bandwidth: (Int(r.value("bandwidth") ?? "") ?? 0).clamped(to: 0...10_000_000_000), width: inherited("width").flatMap(Int.init),
                    height: inherited("height").flatMap(Int.init), frameRate: inherited("frameRate").flatMap(Self.fraction),
                    language: set.value("lang"), standing: !roles.isDisjoint(with: Self.extras) ? 0 : roles.contains("main") ? 2 : 1, channels: Self.channels((r.all("AudioChannelConfiguration") + set.all("AudioChannelConfiguration")).first?.value("value")),
                    isProtected: [period.parent as? XMLElement, period, set, r].contains { $0?.all("ContentProtection").isEmpty == false }, parts: [])
                let baseURL = Self.base(r, setBase)
                let levels = [period, set, r]
                if levels.contains(where: { !$0.all("SegmentTemplate").isEmpty }) {
                    item.parts = Self.template(levels, item: item, base: baseURL, duration: duration)
                } else if let list = levels.reversed().compactMap({ $0.all("SegmentList").first }).first {
                    item.parts = Self.list(list, base: baseURL)
                } else {
                    item.singleFile = baseURL
                }
                func attribute(_ name: String) -> Double? { levels.reversed().lazy.compactMap { ($0.all("SegmentTemplate").first ?? $0.all("SegmentList").first)?.value(name) }.first.flatMap(Double.init) }
                item.begin = (attribute("presentationTimeOffset") ?? 0).within(0...1e18) / (attribute("timescale") ?? 1).within(1...1e12)
                room -= item.parts.count
                representations.append(item)
            }
        }
        return representations
    }

    /// Vimeo says the same things in a format of its own. The beginning of each track is written right into it.
    private mutating func readVimeo(_ data: Data, _ base: URL) throws {
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any], top["video"] is [Any] || top["audio"] is [Any] else { throw DownloadError.unsupported("This playlist couldn’t be understood.") }
        func place(_ path: Any?, _ parent: URL) -> URL { (path as? String).flatMap { $0.isEmpty ? nil : URL(string: $0, relativeTo: parent)?.absoluteURL } ?? parent }
        let root = place(top["base_url"], base)
        for (key, kind) in [("video", Representation.Kind.video), ("audio", .audio)] {
            for t in (top[key] as? [[String: Any]] ?? []).prefix(200) {
                func number(_ name: String) -> Double? { (t[name] as? NSNumber)?.doubleValue }
                guard let id = t["id"] as? String, let segments = t["segments"] as? [[String: Any]] else { continue }
                let folder = place(t["base_url"], root)
                var parts: [StreamPlan.Part] = [], size = 0.0
                if let start = (t["init_segment"] as? String).flatMap({ Data(base64Encoded: $0) }), !start.isEmpty { parts.append(.init(url: folder, bytes: start, isHead: true)) }
                else if let start = t["init_segment_url"] as? String, !start.isEmpty { parts.append(.init(url: place(start, folder), isHead: true)) }
                for s in segments.prefix(200_000) {
                    guard let path = s["url"] as? String, !path.isEmpty else { continue }
                    let from = (s["start"] as? NSNumber)?.doubleValue ?? 0, to = (s["end"] as? NSNumber)?.doubleValue ?? 0
                    parts.append(.init(url: place(path, folder), duration: (to - from).within(0...Self.longest)))
                    size += ((s["size"] as? NSNumber)?.doubleValue ?? 0).within(0...1e15)
                }
                guard parts.count > 1 else { continue }
                let length = (number("duration") ?? 0).within(0...Self.longest)
                duration = max(duration, length)
                // The sizes of the pieces say more than the bitrate does.
                let rate = size > 0 && length > 0 ? size * 8 / length : number("avg_bitrate") ?? number("bitrate") ?? 0
                representations.append(Representation(id: id, kind: kind, mime: t["mime_type"] as? String ?? "video/mp4", codecs: t["codecs"] as? String, bandwidth: Int(rate.within(0...1e10)),
                                                      width: number("width").map { Int($0.within(0...100_000)) }, height: number("height").map { Int($0.within(0...100_000)) }, frameRate: number("framerate")?.within(0...1000),
                                                      language: nil, isProtected: false, parts: parts))
            }
        }
        guard !representations.isEmpty else { throw DownloadError.unsupported("This playlist is empty.") }
    }

    var video: [Representation] { representations.filter { $0.kind == .video } }

    /// The best audio to go with a video. Nil if there is none that could be joined with it: that takes the same kind of file,
    /// or ffmpeg.
    func bestAudio(for v: Representation?) -> Representation? {
        let all = representations.filter { $0.kind == .audio && !$0.isProtected }, fitting = all.filter { v == nil || $0.mime.contains("webm") == v!.mime.contains("webm") }
        let list = fitting.isEmpty && Tool.find("ffmpeg") != nil ? all : fitting
        // The film's own language is that of the main sound, or else of the first. The highest bitrate can be that of a dub by chance, so it only decides in the
        // end. Surround sound is three times the size, and some players can't play it at all.
        let language = list.max { $0.standing < $1.standing }?.language
        func rank(_ r: Representation) -> (Int, Int, Int, Int) { (min(r.standing, 1), r.language == language ? 1 : 0, r.channels <= 2 ? 1 : 0, r.bandwidth) }
        return list.max { rank($0) < rank($1) }
    }

    /// What isn't simply the sound of the film. The numbers stand for help for those who see or hear badly, and for commentaries.
    private static let extras: Set<String> = ["dub", "commentary", "description", "alternate", "supplementary", "enhanced-audio-intelligibility", "emergency", "karaoke", "1", "2", "3", "4", "5"]

    /// Dolby has four digits, with a bit for each loudspeaker. Everybody else has a small number.
    private static func channels(_ s: String?) -> Int { s.flatMap { $0.count == 4 ? Int($0, radix: 16)?.nonzeroBitCount : Int($0) } ?? 2 }

    // MARK: Segments

    private static func template(_ levels: [XMLElement], item: Representation, base: URL, duration: Double) -> [StreamPlan.Part] {
        let templates = levels.compactMap { $0.all("SegmentTemplate").first }
        func attribute(_ name: String) -> String? { templates.reversed().lazy.compactMap { $0.value(name) }.first }
        let timescale = (Double(attribute("timescale") ?? "") ?? 1).within(1...1e12)
        let first = (Int(attribute("startNumber") ?? "") ?? 1).clamped(to: 0...(1 << 60))
        /// Times are added up, so they have to stay well away from the largest number there is.
        func time(_ s: String?) -> Int64? { s.flatMap { Int64($0) }?.clamped(to: 0...(1 << 60)) }
        let most = 200_000
        guard let media = attribute("media") else { return [] }

        func expand(_ pattern: String, number: Int, time: Int64) -> URL? {
            var out = "", rest = pattern[...]
            while let a = rest.firstIndex(of: "$") {
                out += rest[..<a]
                guard let b = rest[rest.index(after: a)...].firstIndex(of: "$") else { break }
                let token = String(rest[rest.index(after: a)..<b])
                let pieces = token.split(separator: "%", maxSplits: 1)
                let width = pieces.count > 1 ? (Int(pieces[1].dropLast().drop { $0 == "0" }) ?? 0).clamped(to: 0...20) : 0
                func pad(_ n: Int64) -> String { let s = String(n); return String(repeating: "0", count: max(0, width - s.count)) + s }
                switch pieces.first.map(String.init) ?? "" {
                case "": out += "$"
                case "RepresentationID": out += item.id
                case "Bandwidth": out += pad(Int64(item.bandwidth))
                case "Number": out += pad(Int64(number))
                case "Time": out += pad(time)
                default: out += "$\(token)$"
                }
                rest = rest[rest.index(after: b)...]
            }
            return URL(string: out + rest, relativeTo: base)?.absoluteURL
        }

        var parts: [StreamPlan.Part] = []
        if let start = attribute("initialization"), let url = expand(start, number: 0, time: 0) { parts.append(.init(url: url, isHead: true)) }
        // For a computer, 18.018 / 2.002 is a little more than 9. But no piece lasts only a few milliseconds.
        let seconds = duration - 0.005
        /// Sound and picture rarely end at the same moment, so there may be no last piece if there would be hardly any film in it. With more, it is missed.
        func isGuess(from begin: Double, lasting length: Double) -> Bool { seconds - begin < min(0.5, length / 2) }

        if let timeline = templates.reversed().compactMap({ $0.all("SegmentTimeline").first }).first {
            var now: Int64 = 0, number = first
            let entries = timeline.all("S"), start = time(attribute("presentationTimeOffset")) ?? 0
            let end = (Int64(checked: (seconds * timescale).rounded(.up)) ?? 0).plus(start)
            for (i, s) in entries.enumerated() {
                if let t = time(s.value("t")) { now = t }
                guard let d = time(s.value("d")), d > 0 else { continue }
                var repeats = Int(s.value("r") ?? "") ?? 0
                let isOpen = repeats < 0 && i + 1 == entries.count
                if repeats < 0 { // "until the next entry"
                    let until = i + 1 < entries.count ? time(entries[i + 1].value("t")) ?? end : end
                    repeats = max(0, Int(until.plus(-now) / d + (until.plus(-now) % d > 0 ? 1 : 0)) - 1)
                }
                for n in 0...min(repeats, most) where parts.count < most {
                    if let url = expand(media, number: number, time: now) { parts.append(.init(url: url, duration: Double(d) / timescale, isGuess: isOpen && n == repeats && isGuess(from: Double(now.plus(-start)) / timescale, lasting: Double(d) / timescale))) }
                    now = now.plus(d); number += 1
                }
            }
        } else if let d = attribute("duration").flatMap(Double.init)?.within(0...1e12), d > 0 {
            let length = d / timescale, count = duration > 0 ? Int((seconds / length).rounded(.up).within(1...Double(most))) : 0
            for i in 0..<count {
                if let url = expand(media, number: first + i, time: Int64(Double(i) * d)) { parts.append(.init(url: url, duration: length, isGuess: i == count - 1 && isGuess(from: Double(i) * length, lasting: length))) }
            }
        }
        return parts
    }

    private static func list(_ list: XMLElement, base: URL) -> [StreamPlan.Part] {
        func range(_ s: String?) -> Range<Int64>? {
            guard let p = s?.split(separator: "-"), p.count == 2, let a = Int64(p[0]), let b = Int64(p[1]), b >= a, b < 1 << 60 else { return nil }
            return byteRange(a, b - a + 1)
        }
        var parts: [StreamPlan.Part] = []
        if let i = list.all("Initialization").first {
            let url = i.value("sourceURL").flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } ?? base
            parts.append(.init(url: url, range: range(i.value("range")), isHead: true))
        }
        let length = ((Double(list.value("duration") ?? "") ?? 0) / (Double(list.value("timescale") ?? "") ?? 1)).within(0...longest)
        for s in list.all("SegmentURL") {
            let url = s.value("media").flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } ?? base
            parts.append(.init(url: url, range: range(s.value("mediaRange")), duration: length))
        }
        return parts
    }

    // MARK: Small parsers

    private static func base(_ e: XMLElement, _ parent: URL) -> URL {
        guard let text = e.all("BaseURL").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return parent }
        return URL(string: text, relativeTo: parent)?.absoluteURL ?? parent
    }

    private static func fraction(_ s: String) -> Double? {
        let p = s.split(separator: "/").compactMap { Double($0) }
        return (p.count == 2 && p[1] > 0 ? p[0] / p[1] : p.first)?.within(0...1000)
    }

    /// No video lasts longer than a year.
    private static let longest = 366.0 * 86400

    /// "PT1H2M3.5S" → 3723.5
    static func seconds(_ s: String?) -> Double? {
        guard let s, s.hasPrefix("P") else { return nil }
        var total = 0.0, number = "", inTime = false
        for ch in s.dropFirst() {
            if ch.isNumber || ch == "." { number.append(ch); continue }
            if ch == "T" { inTime = true; continue }
            let n = Double(number) ?? 0
            number = ""
            switch ch {
            case "D": total += n * 86400
            case "H": total += n * 3600
            case "M": total += inTime ? n * 60 : n * 30 * 86400
            case "S": total += n
            default: break
            }
        }
        return total.within(0...longest)
    }
}

private extension XMLElement {
    func value(_ name: String) -> String? { attribute(forName: name)?.stringValue }
    func all(_ name: String) -> [XMLElement] { (children ?? []).compactMap { $0 as? XMLElement }.filter { $0.localName == name } }
}

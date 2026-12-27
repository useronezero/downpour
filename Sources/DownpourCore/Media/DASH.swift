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
        public var isProtected: Bool
        var parts: [StreamPlan.Part]
        /// The whole track is a single file, so it can be fetched in byte ranges.
        var singleFile: URL?
    }

    public var representations: [Representation] = []
    public var duration: Double = 0
    public var isLive = false

    public init(_ data: Data, base: URL) throws {
        guard let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              let mpd = document.rootElement(), mpd.localName == "MPD" else {
            throw DownloadError.unsupported("That isn't a DASH manifest.")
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
            if i + 1 < periods.count, let next = starts[i + 1] { return next - start }
            return max(0, (total ?? 0) - start)
        }
        // Extra periods are nearly always adverts, so take the main feature.
        let main = lengths.indices.max { lengths[$0] < lengths[$1] }!
        let period = periods[main]
        duration = lengths[main]
        let periodBase = Self.base(period, root)

        for set in period.all("AdaptationSet") {
            let setBase = Self.base(set, periodBase)
            for r in set.all("Representation") {
                func inherited(_ name: String) -> String? { r.value(name) ?? set.value(name) }
                let mime = inherited("mimeType") ?? ""
                let type = set.value("contentType") ?? mime
                let codecs = inherited("codecs")
                let kind: Representation.Kind = type.hasPrefix("video") ? .video : type.hasPrefix("audio") ? .audio : .other
                guard kind != .other else { continue }
                var item = Representation(
                    id: r.value("id") ?? "\(representations.count)", kind: kind, mime: mime, codecs: codecs,
                    bandwidth: Int(r.value("bandwidth") ?? "") ?? 0, width: inherited("width").flatMap(Int.init),
                    height: inherited("height").flatMap(Int.init), frameRate: inherited("frameRate").flatMap(Self.fraction),
                    language: set.value("lang"),
                    isProtected: !set.all("ContentProtection").isEmpty || !r.all("ContentProtection").isEmpty, parts: [])
                let baseURL = Self.base(r, setBase)
                let levels = [period, set, r]
                if levels.contains(where: { !$0.all("SegmentTemplate").isEmpty }) {
                    item.parts = Self.template(levels, item: item, base: baseURL, duration: duration)
                } else if let list = levels.reversed().compactMap({ $0.all("SegmentList").first }).first {
                    item.parts = Self.list(list, base: baseURL)
                } else {
                    item.singleFile = baseURL
                }
                representations.append(item)
            }
        }
        guard !representations.isEmpty else { throw DownloadError.unsupported("This manifest has no video in it.") }
    }

    var video: [Representation] { representations.filter { $0.kind == .video } }

    /// The best audio to go with a video: same container family first, then quality.
    func bestAudio(for v: Representation?) -> Representation? {
        let family = v.map { $0.mime.contains("webm") ? "webm" : "mp4" }
        return representations.filter { $0.kind == .audio }.max { a, b in
            let fa = family == nil || a.mime.contains(family!), fb = family == nil || b.mime.contains(family!)
            return fa != fb ? !fa : a.bandwidth < b.bandwidth
        }
    }

    // MARK: Segments

    private static func template(_ levels: [XMLElement], item: Representation, base: URL, duration: Double) -> [StreamPlan.Part] {
        let templates = levels.compactMap { $0.all("SegmentTemplate").first }
        func attribute(_ name: String) -> String? { templates.reversed().lazy.compactMap { $0.value(name) }.first }
        let timescale = Double(attribute("timescale") ?? "") ?? 1
        let first = Int(attribute("startNumber") ?? "") ?? 1
        guard let media = attribute("media") else { return [] }

        func expand(_ pattern: String, number: Int, time: Int64) -> URL? {
            var out = "", rest = pattern[...]
            while let a = rest.firstIndex(of: "$") {
                out += rest[..<a]
                guard let b = rest[rest.index(after: a)...].firstIndex(of: "$") else { break }
                let token = String(rest[rest.index(after: a)..<b])
                let pieces = token.split(separator: "%", maxSplits: 1)
                let width = pieces.count > 1 ? Int(pieces[1].dropLast().drop { $0 == "0" }) ?? 0 : 0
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
        if let start = attribute("initialization"), let url = expand(start, number: 0, time: 0) { parts.append(.init(url: url)) }

        if let timeline = templates.reversed().compactMap({ $0.all("SegmentTimeline").first }).first {
            var time: Int64 = 0, number = first
            let entries = timeline.all("S")
            let end = Int64((duration * timescale).rounded(.up)) + (Int64(attribute("presentationTimeOffset") ?? "") ?? 0)
            for (i, s) in entries.enumerated() {
                if let t = s.value("t").flatMap(Int64.init) { time = t }
                guard let d = s.value("d").flatMap(Int64.init), d > 0 else { continue }
                var repeats = Int(s.value("r") ?? "") ?? 0
                if repeats < 0 { // "until the next entry"
                    let until = i + 1 < entries.count ? entries[i + 1].value("t").flatMap(Int64.init) ?? end : end
                    repeats = max(0, Int((until - time + d - 1) / d) - 1)
                }
                for _ in 0...min(repeats, 200_000) {
                    if let url = expand(media, number: number, time: time) { parts.append(.init(url: url, duration: Double(d) / timescale)) }
                    time += d; number += 1
                }
            }
        } else if let d = attribute("duration").flatMap(Double.init), d > 0 {
            let length = d / timescale
            let count = min(200_000, Int((duration / length).rounded(.up)))
            for i in 0..<count {
                if let url = expand(media, number: first + i, time: Int64(Double(i) * d)) { parts.append(.init(url: url, duration: length)) }
            }
        }
        return parts
    }

    private static func list(_ list: XMLElement, base: URL) -> [StreamPlan.Part] {
        func range(_ s: String?) -> Range<Int64>? {
            guard let p = s?.split(separator: "-"), p.count == 2, let a = Int64(p[0]), let b = Int64(p[1]), b >= a else { return nil }
            return a..<(b + 1)
        }
        var parts: [StreamPlan.Part] = []
        if let i = list.all("Initialization").first {
            let url = i.value("sourceURL").flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } ?? base
            parts.append(.init(url: url, range: range(i.value("range"))))
        }
        let length = (Double(list.value("duration") ?? "") ?? 0) / (Double(list.value("timescale") ?? "") ?? 1)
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
        return p.count == 2 && p[1] > 0 ? p[0] / p[1] : p.first
    }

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
        return total
    }
}

private extension XMLElement {
    func value(_ name: String) -> String? { attribute(forName: name)?.stringValue }
    func all(_ name: String) -> [XMLElement] { (children ?? []).compactMap { $0 as? XMLElement }.filter { $0.localName == name } }
}

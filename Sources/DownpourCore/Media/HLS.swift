import Foundation

/// An HTTP Live Streaming playlist (RFC 8216), either a list of qualities or a list of segments.
public struct HLSPlaylist {
    public struct Variant: Equatable {
        public var url: URL
        public var bandwidth: Int
        public var width: Int?
        public var height: Int?
        public var frameRate: Double?
        public var codecs: String?
        public var audioGroup: String?

        var isAudioOnly: Bool {
            guard height == nil, let codecs, !codecs.isEmpty else { return false }
            return codecs.split(separator: ",").allSatisfy { c in
                ["mp4a", "ac-3", "ec-3", "opus", "flac", "alac"].contains { c.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix($0) }
            }
        }
    }

    public struct Rendition: Equatable {
        public var group: String
        public var name: String
        public var language: String?
        public var url: URL?
        public var isDefault: Bool
        var channels = 2
    }

    public struct Key: Hashable {
        public var url: URL
        public var iv: Data?
        var method: PieceCipher.Method
    }

    public struct Map: Hashable {
        public var url: URL
        public var range: Range<Int64>?
        public var key: Key?
    }

    public struct Segment: Equatable {
        public var url: URL
        public var duration: Double
        public var range: Range<Int64>?
        public var key: Key?
        public var map: Map?
        public var sequence: Int
        /// Something else begins here: an advert, or the film after it. Its clock can be another one.
        public var isTurn = false

        public static func == (a: Segment, b: Segment) -> Bool { a.url == b.url && a.range == b.range && a.sequence == b.sequence }
    }

    public var variants: [Variant] = []
    public var audio: [Rendition] = []
    public var segments: [Segment] = []
    public var isLive = false
    /// Some of it is encrypted, and only a DRM system has the key. The standard's own ways have one that everybody gets.
    public var isProtected = false

    public var isMaster: Bool { !variants.isEmpty }
    public var duration: Double { segments.reduce(0) { $0 + $1.duration } }

    public init(_ text: String, base: URL) throws {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first?.replacingOccurrences(of: "\u{FEFF}", with: "").hasPrefix("#EXTM3U") == true else {
            throw DownloadError.unsupported("That isn’t a video playlist.")
        }
        func resolve(_ s: String) -> URL? { Links.url(s, relativeTo: base) }

        var pendingVariant: Variant?
        var duration = 0.0
        var pendingRange: (length: Int64, offset: Int64?)?
        var rangeEnd: [URL: Int64] = [:]
        var sequence = 0
        // Lines without a piece between them offer the same key to different systems. One we can use is enough. Together, they take
        // the place of those before. `session` has the same for lines that only announce keys.
        var key: Key?, isLocked = false, isNew = true, session = Set<Bool>()
        var map: Map?
        var isTurn = false
        var ended = false
        var isVOD = false

        func settle() { isProtected = isProtected || isLocked && key == nil; isNew = true }

        for line in lines {
            if !line.hasPrefix("#") {
                guard !line.isEmpty, let url = resolve(line) else { continue }
                if var v = pendingVariant {
                    v.url = url
                    variants.append(v)
                    pendingVariant = nil
                    continue
                }
                var range: Range<Int64>?
                if let r = pendingRange {
                    range = DownpourCore.byteRange(r.offset ?? rangeEnd[url] ?? 0, r.length)
                    guard let range else { throw DownloadError.unsupported("This playlist makes no sense.") }
                    rangeEnd[url] = range.upperBound
                }
                // Two seconds each would be more than four days.
                guard segments.count < 200_000 else { throw DownloadError.unsupported("This playlist is too long.") }
                settle()
                segments.append(Segment(url: url, duration: duration, range: range, key: key, map: map, sequence: sequence, isTurn: isTurn))
                sequence += 1
                isTurn = false
                duration = 0
                pendingRange = nil
                continue
            }
            let colon = line.firstIndex(of: ":")
            let tag = colon.map { String(line[..<$0]) } ?? line
            let value = colon.map { String(line[line.index(after: $0)...]) } ?? ""

            switch tag {
            case "#EXT-X-STREAM-INF":
                let a = Self.attributes(value)
                var v = Variant(url: base, bandwidth: (Int(a["AVERAGE-BANDWIDTH"] ?? a["BANDWIDTH"] ?? "") ?? 0).clamped(to: 0...10_000_000_000))
                if let size = a["RESOLUTION"]?.lowercased().split(separator: "x"), size.count == 2 { v.width = Int(size[0]); v.height = Int(size[1]) }
                v.frameRate = a["FRAME-RATE"].flatMap(Double.init)?.within(0...1000)
                v.codecs = a["CODECS"]
                v.audioGroup = a["AUDIO"]
                pendingVariant = v
            case "#EXT-X-MEDIA":
                let a = Self.attributes(value)
                guard a["TYPE"] == "AUDIO" else { break }
                audio.append(Rendition(group: a["GROUP-ID"] ?? "", name: a["NAME"] ?? "", language: a["LANGUAGE"],
                                       url: a["URI"].flatMap(resolve), isDefault: a["DEFAULT"] == "YES", channels: Int(a["CHANNELS"]?.prefix { $0.isNumber } ?? "") ?? 2))
            case "#EXTINF":
                duration = (Double(value.split(separator: ",", omittingEmptySubsequences: false).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? "") ?? 0).within(0...86400)
            case "#EXT-X-BYTERANGE":
                pendingRange = Self.byteRange(value)
            case "#EXT-X-MEDIA-SEQUENCE":
                sequence = (Int(value) ?? 0).clamped(to: 0...(1 << 60))
            case "#EXT-X-KEY", "#EXT-X-SESSION-KEY":
                let a = Self.attributes(value), isNone = a["METHOD"] ?? "NONE" == "NONE", found = Self.key(a, resolve)
                if tag != "#EXT-X-KEY" { if !isNone { session.insert(found != nil) }; break }
                if isNew || isNone { (key, isLocked, isNew) = (nil, false, false) }
                if !isNone { (key, isLocked) = (found ?? key, true) }
            case "#EXT-X-MAP":
                let a = Self.attributes(value)
                guard let url = a["URI"].flatMap(resolve) else { break }
                let r = a["BYTERANGE"].flatMap(Self.byteRange)
                map = Map(url: url, range: r.flatMap { DownpourCore.byteRange($0.offset ?? 0, $0.length) }, key: key.flatMap { $0.method.isInside ? nil : $0 })
            case "#EXT-X-DISCONTINUITY":
                isTurn = true
            case "#EXT-X-PLAYLIST-TYPE":
                isVOD = value == "VOD"
            case "#EXT-X-ENDLIST":
                ended = true
            default: break
            }
        }
        settle()
        if session == [false] { isProtected = true }
        isLive = !segments.isEmpty && !ended && !isVOD
        if segments.isEmpty && variants.isEmpty { throw DownloadError.unsupported("This playlist is empty.") }
    }

    /// Nil unless it is a key that everybody gets, for one of the ways that belong to HLS itself. DRM systems have formats and
    /// addresses of their own.
    private static func key(_ a: [String: String], _ resolve: (String) -> URL?) -> Key? {
        guard let method = a["METHOD"].flatMap(PieceCipher.Method.init), a["KEYFORMAT"] ?? "identity" == "identity", let url = a["URI"].flatMap(resolve), ["http", "https", "data"].contains(url.scheme?.lowercased()) else { return nil }
        return Key(url: url, iv: a["IV"].flatMap(hex), method: method)
    }

    private static func byteRange(_ s: String) -> (length: Int64, offset: Int64?)? {
        let p = s.split(separator: "@")
        guard let n = p.first.flatMap({ Int64($0) }) else { return nil }
        return (n, p.count > 1 ? Int64(p[1]) : nil)
    }

    /// Splits `A=1,B="x,y",C=z`, respecting quotes.
    static func attributes(_ s: String) -> [String: String] {
        var result: [String: String] = [:]
        var key = "", value = "", inKey = true, quoted = false
        for ch in s + "," {
            if inKey {
                if ch == "=" { inKey = false } else if ch != "," { key.append(ch) }
            } else if ch == "\"" {
                quoted.toggle()
            } else if ch == ",", !quoted {
                result[key.trimmingCharacters(in: .whitespaces)] = value
                key = ""; value = ""; inKey = true
            } else { value.append(ch) }
        }
        return result
    }

    static func hex(_ s: String) -> Data? {
        var digits = s.lowercased().hasPrefix("0x") ? String(s.dropFirst(2)) : s
        if digits.count % 2 == 1 { digits = "0" + digits }
        var data = Data()
        var i = digits.startIndex
        while i < digits.endIndex {
            let j = digits.index(i, offsetBy: 2)
            guard let b = UInt8(digits[i..<j], radix: 16) else { return nil }
            data.append(b); i = j
        }
        guard data.count <= 16 else { return nil }
        return Data(repeating: 0, count: 16 - data.count) + data
    }

    /// The best separate audio track for a variant, if its audio isn't already mixed in.
    func audioTrack(for v: Variant) -> URL? { rendition(for: v)?.url }

    private func rendition(for v: Variant) -> Rendition? {
        guard let group = v.audioGroup else { return nil }
        let candidates = audio.filter { $0.group == group }
        return candidates.first(where: \.isDefault) ?? candidates.first
    }

    /// The best sound to have without a picture. How good it is, only the variants say that go with it. If it has no address, it is in the variants
    /// themselves, and one of them may have nothing else in it.
    var soundAlone: URL? {
        func rank(_ v: Variant) -> (Int, Int) { (rendition(for: v)?.channels ?? 2 <= 2 ? 1 : 0, v.bandwidth) }
        let best = variants.max { rank($0) < rank($1) }
        if let url = best.flatMap(audioTrack) ?? variants.filter(\.isAudioOnly).max(by: { $0.bandwidth < $1.bandwidth })?.url { return url }
        // Then the others that do have an address are in another language, or describe the pictures. Only one that is called the same is the same.
        if let own = best.flatMap(rendition) { return audio.first { $0.url != nil && ($0.name, $0.language) == (own.name, own.language) }?.url }
        return audio.first { $0.isDefault && $0.url != nil }?.url ?? audio.first { $0.url != nil }?.url
    }
}

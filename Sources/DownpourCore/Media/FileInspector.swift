import Foundation

extension MediaInspector {
    /// How long a video file lasts and how large its picture is. A player that a script feeds doesn't say which of the
    /// files on a page it shows, but how long that lasts.
    /// - Returns: nothing to choose if it can't be told.
    public static func inspectFile(_ spec: RequestSpec, on page: URL?, proxy: ProxySettings? = nil, leavesOutYouTube: Bool = false) async -> MediaOffer {
        let border = Border(around: page, proxy: proxy, leavesOutYouTube: leavesOutYouTube), fetcher = Fetcher(spec, proxy: proxy, border: border)
        var at: Int64 = 0, size: Int64?
        // Usually the header comes first. Otherwise it is behind the picture and sound, and what comes before says where.
        for _ in 0..<3 {
            guard await border.mayPass(spec.url), let range = byteRange(at, 1 << 16), let (data, http) = try? await fetcher.piece(of: spec.url, range), !data.isEmpty else { break }
            size = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) } ?? size
            switch MP4Header.find(in: data) {
            case .header(let h):
                let choice = MediaChoice(id: spec.url.absoluteString, label: label(height: h.height, width: h.width, fps: nil) ?? "Video", detail: clock(h.seconds), size: size, ext: "mp4", url: spec.url)
                return MediaOffer(choices: [choice], seconds: h.seconds)
            case .further(let bytes):
                at = at.plus(bytes)
                if let size, at >= size { return MediaOffer(choices: []) }
            case .nowhere: return MediaOffer(choices: [])
            }
        }
        return MediaOffer(choices: [])
    }
}

/// What the header of an MP4 file says about all of it.
struct MP4Header: Equatable {
    var seconds: Double
    var width: Int?
    var height: Int?

    enum Place: Equatable { case header(MP4Header), further(Int64), nowhere }

    /// Looks through the beginning of a file, or of the part that begins with a new box.
    static func find(in data: Data) -> Place {
        var at: Int64 = 0
        while at < data.count {
            guard data.count - Int(at) >= 16 else { return at > 0 ? .further(at) : .nowhere }
            guard let b = box(data, Int(at), data.count) else { return .nowhere }
            if b.type == "moov" { return read(data, b.start..<Int(min(Int64(data.count), b.end))).map { .header($0) } ?? .nowhere }
            // Pieces of a stream have no header of their own.
            if b.type == "moof" { return .nowhere }
            at = b.end
        }
        return .further(at)
    }

    private static func read(_ data: Data, _ range: Range<Int>) -> MP4Header? {
        var header: MP4Header?
        each(data, range) { type, inner in
            // It begins with a version. In the second one, times are twice as long. Nothing but ones means that nobody knows.
            let isLong = number(data, inner, 0, 1) == 1
            if type == "mvhd", let scale = number(data, inner, isLong ? 20 : 12, 4), let time = number(data, inner, isLong ? 24 : 16, isLong ? 8 : 4), scale > 0, time > 0, time < 1 << 62, isLong || time < 0xFFFF_FFFF {
                header = MP4Header(seconds: Double(time) / Double(scale))
            }
            if type == "trak" {
                each(data, inner) { type, inner in
                    // The last two numbers are the size, in 65536ths. Sound has none.
                    guard type == "tkhd", let w = number(data, inner, inner.count - 8, 2), let h = number(data, inner, inner.count - 4, 2), w > 0, h > 0 else { return }
                    if h > header?.height ?? 0 { header?.width = Int(w); header?.height = Int(h) }
                }
            }
        }
        return header.flatMap { $0.seconds < 1e8 ? $0 : nil }
    }

    private static func each(_ data: Data, _ range: Range<Int>, _ body: (String, Range<Int>) -> Void) {
        var at = range.lowerBound
        while let b = box(data, at, range.upperBound), b.end > at {
            body(b.type, b.start..<Int(min(Int64(range.upperBound), b.end)))
            guard b.end < range.upperBound else { return }
            at = Int(b.end)
        }
    }

    /// The box that begins at a place: its name, and where its contents begin and end. The end can be far outside of what is there.
    private static func box(_ data: Data, _ at: Int, _ end: Int) -> (type: String, start: Int, end: Int64)? {
        guard let short = number(data, at..<end, 0, 4), let name = number(data, at..<end, 4, 4) else { return nil }
        let type = String(decoding: (0..<4).map { UInt8(truncatingIfNeeded: name >> (24 - 8 * $0)) }, as: UTF8.self)
        // 1 means that the size follows, and 0 that this is the last one.
        let head = short == 1 ? 16 : 8
        guard let size = short == 1 ? number(data, at..<end, 8, 8) : short == 0 ? 1 << 60 : short, size >= head, size <= 1 << 60 else { return nil }
        return at + head <= end ? (type, at + head, Int64(at) + Int64(size)) : nil
    }

    private static func number(_ data: Data, _ range: Range<Int>, _ offset: Int, _ count: Int) -> UInt64? {
        guard offset >= 0, range.lowerBound + offset + count <= range.upperBound else { return nil }
        return data[data.startIndex + range.lowerBound + offset..<data.startIndex + range.lowerBound + offset + count].reduce(0) { $0 << 8 | UInt64($1) }
    }
}

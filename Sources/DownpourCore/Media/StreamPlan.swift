import Foundation

/// Where a download comes from when it isn't simply a file on a server. Saved with the download, so it can
/// be looked up afresh when resuming.
public enum MediaSource: Codable, Equatable, Sendable {
    case hls(playlist: URL, audio: URL?)
    case dash(manifest: URL, video: String?, audio: String?)
    /// A page that the video engine can read. `format` is what to ask for, in yt-dlp's own words.
    case tool(page: URL, format: String, sort: String?, ext: String)
    /// Some of the files in a ZIP archive.
    case zip(entries: [ZipIndex.Entry])
    /// A whole website, to read offline.
    case site(plan: GrabPlan)

    public var isVideo: Bool { switch self { case .hls, .dash, .tool: true; case .zip, .site: false } }
}

/// Everything there is to fetch for a stream, in order.
struct StreamPlan: Equatable {
    struct Key: Equatable, Hashable { var url: URL; var iv: Data }
    struct Part: Equatable {
        var url: URL
        var range: Range<Int64>?
        var key: Key?
        var duration: Double = 0
        /// For one that can only be fetched whole.
        var size: Int64?
        /// The playlist had it in it, so there is nothing to fetch.
        var bytes: Data?
    }
    struct Track: Equatable {
        var isVideo: Bool
        var parts: [Part]
        /// Container of the joined parts: ts, mp4, webm or aac.
        var container: String
        /// For a stretch of a ZIP archive: what to take out of it.
        var entries: [ZipIndex.Entry] = []
        /// Tells this version of the video from others.
        var id = ""
    }

    var tracks: [Track]
    var duration: Double
    /// Who to be when fetching these, if not the one who asked for the page.
    var visitor: RequestSpec?
    var count: Int { tracks.reduce(0) { $0 + $1.parts.count } }
}

/// Small requests: playlists, manifests and keys.
public final class Fetcher: @unchecked Sendable {
    let spec: RequestSpec
    private let session: URLSession

    public init(_ spec: RequestSpec, proxy: ProxySettings? = nil) {
        self.spec = spec
        let jar = URLSessionConfiguration.ephemeral.httpCookieStorage
        spec.fill(jar)
        let c = URLSessionConfiguration.download(jar: jar, proxy: proxy, perHost: 6)
        c.timeoutIntervalForRequest = 20
        session = URLSession(configuration: c, delegate: SessionGuard(spec), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func get(_ url: URL, range: Range<Int64>? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = spec.urlRequest(to: url, range: range.map { "bytes=\($0.lowerBound)-\($0.upperBound - 1)" })
        request.timeoutInterval = 20
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        var last: Error = DownloadError.network("No answer.")
        for attempt in 0..<4 {
            if attempt > 0 { try await Task.sleep(for: .seconds(0.5 * pow(2, Double(attempt - 1)))) }
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw DownloadError.network("Unexpected answer.") }
                if (200..<300).contains(http.statusCode) { return (data, http) }
                last = http.statusCode == 401 ? DownloadError.authRequired(Site(http.url)?.text) : DownloadError.http(http.statusCode)
                if DownloadError(last).isPermanent { throw last }
            } catch let e as DownloadError where e.isPermanent {
                throw e
            } catch {
                try Task.checkCancellation()
                last = DownloadError(error)
            }
        }
        throw last
    }

    /// Exactly these bytes of a file. Gives up on servers that would send all of it instead.
    func piece(of url: URL, _ range: Range<Int64>) async throws -> (Data, HTTPURLResponse) {
        var request = spec.urlRequest(to: url, range: "bytes=\(range.lowerBound)-\(range.upperBound - 1)")
        request.timeoutInterval = 30
        let (body, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw DownloadError.network("Unexpected answer.") }
        guard http.statusCode == 206 else {
            body.task.cancel()
            if http.statusCode == 200 { return (Data(), http) }
            throw DownloadError.http(http.statusCode)
        }
        var data = Data(capacity: range.count)
        for try await byte in body { data.append(byte); if data.count >= range.count { break } }
        return (data, http)
    }

    func text(_ url: URL) async throws -> (String, URL) {
        let (data, http) = try await get(url)
        return (String(decoding: data, as: UTF8.self), http.url ?? url)
    }
}

extension StreamPlan {
    static func make(_ source: MediaSource, using fetcher: Fetcher) async throws -> StreamPlan {
        switch source {
        case .hls(let playlist, let audio):
            async let main = hlsTrack(playlist, isVideo: true, fetcher)
            async let sound = audio == nil ? nil : hlsTrack(audio!, isVideo: false, fetcher)
            let (video, extra) = try await (main, sound)
            return StreamPlan(tracks: [video.0] + (extra.map { [$0.0] } ?? []), duration: video.1)

        case .dash(let manifest, let videoID, let audioID):
            let (data, http) = try await fetcher.get(manifest)
            let mpd = try DASHManifest(data, base: http.url ?? manifest)
            if mpd.isLive { throw DownloadError.unsupported("This is a live stream. Only finished videos can be downloaded.") }
            var tracks: [Track] = []
            for (id, isVideo) in [(videoID, true), (audioID, false)] {
                guard let id, let r = mpd.representations.first(where: { $0.id == id && ($0.kind == .video) == isVideo }) else { continue }
                if r.isProtected { throw DownloadError.protected }
                var parts = r.parts
                if let file = r.singleFile { parts = try await slices(of: file, fetcher) }
                tracks.append(Track(isVideo: isVideo, parts: parts, container: r.mime.contains("webm") ? "webm" : "mp4"))
            }
            guard !tracks.isEmpty, tracks.allSatisfy({ !$0.parts.isEmpty }) else { throw DownloadError.unsupported("This video's manifest couldn't be understood.") }
            return StreamPlan(tracks: tracks, duration: mpd.duration)

        case .zip(let entries):
            return zip(entries, at: fetcher.spec.url)

        case .tool, .site:
            throw DownloadError.unsupported("Not a stream.")
        }
    }

    /// Files that lie next to each other in the archive are fetched as one stretch.
    static func zip(_ entries: [ZipIndex.Entry], at url: URL) -> StreamPlan {
        var tracks: [Track] = []
        for e in entries.sorted(by: { $0.offset < $1.offset }) {
            if let last = tracks.last, last.entries.last!.end == e.offset { tracks[tracks.count - 1].entries.append(e) }
            else { tracks.append(Track(isVideo: false, parts: [], container: "zip", entries: [e])) }
        }
        for i in tracks.indices {
            tracks[i].parts = slices(tracks[i].entries.first!.offset..<tracks[i].entries.last!.end, of: url)
        }
        return StreamPlan(tracks: tracks, duration: 0)
    }

    static func hlsTrack(_ url: URL, isVideo: Bool, _ fetcher: Fetcher) async throws -> (Track, Double) {
        let (text, base) = try await fetcher.text(url)
        var list = try HLSPlaylist(text, base: base)
        if list.isMaster, let best = list.variants.max(by: { $0.bandwidth < $1.bandwidth }) {
            let (inner, innerBase) = try await fetcher.text(best.url)
            list = try HLSPlaylist(inner, base: innerBase)
        }
        if list.isProtected { throw DownloadError.protected }
        if list.isLive { throw DownloadError.unsupported("This is a live stream. Only finished videos can be downloaded.") }

        var parts: [Part] = []
        var currentMap: HLSPlaylist.Map?
        for s in list.segments {
            if let map = s.map, map != currentMap {
                parts.append(Part(url: map.url, range: map.range, key: map.key.flatMap { k in k.iv.map { Key(url: k.url, iv: $0) } }))
                currentMap = map
            }
            // Without an explicit IV, the segment's sequence number is used.
            let key = s.key.map { k -> Key in
                var iv = Data(repeating: 0, count: 8)
                withUnsafeBytes(of: UInt64(s.sequence).bigEndian) { iv.append(contentsOf: $0) }
                return Key(url: k.url, iv: k.iv ?? iv)
            }
            parts.append(Part(url: s.url, range: s.range, key: key, duration: s.duration))
        }
        let ext = list.segments.first?.url.pathExtension.lowercased() ?? ""
        let container = currentMap != nil ? "mp4" : ["aac", "mp3", "ac3", "vtt"].contains(ext) ? ext : "ts"
        return (Track(isVideo: isVideo, parts: parts, container: container), list.duration)
    }

    /// Cuts a single large file into pieces, so it can be fetched over several connections.
    static func slices(of address: URL, _ fetcher: Fetcher) async throws -> [Part] {
        let (_, http) = try await fetcher.piece(of: address, 0..<1)
        // YouTube, for one, first sends everybody on to another server. Once is enough.
        let url = http.url ?? address
        guard http.statusCode == 206, let total = ContentRange(http.value(forHTTPHeaderField: "Content-Range"))?.total else {
            return [Part(url: url, size: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init).flatMap { $0 > 0 ? $0 : nil })]
        }
        return slices(0..<total, of: url)
    }

    private static func slices(_ whole: Range<Int64>, of url: URL) -> [Part] {
        let size: Int64 = 4 << 20
        return stride(from: whole.lowerBound, to: whole.upperBound, by: Int(size)).map { Part(url: url, range: $0..<min(whole.upperBound, $0 + size)) }
    }
}

import Foundation

/// Where a download comes from when it isn't simply a file on a server. Saved with the download, so it can
/// be looked up afresh when resuming.
public enum MediaSource: Codable, Equatable, Sendable {
    case hls(playlist: URL, audio: URL?)
    case dash(manifest: URL, video: String?, audio: String?)
    /// A page that the video engine can read. `format` names the very files that were on offer, such as "137+140", or is
    /// empty if nobody has asked yet. `quality` is what to look for if they are gone: "p1080", "audio" or "best" as in the
    /// menu, or "max1080" for the best there is up to that.
    case tool(page: URL, format: String, quality: String?, ext: String)
    /// Some of the files in a ZIP archive.
    case zip(entries: [ZipIndex.Entry])
    /// A whole website, to read offline.
    case site(plan: GrabPlan)
    /// Something that a link service gets for the user: from a file host, or a torrent.
    case service(order: ServiceOrder)

    public var isVideo: Bool { switch self { case .hls, .dash, .tool: true; case .zip, .site, .service: false } }
    /// The addresses come from a browser. Once they have expired, only the browser can get new ones.
    public var needsBrowser: Bool { switch self { case .hls, .dash: true; default: false } }
}

/// Everything there is to fetch for a stream.
struct StreamPlan: Equatable {
    struct Key: Equatable, Hashable { var url: URL; var iv: Data; var method: PieceCipher.Method }
    struct Part: Equatable {
        var url: URL
        var range: Range<Int64>?
        var key: Key?
        var duration: Double = 0
        /// The playlist had it in it, so there is nothing to fetch.
        var bytes: Data?
        /// Nobody has said how many pieces there are. Going by how long it all lasts there should be this one, but it may not exist.
        var isGuess = false
        /// Says how to read what follows, which is worth nothing without it.
        var isHead = false
        /// The playlist says that something else begins here: an advert, or the film after it.
        var isTurn = false
    }
    struct Track: Equatable {
        var isVideo: Bool
        /// How to ask for it, with cookies and headers of its own. If it is an ordinary file, this is where it is.
        var request: RequestSpec
        /// What it is made of. Nil for an ordinary file. Empty if only yt-dlp knows.
        var parts: [Part]?
        /// Container of the whole: ts, mp4, webm or aac.
        var container: String
        /// For a stretch of a ZIP archive: what to take out of it.
        var entries: [ZipIndex.Entry] = []
        /// Tells this version of the video from others.
        var id = ""
        /// About how many bytes, if anybody knows.
        var size: Int64?
        /// The most to ask for at a time. YouTube is slow for those who want more.
        var largestRequest: Int64?

        /// For its files while it is being fetched. The site has a say in the id.
        var name: String { (isVideo ? "picture" : entries.isEmpty ? "sound" : "stretch") + "-" + id.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }.prefix(60) }
    }

    var tracks: [Track]
    /// Of the one file there is, only the sound is wanted.
    var isSoundOnly = false
    /// False for what Downpour leaves to yt-dlp.
    var isOurs = true
    /// For a page: what was chosen, for the next time.
    var format = "", quality = ""
    /// Which of the videos on the page this is.
    var item = 1
    /// What the site calls the video.
    var title: String?
    /// What the user should know, because they had chosen something else.
    var note: String?
    /// It was looked up once more, because somebody had been turned away.
    var isRenewed = false
}

/// Small requests: playlists, manifests and keys.
public final class Fetcher: @unchecked Sendable {
    let spec: RequestSpec
    private let border: Border?
    private let session: URLSession
    /// The cookies that servers have handed out since.
    private let given: Cookies
    /// No playlist is anywhere near as long.
    private static let most = 32 << 20

    public convenience init(_ spec: RequestSpec, proxy: ProxySettings? = nil) { self.init(spec, proxy: proxy, border: nil) }

    /// - Parameter border: for what a page has named, rather than the user.
    init(_ spec: RequestSpec, proxy: ProxySettings? = nil, border: Border?) {
        self.spec = spec
        self.border = border
        let jar = URLSessionConfiguration.ephemeral.httpCookieStorage
        spec.fill(jar)
        let c = URLSessionConfiguration.download(jar: jar, proxy: proxy, perHost: 6)
        c.timeoutIntervalForRequest = 20
        // For servers that send a byte now and then.
        c.timeoutIntervalForResource = 600
        let given = Cookies(RequestSpec(url: spec.url)), watch: SessionGuard = border.map { Guide(spec, $0, given) } ?? Collector(spec, given)
        self.given = given
        session = URLSession(configuration: c, delegate: watch, delegateQueue: nil)
    }

    /// Whoever asks for what a playlist names. Some servers only let those in who bring along the cookie that came with it.
    var visitor: RequestSpec {
        var r = spec
        r.cookies += given.all.map { BrowserCookie(name: $0.name, value: $0.value, domain: $0.domain, path: $0.path, secure: $0.isSecure, hostOnly: !$0.domain.hasPrefix(".")) }
        return r
    }

    deinit { session.invalidateAndCancel() }

    func get(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        if let border, await !border.mayPass(url) { throw DownloadError.unsupported("This leads into your own network, and the page is somewhere else.") }
        var request = spec.urlRequest(to: url)
        request.timeoutInterval = 20
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        var last: Error = DownloadError.network("No answer.")
        for attempt in 0..<4 {
            if attempt > 0 { try await Task.sleep(for: .seconds(0.5 * pow(2, Double(attempt - 1)))) }
            do {
                let (body, http) = try await open(request)
                defer { body.task.cancel() }
                if (200..<300).contains(http.statusCode) { return (try await read(body, upTo: Self.most + 1, orThrow: true), http) }
                last = http.statusCode == 401 && http.value(forHTTPHeaderField: "WWW-Authenticate") != nil ? DownloadError.authRequired(Site(http.url)?.text) : DownloadError.http(http.statusCode)
                if DownloadError(last).isPermanent { throw last }
                // A redirect that wasn't followed leads somewhere it mustn't.
                if (300..<400).contains(http.statusCode) { throw DownloadError.unsupported("This leads to a place where the page has no business.") }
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
        let (body, http) = try await open(request)
        defer { body.task.cancel() }
        guard http.statusCode == 206 || http.statusCode == 200 else { throw DownloadError.http(http.statusCode) }
        return (http.statusCode == 200 ? Data() : try await read(body, upTo: range.count), http)
    }

    func text(_ url: URL) async throws -> (String, URL) {
        let (data, http) = try await get(url)
        return (String(decoding: data, as: UTF8.self), http.url ?? url)
    }

    private func open(_ request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let (body, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw DownloadError.network("Unexpected answer.") }
        given.keep(from: http, by: nil)
        return (body, http)
    }

    private func read(_ body: URLSession.AsyncBytes, upTo most: Int, orThrow: Bool = false) async throws -> Data {
        var bytes: [UInt8] = []
        for try await byte in body {
            bytes.append(byte)
            if bytes.count >= most { if orThrow { throw DownloadError.unsupported("This playlist is too long.") }; break }
        }
        return Data(bytes)
    }
}

/// Also keeps the cookies that somebody hands out on the way.
private final class Collector: SessionGuard, @unchecked Sendable {
    private let cookies: Cookies
    init(_ spec: RequestSpec, _ cookies: Cookies) { self.cookies = cookies; super.init(spec) }

    override func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        cookies.keep(from: response, by: nil)
        super.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
    }
}

extension StreamPlan {
    static func make(_ source: MediaSource, as visitor: RequestSpec, isFresh: Bool = false, proxy: ProxySettings?) async throws -> StreamPlan {
        let fetcher = Fetcher(visitor, proxy: proxy)
        do {
            switch source {
            case .hls(let playlist, let audio):
                func look() async throws -> [Track] {
                    async let picture = hlsTrack(playlist, isVideo: true, fetcher)
                    async let sound = audio == nil ? nil : hlsTrack(audio!, isVideo: false, fetcher)
                    return try await [picture] + (sound.map { [$0] } ?? [])
                }
                var tracks: [Track]
                do { tracks = try await look() } catch let e as DownloadError {
                    // The overview that names them may hand out a cookie for them.
                    let before = fetcher.visitor
                    guard [.http(401), .http(403)].contains(e), visitor.url != playlist, (try? await fetcher.get(visitor.url)) != nil, fetcher.visitor != before else { throw e }
                    tracks = try await look()
                }
                // Both bring along the same, or their pieces wouldn't be fetched side by side.
                let who = fetcher.visitor
                for i in tracks.indices { tracks[i].request = who }
                return StreamPlan(tracks: tracks)

            case .dash(let manifest, let video, let audio):
                let (data, http) = try await fetcher.get(manifest), mpd = try DASHManifest(data, base: http.url ?? manifest), visitor = fetcher.visitor
                if mpd.isLive { throw DownloadError.unsupported("This is a live stream. Only finished videos can be downloaded.") }
                let tracks = try [(video, true), (audio, false)].compactMap { id, isVideo -> Track? in
                    guard let id else { return nil }
                    guard let r = mpd.representations.first(where: { $0.id == id && ($0.kind == .video) == isVideo }) else { throw gone }
                    if r.isProtected { throw DownloadError.protected }
                    return Track(isVideo: isVideo, request: r.singleFile.map(visitor.fetching) ?? visitor, parts: r.singleFile == nil ? r.parts : nil, container: r.mime.contains("webm") ? "webm" : "mp4", id: id,
                                 size: Int64(checked: Double(r.bandwidth) / 8 * mpd.duration).flatMap { $0 > 0 ? $0 : nil })
                }
                guard !tracks.isEmpty, tracks.allSatisfy({ $0.parts?.isEmpty != true }) else { throw DownloadError.unsupported("This video’s manifest couldn’t be understood.") }
                return StreamPlan(tracks: tracks)

            case .tool(let page, let format, let quality, _): return try await self.page(page, format, quality ?? "max", as: visitor, isFresh: isFresh, proxy: proxy)
            case .zip(let entries): return zip(entries, of: visitor)
            case .site, .service: throw DownloadError.unsupported("Not a stream.")
            }
        } catch DownloadError.http(let code) where source.needsBrowser && [401, 403, 404, 410].contains(code) { throw DownloadError.linkExpired(code) }
    }

    /// Files that lie next to each other in the archive are fetched as one stretch.
    static func zip(_ entries: [ZipIndex.Entry], of archive: RequestSpec) -> StreamPlan {
        var tracks: [Track] = []
        for e in entries.sorted(by: { $0.offset < $1.offset }) {
            if let last = tracks.last, last.entries.last!.end == e.offset { tracks[tracks.count - 1].entries.append(e) }
            else { tracks.append(Track(isVideo: false, request: archive, container: "zip", entries: [e], id: "\(e.offset)")) }
        }
        for i in tracks.indices {
            let whole = tracks[i].entries.first!.offset..<tracks[i].entries.last!.end
            // The archive says how long everything is, and can say anything.
            let size = max(1 << 20, Int64(whole.count) / 100_000)
            tracks[i].parts = stride(from: whole.lowerBound, to: whole.upperBound, by: Int(size)).map { Part(url: archive.url, range: $0..<min(whole.upperBound, $0.plus(size))) }
        }
        return StreamPlan(tracks: tracks)
    }

    /// - Parameter seconds: how long the video is, if somebody knows. Then the playlist doesn't have to say where it ends.
    static func hlsTrack(_ url: URL, isVideo: Bool, lasting seconds: Double? = nil, _ fetcher: Fetcher) async throws -> Track {
        let (text, base) = try await fetcher.text(url)
        var list = try HLSPlaylist(text, base: base)
        if list.isMaster, let best = list.variants.max(by: { $0.bandwidth < $1.bandwidth }) {
            let (inner, innerBase) = try await fetcher.text(best.url)
            list = try HLSPlaylist(inner, base: innerBase)
        }
        if list.isProtected { throw DownloadError.protected }
        if list.isLive, seconds.map({ list.duration < $0 * 0.9 }) ?? true { throw DownloadError.unsupported("This is a live stream. Only finished videos can be downloaded.") }

        var parts: [Part] = []
        var currentMap: HLSPlaylist.Map?
        for s in list.segments {
            // Without an explicit IV, the segment's sequence number is used. A map should have one. If it doesn't, ffmpeg takes that of
            // the segment behind it, too.
            func key(_ k: HLSPlaylist.Key?) -> Key? { k.map { Key(url: $0.url, iv: $0.iv ?? Data(count: 8) + MP4Joiner.be(UInt64(s.sequence)), method: $0.method) } }
            if let map = s.map, map != currentMap {
                parts.append(Part(url: map.url, range: map.range, key: key(map.key), isHead: true))
                currentMap = map
            }
            parts.append(Part(url: s.url, range: s.range, key: key(s.key), duration: s.duration, isTurn: s.isTurn))
        }
        guard !parts.isEmpty else { throw DownloadError.unsupported("This playlist is empty.") }
        let ext = list.segments.first?.url.pathExtension.lowercased() ?? ""
        return Track(isVideo: isVideo, request: fetcher.visitor, parts: parts, container: currentMap != nil ? "mp4" : ["aac", "mp3", "ac3", "vtt"].contains(ext) ? ext : "ts")
    }
}

private extension RequestSpec {
    /// The same visitor fetching a file that this address has led to.
    func fetching(_ file: URL) -> RequestSpec {
        var r = aimed(at: file, from: referrer.flatMap(URL.init(string:)))
        // What the browser said to this server is right as it is.
        if Site(file) == Site(url) { r.referrer = referrer }
        return r
    }
}

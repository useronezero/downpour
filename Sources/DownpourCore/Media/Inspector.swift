import Foundation

/// One thing the user can pick when downloading a video, such as "1080p".
public struct MediaChoice: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var label: String
    public var detail: String?
    public var size: Int64?
    public var ext: String
    /// Nil for a plain file, which is downloaded directly from `url`.
    public var source: MediaSource?
    public var url: URL

    public init(id: String, label: String, detail: String? = nil, size: Int64? = nil, ext: String, source: MediaSource? = nil, url: URL) {
        self.id = id; self.label = label; self.detail = detail; self.size = size; self.ext = ext; self.source = source; self.url = url
    }
}

public struct MediaOffer: Codable, Equatable, Sendable {
    public var title: String?
    public var choices: [MediaChoice]
    /// Why there is nothing to choose.
    public var problem: String?
    /// Something worth knowing before choosing.
    public var note: String?
    /// The files and playlists behind a page. By these, the browser knows what it has shown already.
    public var addresses: [String]?
    /// Exactly how long it lasts. By this, the browser knows which player shows it.
    public var seconds: Double?

    public init(title: String? = nil, choices: [MediaChoice], problem: String? = nil, note: String? = nil, addresses: [String]? = nil, seconds: Double? = nil) {
        self.title = title; self.choices = choices; self.problem = problem; self.note = note; self.addresses = addresses; self.seconds = seconds
    }
}

/// Works out which qualities a video is available in.
public enum MediaInspector {
    /// - Parameters:
    ///   - page: what has named it. A page on the internet can't have this look at anything in the user's own network.
    ///   - leavesOutYouTube: for the extension from Google's store, which must have nothing to do with it.
    public static func inspect(_ spec: RequestSpec, on page: URL?, proxy: ProxySettings? = nil, leavesOutYouTube: Bool = false) async -> MediaOffer {
        await inspect(spec, proxy: proxy, border: Border(around: page, proxy: proxy, leavesOutYouTube: leavesOutYouTube))
    }
    public static func inspect(_ spec: RequestSpec, proxy: ProxySettings? = nil) async -> MediaOffer { await inspect(spec, proxy: proxy, border: nil) }

    private static func inspect(_ spec: RequestSpec, proxy: ProxySettings?, border: Border?) async -> MediaOffer {
        do {
            var offer = try await stream(spec, proxy: proxy, border: border).offer
            if let border { offer.choices = await open(offer.choices, border) }
            return offer
        } catch { return MediaOffer(choices: [], problem: DownloadError(error).message) }
    }

    /// Without those that lead somewhere they mustn't. A page can name any number of servers in a playlist, and all of them
    /// have to be looked up, so there is an end to it.
    static func open(_ choices: [MediaChoice], _ border: Border) async -> [MediaChoice] {
        var open: [MediaChoice] = []
        for c in choices.prefix(12) { if await border.mayPass(c.source) { open.append(c) } }
        return open
    }

    /// What a playlist has to offer, and what it takes to recognise it.
    struct Stream {
        var offer: MediaOffer
        /// The playlists that it names, if it is an overview.
        var inner: [URL] = []
        /// Some of the pieces it is made of, at the best quality. Only the same video has the same.
        var pieces: [URL] = []
        var isSoundOnly = false
    }

    /// - Parameter known: what it says, and where that came from, if somebody has read it already.
    static func stream(_ spec: RequestSpec, proxy: ProxySettings?, border: Border?, known: (data: Data, address: URL)? = nil) async throws -> Stream {
        let fetcher = Fetcher(spec, proxy: proxy, border: border)
        var data = known?.data ?? Data(), base = known?.address ?? spec.url
        if known == nil {
            let answer = try await fetcher.get(spec.url)
            data = answer.0
            base = answer.1.url ?? base
        }
        let text = String(decoding: data.prefix(4096), as: UTF8.self), stream: Stream
        if text.contains("#EXTM3U") { stream = try await hls(String(decoding: data, as: UTF8.self), base: base, fetcher) }
        else if text.contains("<MPD") || text.contains("\"clip_id\"") { stream = try dash(data, base: base) }
        else { throw DownloadError.unsupported("This isn’t a video Downpour understands.") }
        guard border.map({ b in stream.pieces.allSatisfy { b.isOpen($0) } }) ?? true else { throw DownloadError.unsupported("This leads to a place where the page has no business.") }
        return stream
    }

    // MARK: HLS

    private static func hls(_ text: String, base: URL, _ fetcher: Fetcher) async throws -> Stream {
        let list = try HLSPlaylist(text, base: base)
        if list.isProtected { throw DownloadError.protected }
        func pieces(_ l: HLSPlaylist) -> [URL] { some(l.segments.map(\.url)) }
        guard list.isMaster else {
            if list.isLive { throw DownloadError.unsupported("This is a live stream. Only finished videos can be downloaded.") }
            let offer = MediaOffer(choices: [MediaChoice(id: "hls", label: "Video", detail: clock(list.duration), ext: "mp4", source: .hls(playlist: base, audio: nil), url: base)], seconds: list.duration)
            return Stream(offer: offer, pieces: pieces(list), isSoundOnly: ["aac", "mp3", "m4a", "ac3", "ec3"].contains(list.segments.first?.url.pathExtension.lowercased() ?? ""))
        }

        // One quality's playlist tells us the running time, and whether this can be downloaded at all.
        let best = list.variants.max { $0.bandwidth < $1.bandwidth }!
        let (inner, innerBase) = try await fetcher.text(best.url)
        let sample = try HLSPlaylist(inner, base: innerBase)
        if sample.isProtected { throw DownloadError.protected }
        if sample.isLive { throw DownloadError.unsupported("This is a live stream. Only finished videos can be downloaded.") }

        var choices: [MediaChoice] = []
        let videos = bestPerHeight(list.variants.filter { !$0.isAudioOnly })
        for v in videos {
            choices.append(MediaChoice(id: v.url.absoluteString, label: label(height: v.height, width: v.width, fps: v.frameRate) ?? "Video", detail: clock(sample.duration),
                                       size: v.bandwidth > 0 ? Int64(checked: Double(v.bandwidth) / 8 * sample.duration) : nil, ext: "mp4",
                                       source: .hls(playlist: v.url, audio: list.audioTrack(for: v)), url: base))
        }
        if let sound = list.soundAlone {
            choices.append(MediaChoice(id: "audio", label: "Audio only", detail: clock(sample.duration), ext: "m4a", source: .hls(playlist: sound, audio: nil), url: base))
        }
        // Words and small pictures have playlists of their own.
        let others = text.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("#EXT-X-MEDIA:") || $0.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") }.prefix(1000)
            .compactMap { HLSPlaylist.attributes(String($0.drop { $0 != ":" }.dropFirst()))["URI"].flatMap { Links.url($0, relativeTo: base) } }
        let note = note(videos.filter { !PageFormat.plays($0.codecs) }.map { label(height: $0.height, width: $0.width, fps: $0.frameRate) ?? "Video" }, of: videos.count)
        return Stream(offer: MediaOffer(choices: choices, note: note, seconds: sample.duration), inner: list.variants.map(\.url) + others, pieces: pieces(sample))
    }

    /// The first, the middle and the last.
    private static func some(_ list: [URL]) -> [URL] { list.isEmpty ? [] : [list[0], list[list.count / 2], list[list.count - 1]] }

    private static func bestPerHeight(_ variants: [HLSPlaylist.Variant]) -> [HLSPlaylist.Variant] {
        var best: [String: HLSPlaylist.Variant] = [:]
        // More bits are no help if this Mac can't show them.
        func rank(_ v: HLSPlaylist.Variant) -> (Int, Int) { (PageFormat.plays(v.codecs) ? 1 : 0, v.bandwidth) }
        for v in variants {
            let key = label(height: v.height, width: v.width, fps: v.frameRate) ?? "\(v.bandwidth)"
            if let old = best[key], rank(old) >= rank(v) { continue }
            best[key] = v
        }
        return best.values.sorted { ($0.height ?? 0, $0.bandwidth) > ($1.height ?? 0, $1.bandwidth) }
    }

    // MARK: DASH

    private static func dash(_ data: Data, base: URL) throws -> Stream {
        let mpd = try DASHManifest(data, base: base)
        if mpd.isLive { throw DownloadError.unsupported("This is a live stream. Only finished videos can be downloaded.") }
        let usable = mpd.representations.filter { !$0.isProtected }
        guard !usable.isEmpty else { throw DownloadError.protected }

        var best: [String: DASHManifest.Representation] = [:]
        // A picture without its sound is worth little, and so is one that this Mac can't show. MP4 plays everywhere on a Mac, so prefer it over WebM at the same size.
        func plays(_ r: DASHManifest.Representation) -> Bool { !r.mime.contains("webm") && PageFormat.plays(r.codecs) }
        func rank(_ r: DASHManifest.Representation) -> (Int, Int, Int, Int) { (mpd.bestAudio(for: r) != nil ? 1 : 0, plays(r) ? 1 : 0, r.mime.contains("mp4") ? 1 : 0, r.bandwidth) }
        for r in usable where r.kind == .video {
            let key = label(height: r.height, width: r.width, fps: r.frameRate) ?? r.id
            if let old = best[key], rank(old) >= rank(r) { continue }
            best[key] = r
        }
        let hasSound = mpd.representations.contains { $0.kind == .audio }
        let videos = best.values.sorted { ($0.height ?? 0, $0.bandwidth) > ($1.height ?? 0, $1.bandwidth) }
        var choices = videos.map { v -> MediaChoice in
            let audio = mpd.bestAudio(for: v)
            return MediaChoice(id: v.id, label: (label(height: v.height, width: v.width, fps: v.frameRate) ?? "Video") + (hasSound && audio == nil ? ", no sound" : ""), detail: clock(mpd.duration),
                               size: Int64(checked: Double(v.bandwidth + (audio?.bandwidth ?? 0)) / 8 * mpd.duration), ext: "mp4",
                               source: .dash(manifest: base, video: v.id, audio: audio?.id), url: base)
        }
        if let audio = mpd.bestAudio(for: nil) {
            choices.append(MediaChoice(id: "audio-" + audio.id, label: "Audio only", detail: clock(mpd.duration), size: Int64(checked: Double(audio.bandwidth) / 8 * mpd.duration),
                                       ext: "m4a", source: .dash(manifest: base, video: nil, audio: audio.id), url: base))
        }
        let largest = usable.filter { $0.kind == .video }.max { $0.bandwidth < $1.bandwidth } ?? usable[0]
        let notes = [mpd.isPartial ? "Some parts of this video can’t be saved with the rest. They are often adverts." : nil, note(videos.filter { !plays($0) }.map { label(height: $0.height, width: $0.width, fps: $0.frameRate) ?? "Video" }, of: videos.count)].compactMap { $0 }
        return Stream(offer: MediaOffer(choices: choices, note: notes.isEmpty ? nil : notes.joined(separator: " "), seconds: mpd.duration), pieces: largest.singleFile.map { [$0] } ?? some(largest.parts.filter { !$0.isHead }.map(\.url)))
    }

    // MARK: Sites that hide their videos

    /// Sites whose addresses lead to a page with a video, and hardly ever to a file. The extension has the same
    /// list, in rules.js.
    private static let sites = ["youtube.com", "youtu.be", "vimeo.com", "x.com", "twitter.com", "instagram.com", "facebook.com", "tiktok.com", "reddit.com", "dailymotion.com", "bilibili.com",
                                "soundcloud.com", "twitch.tv", "linkedin.com", "pinterest.com", "tumblr.com", "ok.ru", "vk.com"]

    public static func isVideoPage(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), sites.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return false }
        return GrabPlan.isPage(url) && url.path.count > 1
    }

    /// Reads the page itself, for sites that hide their videos.
    /// - Parameters:
    ///   - visitor: the browser's cookies, for videos that not everybody gets to see.
    ///   - leavesOutYouTube: for the extension from Google's store, which must have nothing to do with it.
    ///   - renew: gets a newer engine, and says whether there was one.
    public static func inspectPage(_ page: URL, as visitor: RequestSpec? = nil, leavesOutYouTube: Bool = false, proxy: ProxySettings? = nil, renew: (@Sendable () async -> Bool)? = nil) async -> MediaOffer {
        let border = Border(around: page, proxy: proxy, leavesOutYouTube: leavesOutYouTube), isKnown = isVideoPage(page)
        if leavesOutYouTube, Border.isYouTube(page) { return MediaOffer(choices: [], problem: "This extension can’t save videos from this site.") }
        if !isKnown, await !isForEngine(page, as: visitor ?? RequestSpec(url: page), proxy: proxy, border) { return MediaOffer(choices: [], problem: "No downloadable video was found on this page.") }
        for attempt in 0... {
            do {
                let answer = try await EngineRoom.shared.read(page, as: visitor, EngineRoom.oneVideo(on: page) + border.options(isRead: !isKnown))
                return offer(EngineRoom.firstVideo(in: answer).info, page: page)
            } catch let problem as EngineRoom.Problem {
                if attempt == 0, !problem.isUnknownPage, let renew, await renew() { continue }
                return MediaOffer(choices: [], problem: problem.text)
            } catch { return MediaOffer(choices: [], problem: DownloadError(error).message) }
        }
        fatalError("not reached")
    }

    /// The engine goes wherever a page leads. So it doesn't get to see one that leads into the user's own network, or to what it
    /// has to leave out. One that can't be read here may still be fine, unless that was the reason.
    static func isForEngine(_ page: URL, as visitor: RequestSpec, proxy: ProxySettings?, _ border: Border) async -> Bool {
        do {
            let (text, address) = try await Fetcher(EngineRoom.strangerToYouTube(visitor).aimed(at: page), proxy: proxy, border: border).text(page)
            return await border.isHarmless(text, at: address)
        } catch DownloadError.unsupported { return false } catch { return !border.leavesOutYouTube }
    }

    // MARK: Wording

    static func label(height: Int?, width: Int?, fps: Double?) -> String? {
        guard let height else { return nil }
        let h = lines(height: height, width: width), rate = (fps ?? 0).within(0...1000)
        let name = h >= 4320 ? "8K" : (2160..<2880).contains(h) ? "4K" : "\(h)p"
        return rate > 40 ? name + "\(Int(rate.rounded()))" : name
    }

    /// Portrait and very wide videos go by the standard that they belong to.
    static func lines(height h: Int, width w: Int?) -> Int {
        let short = min(h, w ?? h)
        return (1900...1930).contains(w ?? 0) && short < 1080 ? 1080 : (1270...1290).contains(w ?? 0) && short < 720 ? 720 : short
    }

    static func clock(_ seconds: Double) -> String? {
        guard seconds >= 1, seconds < 1e8 else { return nil }
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

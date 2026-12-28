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

    public init(title: String? = nil, choices: [MediaChoice], problem: String? = nil, note: String? = nil, addresses: [String]? = nil) {
        self.title = title; self.choices = choices; self.problem = problem; self.note = note; self.addresses = addresses
    }
}

/// Works out which qualities a video is available in.
public enum MediaInspector {
    public static func inspect(_ spec: RequestSpec, proxy: ProxySettings? = nil) async -> MediaOffer {
        do {
            let fetcher = Fetcher(spec, proxy: proxy)
            let (data, http) = try await fetcher.get(spec.url)
            let base = http.url ?? spec.url
            let text = String(decoding: data.prefix(4096), as: UTF8.self)
            if text.contains("#EXTM3U") { return try await hls(String(decoding: data, as: UTF8.self), base: base, fetcher) }
            if text.contains("<MPD") || text.contains("\"clip_id\"") { return try dash(data, base: base) }
            return MediaOffer(choices: [], problem: "This isn't a video Downpour understands.")
        } catch {
            return MediaOffer(choices: [], problem: DownloadError(error).message)
        }
    }

    // MARK: HLS

    private static func hls(_ text: String, base: URL, _ fetcher: Fetcher) async throws -> MediaOffer {
        let list = try HLSPlaylist(text, base: base)
        if list.isProtected { throw DownloadError.protected }
        guard list.isMaster else {
            if list.isLive { throw DownloadError.unsupported("This is a live stream. Only finished videos can be downloaded.") }
            return MediaOffer(choices: [MediaChoice(id: "hls", label: "Video", detail: clock(list.duration), ext: "mp4", source: .hls(playlist: base, audio: nil), url: base)])
        }

        // One quality's playlist tells us the running time, and whether this can be downloaded at all.
        let best = list.variants.max { $0.bandwidth < $1.bandwidth }!
        let (inner, innerBase) = try await fetcher.text(best.url)
        let sample = try HLSPlaylist(inner, base: innerBase)
        if sample.isProtected { throw DownloadError.protected }
        if sample.isLive { throw DownloadError.unsupported("This is a live stream. Only finished videos can be downloaded.") }

        var choices: [MediaChoice] = []
        for v in bestPerHeight(list.variants.filter { !$0.isAudioOnly }) {
            choices.append(MediaChoice(id: v.url.absoluteString, label: label(height: v.height, width: v.width, fps: v.frameRate) ?? "Video", detail: clock(sample.duration),
                                       size: v.bandwidth > 0 ? Int64(checked: Double(v.bandwidth) / 8 * sample.duration) : nil, ext: "mp4",
                                       source: .hls(playlist: v.url, audio: list.audioTrack(for: v)), url: base))
        }
        let sound = list.audio.first { $0.isDefault && $0.url != nil }?.url ?? list.audio.first { $0.url != nil }?.url ?? list.variants.first(where: \.isAudioOnly)?.url
        if let sound {
            choices.append(MediaChoice(id: "audio", label: "Audio only", detail: clock(sample.duration), ext: "m4a", source: .hls(playlist: sound, audio: nil), url: base))
        }
        return MediaOffer(choices: choices)
    }

    private static func bestPerHeight(_ variants: [HLSPlaylist.Variant]) -> [HLSPlaylist.Variant] {
        var best: [String: HLSPlaylist.Variant] = [:]
        for v in variants {
            let key = label(height: v.height, width: v.width, fps: v.frameRate) ?? "\(v.bandwidth)"
            if let old = best[key], old.bandwidth >= v.bandwidth { continue }
            best[key] = v
        }
        return best.values.sorted { ($0.height ?? 0, $0.bandwidth) > ($1.height ?? 0, $1.bandwidth) }
    }

    // MARK: DASH

    private static func dash(_ data: Data, base: URL) throws -> MediaOffer {
        let mpd = try DASHManifest(data, base: base)
        if mpd.isLive { throw DownloadError.unsupported("This is a live stream. Only finished videos can be downloaded.") }
        let usable = mpd.representations.filter { !$0.isProtected }
        guard !usable.isEmpty else { throw DownloadError.protected }

        var best: [String: DASHManifest.Representation] = [:]
        for r in usable where r.kind == .video {
            let key = label(height: r.height, width: r.width, fps: r.frameRate) ?? r.id
            // MP4 plays everywhere on a Mac, so prefer it over WebM at the same size.
            if let old = best[key], (old.mime.contains("mp4") ? 1 : 0, old.bandwidth) >= (r.mime.contains("mp4") ? 1 : 0, r.bandwidth) { continue }
            best[key] = r
        }
        var choices = best.values.sorted { ($0.height ?? 0, $0.bandwidth) > ($1.height ?? 0, $1.bandwidth) }.map { v -> MediaChoice in
            let audio = mpd.bestAudio(for: v)
            return MediaChoice(id: v.id, label: label(height: v.height, width: v.width, fps: v.frameRate) ?? "Video", detail: clock(mpd.duration),
                               size: Int64(checked: Double(v.bandwidth + (audio?.bandwidth ?? 0)) / 8 * mpd.duration), ext: "mp4",
                               source: .dash(manifest: base, video: v.id, audio: audio?.id), url: base)
        }
        if let audio = mpd.bestAudio(for: nil), !audio.isProtected {
            choices.append(MediaChoice(id: "audio-" + audio.id, label: "Audio only", detail: clock(mpd.duration), size: Int64(checked: Double(audio.bandwidth) / 8 * mpd.duration),
                                       ext: "m4a", source: .dash(manifest: base, video: nil, audio: audio.id), url: base))
        }
        return MediaOffer(choices: choices)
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
    ///   - renew: gets a newer engine, and says whether there was one.
    public static func inspectPage(_ page: URL, as visitor: RequestSpec? = nil, renew: (@Sendable () async -> Bool)? = nil) async -> MediaOffer {
        for attempt in 0... {
            do {
                var info = try await EngineRoom.shared.read(page, as: visitor, ["--no-playlist", "--playlist-items", "1"])
                if let first = (info["entries"] as? [[String: Any]])?.first { info = first }
                return offer(info, page: page)
            } catch let problem as EngineRoom.Problem {
                if attempt == 0, !problem.isUnknownPage, let renew, await renew() { continue }
                return MediaOffer(choices: [], problem: problem.text)
            } catch { return MediaOffer(choices: [], problem: DownloadError(error).message) }
        }
        fatalError("not reached")
    }

    // MARK: Wording

    static func label(height: Int?, width: Int?, fps: Double?) -> String? {
        guard let height else { return nil }
        let h = lines(height: height, width: width), rate = (fps ?? 0).within(0...1000)
        let name = h >= 4320 ? "8K" : h >= 2880 ? "5K" : h >= 2160 ? "4K" : "\(h)p"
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

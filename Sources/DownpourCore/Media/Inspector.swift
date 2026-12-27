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

    public init(title: String? = nil, choices: [MediaChoice], problem: String? = nil) {
        self.title = title; self.choices = choices; self.problem = problem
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
            if text.contains("<MPD") { return try dash(data, base: base) }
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

    // MARK: Sites that need yt-dlp

    /// Sites whose addresses lead to a page with a video, and hardly ever to a file. The extension has the same
    /// list, in rules.js.
    private static let sites = ["youtube.com", "youtu.be", "vimeo.com", "x.com", "twitter.com", "instagram.com", "facebook.com", "tiktok.com", "reddit.com", "dailymotion.com", "bilibili.com",
                                "soundcloud.com", "twitch.tv", "linkedin.com", "pinterest.com", "tumblr.com", "ok.ru", "vk.com"]

    public static func isVideoPage(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), sites.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return false }
        return GrabPlan.isPage(url) && url.path.count > 1
    }

    /// Asks yt-dlp, if it is installed, what a page has to offer.
    /// - Parameter refresh: gets a newer yt-dlp, and says whether there was one.
    public static func inspectPage(_ page: URL, refresh: (@Sendable () async -> Bool)? = nil) async -> MediaOffer {
        guard let tool = Tool.find("yt-dlp") else {
            return MediaOffer(choices: [], problem: "This site needs the video helper. Add it in Downpour’s settings, under Browser.")
        }
        let offer = await inspectPage(page, tool)
        // More often than not, the site has changed and yt-dlp already knows about it.
        if offer.choices.isEmpty, tool == Tool.managedTool, let refresh, await refresh() { return await inspectPage(page, Tool.managedTool) }
        return offer
    }

    private static func inspectPage(_ page: URL, _ tool: URL) async -> MediaOffer {
        do {
            let result = try await Tool.run(tool, ["--ignore-config", "-J", "--no-playlist", "--playlist-items", "1", "--no-warnings", "--socket-timeout", "15"] + ToolDownload.engine(for: tool)
                                            + (ProxySettings.current.map { ["--proxy", $0.address] } ?? []) + ["--", page.absoluteString])
            guard result.status == 0, var info = try? JSONSerialization.jsonObject(with: result.output) as? [String: Any] else {
                return MediaOffer(choices: [], problem: ToolDownload.explain(result.errors))
            }
            if let first = (info["entries"] as? [[String: Any]])?.first { info = first }
            return offer(info, page: page, canConvert: Tool.find("ffmpeg") != nil)
        } catch {
            return MediaOffer(choices: [], problem: DownloadError(error).message)
        }
    }

    /// - Parameter canConvert: whether ffmpeg is there. Without it, only what macOS can join itself is offered.
    static func offer(_ info: [String: Any], page: URL, canConvert: Bool = true) -> MediaOffer {
        let title = info["title"] as? String
        if info["is_live"] as? Bool == true {
            return MediaOffer(title: title, choices: [], problem: "This is a live stream. Only finished videos can be downloaded.")
        }
        let formats = (info["formats"] as? [[String: Any]] ?? []).filter { canConvert || ["mp4", "m4a", "mov", "mp3"].contains($0["ext"] as? String ?? "") }
        func number(_ f: [String: Any], _ keys: String...) -> Double? { keys.lazy.compactMap { (f[$0] as? NSNumber)?.doubleValue }.first }
        func has(_ f: [String: Any], _ key: String) -> Bool { (f[key] as? String).map { $0 != "none" } ?? false }
        // yt-dlp says "none" when there is no picture, and nothing (or null) when it doesn't know.
        func mayHavePicture(_ f: [String: Any]) -> Bool { f["vcodec"] as? String != "none" }
        let duration = (info["duration"] as? NSNumber)?.doubleValue

        let sound = formats.filter { has($0, "acodec") && !has($0, "vcodec") }.compactMap { number($0, "filesize", "filesize_approx") }.max() ?? 0
        var sizes: [Int: (size: Double?, fps: Double?)] = [:]
        for f in formats where mayHavePicture(f) {
            guard let h = number(f, "height").map({ Int($0.within(0...20_000)) }), h >= 100 else { continue }
            let size = number(f, "filesize", "filesize_approx").map { $0 + (has(f, "acodec") ? 0 : sound) }
            // This matches the preference passed to yt-dlp below, so the size shown is about right.
            let isH264 = (f["vcodec"] as? String)?.hasPrefix("avc1") == true
            if sizes[h] == nil || isH264 { sizes[h] = (size ?? sizes[h]?.size, number(f, "fps")) }
        }
        var choices = sizes.keys.sorted(by: >).prefix(8).map { h -> MediaChoice in
            MediaChoice(id: "p\(h)", label: label(height: h, width: nil, fps: sizes[h]?.fps) ?? "\(h)p", detail: duration.flatMap(clock), size: sizes[h]?.size.flatMap { Int64(checked: $0) }, ext: "mp4",
                        source: .tool(page: page, format: canConvert ? "bv*[height<=\(h)]+ba/b[height<=\(h)]/b" : "bv[ext=mp4][height<=\(h)]+ba[ext=m4a]/b[ext=mp4][height<=\(h)]/b[ext=mp4]",
                                      sort: "res:\(h),vcodec:h264,acodec:aac", ext: "mp4"), url: page)
        }
        if choices.isEmpty, !formats.isEmpty, formats.contains(where: mayHavePicture) {
            choices.append(MediaChoice(id: "best", label: "Best quality", detail: duration.flatMap(clock), ext: "mp4",
                                       source: .tool(page: page, format: canConvert ? "bv*+ba/b" : "bv[ext=mp4]+ba[ext=m4a]/b[ext=mp4]", sort: nil, ext: "mp4"), url: page))
        }
        if formats.contains(where: { has($0, "acodec") }) {
            choices.append(MediaChoice(id: "m4a", label: "Audio only", detail: duration.flatMap(clock), size: sound > 0 ? Int64(checked: sound) : nil, ext: "m4a",
                                       source: .tool(page: page, format: "ba[ext=m4a]/ba/b", sort: nil, ext: "m4a"), url: page))
        }
        return MediaOffer(title: title, choices: choices, problem: choices.isEmpty ? "No downloadable video was found on this page." : nil)
    }

    // MARK: Wording

    static func label(height: Int?, width: Int?, fps: Double?) -> String? {
        guard var h = height else { return nil }
        // Name portrait and very wide videos after the standard they belong to.
        if let w = width { h = w < h ? w : h; if w >= 1900 && w <= 1930 && h < 1080 { h = 1080 } else if w >= 1270 && w <= 1290 && h < 720 { h = 720 } }
        let name = h >= 4320 ? "8K" : h >= 2160 ? "4K" : "\(h)p"
        let rate = (fps ?? 0).within(0...1000)
        return rate > 40 ? name + "\(Int(rate.rounded()))" : name
    }

    static func clock(_ seconds: Double) -> String? {
        guard seconds >= 1, seconds < 1e8 else { return nil }
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

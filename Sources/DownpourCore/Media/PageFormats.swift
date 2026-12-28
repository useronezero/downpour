import Foundation
import VideoToolbox

/// One of the versions of a video that the engine has found on a page.
struct PageFormat {
    var id: String
    var ext: String
    /// How it is served: "https", "m3u8_native" (HLS) and so on.
    var way: String
    var height: Int?
    var width: Int?
    var fps: Double?
    /// Nil when the engine doesn't know. It says "none" when there is nothing.
    var picture: String?
    var sound: String?
    var channels: Int
    /// Bytes, or about as many.
    var size: Double?
    var rate: Double

    /// Nil for everything that can't be saved as a video or as sound.
    init?(_ f: [String: Any], duration: Double?) {
        func number(_ key: String) -> Double? { (f[key] as? NSNumber)?.doubleValue }
        // The page has a say in what this is called, so nothing but pictures and sound gets through. "Film.command"
        // would be a program.
        guard let id = f["format_id"] as? String, let ext = (f["ext"] as? String)?.lowercased(), Self.types.contains(ext), f["has_drm"] as? Bool != true else { return nil }
        self.id = id
        self.ext = ext
        way = f["protocol"] as? String ?? "https"
        picture = f["vcodec"] as? String
        sound = f["acodec"] as? String
        channels = Int((number("audio_channels") ?? 2).within(0...64))
        guard picture != "none" || sound != "none" else { return nil } // small pictures for a preview
        height = number("height").map { Int($0.within(0...20_000)) }.flatMap { $0 > 0 ? $0 : nil }
        width = number("width").map { Int($0.within(0...20_000)) }.flatMap { $0 > 0 ? $0 : nil }
        fps = number("fps")
        rate = (number("tbr") ?? 0).within(0...10_000_000)
        size = number("filesize") ?? number("filesize_approx") ?? (rate > 0 ? duration.map { $0 * rate * 125 } : nil)
    }

    static let types: Set<String> = ["mp4", "m4v", "mov", "webm", "mkv", "3gp", "3g2", "flv", "f4v", "avi", "wmv", "asf", "ts", "mts", "m2ts", "mpg", "mpeg", "ogv", "divx",
                                      "m4a", "m4b", "mp3", "aac", "ogg", "oga", "opus", "weba", "wav", "flac", "aif", "aiff", "mka", "wma", "ac3", "eac3", "ape", "caf"]

    var hasPicture: Bool { picture != "none" }
    var hasSound: Bool { sound != "none" }
    var isHLS: Bool { way.hasPrefix("m3u8") }
    var isWebM: Bool { ext == "webm" || ext == "mkv" }

    /// Whether QuickTime and the rest of macOS can show it. Other players show everything.
    var playsOnMac: Bool {
        guard hasPicture else { return ["m4a", "mp4", "mp3", "aac", "wav", "aif", "aiff", "flac", "caf"].contains(ext) }
        guard ["mp4", "m4v", "mov", "3gp"].contains(ext) else { return false }
        guard let codec = picture?.lowercased() else { return true }
        if codec.hasPrefix("av01") || codec == "av1" { return Self.hasAV1 }
        return !["vp8", "vp9", "vp08", "vp09"].contains { codec.hasPrefix($0) }
    }
    /// Newer Macs have it built into the chip.
    private static let hasAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    /// How well this would do as the sound of something. Surround sound is three times the size, and some players
    /// can't play it at all.
    var asSound: [Double] { [playsOnMac || isWebM ? 1 : 0, sound != nil ? 1 : 0, channels <= 2 ? 1 : 0, isHLS ? 0 : 1] }

    /// Whether this picture and that sound can be joined.
    func fits(_ sound: PageFormat) -> Bool { isHLS == sound.isHLS && (isHLS || isWebM == sound.isWebM) }
}

extension MediaInspector {
    /// Turns what the engine says about a page into a menu of qualities.
    static func offer(_ info: [String: Any], page: URL) -> MediaOffer {
        let title = info["title"] as? String
        if info["is_live"] as? Bool == true {
            return MediaOffer(title: title, choices: [], problem: "This is a live stream. Only finished videos can be downloaded.")
        }
        let duration = (info["duration"] as? NSNumber)?.doubleValue, time = duration.flatMap(clock)
        let listed = info["formats"] as? [[String: Any]] ?? (info["url"] is String ? [info] : [])
        // The engine puts the best last.
        let formats = listed.compactMap { PageFormat($0, duration: duration) }
        func bestSound(_ list: [PageFormat]) -> PageFormat? {
            // Of several that are equally good, `max` would take the first.
            list.reversed().max { $0.asSound.lexicographicallyPrecedes($1.asSound) }
        }
        let sounds = formats.filter { !$0.hasPicture && $0.hasSound }
        typealias Pair = (picture: PageFormat, sound: PageFormat?)
        /// One that plays everywhere is worth more than one that is a little better.
        func isBetter(_ a: Pair, _ b: Pair) -> Bool {
            func rank(_ p: Pair) -> [Double] {
                let v = p.picture
                return [v.hasSound || p.sound != nil ? 1 : 0, v.playsOnMac ? 1 : 0, v.isHLS ? 0 : 1, v.isWebM ? 0 : 1, (v.fps ?? 0) > 40 ? 1 : 0, v.rate]
            }
            return rank(b).lexicographicallyPrecedes(rank(a))
        }
        var best: [Int: Pair] = [:], other: Pair?
        for v in formats where v.hasPicture {
            let pair = (v, v.hasSound ? nil : bestSound(sounds.filter(v.fits)))
            if let h = v.height { if best[h] == nil || isBetter(pair, best[h]!) { best[h] = pair } } else if other == nil || isBetter(pair, other!) { other = pair }
        }

        func choice(_ id: String, _ label: String, _ p: Pair, otherwise: String) -> MediaChoice {
            let ext = p.picture.isWebM ? "webm" : p.picture.isHLS || p.sound != nil ? "mp4" : p.picture.ext
            return MediaChoice(id: id, label: label, detail: time, size: p.picture.size.map { $0 + (p.sound?.size ?? 0) }.flatMap { Int64(checked: $0) }, ext: ext,
                               // The second part is for later, when these very files may not be there any more.
                               source: .tool(page: page, format: p.picture.id + (p.sound.map { "+" + $0.id } ?? "") + "/" + otherwise, sort: nil, ext: ext), url: page)
        }
        let heights = best.keys.filter { $0 >= 100 }.sorted(by: >).prefix(10)
        var choices = heights.map { h -> MediaChoice in
            let v = best[h]!.picture
            return choice("p\(h)", label(height: h, width: v.width, fps: v.fps) ?? "\(h)p", best[h]!, otherwise: standardFormat(upTo: h))
        }
        if choices.isEmpty, let p = other ?? best.values.first { choices.append(choice("best", "Best quality", p, otherwise: standardFormat(upTo: nil))) }
        let needsPlayer = heights.filter { !best[$0]!.picture.playsOnMac }.map { h in choices.first { $0.id == "p\(h)" }!.label }

        if let a = bestSound(sounds.filter(\.playsOnMac)) ?? bestSound(sounds) {
            let ext = a.ext == "mp4" || a.isHLS ? "m4a" : a.ext
            choices.append(MediaChoice(id: "audio", label: "Audio only", detail: time, size: a.size.flatMap { Int64(checked: $0) }, ext: ext,
                                       source: .tool(page: page, format: a.id + "/ba[ext=m4a]/ba", sort: nil, ext: ext), url: page))
        }
        return MediaOffer(title: title, choices: choices, problem: choices.isEmpty ? formats.isEmpty && !listed.isEmpty ? DownloadError.protected.message : "No downloadable video was found on this page." : nil,
                          note: note(needsPlayer, of: heights.count),
                          addresses: Array(Set(listed.flatMap { [$0["url"], $0["manifest_url"]] }.compactMap { $0 as? String }.filter { $0.utf8.count <= 4096 }).prefix(100)))
    }

    /// What to ask for without knowing what there is: something that plays on every Mac if possible, and otherwise
    /// whatever comes closest.
    static func standardFormat(upTo height: Int?) -> String {
        let h = height.map { "[height<=\($0)]" } ?? ""
        // Above 1080p there is hardly any H.264.
        let first = (height ?? 1080) <= 1080 ? "bv\(h)[vcodec^=avc1][ext=mp4]+ba[ext=m4a]/" : ""
        return first + "bv\(h)[ext=mp4]+ba[ext=m4a]/b\(h)[ext=mp4]/bv\(h)[ext=webm]+ba[ext=webm]/b\(h)/b"
    }

    private static func note(_ labels: [String], of all: Int) -> String? {
        guard let last = labels.last else { return nil }
        let player = "a player such as IINA or VLC."
        if labels.count == all { return all == 1 ? "This video needs \(player)" : "This video needs \(player)" }
        return labels.count == 1 ? "\(last) needs \(player)" : "\(labels.dropLast().joined(separator: ", ")) and \(last) need \(player)"
    }
}

extension StreamPlan {
    /// The page's video is served in a way that Downpour leaves to yt-dlp.
    struct NotOurs: Error {}

    /// The very files behind a page, so that Downpour can fetch them itself, over many connections.
    /// - Parameter isFresh: ask the page again, because the addresses it gave have expired.
    static func page(_ page: URL, _ format: String, _ sort: String?, as visitor: RequestSpec, isFresh: Bool, proxy: ProxySettings?) async throws -> StreamPlan {
        let one = ["--no-playlist", "--playlist-items", "1"]
        func read(_ options: [String]) async throws -> [String: Any] {
            do {
                let info = try await EngineRoom.shared.read(page, as: visitor, one + options, isFresh: isFresh)
                return (info["entries"] as? [[String: Any]])?.first ?? info
            } catch let problem as EngineRoom.Problem { throw problem.asDownloadError }
        }
        var info = try await read([]), files: [[String: Any]] = []
        // Usually the ones that were on offer a moment ago are still there.
        let ids = format.prefix { $0 != "/" }.split(separator: "+").map(String.init), all = info["formats"] as? [[String: Any]] ?? []
        files = ids.compactMap { id in all.last { $0["format_id"] as? String == id } }
        if files.count != ids.count {
            info = try await read(["-f", format] + (sort.map { ["-S", $0] } ?? []))
            files = info["requested_formats"] as? [[String: Any]] ?? [info]
        }

        var tracks: [Track] = [], who: RequestSpec?
        for f in files {
            guard let url = (f["url"] as? String).flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw NotOurs() }
            let me = request(for: f, at: url), fetcher = Fetcher(me, proxy: proxy)
            who = who ?? me
            let isVideo = f["vcodec"] as? String != "none", ext = (f["ext"] as? String ?? "mp4").lowercased(), id = f["format_id"] as? String ?? ""
            guard PageFormat.types.contains(ext) else { throw DownloadError.unsupported("This isn’t a video.") }
            switch f["protocol"] as? String ?? "https" {
            case "http", "https":
                tracks.append(Track(isVideo: isVideo, parts: try await slices(of: url, fetcher), container: ext, id: id))
            case "m3u8", "m3u8_native":
                var track = try await hlsTrack(url, isVideo: isVideo, fetcher).0
                track.id = id
                tracks.append(track)
            case "http_dash_segments":
                let base = (f["fragment_base_url"] as? String).flatMap(URL.init(string:))
                let parts = (f["fragments"] as? [[String: Any]] ?? []).compactMap { p -> Part? in
                    let address = p["url"] as? String ?? p["path"] as? String
                    return address.flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }.map { Part(url: $0, duration: (p["duration"] as? NSNumber)?.doubleValue ?? 0) }
                }
                guard !parts.isEmpty else { throw NotOurs() }
                tracks.append(Track(isVideo: isVideo, parts: parts, container: ext == "webm" ? "webm" : "mp4", id: id))
            default: throw NotOurs()
            }
        }
        guard !tracks.isEmpty, tracks.allSatisfy({ !$0.parts.isEmpty }) else { throw NotOurs() }
        return StreamPlan(tracks: tracks, duration: (info["duration"] as? NSNumber)?.doubleValue ?? 0, visitor: who)
    }

    /// Who the engine was when it asked for a file, down to the name of the browser.
    static func request(for f: [String: Any], at url: URL) -> RequestSpec {
        var headers = f["http_headers"] as? [String: String] ?? [:]
        func take(_ name: String) -> String? { headers.first { $0.key.lowercased() == name }.flatMap { headers.removeValue(forKey: $0.key) } }
        // The engine tells every server the whole address of the page. Browsers don't.
        let agent = take("user-agent"), referrer = take("referer").flatMap(URL.init(string:)).flatMap { RequestSpec.referrer(from: $0, to: url) }
        return RequestSpec(url: url, referrer: referrer, userAgent: agent, headers: headers, cookies: (f["cookies"] as? String).map(cookies) ?? [])
    }

    /// "a=1; Domain=.example.com; Path=/; Secure; Expires=…; b=2; Domain=…"
    static func cookies(_ text: String) -> [BrowserCookie] {
        var list: [BrowserCookie] = []
        for part in text.prefix(200_000).components(separatedBy: "; ") {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init), name = pair[0].trimmingCharacters(in: .whitespaces)
            var value = pair.count > 1 ? pair[1] : ""
            if value.count > 1, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
            switch name.lowercased() {
            case "domain": if !list.isEmpty { list[list.count - 1].domain = value; list[list.count - 1].hostOnly = !value.hasPrefix(".") }
            case "path": if !list.isEmpty { list[list.count - 1].path = value }
            case "secure": if !list.isEmpty { list[list.count - 1].secure = true }
            case "expires", "max-age", "version", "samesite", "httponly", "": break
            default: list.append(BrowserCookie(name: name, value: value, domain: ""))
            }
        }
        return list.filter { !$0.domain.isEmpty }
    }
}

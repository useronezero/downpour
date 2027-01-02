import Foundation
import VideoToolbox

/// One of the versions of a video that the engine has found on a page.
struct PageFormat {
    /// Everything that the engine says about it.
    let info: [String: Any]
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
    /// How much the site recommends its language: the original more than a translation.
    var language: Double
    /// Bytes, or about as many.
    var size: Double?
    var rate: Double

    /// Nil for everything that can't be saved as a video or as sound.
    init?(_ f: [String: Any], duration: Double?) {
        func number(_ key: String) -> Double? { (f[key] as? NSNumber)?.doubleValue }
        // The page has a say in what this is called, so nothing but pictures and sound gets through. "Film.command"
        // would be a program.
        guard let id = f["format_id"] as? String, let ext = (f["ext"] as? String)?.lowercased(), Self.videos.contains(ext) || Self.sounds.contains(ext), f["has_drm"] as? Bool != true else { return nil }
        info = f
        self.id = id
        self.ext = ext
        way = f["protocol"] as? String ?? "https"
        picture = f["vcodec"] as? String ?? (Self.sounds.contains(ext) ? "none" : nil)
        sound = f["acodec"] as? String
        channels = Int((number("audio_channels") ?? 2).within(0...64))
        language = (number("language_preference") ?? -1).within(-1000...1000)
        guard picture != "none" || sound != "none" else { return nil } // small pictures for a preview
        height = number("height").map { Int($0.within(0...20_000)) }.flatMap { $0 > 0 ? $0 : nil }
        width = number("width").map { Int($0.within(0...20_000)) }.flatMap { $0 > 0 ? $0 : nil }
        fps = number("fps")
        rate = (number("tbr") ?? 0).within(0...10_000_000)
        size = number("filesize") ?? number("filesize_approx") ?? (rate > 0 ? duration.map { $0 * rate * 125 } : nil)
    }

    private static let videos: Set<String> = ["mp4", "m4v", "mov", "webm", "mkv", "3gp", "3g2", "flv", "f4v", "avi", "wmv", "asf", "ts", "mts", "m2ts", "mpg", "mpeg", "ogv", "divx"]
    private static let sounds: Set<String> = ["m4a", "m4b", "mp3", "aac", "ogg", "oga", "opus", "weba", "wav", "flac", "aif", "aiff", "mka", "wma", "ac3", "eac3", "ape", "caf"]

    var hasPicture: Bool { picture != "none" }
    var hasSound: Bool { sound != "none" }
    var isHLS: Bool { way.hasPrefix("m3u8") }
    var isFile: Bool { way == "https" || way == "http" }
    var isMP4: Bool { ["mp4", "m4v", "mov", "m4a"].contains(ext) }
    var isWebM: Bool { ["webm", "mkv", "weba"].contains(ext) }
    /// Downpour can join what belongs to the same family.
    var family: String? { isWebM ? "webm" : isMP4 || isHLS || ext == "aac" ? "mp4" : nil }
    var isHDR: Bool { info["dynamic_range"].map { $0 as? String != "SDR" && !($0 is NSNull) } ?? false }
    /// 1080 for everything that goes by that name. Nil when nobody knows.
    var lines: Int? { height.map { MediaInspector.lines(height: $0, width: width) } }

    /// Whether QuickTime and the rest of macOS can show it. Other players show everything.
    var playsOnMac: Bool {
        guard hasPicture else { return ["m4a", "mp4", "mp3", "aac", "wav", "aif", "aiff", "flac", "caf"].contains(ext) }
        return ["mp4", "m4v", "mov", "3gp"].contains(ext) && Self.plays(picture)
    }
    /// The same for all the codecs that a playlist or a manifest names. If it names none, there is no reason to doubt it.
    static func plays(_ codecs: String?) -> Bool {
        (codecs ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.allSatisfy { c in isAV1(c) ? hasAV1 : !["vp8", "vp9", "vp08", "vp09"].contains { c.hasPrefix($0) } }
    }
    private var isAV1: Bool { picture.map(Self.isAV1) ?? false }
    private static func isAV1(_ codec: String) -> Bool { codec.lowercased().hasPrefix("av01") || codec.lowercased() == "av1" }
    /// Newer Macs have it built into the chip.
    nonisolated(unsafe) static var hasAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) // the tests are for both kinds of Macs

    /// What makes a picture better than others, the most important first. One that plays everywhere is worth more than one
    /// that is a little better. Surround sound is three times the size, and some players can't play it at all.
    /// - Parameter sound: what would go with it.
    func rank(with sound: PageFormat?) -> [Double] {
        [hasSound || sound != nil, playsOnMac].map { $0 ? 1 : 0 } + [(sound ?? self).language] + [!isAV1, !isHDR, !isHLS, !isWebM, (fps ?? 0) > 40].map { $0 ? 1 : 0 } + [rate]
    }
    /// The best of several sounds. If nothing else decides, it is the last one, because the engine puts the best last.
    /// - Parameter picture: what it is for. It is better if both are served in the same way.
    static func best(_ sounds: [PageFormat], for picture: PageFormat? = nil) -> PageFormat? {
        sounds.reversed().map { s in (s, [s.isHLS == picture?.isHLS, s.playsOnMac || s.isWebM, s.sound != nil].map { $0 ? 1 : 0 } + [s.language] + [s.channels <= 2, !s.isHLS].map { $0 ? 1 : 0 }) }
            .max { $0.1.lexicographicallyPrecedes($1.1) }?.0
    }
}

extension MediaInspector {
    /// A line in the menu of qualities.
    struct Option {
        /// "p1080", "best" or "audio". It means the same tomorrow, when the site may have other files for it.
        var id: String
        var label: String
        var picture: PageFormat?
        var sound: PageFormat?
        var files: [PageFormat] { [picture, sound].compactMap { $0 } }
        /// There is no file with the sound alone, so it is taken out of a video.
        var isTakenOut: Bool { id == "audio" && picture != nil }
    }

    /// What there is to choose from, the best first.
    static func options(_ info: [String: Any]) -> [Option] {
        let formats = Self.formats(info), pictures = formats.filter(\.hasPicture), sounds = formats.filter { !$0.hasPicture }
        typealias Pair = (picture: PageFormat, sound: PageFormat?, rank: [Double])
        var best: [Int: Pair] = [:]
        lazy var hasFFmpeg = Tool.find("ffmpeg") != nil
        for p in pictures {
            let sound = p.hasSound ? nil : PageFormat.best(sounds.filter { $0.family != nil && $0.family == p.family }, for: p) ?? (hasFFmpeg ? PageFormat.best(sounds) : nil)
            let rank = p.rank(with: sound), lines = p.lines ?? 0
            if let old = best[lines], rank.lexicographicallyPrecedes(old.rank) { continue }
            best[lines] = (p, sound, rank)
        }
        func option(_ id: String, _ label: String, _ p: Pair) -> Option {
            Option(id: id, label: label + (p.picture.isHDR ? " HDR" : "") + (p.picture.hasSound || p.sound != nil ? "" : ", no sound"), picture: p.picture, sound: p.sound)
        }
        let heights = best.keys.filter { $0 >= 100 }.sorted(by: >).prefix(10)
        var options = heights.map { h in option("p\(h)", label(height: h, width: nil, fps: best[h]!.picture.fps) ?? "\(h)p", best[h]!) }
        // One without a height is only of interest if it could be better than the others.
        if let unknown = best[0] ?? (heights.isEmpty ? best.max { $0.key < $1.key }?.value : nil), heights.isEmpty || unknown.picture.id == pictures.last?.id || unknown.picture.rate > best[heights[0]]!.picture.rate {
            options.insert(option("best", "Best quality", unknown), at: 0)
        }

        if let sound = PageFormat.best(sounds.filter(\.playsOnMac)) ?? PageFormat.best(sounds) { options.append(Option(id: "audio", label: "Audio only", sound: sound)) }
        else if let small = pictures.filter({ $0.isMP4 && $0.isFile && $0.hasSound && $0.sound != nil }).min(by: { ($0.size ?? .infinity, $0.lines ?? .max) < ($1.size ?? .infinity, $1.lines ?? .max) }) {
            options.append(Option(id: "audio", label: "Audio only", picture: small))
        }
        return options
    }

    private static func formats(_ info: [String: Any]) -> [PageFormat] {
        let listed = info["formats"] as? [[String: Any]] ?? (info["url"] is String ? [info] : [])
        return listed.compactMap { PageFormat($0, duration: (info["duration"] as? NSNumber)?.doubleValue) }
    }

    /// The very files that were chosen, or if they are gone, others of the same quality. Never another quality.
    /// - Parameter quality: as in `MediaSource.tool`.
    static func option(_ ids: [String], _ quality: String, in info: [String: Any]) -> Option? {
        let formats = Self.formats(info), files = ids.compactMap { id in formats.last { $0.id == id } }
        // Some sites only number their files, and tomorrow the second one can be something else.
        if !ids.isEmpty, files.count == ids.count, !quality.hasPrefix("p") || files[0].lines.map({ "p\($0)" }) == quality {
            return Option(id: quality, label: "", picture: files.first(where: \.hasPicture), sound: files.first { !$0.hasPicture })
        }
        let options = options(info)
        guard quality.hasPrefix("max") else { return options.first { $0.id == quality } }
        let most = Int(quality.dropFirst(3)) ?? .max, videos = options.filter { $0.id != "audio" }
        return videos.first { ($0.picture?.lines ?? 0) <= most } ?? videos.last ?? options.first
    }

    /// Turns what the engine says about a page into a menu of qualities.
    static func offer(_ info: [String: Any], page: URL) -> MediaOffer {
        let title = info["title"] as? String
        if info["is_live"] as? Bool == true { return MediaOffer(title: title, choices: [], problem: "This is a live stream. Only finished videos can be downloaded.") }
        let options = options(info), time = (info["duration"] as? NSNumber).flatMap { clock($0.doubleValue) }
        let choices = options.map { o -> MediaChoice in
            let p = o.picture, ext = o.id == "audio" ? o.sound.map { $0.ext == "mp4" || $0.isHLS ? "m4a" : $0.ext } ?? "m4a" : p.map { o.sound == nil && $0.isFile ? $0.ext : $0.isWebM ? "webm" : "mp4" } ?? "mp4"
            let sizes = o.files.map(\.size), size = o.isTakenOut || sizes.first == .some(nil) ? nil : sizes.reduce(0) { $0 + ($1 ?? 0) }
            return MediaChoice(id: o.id, label: o.label, detail: time, size: size.flatMap { Int64(checked: $0) }, ext: ext, source: .tool(page: page, format: o.files.map(\.id).joined(separator: "+"), quality: o.id, ext: ext), url: page)
        }
        let listed = info["formats"] as? [[String: Any]] ?? (info["url"] is String ? [info] : []), isProtected = Self.formats(info).isEmpty && listed.contains { $0["has_drm"] as? Bool == true }
        return MediaOffer(title: title, choices: choices, problem: !choices.isEmpty ? nil : isProtected ? DownloadError.protected.message : "No downloadable video was found on this page.", note: note(options),
                          addresses: Array(Set(listed.flatMap { [$0["url"], $0["manifest_url"]] }.compactMap { $0 as? String }.filter { $0.utf8.count <= 4096 }).prefix(100)))
    }

    /// The usual qualities, for a video that nobody has asked about yet. If it doesn't have one of them, the next best is taken.
    static func standardChoices(for page: URL, seconds: Double?, soundOnly: Bool) -> [MediaChoice] {
        let videos = [("max", "Best quality"), ("max1080", "1080p"), ("max720", "720p"), ("max480", "480p")]
        return ((soundOnly ? [] : videos) + [("audio", "Audio only")]).map { id, label in
            let ext = id == "audio" ? "m4a" : "mp4"
            return MediaChoice(id: id, label: label, detail: seconds.flatMap(clock), ext: ext, source: .tool(page: page, format: "", quality: id, ext: ext), url: page)
        }
    }

    private static func note(_ options: [Option]) -> String? {
        let videos = options.filter { $0.id != "audio" }
        return note(videos.filter { $0.picture?.playsOnMac == false }.map(\.label), of: videos.count)
    }

    /// - Parameter labels: the qualities that macOS can't show, of so many.
    static func note(_ labels: [String], of count: Int) -> String? {
        guard let last = labels.last else { return nil }
        let player = "a player such as IINA or VLC."
        if labels.count == count { return "This video needs \(player)" }
        return labels.count == 1 ? "\(last) needs \(player)" : "\(labels.dropLast().joined(separator: ", ")) and \(last) need \(player)"
    }
}

extension StreamPlan {
    static let gone = DownloadError.unsupported("This quality isn’t on offer at the moment. What you have is kept. Try again later, or choose another quality on the page.")

    /// The very files behind a page, so that Downpour can fetch them itself, over many connections.
    /// - Parameter isFresh: ask the page again, because the addresses it gave have expired.
    static func page(_ page: URL, _ format: String, _ quality: String, as visitor: RequestSpec, isFresh: Bool, proxy: ProxySettings?) async throws -> StreamPlan {
        let ids = format.split(separator: "+").map(String.init), wanted = quality.hasPrefix("max") ? Int(quality.dropFirst(3)) : nil
        /// What there was at first, if that was less than wanted. It is better than nothing.
        var less: (option: MediaInspector.Option, info: [String: Any], item: Int)?
        // YouTube sometimes offers less than it has.
        for attempt in 0..<3 {
            let isFresh = isFresh || attempt > 0
            var found = less
            do {
                let (info, item) = EngineRoom.firstVideo(in: try await EngineRoom.shared.read(page, as: visitor, EngineRoom.oneVideo(on: page), isFresh: isFresh))
                if let option = MediaInspector.option(ids, quality, in: info) { found = (option, info, item) }
            } catch let problem as EngineRoom.Problem { if less == nil { throw problem.asDownloadError } }
            guard let (option, info, item) = found else { continue }
            let lines = option.picture?.lines
            if attempt == 0, let wanted, let lines, lines < wanted { less = found; continue }
            // How long it is, or nil if it may still be going on.
            let isLive = info["is_live"] as? Bool, seconds = isLive == true ? nil : (info["duration"] as? NSNumber)?.doubleValue ?? (isLive == false ? 0 : nil)

            func forTheEngine(_ f: PageFormat) -> Track { Track(isVideo: f.hasPicture, request: visitor, parts: f.isFile ? nil : [], container: f.ext, id: f.id) }
            var plan = StreamPlan(tracks: [], isSoundOnly: option.isTakenOut, format: option.files.map(\.id).joined(separator: "+"), quality: option.id)
            plan.item = item
            plan.title = (info["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let wanted, let lines, lines != wanted, let name = MediaInspector.label(height: lines, width: nil, fps: nil) { plan.note = "\(wanted)p wasn’t on offer, so this is \(name)." }
            do {
                for f in option.files {
                    // For what is left to yt-dlp, it is enough to know what it is.
                    let track = try await track(f, lasting: seconds, proxy: proxy)
                    plan.isOurs = plan.isOurs && track != nil
                    plan.tracks.append(track ?? forTheEngine(f))
                }
            } catch DownloadError.http(let code) {
                // Its playlist may have expired since.
                guard isFresh else { continue }
                guard (400..<500).contains(code) else { throw DownloadError.http(code) }
                plan.isOurs = false
                plan.tracks = option.files.map(forTheEngine)
            }
            // YouTube only hands out a video when its adverts could be over.
            let wait = (option.files.compactMap { ($0.info["available_at"] as? NSNumber)?.doubleValue }.max() ?? 0) - Date().timeIntervalSince1970
            if wait > 0 { try await Task.sleep(for: .seconds(min(wait, 60))) }
            return plan
        }
        throw gone
    }

    /// Nil if it is served in a way that isn't worth building in.
    private static func track(_ f: PageFormat, lasting seconds: Double?, proxy: ProxySettings?) async throws -> Track? {
        guard let url = (f.info["url"] as? String).flatMap({ Links.url($0) }), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        let me = request(for: f.info, at: url)
        var track = Track(isVideo: f.hasPicture, request: me, container: f.isWebM ? "webm" : f.ext, id: f.id)
        if f.isHLS { track = try await hlsTrack(url, isVideo: f.hasPicture, lasting: seconds, Fetcher(me, proxy: proxy)); track.id = f.id }
        else if f.way == "http_dash_segments" {
            let base = (f.info["fragment_base_url"] as? String).flatMap { Links.url($0) }, fragments = f.info["fragments"] as? [[String: Any]] ?? []
            track.parts = fragments.prefix(200_000).enumerated().compactMap { i, p in
                ((p["url"] ?? p["path"]) as? String).flatMap { Links.url($0, relativeTo: base) }.map { Part(url: $0, duration: (p["duration"] as? NSNumber)?.doubleValue ?? 0, isHead: i == 0) }
            }
            guard track.parts?.isEmpty == false, track.parts?.count == fragments.count else { return nil }
        } else if !f.isFile { return nil }
        track.size = f.size.flatMap { Int64(checked: $0) }
        track.largestRequest = ((f.info["downloader_options"] as? [String: Any])?["http_chunk_size"] as? NSNumber).map { max(1 << 20, $0.int64Value) }
        return track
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
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init), name = pair[0].trimmingCharacters(in: .whitespaces), value = unquoted(pair.count > 1 ? pair[1] : "")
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

    /// Python writes a value in quotes if it has unusual letters in it, and those as numbers: "a\054b" is a,b.
    private static func unquoted(_ text: String) -> String {
        guard text.count > 1, text.hasPrefix("\""), text.hasSuffix("\"") else { return text }
        var rest = Array(text.utf8.dropFirst().dropLast())[...], out: [UInt8] = []
        while let c = rest.popFirst() {
            guard c == UInt8(ascii: "\\"), let next = rest.first else { out.append(c); continue }
            if let number = UInt8(String(decoding: rest.prefix(3), as: UTF8.self), radix: 8), rest.count > 2 { out.append(number); rest = rest.dropFirst(3) } else { out.append(next); rest = rest.dropFirst() }
        }
        return String(decoding: out, as: UTF8.self)
    }
}

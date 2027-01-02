import Foundation
import Network
import Observation

/// What knows how YouTube and more than 1,000 other sites hide their videos: yt-dlp. It comes inside the app, and is
/// renewed from its project's page on GitHub, because sites change often, and an old version stops working within
/// weeks. A small JavaScript engine for the puzzles on YouTube's pages, QuickJS, is part of the app itself.
@MainActor @Observable
public final class VideoEngine {
    public private(set) var version: String?
    public private(set) var isUpdating = false
    /// Whether the user wants it to be renewed.
    @ObservationIgnored public var mayUpdate: () -> Bool = { true }
    @ObservationIgnored private var work: Task<Bool, Never>?

    public init() { version = EngineRoom.installed?.tool ?? EngineRoom.bundled?.tool }

    /// Puts it in place ahead of time, so that the first video doesn't have to wait for that. After that, looks for a
    /// newer version every few days. To be called before anything can need the engine, because it clears up first.
    public func prepare() {
        EngineRoom.tidy()
        Task(priority: .utility) {
            try? await EngineRoom.shared.ready()
            version = EngineRoom.installed?.tool ?? version
            // Some people never quit an app.
            while !Task.isCancelled {
                if mayUpdate(), Date().timeIntervalSince(EngineRoom.installed?.checked ?? .distantPast) > 3 * 86400 { await update() }
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
    }

    /// For when a page couldn't be read. More often than not the site has changed, and a newer yt-dlp knows about it.
    /// Returns true if there was one.
    public func renew() async -> Bool {
        // Not for every page without a video.
        guard mayUpdate(), Date().timeIntervalSince(EngineRoom.installed?.checked ?? .distantPast) > 3600 else { return false }
        return await update()
    }

    @discardableResult
    public func update() async -> Bool {
        if let work { return await work.value }
        isUpdating = true
        let task = Task { (try? await EngineRoom.shared.renew()) ?? false }
        work = task
        defer { work = nil; isUpdating = false; version = EngineRoom.installed?.tool ?? version }
        return await task.value
    }

    /// For when the app quits.
    public nonisolated static func stop() {
        Tool.stopAll()
        try? FileManager.default.removeItem(at: EngineRoom.desks)
    }
}

/// Puts the engine where it can be started, and asks it things. Whoever needs it before it is ready waits here.
actor EngineRoom {
    static let shared = EngineRoom()

    /// `checked` is when GitHub was last asked for a newer one.
    struct Versions: Codable, Equatable { var tool: String; var checked: Date? }
    private static var note: URL { Tool.folder.appendingPathComponent("installed.json") }
    static var installed: Versions? { (try? Data(contentsOf: note)).flatMap { try? JSONDecoder().decode(Versions.self, from: $0) } }

    /// A folder for each time it runs, for what it is told and what it notes down.
    static var desks: URL { Tool.folder.appendingPathComponent("Desks", isDirectory: true) }

    #if DEBUG
    private static var test: URL? { ProcessInfo.processInfo.environment["DOWNPOUR_ENGINE"].map { URL(fileURLWithPath: $0, isDirectory: true) } }
    #else
    private static let test: URL? = nil
    #endif
    /// The copy inside the app.
    private static var bundle: URL? { test ?? Bundle.main.resourceURL?.appendingPathComponent("Engine", isDirectory: true) }
    static var bundled: Versions? { bundle.flatMap { try? Data(contentsOf: $0.appendingPathComponent("versions.json")) }.flatMap { try? JSONDecoder().decode(Versions.self, from: $0) } }
    /// Solves the puzzles.
    private static var solver: URL? {
        [test?.appendingPathComponent("qjs"), Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/qjs")].compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private var preparing: SharedWork<Bool>?

    // MARK: - Setting up

    /// Returns once there is an engine at least as new as the one that came with the app.
    func ready() async throws {
        if let preparing { _ = try await preparing.value(); return }
        let isThere = FileManager.default.isExecutableFile(atPath: Tool.managedTool.path), bundled = Self.bundled
        if isThere, bundled == nil || Self.installed.map({ !GitHubRelease.isNewer(bundled!.tool, than: $0.tool) }) == true { return }
        guard let bundled, let zip = Self.bundle?.appendingPathComponent("yt-dlp.zip") else { throw DownloadError.unsupported("The video engine is missing from this copy of Downpour. Please download Downpour again.") }
        let work = SharedWork {
            try await Self.place(zip, as: bundled.tool)
            try Self.write(Versions(tool: bundled.tool))
            return true
        }
        preparing = work
        defer { preparing = nil }
        // If the newer one doesn't work here, the older one still does.
        do { _ = try await work.value() } catch { if !isThere || error is CancellationError { throw error } }
    }

    /// Fetches the newest version, if there is one.
    func renew() async throws -> Bool {
        try? await ready()
        let latest = try await GitHubRelease.latest("yt-dlp/yt-dlp"), old = Self.installed
        guard let file = latest.assets.first(where: { $0.name == "yt-dlp_macos.zip" }), old.map({ GitHubRelease.isNewer(latest.version, than: $0.tool) }) ?? true else {
            if let old { try Self.write(Versions(tool: old.tool, checked: Date())) }
            return false
        }
        let zip = Tool.folder.appendingPathComponent("yt-dlp.new.zip")
        defer { try? FileManager.default.removeItem(at: zip) }
        // Also if this fails: the next page without a video is no reason to fetch it all over again.
        if let old { try Self.write(Versions(tool: old.tool, checked: Date())) }
        try await file.fetch(to: zip) { _ in }
        try await Self.place(zip, as: latest.version)
        try Self.write(Versions(tool: latest.version, checked: Date()))
        return true
    }

    private static func write(_ v: Versions) throws { try JSONEncoder().encode(v).write(to: note, options: .atomic) }

    /// Each version has a folder of its own, and "yt-dlp" leads to the one to use. What is running keeps its own.
    private static func place(_ zip: URL, as version: String) async throws {
        // This becomes the name of a folder.
        guard version.count < 40, version.first?.isNumber == true, version.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }) else { throw DownloadError.damaged }
        let fm = FileManager.default, fresh = Tool.folder.appendingPathComponent("yt-dlp.fresh", isDirectory: true), home = Tool.folder.appendingPathComponent("yt-dlp-" + version, isDirectory: true)
        try fm.createDirectory(at: Tool.folder, withIntermediateDirectories: true)
        try? fm.removeItem(at: fresh)
        defer { try? fm.removeItem(at: fresh) }
        // The user has allowed this app, and this is a part of it.
        let unpacked = try await Tool.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", "--noqtn", zip.path, fresh.path])
        let program = fresh.appendingPathComponent("yt-dlp_macos")
        guard unpacked.status == 0, fm.isExecutableFile(atPath: program.path) else { throw unpacked.errors.contains("No space") ? DownloadError.diskFull(needed: 200 << 20) : .damaged }
        // Starting it once here means that nobody has to wait for macOS to check it later.
        guard try await Tool.run(program, ["--version"], deadline: 180).status == 0 else { throw DownloadError.unsupported("The video engine doesn’t run on this Mac.") }
        try? fm.removeItem(at: home)
        try fm.moveItem(at: fresh, to: home)
        let link = Tool.folder.appendingPathComponent("yt-dlp"), new = Tool.folder.appendingPathComponent("yt-dlp.link")
        try? fm.removeItem(at: new)
        try fm.createSymbolicLink(atPath: new.path, withDestinationPath: home.lastPathComponent)
        guard rename(new.path, link.path) == 0 else { throw DownloadError.cannotWrite(String(cString: strerror(errno))) }
    }

    /// Clears away what an earlier run may have left behind: an engine that is still at work, what it was told, and
    /// versions that have been replaced. Once something has been started, this would take it for a leftover.
    static func tidy() {
        let fm = FileManager.default, home = real(Tool.folder)
        var pids = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        for pid in pids.prefix(max(0, count)) where pid > 1 {
            var info = proc_bsdinfo(), path = [CChar](repeating: 0, count: 4096)
            // Only ones whose app is gone.
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0, info.pbi_ppid == 1, info.pbi_uid == getuid(),
                  proc_pidpath(pid, &path, UInt32(path.count)) > 0, String(cString: path).hasPrefix(home + "/yt-dlp") else { continue }
            kill(pid, SIGKILL)
        }
        try? fm.removeItem(at: desks)
        let current = try? fm.destinationOfSymbolicLink(atPath: Tool.folder.appendingPathComponent("yt-dlp").path)
        guard let current else { return }
        for name in (try? fm.contentsOfDirectory(atPath: Tool.folder.path)) ?? [] where name.hasPrefix("yt-dlp") && name != "yt-dlp" && name != current {
            try? fm.removeItem(at: Tool.folder.appendingPathComponent(name))
        }
    }

    // MARK: - Asking

    /// Why a page couldn't be read.
    struct Problem: Error {
        /// For the user.
        var text: String
        /// Nothing that yt-dlp knows is here. Any other way of looking is as good.
        var isUnknownPage = false
        /// A bad connection or a busy server. Later it may well work.
        var isTemporary = false
        /// What the server has answered instead, if that was the reason.
        var code: Int?

        var asDownloadError: DownloadError { isTemporary ? .network(text) : .unsupported(text) }
    }

    /// What it said about a page a moment ago. Choosing a quality and downloading it follow each other closely, and
    /// asking takes a few seconds.
    private var recent: [String: (time: Date, answer: Data)] = [:]
    private var asking: [String: SharedWork<Data>] = [:]

    /// Everything yt-dlp can tell about a page.
    /// - Parameters:
    ///   - visitor: the browser's cookies, for videos that not everybody gets to see.
    ///   - isFresh: don't settle for what it said a moment ago.
    func read(_ page: URL, as visitor: RequestSpec?, _ options: [String], isFresh: Bool = false) async throws -> [String: Any] {
        // Somebody who is signed in may get to see something else.
        let key = page.absoluteString + options.joined(separator: " ") + (ProxySettings.current?.address ?? "") + (visitor?.cookies.map { "\($0.domain)\($0.name)=\($0.value)" }.sorted().joined() ?? "")
        var data: Data
        if !isFresh, let known = recent[key], Date().timeIntervalSince(known.time) < 900 { data = known.answer }
        else if !isFresh, let work = asking[key] { data = try await work.value() }
        else {
            try await ready()
            let work = SharedWork { () -> Data in
                let result = try await Self.attempt(page, as: visitor) { try await Self.run(page, as: $0, ["-J", "--no-warnings", "--socket-timeout", "15"] + options, deadline: 120) }
                guard Self.isAnswer(result), result.output.count > 2 else { throw Self.explain(result.errors) }
                return result.output
            }
            asking[key] = work
            defer { if asking[key] === work { asking[key] = nil } }
            data = try await work.value()
            recent = recent.filter { Date().timeIntervalSince($0.value.time) < 900 }
            recent[key] = (Date(), data)
        }
        guard let info = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { recent[key] = nil; throw Problem(text: "This page couldn’t be read.") }
        // A broadcast ends, and a page without a video can get one.
        if info["is_live"] as? Bool == true || (info["formats"] as? [Any])?.isEmpty != false && (info["entries"] as? [Any])?.isEmpty != false && info["url"] == nil { recent[key] = nil }
        return info
    }

    /// Tries it as the visitor and as a stranger, in the order that makes sense for the site.
    static func attempt(_ page: URL, as visitor: RequestSpec?, _ body: (RequestSpec?) async throws -> Tool.Result) async throws -> Tool.Result {
        guard let visitor, !visitor.cookies.isEmpty else { return try await body(nil) }
        if isYouTube(page) {
            // YouTube is at its best for strangers: others get fewer qualities and more puzzles, and an account could be
            // blocked for it. So the user's own is only used for what nobody else gets to see.
            let result = try await body(nil), text = result.errors.lowercased()
            guard result.status != 0, ["--cookies", "sign in", "log in", "members"].contains(where: text.contains) else { return result }
            return try await body(visitor)
        }
        let result = try await body(visitor)
        if isAnswer(result) || explain(result.errors).isUnknownPage { return result }
        // Cookies can also be in the way.
        let other = try await body(nil)
        return isAnswer(other) ? other : result
    }

    /// Whether it has found something out. A photo among the videos of a post counts as a failure, but the videos are there all the same.
    private static func isAnswer(_ result: Tool.Result) -> Bool {
        if result.status == 0 { return true }
        guard result.output.first == UInt8(ascii: "{"), let info = (try? JSONSerialization.jsonObject(with: result.output)) as? [String: Any] else { return false }
        return [info["formats"], info["entries"]].contains { ($0 as? [Any])?.contains { ($0 as? [String: Any])?.isEmpty == false } == true }
    }

    /// What to ask when one video is wanted. A post on Instagram can begin with photos, and comes as a whole anyway.
    static func oneVideo(on page: URL) -> [String] {
        let isPost = ["instagram.com", "www.instagram.com"].contains(page.host?.lowercased()) && page.pathComponents.contains("p")
        return ["--no-playlist", "--playlist-items", isPost ? "1:20" : "1"]
    }

    /// The first of several that there is something to play of, and its number on the page.
    static func firstVideo(in answer: [String: Any]) -> (info: [String: Any], item: Int) {
        let all = (answer["entries"] as? [Any] ?? []).enumerated().compactMap { n, e in (e as? [String: Any]).map { (info: $0, item: ($0["playlist_index"] as? NSNumber)?.intValue ?? n + 1) } }
        return all.first { ($0.info["formats"] as? [Any])?.isEmpty == false } ?? all.first ?? (answer, 1)
    }

    static func isYouTube(_ page: URL) -> Bool { ["youtube.com", "youtu.be"].contains { page.host?.lowercased() == $0 || page.host?.lowercased().hasSuffix("." + $0) == true } }

    /// The same visitor for what Downpour itself asks. It mustn't tell YouTube who is looking: whether a video takes an account is
    /// for the engine to find out.
    static func strangerToYouTube(_ visitor: RequestSpec) -> RequestSpec {
        var r = visitor
        r.cookies.removeAll { c in URL(string: "https://" + c.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))).map(isYouTube) ?? false }
        return r
    }

    /// - Parameter work: a folder that it may write to.
    static func run(_ page: URL, as visitor: RequestSpec?, _ options: [String], in work: URL? = nil, proxy: ProxySettings? = .current, deadline: Double? = nil, onLine: (@Sendable (String) -> Void)? = nil) async throws -> Tool.Result {
        let fm = FileManager.default, desk = desks.appendingPathComponent(UUID().uuidString, isDirectory: true), cache = Tool.folder.appendingPathComponent("cache", isDirectory: true)
        for folder in [desk, cache] { try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        defer { try? fm.removeItem(at: desk) }
        // The user's own settings, plugins and programs for yt-dlp are none of this one's business.
        var arguments = ["--ignore-config", "--no-plugin-dirs", "--cache-dir", cache.path] + options
        if let solver { arguments += ["--no-js-runtimes", "--js-runtimes", "quickjs:" + solver.path] }
        var way = proxy ?? .system
        if way == nil { way = await .fromFile(for: page) }
        if let way { arguments += ["--proxy", way.address] }
        // A page that is on this Mac itself may go wherever it wants here. To all the others, only a proxy is open.
        var doors: [Int]?
        if !ContentFinder.isThisMac(page.host ?? "") {
            doors = []
            for proxy in way.map({ [$0] }) ?? ProxySettings.withoutBeingTold() where (1...65_535).contains(proxy.port) { if await ContentFinder.leadsHere(proxy.host) { doors?.append(proxy.port) } }
        }
        if let visitor, !visitor.cookies.isEmpty {
            let jar = desk.appendingPathComponent("cookies")
            guard fm.createFile(atPath: jar.path, contents: Data(cookieFile(visitor.cookies).utf8), attributes: [.posixPermissions: 0o600]) else { throw DownloadError.cannotWrite("the disk may be full") }
            arguments += ["--cookies", jar.path]
            if let agent = visitor.userAgent, !isYouTube(page) { arguments += ["--user-agent", agent] }
        }
        // Everybody on this Mac can see what programs are started with, so the address is given to it to read.
        arguments += ["--batch-file", "-"]
        let program = real(Tool.managedTool), fence = fence(work: work, desk: desk, cache: cache, doors: doors)
        return try await Tool.run(URL(fileURLWithPath: fence.first ?? program), (fence.isEmpty ? [] : fence.dropFirst() + [program]) + arguments, input: Data((page.absoluteString + "\n").utf8),
                                  environment: ["TMPDIR": desk.path + "/"], deadline: deadline, onLine: onLine)
    }

    /// yt-dlp reads whatever a website sends, and runs some of it. So macOS keeps it away from everything that is the
    /// user's: it can't read their files or the clipboard, only write where it is told to, and start nothing but its own helpers. Nor can it
    /// get macOS or another app to do any of that, or talk to programs on this Mac.
    /// - Parameter doors: the ports on this Mac that are open to it all the same. Nil stands for all of them.
    private static func fence(work: URL?, desk: URL, cache: URL, doors: [Int]?) -> [String] {
        let guardian = "/usr/bin/sandbox-exec"
        guard FileManager.default.isExecutableFile(atPath: guardian) else { return [] }
        let helpers = [solver, Tool.find("ffmpeg"), Tool.find("ffprobe")].compactMap { $0.map(real) }
        var rules = """
        (version 1)
        (allow default)
        (deny file-read-data (subpath "/Users") (subpath "/Volumes") (subpath (param "HOME")))
        (deny file-write*)
        (allow file-read-data (subpath (param "TOOLS")))
        (allow file-read-data file-write* (subpath (param "DESK")) (subpath (param "CACHE")))
        (allow file-write* (literal "/dev/null"))
        (deny process-exec*)
        (deny lsopen)
        (deny appleevent-send)
        (deny mach-lookup (global-name "com.apple.pasteboard.1"))
        (allow process-exec* (subpath (param "TOOLS")))
        """
        var values = ["HOME": NSHomeDirectory(), "TOOLS": real(Tool.folder), "DESK": real(desk), "CACHE": real(cache)]
        if let work { values["WORK"] = real(work); rules += "\n(allow file-read-data file-write* (subpath (param \"WORK\")))" }
        for (i, path) in helpers.enumerated() { values["HELPER\(i)"] = path; rules += "\n(allow process-exec* file-read-data (literal (param \"HELPER\(i)\")))" }
        if let doors { rules += "\n(deny network-outbound (remote ip \"localhost:*\"))" + doors.map { "\n(allow network-outbound (remote ip \"localhost:\($0)\"))" }.joined() }
        #if DEBUG
        // The tests have a stand-in for yt-dlp, which is a script and may ask a server of theirs.
        if let door = ProcessInfo.processInfo.environment["DOWNPOUR_FENCE_PORT"] { rules += "\n(allow network-outbound (remote ip \"localhost:\(door)\"))" }
        if let test = ProcessInfo.processInfo.environment["DOWNPOUR_FENCE_ALSO"] { values["TEST"] = real(URL(fileURLWithPath: test)); rules += "\n(allow process-exec* file-read-data (subpath (param \"TEST\")))" }
        #endif
        return [guardian] + values.flatMap { ["-D", "\($0)=\($1)"] } + ["-p", rules]
    }

    /// Without any links on the way, which is how macOS sees it.
    private static func real(_ url: URL) -> String {
        guard let path = realpath(url.path, nil) else { return url.path }
        defer { free(path) }
        return String(cString: path)
    }

    /// The format that Netscape once used, which yt-dlp still reads.
    static func cookieFile(_ cookies: [BrowserCookie]) -> String {
        let later = Int(Date().timeIntervalSince1970) + 7 * 86400
        return "# Netscape HTTP Cookie File\n" + cookies.compactMap { c in
            let bare = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
            let fields = [c.hostOnly ? bare : "." + bare, c.hostOnly ? "FALSE" : "TRUE", c.path, c.secure ? "TRUE" : "FALSE", "\(later)", c.name, c.value]
            // These would begin a field or a line of their own.
            return fields.contains { $0.contains { $0 == "\t" || $0.isNewline } } ? nil : fields.joined(separator: "\t") + "\n"
        }.joined()
    }

    /// yt-dlp's last error line, without its prefixes.
    static func explain(_ errors: String) -> Problem {
        // Some of them go back to the beginning of the line first.
        let lines = errors.replacingOccurrences(of: "\r", with: "").split(whereSeparator: \.isNewline).filter { $0.contains("ERROR") }
        // What comes after this one is only that it couldn't go on.
        guard let line = lines.last(where: { $0.contains("] Got error: ") }) ?? lines.last else { return Problem(text: "This page couldn’t be read.") }
        // It can repeat what a page says, at any length.
        var text = String(line.prefix(600))
        if let r = text.range(of: "ERROR: ") { text = String(text[r.upperBound...]) }
        if text.hasPrefix("["), let i = text.firstIndex(of: "]") { text = text[text.index(after: i)...].trimmingCharacters(in: .whitespaces) }
        if text.hasPrefix("Got error: ") { text.removeFirst(11) }
        // The site's own number for the video.
        if let i = text.firstIndex(of: ":"), text[text.index(after: i)...].hasPrefix(" "), text[..<i].allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }), text[..<i].count >= 6 || text[..<i].contains(where: \.isNumber) {
            text = String(text[text.index(i, offsetBy: 2)...])
        }
        if text.contains("Unsupported URL") { return Problem(text: "No downloadable video was found on this page.", isUnknownPage: true) }
        // Vimeo, for one, checks whether it is talking to a browser. yt-dlp says that it takes a login, but in the browser everybody can watch. The extension sees what the browser gets.
        if text.contains("impersonat") || text.contains("TLS fingerprint") || text.contains("web client only works when logged-in") || text.localizedCaseInsensitiveContains("cloudflare") { return Problem(text: "This site only lets browsers in. Play the video in your browser, and click Download there.") }
        let start = String(line.prefix(4000)), code = start.range(of: #"(?<=HTTP Error )\d{3}"#, options: .regularExpression).flatMap { Int(start[$0]) }
        // It only tries again what may work the next time, so what it has given up is still that.
        let isTemporary = code.map { !DownloadError.http($0).isPermanent } ?? ["] Got error: ", "TransportError", "timed out", "Connection reset", "Connection refused", "Connection aborted", "Failed to establish a new connection", "getaddrinfo", "Failed to resolve", "nodename nor servname", "Network is unreachable", "IncompleteRead", "SSLError", "UNEXPECTED_EOF"].contains(where: start.contains)
        if text.localizedCaseInsensitiveContains("drm") { return Problem(text: DownloadError.protected.message) }
        // Its advice is for people who use it in Terminal.
        for tail in ["; please report", ". Use --", " Use --", ". See  http", ". See http", ". Install ", " (caused by", ". Giving up after"] { if let r = text.range(of: tail) { text = String(text[..<r.lowerBound]) } }
        return Problem(text: isTemporary ? "The site can’t be reached at the moment." : "The site says: " + String(text.prefix(220)), isTemporary: isTemporary, code: code)
    }
}

extension ProxySettings {
    /// A SOCKS proxy from the Mac's own settings. Python knows about the other kinds, but not about this one.
    static var system: ProxySettings? {
        guard let all = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any], (all[kCFNetworkProxiesSOCKSEnable as String] as? NSNumber)?.boolValue == true,
              let host = all[kCFNetworkProxiesSOCKSProxy as String] as? String, !host.isEmpty else { return nil }
        return ProxySettings(kind: .socks, host: host, port: (all[kCFNetworkProxiesSOCKSPort as String] as? NSNumber)?.intValue ?? 1080)
    }

    /// The ones that Python goes by when it isn't told about any: those in the environment, or in the Mac's settings.
    static func withoutBeingTold(_ environment: [String: String] = ProcessInfo.processInfo.environment, _ settings: [String: Any]? = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) -> [ProxySettings] {
        environment.filter { ["http_proxy", "https_proxy", "all_proxy"].contains($0.key.lowercased()) && !$0.value.isEmpty }.values.map { var p = ProxySettings(kind: .http, host: "", port: 80); p.understand($0); return p }
            + ["HTTP", "HTTPS"].compactMap { kind in
                guard (settings?[kind + "Enable"] as? NSNumber)?.boolValue == true, let host = settings?[kind + "Proxy"] as? String, !host.isEmpty else { return nil }
                return ProxySettings(kind: .http, host: host, port: (settings?[kind + "Port"] as? NSNumber)?.intValue ?? 80)
            }
    }

    /// In companies and universities, and with some apps that are proxies themselves, the Mac's settings only name a file that says which proxy is for which address. Python
    /// doesn't know about these. Nil if there is no such file, if it can't be had in time, or if it says that this address needs no proxy.
    static func fromFile(for url: URL, _ settings: [String: Any]? = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any], within seconds: Double = 5) async -> ProxySettings? {
        guard let settings, (settings[kCFNetworkProxiesProxyAutoConfigEnable as String] as? NSNumber)?.boolValue == true else { return nil }
        let list = CFNetworkCopyProxiesForURL(url as CFURL, settings as CFDictionary).takeRetainedValue() as? [[String: Any]] ?? []
        guard let file = list.first?[kCFProxyAutoConfigurationURLKey as String] as? URL else { return nil }
        return await withCheckedContinuation { done in Thread.detachNewThread { done.resume(returning: ask(file, about: url, seconds)) } }
    }

    private final class Answer { var list: [[String: Any]] = [], isThere = false }
    private static func ask(_ file: URL, about url: URL, _ seconds: Double) -> ProxySettings? {
        let answer = Answer(), end = monotonicNow() + seconds, mode = CFRunLoopMode("downpour.proxy" as CFString)
        var context = CFStreamClientContext(version: 0, info: Unmanaged.passUnretained(answer).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let source = CFNetworkExecuteProxyAutoConfigurationURL(file as CFURL, url as CFURL, { answer, list, error in
            let answer = Unmanaged<Answer>.fromOpaque(answer).takeUnretainedValue()
            // With an error, there is no list.
            if error == nil { answer.list = list as? [[String: Any]] ?? [] }
            answer.isThere = true
        }, &context)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, mode)
        while !answer.isThere, case let left = end - monotonicNow(), left > 0, CFRunLoopRunInMode(mode, left, true) != .finished {}
        CFRunLoopSourceInvalidate(source)
        let kinds = [kCFProxyTypeHTTP as String: Kind.http, kCFProxyTypeHTTPS as String: .http, kCFProxyTypeSOCKS as String: .socks]
        for (n, way) in answer.list.enumerated() {
            guard let kind = (way[kCFProxyTypeKey as String] as? String).flatMap({ kinds[$0] }), let host = way[kCFProxyHostNameKey as String] as? String, let port = (way[kCFProxyPortNumberKey as String] as? NSNumber)?.intValue else { return nil }
            let proxy = ProxySettings(kind: kind, host: host, port: port)
            // Often there is another way in case that one can't be reached, such as at home. A browser would try that by itself, but the engine doesn't.
            if n == answer.list.count - 1 || proxy.answers(within: (end - monotonicNow()) / 2) { return proxy }
        }
        return nil
    }
    private func answers(within seconds: Double) -> Bool {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let straight = NWParameters.tcp, known = DispatchSemaphore(value: 0)
        straight.preferNoProxies = true
        let line = NWConnection(host: .init(host), port: port, using: straight)
        nonisolated(unsafe) var isThere = false
        line.stateUpdateHandler = { state in
            switch state {
            case .ready: isThere = true; known.signal()
            case .waiting, .failed: known.signal()
            default: break
            }
        }
        line.start(queue: .global())
        defer { line.cancel() }
        return known.wait(timeout: .now() + max(0, seconds)) == .success && isThere
    }
}

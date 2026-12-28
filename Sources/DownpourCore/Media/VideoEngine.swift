import Foundation
import Observation

/// What knows how YouTube and more than 1,000 other sites hide their videos: yt-dlp, with a small JavaScript engine for
/// the puzzles on YouTube's pages. Both come inside the app. They are renewed from their projects' pages on GitHub,
/// because sites change often, and an old version stops working within weeks.
@MainActor @Observable
public final class VideoEngine {
    public private(set) var version: String?
    public private(set) var isUpdating = false
    @ObservationIgnored private var work: Task<Bool, Never>?

    public init() { version = EngineRoom.installed?.tool ?? EngineRoom.bundled?.tool }

    /// Puts it in place ahead of time, so that the first video doesn't have to wait for that. After that, looks for a
    /// newer version every few days.
    public func prepare() {
        Task(priority: .utility) {
            try? await EngineRoom.shared.ready()
            version = EngineRoom.installed?.tool ?? version
            if let last = EngineRoom.installed?.checked, Date().timeIntervalSince(last) > 3 * 86400 { await update() }
        }
    }

    /// For when a page couldn't be read. More often than not the site has changed, and a newer yt-dlp knows about it.
    /// Returns true if there was one.
    public func renew() async -> Bool {
        // Not for every page without a video.
        guard let last = EngineRoom.installed?.checked, Date().timeIntervalSince(last) > 3600 else { return false }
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
}

/// Puts the engine where it can be started, and asks it things. Whoever needs it before it is ready waits here.
actor EngineRoom {
    static let shared = EngineRoom()

    struct Versions: Codable, Equatable { var tool: String; var engine: String; var checked: Date? }
    private static var note: URL { Tool.folder.appendingPathComponent("installed.json") }
    static var installed: Versions? { (try? Data(contentsOf: note)).flatMap { try? JSONDecoder().decode(Versions.self, from: $0) } }

    /// The copy inside the app.
    private static var bundle: URL? {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["DOWNPOUR_ENGINE"] { return URL(fileURLWithPath: test, isDirectory: true) }
        #endif
        return Bundle.main.resourceURL?.appendingPathComponent("Engine", isDirectory: true)
    }
    static var bundled: Versions? { bundle.flatMap { try? Data(contentsOf: $0.appendingPathComponent("versions.json")) }.flatMap { try? JSONDecoder().decode(Versions.self, from: $0) } }

    private var preparing: Task<Void, Error>?

    // MARK: - Setting up

    /// Returns once there is an engine at least as new as the one that came with the app.
    func ready() async throws {
        if let preparing { return try await preparing.value }
        let isThere = FileManager.default.isExecutableFile(atPath: Tool.managedTool.path), bundled = Self.bundled
        if isThere, bundled == nil || Self.installed.map({ !GitHubRelease.isNewer(bundled!.tool, than: $0.tool) }) == true { return }
        guard let bundled, let folder = Self.bundle else { throw DownloadError.unsupported("The video engine is missing from this copy of Downpour. Please download Downpour again.") }
        let task = Task {
            try FileManager.default.createDirectory(at: Tool.folder, withIntermediateDirectories: true)
            try await Self.place(engine: folder.appendingPathComponent(Self.engineName))
            try await Self.place(tool: folder.appendingPathComponent("yt-dlp.zip"))
            try Self.write(Versions(tool: bundled.tool, engine: bundled.engine, checked: Date()))
        }
        preparing = task
        defer { preparing = nil }
        try await task.value
    }

    /// Fetches the newest version, if there is one.
    func renew() async throws -> Bool {
        try? await ready()
        async let tools = GitHubRelease.latest("yt-dlp/yt-dlp"), engines = GitHubRelease.latest("quickjs-ng/quickjs")
        let (tool, engine) = try await (tools, engines), old = Self.installed
        guard let toolFile = tool.assets.first(where: { $0.name == "yt-dlp_macos.zip" }), let engineFile = engine.assets.first(where: { $0.name == "qjs-darwin-" + Self.engineName.dropFirst(4) }) else { return false }
        let toolIsNew = old.map { GitHubRelease.isNewer(tool.version, than: $0.tool) } ?? true, engineIsNew = old.map { GitHubRelease.isNewer(engine.version, than: $0.engine) } ?? true
        let task = Task {
            for (asset, isNew, place) in [(engineFile, engineIsNew, Self.place(engine:)), (toolFile, toolIsNew, Self.place(tool:))] where isNew {
                let file = Tool.folder.appendingPathComponent(asset.name + ".new")
                defer { try? FileManager.default.removeItem(at: file) }
                try await asset.fetch(to: file) { _ in }
                try await place(file)
            }
        }
        try await task.value
        try Self.write(Versions(tool: toolIsNew ? tool.version : old!.tool, engine: engineIsNew ? engine.version : old!.engine, checked: Date()))
        return toolIsNew
    }

    private static var engineName: String {
        #if arch(arm64)
        "qjs-arm64"
        #else
        "qjs-x86_64"
        #endif
    }

    private static func write(_ v: Versions) throws { try JSONEncoder().encode(v).write(to: note, options: .atomic) }

    private static func place(engine file: URL) async throws {
        let fm = FileManager.default, fresh = Tool.folder.appendingPathComponent("qjs.fresh")
        try? fm.removeItem(at: fresh)
        try fm.copyItem(at: file, to: fresh)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fresh.path)
        // The user has allowed this app, and this is a part of it.
        removexattr(fresh.path, "com.apple.quarantine", 0)
        try? fm.removeItem(at: Tool.managedEngine)
        try fm.moveItem(at: fresh, to: Tool.managedEngine)
    }

    private static func place(tool zip: URL) async throws {
        let fm = FileManager.default, fresh = Tool.folder.appendingPathComponent("yt-dlp.fresh", isDirectory: true)
        try? fm.removeItem(at: fresh)
        defer { try? fm.removeItem(at: fresh) }
        let unpacked = try await Tool.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", "--noqtn", zip.path, fresh.path])
        let program = fresh.appendingPathComponent("yt-dlp_macos")
        guard unpacked.status == 0, fm.isExecutableFile(atPath: program.path) else { throw unpacked.errors.contains("No space") ? DownloadError.diskFull(needed: 200 << 20) : .damaged }
        // Starting it once here means that nobody has to wait for macOS to check it later.
        guard try await Tool.run(program, ["--version"]).status == 0 else { throw DownloadError.unsupported("The video engine doesn’t run on this Mac.") }
        let place = Tool.managedTool.deletingLastPathComponent()
        try? fm.removeItem(at: place)
        try fm.moveItem(at: fresh, to: place)
    }

    // MARK: - Asking

    /// Why a page couldn't be read.
    struct Problem: Error {
        /// For the user.
        var text: String
        /// Nothing that yt-dlp knows is here. Any other way of looking is as good.
        var isUnknownPage = false
    }

    /// What it said about a page a moment ago. Choosing a quality and downloading it follow each other closely, and
    /// asking takes a few seconds.
    private var recent: [String: (time: Date, answer: Data)] = [:]
    private var asking: [String: Task<Data, Error>] = [:]

    /// Everything yt-dlp can tell about a page.
    /// - Parameters:
    ///   - visitor: the browser's cookies, for videos that not everybody gets to see.
    ///   - isFresh: don't settle for what it said a moment ago.
    func read(_ page: URL, as visitor: RequestSpec?, _ options: [String], isFresh: Bool = false) async throws -> [String: Any] {
        // Somebody who is signed in may get to see something else.
        let key = page.absoluteString + options.joined(separator: " ") + (visitor?.cookies.map { "\($0.domain)\($0.name)=\($0.value)" }.sorted().joined() ?? "")
        var data: Data
        if !isFresh, let known = recent[key], Date().timeIntervalSince(known.time) < 900 { data = known.answer }
        else if !isFresh, let task = asking[key] { data = try await task.value }
        else {
            try await ready()
            let task = Task { try await Self.ask(page, as: visitor, options) }
            asking[key] = task
            defer { asking[key] = nil }
            data = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            recent = recent.filter { Date().timeIntervalSince($0.value.time) < 900 }
            recent[key] = (Date(), data)
        }
        guard let info = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Problem(text: "This page couldn’t be read.") }
        return info
    }

    private static func ask(_ page: URL, as visitor: RequestSpec?, _ options: [String]) async throws -> Data {
        let hasCookies = visitor?.cookies.isEmpty == false
        // YouTube is at its best for strangers. Signed-in visitors get fewer qualities, and more puzzles.
        let order = !hasCookies ? [false] : isYouTube(page) ? [false, true] : [true, false]
        var problem: Problem?
        for signedIn in order {
            let result = try await run(page, as: signedIn ? visitor : nil, ["-J", "--no-warnings", "--socket-timeout", "15"] + options)
            if result.status == 0, result.output.count > 2 { return result.output }
            let new = explain(result.errors)
            // What it told somebody who is signed in says more.
            if problem == nil || signedIn { problem = new }
            if new.isUnknownPage { break }
        }
        throw problem!
    }

    static func isYouTube(_ page: URL) -> Bool { ["youtube.com", "youtu.be"].contains { page.host?.lowercased() == $0 || page.host?.lowercased().hasSuffix("." + $0) == true } }

    static func run(_ page: URL, as visitor: RequestSpec?, _ options: [String], proxy: ProxySettings? = .current, onLine: (@Sendable (String) -> Void)? = nil) async throws -> Tool.Result {
        var arguments = ["--ignore-config", "--no-plugin-dirs", "--cache-dir", Tool.folder.appendingPathComponent("cache").path] + options
        if FileManager.default.isExecutableFile(atPath: Tool.managedEngine.path) { arguments += ["--js-runtimes", "quickjs:" + Tool.managedEngine.path] }
        if let proxy { arguments += ["--proxy", proxy.address] }
        var jar: URL?
        defer { if let jar { try? FileManager.default.removeItem(at: jar) } }
        if let visitor, !visitor.cookies.isEmpty {
            // In this user's own temporary folder, and gone as soon as yt-dlp has finished.
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("downpour-\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: file.path, contents: Data(cookieFile(visitor.cookies).utf8), attributes: [.posixPermissions: 0o600]) else { throw DownloadError.cannotWrite("the temporary folder isn’t writable") }
            jar = file
            arguments += ["--cookies", file.path]
            if let agent = visitor.userAgent, !isYouTube(page) { arguments += ["--user-agent", agent] }
        }
        return try await Tool.run(Tool.managedTool, arguments + ["--", page.absoluteString], onLine: onLine)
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
        guard let line = errors.split(whereSeparator: \.isNewline).last(where: { $0.contains("ERROR") }) else { return Problem(text: "This page couldn’t be read.") }
        var text = String(line)
        if let r = text.range(of: "ERROR: ") { text = String(text[r.upperBound...]) }
        if text.hasPrefix("["), let i = text.firstIndex(of: "]") { text = text[text.index(after: i)...].trimmingCharacters(in: .whitespaces) }
        // The site's own number for the video.
        if let r = text.range(of: #"^([\w-]{6,}|\w*\d[\w-]*): "#, options: .regularExpression) { text.removeSubrange(r) }
        if text.contains("Unsupported URL") { return Problem(text: "No downloadable video was found on this page.", isUnknownPage: true) }
        // Vimeo, for one, checks whether it is talking to a browser. The extension sees what the browser gets.
        if text.contains("impersonat") || text.contains("TLS fingerprint") || text.localizedCaseInsensitiveContains("cloudflare") { return Problem(text: "This site only lets browsers in. Play the video in your browser, and click Download there.") }
        if text.localizedCaseInsensitiveContains("drm") { return Problem(text: DownloadError.protected.message) }
        // Its advice is for people who use it in Terminal.
        for tail in ["; please report", ". Use --", " Use --", ". See  http", ". See http", ". Install "] { if let r = text.range(of: tail) { text = String(text[..<r.lowerBound]) } }
        return Problem(text: "The site says: " + String(text.prefix(220)))
    }
}

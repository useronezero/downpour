import Foundation
import Observation

/// Fetches yt-dlp for people who don't use a package manager, and keeps it current. It has to be: sites
/// like YouTube change often, and an old version stops working within weeks.
@MainActor @Observable
public final class VideoTools {
    public enum State: Equatable, Sendable {
        case missing
        /// The share that has been downloaded.
        case installing(Double)
        case ready
        case failed(String)
    }

    public private(set) var state: State
    /// What was installed here. Nil if the user has their own copy, which is theirs to update.
    public private(set) var version: String?
    /// Called when videos from these sites have become available.
    @ObservationIgnored public var onReady: (() -> Void)?
    @ObservationIgnored private var work: Task<Bool, Never>?

    private struct Installed: Codable { var tool: String; var engine: String; var checked: Date }
    private nonisolated static var note: URL { Tool.folder.appendingPathComponent("installed.json") }

    public init() {
        let saved = Self.saved
        version = saved?.tool
        state = Tool.find("yt-dlp") != nil ? .ready : .missing
    }

    private nonisolated static var saved: Installed? { (try? Data(contentsOf: note)).flatMap { try? JSONDecoder().decode(Installed.self, from: $0) } }

    public func install() { Task { _ = await update(force: true) } }
    public func cancel() { work?.cancel() }

    /// Looks for a newer version every few days, for as long as videos are being used at all.
    public func updateIfOld() {
        guard let saved = Self.saved, Date().timeIntervalSince(saved.checked) > 3 * 86400 else { return }
        Task { _ = await update(force: false) }
    }

    /// Returns true if something new was installed.
    @discardableResult
    public func update(force: Bool) async -> Bool {
        guard force || version != nil else { return false }
        if let work { return await work.value }
        let isFirst = Tool.find("yt-dlp") == nil
        if isFirst { state = .installing(0) }
        let task = Task { () -> Bool in
            do {
                let done = try await Self.fetch { share in Task { @MainActor in if case .installing(let old) = self.state, share > old { self.state = .installing(share) } } }
                version = done.version
                state = .ready
                if done.isNew { onReady?() }
                return done.isNew
            } catch {
                if isFirst { state = Task.isCancelled ? .missing : .failed(DownloadError(error).message) }
                return false
            }
        }
        work = task
        defer { work = nil }
        return await task.value
    }

    private nonisolated static func fetch(_ progress: @escaping @Sendable (Double) -> Void) async throws -> (version: String, isNew: Bool) {
        // YouTube's pages contain puzzles that take a small JavaScript engine to solve.
        async let tools = GitHubRelease.latest("yt-dlp/yt-dlp"), engines = GitHubRelease.latest("quickjs-ng/quickjs")
        let (tool, engine) = try await (tools, engines)
        #if arch(arm64)
        let engineName = "qjs-darwin-arm64"
        #else
        let engineName = "qjs-darwin-x86_64"
        #endif
        guard let toolFile = tool.assets.first(where: { $0.name == "yt-dlp_macos.zip" }), let engineFile = engine.assets.first(where: { $0.name == engineName }) else {
            throw DownloadError.unsupported("The project’s download page has changed. Update Downpour and try again.")
        }

        let old = saved
        let fm = FileManager.default, folder = Tool.folder
        let toolIsNew = old?.tool != tool.version || !fm.isExecutableFile(atPath: Tool.managedTool.path)
        let engineIsNew = old?.engine != engine.version || !fm.isExecutableFile(atPath: Tool.managedEngine.path)
        let total = Double((toolIsNew ? toolFile.size : 0) + (engineIsNew ? engineFile.size : 0))

        if engineIsNew {
            let file = folder.appendingPathComponent("engine.new")
            try await engineFile.fetch(to: file) { progress(Double($0) / total) }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            try? fm.removeItem(at: Tool.managedEngine)
            try fm.moveItem(at: file, to: Tool.managedEngine)
        }
        if toolIsNew {
            let zip = folder.appendingPathComponent("yt-dlp.zip"), fresh = folder.appendingPathComponent("yt-dlp.new", isDirectory: true)
            let before = engineIsNew ? engineFile.size : 0
            defer { try? fm.removeItem(at: zip); try? fm.removeItem(at: fresh) }
            try await toolFile.fetch(to: zip) { progress(Double(before + $0) / total) }
            try? fm.removeItem(at: fresh)
            let unpacked = try await Tool.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", zip.path, fresh.path])
            guard unpacked.status == 0, fm.isExecutableFile(atPath: fresh.appendingPathComponent("yt-dlp_macos").path) else { throw DownloadError.damaged }
            // Starting it once here means the user doesn't have to wait for macOS to check it later.
            let test = try await Tool.run(fresh.appendingPathComponent("yt-dlp_macos"), ["--version"])
            guard test.status == 0 else { throw DownloadError.unsupported("yt-dlp doesn’t run on this Mac.") }
            let place = Tool.managedTool.deletingLastPathComponent()
            try? fm.removeItem(at: place)
            try fm.moveItem(at: fresh, to: place)
        }
        try JSONEncoder().encode(Installed(tool: tool.version, engine: engine.version, checked: Date())).write(to: note, options: .atomic)
        return (tool.version, toolIsNew)
    }

    /// Removes the copy that was installed here.
    public func remove() {
        try? FileManager.default.removeItem(at: Tool.folder)
        version = nil
        state = Tool.find("yt-dlp") != nil ? .ready : .missing
    }
}

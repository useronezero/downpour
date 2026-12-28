import Foundation

/// Has yt-dlp do the fetching as well as the looking. It is slower at that than Downpour, but knows a few protocols
/// that aren't worth building in, and some servers let nobody else in.
final class ToolDownload: PartJob, @unchecked Sendable {
    private let page: URL
    private let visitor: RequestSpec
    private let ids: [String]
    private let work: URL
    private let limiters: [RateLimiter]
    private let proxy: ProxySettings?

    private let lock = NSLock()
    private var connections: Int
    private var state = JobSnapshot()
    /// The files are fetched one after the other. This counts the ones that are finished.
    private var earlier: Int64 = 0
    /// Where each of them is.
    private var files: [String: URL] = [:]

    /// - Parameter ids: yt-dlp's names for the files.
    init(page: URL, as visitor: RequestSpec, ids: [String], work: URL, connections: Int, proxy: ProxySettings?, limiters: [RateLimiter]) {
        self.page = page; self.visitor = visitor; self.ids = ids
        self.work = work; self.connections = connections; self.proxy = proxy; self.limiters = limiters
        state.phase = .connecting
        state.resumable = true
        state.totalIsExact = false
    }

    // These count from the next time it is started.
    func setConnections(_ count: Int) { lock.withLock { connections = count } }
    func limitChanged() {}
    func reconnect() {}
    func snapshot() -> JobSnapshot { lock.withLock { state } }

    /// - Returns: the files, in the order of `ids`.
    func run() async throws -> [URL] {
        try await EngineRoom.shared.ready()
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var options = [
            "--no-playlist", "--playlist-items", "1", "--newline", "--no-color", "--no-mtime", "--continue", "--no-warnings",
            // Each by itself, with a comma. Downpour joins them.
            "-N", "\(lock.withLock { connections })", "-f", ids.joined(separator: ","), "-o", work.appendingPathComponent("video.%(format_id)s.%(ext)s").path, "--progress",
            "--progress-template", "download:DP|%(progress.status)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s",
            "--print", "after_move:FILE|%(format_id)s|%(filepath)s",
        ]
        if let limit = limiters.map(\.limit).filter({ $0 > 0 }).min() { options += ["-r", "\(limit)"] }

        lock.withLock { earlier = 0 }
        let chosen = options
        let result = try await EngineRoom.attempt(page, as: visitor) { [self] in try await EngineRoom.run(page, as: $0, chosen, in: work, proxy: proxy, onLine: { [weak self] in self?.heard($0) }) }
        guard result.status == 0 else { throw result.errors.contains("Requested format is not available") ? StreamPlan.gone : EngineRoom.explain(result.errors).asDownloadError }
        return try ids.map { id in
            // It says nothing about one of several that isn't there.
            guard let file = lock.withLock({ files[id] }), file.path.hasPrefix(work.path + "/"), FileManager.default.fileExists(atPath: file.path) else { throw StreamPlan.gone }
            if Muxer.isWebPage(file) { try? FileManager.default.removeItem(at: file); throw DownloadError.unsupported("The site sent a web page instead of the video.") }
            return file
        }
    }

    private func heard(_ line: String) {
        let f = line.split(separator: "|", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
        func number(_ i: Int) -> Int64? { Double(f[i]).flatMap { Int64(checked: max(0, $0)) } }
        if f.first == "FILE", f.count > 2 { return lock.withLock { files[f[1]] = URL(fileURLWithPath: f[2...].joined(separator: "|")) } }
        guard f.first == "DP", f.count == 6 else { return }
        lock.withLock {
            state.phase = .downloading
            let now = number(2) ?? 0, whole = number(3) ?? number(4) ?? 0
            state.received = earlier.plus(now)
            state.total = earlier.plus(max(whole, now))
            state.speed = Double(number(5) ?? 0)
            state.spans = [Stretch(start: 0, filled: state.progress ?? 0, end: 1, active: true)]
            if f[1] == "finished" { earlier = earlier.plus(max(whole, now)) }
        }
    }
}

import Foundation

/// Has yt-dlp do the fetching as well as the looking. It is slower at that than Downpour, but knows a few protocols
/// that aren't worth building in.
final class ToolDownload: @unchecked Sendable {
    private let page: URL
    private let visitor: RequestSpec?
    private let format: String
    private let sort: String?
    private let ext: String
    private let work: URL
    private let limiters: [RateLimiter]
    private let proxy: ProxySettings?

    private let lock = NSLock()
    private var connections: Int
    private var state = JobSnapshot()
    /// Picture and sound are fetched one after the other. This counts the ones that are finished.
    private var earlier: Int64 = 0

    init(page: URL, as visitor: RequestSpec?, format: String, sort: String?, ext: String, work: URL, connections: Int, proxy: ProxySettings?, limiters: [RateLimiter]) {
        self.page = page; self.visitor = visitor; self.format = format; self.sort = sort; self.ext = ext
        self.work = work; self.connections = connections; self.proxy = proxy; self.limiters = limiters
        state.phase = .connecting
        state.resumable = true
        state.totalIsExact = false
    }

    func setConnections(_ count: Int) { lock.withLock { connections = count } }
    func snapshot() -> JobSnapshot { lock.withLock { state } }

    func run() async throws -> URL {
        try await EngineRoom.shared.ready()
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var options = [
            "--no-playlist", "--playlist-items", "1", "--newline", "--no-color", "--no-mtime", "--continue", "--no-warnings",
            // Picture and sound stay two files, which are joined further down.
            "-N", "\(lock.withLock { connections })", "-f", format.replacingOccurrences(of: "+", with: ","), "-o", work.appendingPathComponent("video.%(format_id)s.%(ext)s").path, "--progress",
            "--progress-template", "download:DP|%(progress.status)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s",
            "--progress-template", "postprocess:PP|%(progress.status)s",
        ]
        if let sort { options += ["-S", sort] }
        if let limit = limiters.map(\.limit).filter({ $0 > 0 }).min() { options += ["-r", "\(limit)"] }

        lock.withLock { earlier = 0 }
        let chosen = options
        let result = try await EngineRoom.attempt(page, as: visitor) { [self] in try await EngineRoom.run(page, as: $0, chosen, in: work, proxy: proxy, onLine: { [weak self] in self?.progress($0) }) }
        guard result.status == 0 else { throw EngineRoom.explain(result.errors).asDownloadError }

        let files = ((try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("video.") && !["part", "ytdl"].contains($0.pathExtension) }
        guard let file = files.first else { throw DownloadError.unsupported("The video engine finished without producing a file.") }
        if files.count == 1, Muxer.container(of: file) != "ts" { return file }
        lock.withLock { state.phase = .processing("Joining video"); state.fraction = 1; state.speed = 0 }
        let inputs = files.map { Muxer.Input(url: $0, container: $0.pathExtension == "webm" ? "webm" : "mp4", isVideo: !["m4a", "mp3", "aac", "opus", "ogg"].contains($0.pathExtension)) }
        return try await Muxer.mux(inputs.sorted { $0.isVideo && !$1.isVideo }, in: work)
    }

    private func progress(_ line: String) {
        let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        func number(_ i: Int) -> Int64? { f.count > i ? Double(f[i]).flatMap { Int64(checked: max(0, $0)) } : nil }
        if f.first == "PP" { lock.withLock { state.phase = .processing("Joining video"); state.fraction = 1; state.speed = 0 }; return }
        guard f.first == "DP", f.count >= 6 else { return }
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

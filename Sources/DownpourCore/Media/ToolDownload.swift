import Foundation

/// Has yt-dlp do the fetching as well as the looking. It is slower at that than Downpour, but knows a few protocols
/// that aren't worth building in.
public final class ToolDownload: DownloadJob, @unchecked Sendable {
    public var onEvent: ((JobEvent) -> Void)?

    private let page: URL
    private let visitor: RequestSpec?
    private let format: String
    private let sort: String?
    private let ext: String
    private let work: URL
    private let estimate: Int64?
    private let limiters: [RateLimiter]
    private let proxy: ProxySettings?

    private let lock = NSLock()
    private var connections: Int
    private var task: Task<Void, Never>?
    private var state = JobSnapshot()
    /// Picture and sound are fetched one after the other. This counts the ones that are finished.
    private var earlier: Int64 = 0
    private var stopping: [() -> Void] = []
    private var restarting = false

    public init(page: URL, as visitor: RequestSpec? = nil, format: String, sort: String?, ext: String, work: URL, estimate: Int64?, options: EngineOptions = .init(), limiters: [RateLimiter] = []) {
        self.page = page; self.visitor = visitor; self.format = format; self.sort = sort; self.ext = ext
        self.work = work; self.estimate = estimate; self.limiters = limiters
        connections = options.connections
        proxy = options.proxy
    }

    public func start() {
        lock.withLock {
            guard task == nil else { return }
            state.phase = .connecting
            state.resumable = true
            state.totalIsExact = false
            task = Task { [self] in
                do {
                    var file: URL
                    repeat { file = try await run() } while lock.withLock { defer { restarting = false }; return restarting }
                    end(.finished)
                    onEvent?(.finished(file))
                } catch is CancellationError { end(.stopped) } catch {
                    let e = DownloadError(error)
                    end(.failed(e))
                    onEvent?(.failed(e))
                }
            }
        }
    }

    private func end(_ phase: JobPhase) {
        let waiting: [() -> Void] = lock.withLock {
            state.phase = phase
            state.speed = 0
            task = nil
            defer { stopping = [] }
            return stopping
        }
        waiting.forEach { $0() }
    }

    public func stop(completion: (() -> Void)?) {
        let running: Task<Void, Never>? = lock.withLock {
            if task != nil, let completion { stopping.append(completion) }
            return task
        }
        if let running { running.cancel() } else { completion?() }
    }

    public func setConnections(_ count: Int) { lock.withLock { connections = count } }
    public func limitChanged() {}
    public func reconnect() {}
    public func snapshot() -> JobSnapshot { lock.withLock { state } }

    private func run() async throws -> URL {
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
        let result = try await EngineRoom.run(page, as: visitor, options, proxy: proxy, onLine: { [weak self] in self?.progress($0) })
        guard result.status == 0 else { throw DownloadError.unsupported(EngineRoom.explain(result.errors).text) }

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
        var announce = false
        lock.withLock {
            announce = state.phase == .connecting
            state.phase = .downloading
            let now = number(2) ?? 0, whole = number(3) ?? number(4) ?? 0
            state.received = earlier.plus(now)
            state.total = max(estimate ?? 0, earlier.plus(max(whole, now)))
            state.speed = Double(number(5) ?? 0)
            state.spans = [Stretch(start: 0, filled: state.progress ?? 0, end: 1, active: true)]
            if f[1] == "finished" { earlier = earlier.plus(max(whole, now)) }
        }
        if announce { onEvent?(.ready(ResourceInfo(finalURL: page, total: nil, mime: ext == "m4a" ? "audio/mp4" : "video/mp4", dispositionName: nil, etag: nil, lastModified: nil))) }
    }
}

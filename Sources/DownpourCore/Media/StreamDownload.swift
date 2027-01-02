import Foundation

/// Downloads a video that isn't simply a file: finds out where its picture and its sound are, fetches each, and joins
/// them. Also takes some of the files out of a ZIP archive.
public final class StreamDownload: DownloadJob, @unchecked Sendable {
    public var onEvent: ((JobEvent) -> Void)?

    private let spec: RequestSpec
    private let source: MediaSource
    private let work: URL
    private let options: EngineOptions
    private let limiters: [RateLimiter]

    private let lock = NSLock()
    // Guarded by `lock`.
    private var connections: Int
    private var task: Task<Void, Never>?
    private var phase = JobPhase.idle
    private var stopping: [() -> Void] = []
    /// What there is to fetch, and which of it is being fetched now.
    private var parts: [JobSnapshot] = []
    private var current: (index: Int, job: any PartJob)?
    private var isAnnounced = false, note: String?, title: String?

    /// - Parameter work: a folder for what arrives. It is kept when stopping, so the download can resume.
    public init(spec: RequestSpec, source: MediaSource, work: URL, options: EngineOptions = .init(), limiters: [RateLimiter] = []) {
        self.spec = spec
        self.source = source
        self.work = work
        self.options = options
        self.limiters = limiters
        connections = options.connections
    }

    public func start() {
        lock.withLock {
            guard task == nil else { return }
            phase = .connecting
            task = Task(priority: .userInitiated) { [self] in
                do {
                    let file = try await run()
                    end(.finished)
                    onEvent?(.finished(file))
                } catch {
                    // Only if it was this one that was stopped, and not something that it was waiting for.
                    if Task.isCancelled { return end(.stopped) }
                    let e = DownloadError(error)
                    end(.failed(e))
                    onEvent?(.failed(e))
                }
            }
        }
    }

    private func end(_ final: JobPhase) {
        let waiting: [() -> Void] = lock.withLock {
            phase = final
            task = nil
            defer { stopping = [] }
            return stopping
        }
        waiting.forEach { $0() }
    }

    public func stop(completion: (() -> Void)?) {
        let running: Task<Void, Never>? = lock.withLock {
            guard let task else { return nil }
            if let completion { stopping.append(completion) }
            return task
        }
        if let running { running.cancel() } else { completion?() }
    }

    public func setConnections(_ count: Int) { lock.withLock { connections = max(1, count); return current?.job }?.setConnections(max(1, count)) }
    public func limitChanged() { lock.withLock { current?.job }?.limitChanged() }
    public func reconnect() { lock.withLock { current?.job }?.reconnect() }

    // MARK: - Work

    private var isPage: Bool { if case .tool = source { true } else { false } }
    private var hasLittle: Bool { snapshot().received < PieceDownload.little }

    private func run() async throws -> URL {
        var plan = try await look(), fruitless = 0
        while true {
            let before = snapshot().received
            do { return try await join(try await fetch(plan), plan) } catch let e as DownloadError where plan.isOurs {
                let code: Int
                switch e {
                case .http(let c), .linkExpired(let c): code = c
                case .authRequired where isPage: code = 401
                case .unsupported where isPage && hasLittle: code = 0
                default: throw e
                }
                // Addresses expire. Looking again gives new ones, and what has arrived is still good.
                fruitless = snapshot().received - before < PieceDownload.little ? fruitless + 1 : 0
                let isTurnedAway = [401, 403, 404, 410].contains(code)
                if isTurnedAway, fruitless < 3 { plan = try await look(isFresh: true) }
                // What a site doesn't give to Downpour, it perhaps gives to yt-dlp.
                else if isPage, hasLittle { plan.isOurs = false }
                // For a page, there is no link that the user could update.
                else { throw !isTurnedAway ? e : isPage ? .http(code) : DownloadError.linkExpired(code) }
            }
        }
    }

    /// Finds out where everything is. If the network or the site is in trouble, it keeps trying for as long as the regular
    /// engine would.
    private func look(isFresh: Bool = false) async throws -> StreamPlan {
        let choice = work.appendingPathComponent("choice"), isNew = !FileManager.default.fileExists(atPath: work.path)
        var source = source, tries = 0; let began = monotonicNow()
        // The source can leave open which quality it is, and the site can have other files by now. Then the first choice counts.
        if case .tool(let page, _, _, let ext) = source, let words = (try? String(contentsOf: choice, encoding: .utf8))?.split(separator: "\n"), words.count == 2 {
            source = .tool(page: page, format: String(words[0]), quality: String(words[1]), ext: ext)
        }
        while true {
            lock.withLock { phase = .connecting }
            do {
                var plan = try await StreamPlan.make(source, as: spec, isFresh: isFresh, proxy: options.proxy)
                plan.isRenewed = isFresh
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                if isPage { try "\(plan.format)\n\(plan.quality)".write(to: choice, atomically: true, encoding: .utf8) }
                lock.withLock { note = plan.note ?? note; title = plan.title }
                return plan
            } catch {
                try Task.checkCancellation()
                let e = DownloadError(error), isOnline = Reachability.shared.isOnline
                if isOnline { tries += 1 }
                let isUnreached = if case .network = e { monotonicNow() - began < options.patience } else { false }
                guard !isOnline || !e.isPermanent && (tries < (isNew ? 4 : options.maxAttempts) || !isNew && isUnreached) else { throw e }
                lock.withLock { phase = isOnline ? .retrying : .offline }
                repeat { try await Task.sleep(for: .seconds(min(30, 0.5 * pow(2, Double(max(0, tries - 1)))))) } while !Reachability.shared.isOnline
            }
        }
    }

    /// Fetches what isn't there yet. The sound comes before the picture: it is small, and once it is there, the size of
    /// everything is known.
    private func fetch(_ plan: StreamPlan) async throws -> [URL] {
        if !plan.isOurs, case .tool(let page, _, _, _) = source {
            let files = plan.tracks.map { work.appendingPathComponent($0.name + "." + $0.container) }
            let job = ToolDownload(page: page, item: plan.item, as: spec, plan.tracks, to: files, work: work.appendingPathComponent("engine", isDirectory: true), connections: lock.withLock { connections }, proxy: options.proxy, limiters: limiters, patience: options.patience)
            lock.withLock { phase = .downloading; parts = [JobSnapshot()]; current = (0, job) }
            announce()
            try await job.run()
            regret(job.lost)
            return files
        }
        let tracks = plan.tracks, files = tracks.map { work.appendingPathComponent($0.name + "." + $0.container) }
        func isThere(_ t: Int) -> Bool { FileManager.default.fileExists(atPath: files[t].path) }
        // Small pieces of several tracks are fetched side by side, if all of them are for the same visitor.
        let groups = tracks.allSatisfy { $0.parts != nil && $0.request == tracks[0].request } ? [Array(tracks.indices)] : tracks.indices.map { [$0] }
        lock.withLock {
            phase = .downloading
            current = nil
            parts = groups.map { g in g.allSatisfy(isThere) ? Self.finished(g.map { files[$0] }) : expected(g.map { tracks[$0] }) }
        }
        for (n, whole) in groups.enumerated().reversed() {
            let group = whole.filter { !isThere($0) }, made: [URL]
            if group.isEmpty { continue }
            if tracks[group[0]].parts == nil { made = [try await fetchFile(tracks[group[0]], n)] } else {
                let job = PieceDownload(group.map { tracks[$0] }, work: work, connections: lock.withLock { connections }, proxy: options.proxy, limiters: limiters, patience: options.patience, isRenewed: plan.isRenewed)
                lock.withLock { current = (n, job) }
                made = try await job.run { [self] in
                    let s = job.snapshot()
                    if s.totalIsExact, let total = s.total { try PartFile.makeSure(of: total - s.received + tracks.flatMap(\.entries).reduce(0) { $0.plus($1.size) }, in: work) }
                    if n == 0 { announce() }
                }
                regret(job.lost)
            }
            for (from, to) in zip(made, group.map { files[$0] }) { try FileManager.default.moveItem(at: from, to: to) }
            lock.withLock { current = nil; parts[n] = Self.finished(whole.map { files[$0] }) }
        }
        return files
    }

    /// Says so if pieces are missing in the result.
    private func regret(_ pieces: (Int, of: Int)) {
        let (lost, all) = pieces
        if lost > 0 { lock.withLock { note = [note, lost == 1 ? "One of \(all) pieces isn’t on the server any more, so there is a short gap." : "\(lost) of \(all) pieces aren’t on the server any more, so there are short gaps."].compactMap { $0 }.joined(separator: " ") } }
    }

    /// An ordinary file is a job for the regular engine.
    private func fetchFile(_ track: StreamPlan.Track, _ n: Int, isSecondTry: Bool = false) async throws -> URL {
        let part = work.appendingPathComponent(track.name + ".part"), state = work.appendingPathComponent(track.name + ".state")
        // The address is new. On another server, the same file can have another date, and there its size and contents have to do.
        SegmentedDownload.edit(state) { saved in
            if saved.finalURL.host != track.request.url.host { saved.etag = nil; saved.lastModified = nil }
            saved.finalURL = track.request.url
        }
        var options = options
        options.connections = lock.withLock { connections }
        options.largestRequest = track.largestRequest
        // Whoever has looked at the video has said this name, and the address may only be good for that one.
        var request = track.request
        request.userAgent = request.userAgent ?? RequestSpec.defaultUserAgent
        let job = SegmentedDownload(spec: request, part: part, state: state, options: options, limiters: limiters)
        lock.withLock { current = (n, job) }
        do {
            let file = try await job.run { [self] info in
                // Joining takes a second copy. It is better to know now that there is no room for that than at the end.
                try PartFile.makeSure(of: lock.withLock { parts[n].total = info.total; return parts.count < 2 ? 0 : parts.reduce(0) { $0.plus($1.total ?? 0) } }, in: work)
                if n == 0 { announce() }
            }
            if !Muxer.isWebPage(file) { return file }
            try? FileManager.default.removeItem(at: file)
            throw DownloadError.http(403)
        } catch DownloadError.fileChanged where !isSecondTry && job.snapshot().received < PieceDownload.little {
            for file in [part, state] { try? FileManager.default.removeItem(at: file) }
            return try await fetchFile(track, n, isSecondTry: true)
        }
    }

    /// Everything is under way, and what was there from an earlier run belongs to it.
    private func announce() {
        guard lock.withLock({ defer { isAnnounced = true }; return !isAnnounced }) else { return }
        onEvent?(.ready(ResourceInfo(finalURL: spec.url, total: nil, mime: source.isVideo ? "video/mp4" : nil, dispositionName: lock.withLock { title }, etag: nil, lastModified: nil)))
    }

    private func join(_ files: [URL], _ plan: StreamPlan) async throws -> URL {
        announce()
        if case .zip(let entries) = source { return try unpack(entries, files, plan) }
        lock.withLock { phase = .processing("Joining video") }
        let film = try await Muxer.mux(zip(files, plan.tracks).map { .init(url: $0, container: $1.container, isVideo: $1.isVideo, turns: PieceDownload.turns(in: $0, of: $1, work)) }, in: work, soundOnly: plan.isSoundOnly) { [self] text in lock.withLock { note = [note, text].compactMap { $0 }.joined(separator: " ") } }
        // Where only the pictures and the sound were encrypted, everything around them looks right, whatever the key was.
        var closed: [(at: Double, lasts: Double)] = []
        for track in plan.tracks { _ = track.parts?.reduce(0.0) { if $1.key?.method.isInside == true { closed.append(($0, $1.duration)) }; return $0 + $1.duration } }
        if !closed.isEmpty, await !Muxer.isReadable(film, at: zip([0, closed.count / 2, closed.count - 1], [0, 0.5, 0.75]).map { closed[$0].at + closed[$0].lasts * $1 }) {
            // Whoever tries again, perhaps with another key, begins anew.
            (files + [film]).forEach { try? FileManager.default.removeItem(at: $0) }
            throw DownloadError.wrongKey
        }
        return film
    }

    /// One file comes out as it is, several in a folder.
    private func unpack(_ entries: [ZipIndex.Entry], _ stretches: [URL], _ plan: StreamPlan) throws -> URL {
        lock.withLock { phase = .processing("Unpacking") }
        let folder = work.appendingPathComponent("files", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        var taken = Set<String>(), files: [URL] = [], bad: ZipIndex.Entry?
        defer { if files.count < entries.count { try? FileManager.default.removeItem(at: folder) } }
        for (stretch, track) in zip(stretches, plan.tracks) {
            let base = track.entries[0].offset
            do { files += try Unzip.unpack(track.entries, from: stretch, base: base, into: folder, taken: &taken) } catch let damage as Unzip.Damaged {
                // All that lies before this file is good. So that stays, and the next try goes on from there.
                let good = min(damage.entry.offset - base, PartFile.size(of: [stretch])), part = work.appendingPathComponent(track.name + ".part")
                rename(stretch.path, part.path)
                truncate(part.path, good)
                bad = bad ?? damage.entry
            }
        }
        if let bad { throw DownloadError.unsupported("“\(bad.name)” arrived damaged. Try again to fetch it once more. If that doesn’t help, the ZIP file itself is damaged.") }
        if entries.count == 1 {
            guard entries[0].isLink else { return files[0] }
            let goal = Unzip.goal(of: files[0]).map { "“\(FileNaming.visible($0))”" } ?? "another file"
            throw DownloadError.unsupported("“\(entries[0].name)” is only a link to \(goal). Pick that one instead, or take the whole file.")
        }
        let left = Unzip.makeLinks(plan.tracks.flatMap(\.entries), at: files, below: folder)
        Unzip.joinTwins(files)
        if let one = left.first { lock.withLock { note = left.count == 1 ? "“\(one.name)” is a link that leads out of this ZIP, so it was left out." : "\(left.count) links lead out of this ZIP, so they were left out." } }
        return folder
    }

    // MARK: - Progress

    private static func finished(_ files: [URL]) -> JobSnapshot {
        var s = JobSnapshot()
        s.received = files.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int64) ?? 0) }
        s.total = s.received
        s.resumable = true
        s.spans = [Stretch(start: 0, filled: 1, end: 1, active: false)]
        return s
    }

    /// Until it is their turn.
    private func expected(_ tracks: [StreamPlan.Track]) -> JobSnapshot {
        var s = JobSnapshot()
        s.received = tracks.reduce(0) { $0 + SegmentedDownload.received(work.appendingPathComponent($1.name + ".state")) }
        s.total = tracks.contains { $0.size == nil } ? nil : tracks.reduce(0) { $0.plus($1.size!) }
        s.totalIsExact = false
        return s
    }

    public func snapshot() -> JobSnapshot {
        let (phase, now, expected, note) = lock.withLock { (self.phase, current, parts, self.note) }
        var parts = expected
        if let now {
            parts[now.index] = now.job.snapshot()
            if parts[now.index].total == nil { parts[now.index].total = expected[now.index].total; parts[now.index].totalIsExact = false }
        }
        var s = JobSnapshot.together(parts)
        s.phase = phase
        s.note = note
        guard phase == .downloading else { s.speed = 0; s.connections = []; if case .processing = phase { s.fraction = 1 }; return s }
        // While one follows the other, the whole goes on.
        if let one = now.map({ parts[$0.index].phase }), [.retrying, .offline].contains(one) || one == .connecting && s.received == 0 { s.phase = one }
        return s
    }
}

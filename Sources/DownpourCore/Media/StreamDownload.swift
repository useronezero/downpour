import CommonCrypto
import Foundation

/// Downloads a video that is served as many small pieces, then joins them into one file.
public final class StreamDownload: DownloadJob, @unchecked Sendable {
    public var onEvent: ((JobEvent) -> Void)?

    private let spec: RequestSpec
    private let source: MediaSource
    private let work: URL
    private let limiters: [RateLimiter]
    private let proxy: ProxySettings?
    private let maxWorkers = 32

    private let lock = NSLock()
    // Guarded by `lock`.
    private var connections: Int
    private var task: Task<Void, Never>?
    private var phase = JobPhase.idle
    private var plan: StreamPlan?
    /// Known when every piece is a byte range.
    private var exactTotal: Int64?
    private var pieces: [[Piece]] = []
    private var workers: [Worker] = []
    private var received: Int64 = 0
    private var meter = SpeedMeter()
    private var stopping: [() -> Void] = []
    /// Does the fetching for the few sites where Downpour can't.
    private var helper: ToolDownload?

    private enum Piece: Equatable { case waiting, active, done(Int64), missing }

    /// - Parameter work: a folder for the pieces. It is kept when stopping, so the download can resume.
    public init(spec: RequestSpec, source: MediaSource, work: URL, options: EngineOptions = .init(), limiters: [RateLimiter] = []) {
        self.spec = spec
        self.source = source
        self.work = work
        self.limiters = limiters
        proxy = options.proxy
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
                } catch is CancellationError {
                    end(.stopped)
                } catch {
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
            workers.forEach { $0.close() }
            workers = []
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

    public func setConnections(_ count: Int) { lock.withLock { connections = max(1, count); helper?.setConnections(connections) } }
    public func limitChanged() {}
    public func reconnect() { lock.withLock { workers }.forEach { $0.abort() } }

    // MARK: - Work

    private func run() async throws -> URL {
        do { return try await fetchAndJoin() } catch is StreamPlan.NotOurs { return try await handOver() }
    }

    private func handOver() async throws -> URL {
        guard case .tool(let page, let format, let sort, let ext) = source else { throw DownloadError.damaged }
        try Task.checkCancellation()
        onEvent?(.ready(ResourceInfo(finalURL: spec.url, total: nil, mime: "video/mp4", dispositionName: nil, etag: nil, lastModified: nil)))
        let helper = lock.withLock { () -> ToolDownload in
            let h = ToolDownload(page: page, as: spec, format: format, sort: sort, ext: ext, work: work.appendingPathComponent("engine", isDirectory: true), connections: connections, proxy: proxy, limiters: limiters)
            self.helper = h
            return h
        }
        return try await helper.run()
    }

    private func look(using fetcher: Fetcher, isFresh: Bool) async throws -> StreamPlan {
        guard case .tool(let page, let format, let sort, _) = source else { return try await StreamPlan.make(source, using: fetcher) }
        return try await StreamPlan.page(page, format, sort, as: spec, isFresh: isFresh, proxy: proxy)
    }

    private func fetchAndJoin() async throws -> URL {
        var plan = try await look(using: Fetcher(spec, proxy: proxy), isFresh: false)
        let fetcher = Fetcher(plan.visitor ?? spec, proxy: proxy)
        try prepare(plan)
        onEvent?(.ready(ResourceInfo(finalURL: spec.url, total: nil, mime: source.isVideo ? "video/mp4" : nil, dispositionName: nil, etag: nil, lastModified: nil)))

        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                self.lock.withLock {
                    let now = monotonicNow()
                    self.meter.sample(self.received, at: now)
                    self.workers.forEach { $0.meter.sample($0.bytes, at: now) }
                }
            }
        }
        defer { ticker.cancel() }

        // Addresses of pieces can expire while downloading. Looking up the playlist again gives new ones.
        do {
            for round in 0... {
                do { try await fetchAll(plan, keys: KeyCache(fetcher)); break } catch let e as DownloadError {
                    guard case .http(let code) = e, [401, 403, 410].contains(code) else { throw e }
                    guard round < 3 else { throw DownloadError.linkExpired(code) }
                    let fresh = try await look(using: fetcher, isFresh: true)
                    guard Self.layout(fresh) == Self.layout(plan) else { throw DownloadError.linkExpired(code) }
                    plan = fresh
                }
            }
        } catch let e as DownloadError {
            // What a site doesn't give to Downpour, it perhaps gives to yt-dlp.
            switch e { case .http, .linkExpired, .unsupported: if case .tool = source { throw StreamPlan.NotOurs() }; throw e; default: throw e }
        }

        if case .zip(let entries) = source { return try unpack(entries, plan) }
        lock.withLock { phase = .processing("Joining video") }
        var inputs: [Muxer.Input] = []
        for (t, track) in plan.tracks.enumerated() { inputs.append(.init(url: try join(t, track), container: track.container, isVideo: track.isVideo)) }
        try Task.checkCancellation()
        return try await Muxer.mux(inputs, in: work)
    }

    /// One file comes out as it is, several in a folder.
    private func unpack(_ entries: [ZipIndex.Entry], _ plan: StreamPlan) throws -> URL {
        lock.withLock { phase = .processing("Unpacking") }
        let folder = work.appendingPathComponent("files", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        var taken = Set<String>(), files: [URL] = []
        for (t, track) in plan.tracks.enumerated() {
            guard !lock.withLock({ pieces[t].contains(.missing) }) else { throw DownloadError.http(404) }
            let stretch = try join(t, track)
            files += try Unzip.unpack(track.entries, from: stretch, base: track.entries[0].offset, into: folder, taken: &taken)
            try? FileManager.default.removeItem(at: stretch)
        }
        return entries.count == 1 ? files[0] : folder
    }

    /// Finds out which pieces an earlier run left behind.
    private func prepare(_ plan: StreamPlan) throws {
        let fm = FileManager.default
        let note = work.appendingPathComponent("layout")
        let layout = Self.layout(plan)
        if (try? String(contentsOf: note, encoding: .utf8)) != layout {
            try? fm.removeItem(at: work)
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            try layout.write(to: note, atomically: true, encoding: .utf8)
        }
        var total: Int64 = 0
        let found = plan.tracks.enumerated().map { t, track in
            track.parts.indices.map { i -> Piece in
                guard let size = try? fm.attributesOfItem(atPath: file(t, i).path)[.size] as? Int64 else { return .waiting }
                total += size
                return .done(size)
            }
        }
        let sizes = plan.tracks.flatMap(\.parts).map { $0.range.map { Int64($0.count) } ?? $0.size }
        let exact = sizes.contains { $0 == nil } ? nil : sizes.reduce(Int64(0)) { $0.plus($1!) }
        lock.withLock { self.plan = plan; pieces = found; received = total; exactTotal = exact; phase = .downloading }
    }

    /// Pieces from an earlier run are only of use if this hasn't changed.
    private static func layout(_ plan: StreamPlan) -> String {
        plan.tracks.map { t in
            let end = t.id.isEmpty ? "" : "\(t.id):\(t.parts.last?.range?.upperBound ?? 0):"
            return end + "\(t.container):\(t.parts.count)" + (t.entries.first.map { "@\($0.offset)" } ?? "")
        }.joined(separator: ",")
    }

    private func file(_ track: Int, _ index: Int) -> URL { work.appendingPathComponent(String(format: "%d-%06d", track, index)) }

    private func fetchAll(_ plan: StreamPlan, keys: KeyCache) async throws {
        let jar = URLSessionConfiguration.ephemeral.httpCookieStorage, who = plan.visitor ?? spec
        who.fill(jar)
        let crew = (0..<maxWorkers).map { Worker(who, index: $0, configuration: .download(jar: jar, proxy: proxy, perHost: 1), limiters: limiters) }
        lock.withLock { workers.forEach { $0.close() }; workers = crew }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in crew { group.addTask { try await self.keepFetching(worker, plan, keys) } }
            // Not `waitForAll`: that would leave the others waiting for work after one has failed.
            while try await group.next() != nil {}
        }
    }

    private func keepFetching(_ worker: Worker, _ plan: StreamPlan, _ keys: KeyCache) async throws {
        while true {
            try Task.checkCancellation()
            let job: (Int, Int)?? = lock.withLock {
                guard pieces.contains(where: { $0.contains(.waiting) || $0.contains(.active) }) else { return .some(nil) }
                guard worker.index < connections else { return nil }
                for t in pieces.indices {
                    if let i = pieces[t].firstIndex(of: .waiting) { pieces[t][i] = .active; return .some((t, i)) }
                }
                return pieces.contains { $0.contains(.active) } ? nil : .some(nil)
            }
            guard let job else { try await Task.sleep(for: .milliseconds(200)); continue }
            guard let (t, i) = job else { return }
            do {
                let size = try await fetch(plan.tracks[t].parts[i], as: plan.visitor ?? spec, to: file(t, i), worker, keys)
                lock.withLock { pieces[t][i] = .done(size) }
            } catch {
                lock.withLock { pieces[t][i] = .waiting }
                guard case .http(404) = DownloadError(error) else { throw error }
                // One lost piece is a small jump in the picture. Many means something is wrong.
                let tooMany: Bool = lock.withLock {
                    pieces[t][i] = .missing
                    return pieces[t].filter { $0 == .missing }.count > max(1, pieces[t].count / 100)
                }
                if tooMany { throw error }
            }
        }
    }

    private func fetch(_ part: StreamPlan.Part, as who: RequestSpec, to file: URL, _ worker: Worker, _ keys: KeyCache) async throws -> Int64 {
        if let bytes = part.bytes {
            do { try bytes.write(to: file, options: .atomic) } catch { throw DownloadError.diskFull(needed: Int64(bytes.count)) }
            lock.withLock { received += Int64(bytes.count) }
            return Int64(bytes.count)
        }
        let scratch = file.appendingPathExtension("tmp")
        let request = who.urlRequest(to: part.url, range: part.range.map { "bytes=\($0.lowerBound)-\($0.upperBound - 1)" })
        var attempt = 0
        while true {
            try Task.checkCancellation()
            var counted: Int64 = 0
            do {
                try await worker.fetch(request, to: scratch, expecting: part.range) { [self] n in
                    lock.withLock { received += Int64(n); counted += Int64(n) }
                }
                if let range = part.range, counted != range.count { throw DownloadError.network("The connection was lost.") }
                if let key = part.key { try decrypt(scratch, key: try await keys.key(key.url), iv: key.iv) }
                try? FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: scratch, to: file)
                return (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? counted
            } catch {
                try? FileManager.default.removeItem(at: scratch)
                lock.withLock { received -= counted }
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                let e = DownloadError(error)
                attempt += 1
                if e.isPermanent || attempt >= 8 && Reachability.shared.isOnline { throw e }
                if !Reachability.shared.isOnline {
                    attempt = 0
                    lock.withLock { phase = .offline }
                    while !Reachability.shared.isOnline { try await Task.sleep(for: .milliseconds(500)) }
                    lock.withLock { phase = .downloading }
                }
                try await Task.sleep(for: .seconds(min(10, 0.3 * pow(2, Double(attempt)))))
            }
        }
    }

    /// The standard's own encryption, whose key is served next to the video.
    private func decrypt(_ file: URL, key: Data, iv: Data) throws {
        let input = try Data(contentsOf: file, options: .mappedIfSafe)
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else { throw DownloadError.protected }
        for padding in [CCOptions(kCCOptionPKCS7Padding), 0] {
            var output = Data(count: input.count + kCCBlockSizeAES128)
            var size = 0
            let capacity = output.count
            let status = output.withUnsafeMutableBytes { o in input.withUnsafeBytes { i in key.withUnsafeBytes { k in iv.withUnsafeBytes { v in
                CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), padding, k.baseAddress, key.count, v.baseAddress,
                        i.baseAddress, input.count / 16 * 16, o.baseAddress, capacity, &size)
            } } } }
            if status == kCCSuccess {
                try output.prefix(size).write(to: file, options: .atomic)
                return
            }
        }
        throw DownloadError.unsupported("Couldn't decrypt part of the video.")
    }

    private func join(_ t: Int, _ track: StreamPlan.Track) throws -> URL {
        let output = work.appendingPathComponent("track\(t).\(track.container)")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        for i in track.parts.indices {
            try Task.checkCancellation()
            guard let data = try? Data(contentsOf: file(t, i), options: .mappedIfSafe) else { continue } // a missing piece
            do { try handle.write(contentsOf: data) } catch { throw DownloadError.diskFull(needed: Int64(data.count)) }
        }
        return output
    }

    // MARK: - Progress

    public func snapshot() -> JobSnapshot {
        if let helper = lock.withLock({ phase == .connecting || phase == .downloading ? helper : nil }) { return helper.snapshot() }
        return lock.withLock {
            var s = JobSnapshot()
            s.phase = phase
            s.received = received
            s.resumable = true
            s.totalIsExact = exactTotal != nil
            s.speed = phase == .downloading ? meter.rate : 0
            s.connections = workers.prefix(connections).map(\.info)
            guard plan != nil else { return s }

            let all = pieces.flatMap { $0 }
            let sizes = pieces.map { track -> (known: Int64, count: Int) in
                track.reduce(into: (0, 0)) { if case .done(let n) = $1 { $0.0 += n; $0.1 += 1 } }
            }
            if let exactTotal { s.total = exactTotal }
            else if zip(sizes, pieces).allSatisfy({ $0.count > 0 || $1.isEmpty }) {
                let estimate = zip(sizes, pieces).reduce(Int64(0)) { $0 + $1.0.known * Int64($1.1.count) / Int64(max(1, $1.0.count)) }
                s.total = max(estimate, received)
            }
            let done = all.filter { if case .done = $0 { return true } else { return $0 == .missing } }.count
            if case .processing = phase { s.fraction = 1 } else if !all.isEmpty, exactTotal == nil { s.fraction = Double(done) / Double(all.count) }

            // Neighbouring pieces in the same state are drawn as one.
            var i = 0
            while i < all.count {
                func kind(_ p: Piece) -> Int { switch p { case .waiting: 0; case .active: 1; case .done, .missing: 2 } }
                var j = i
                while j < all.count, kind(all[j]) == kind(all[i]), kind(all[i]) != 1 || j == i { j += 1 }
                let a = Double(i) / Double(all.count), b = Double(j) / Double(all.count)
                s.spans.append(Stretch(start: a, filled: kind(all[i]) == 2 ? b : a, end: b, active: kind(all[i]) == 1))
                i = j
            }
            return s
        }
    }
}

/// Fetches one piece at a time into a file, over its own connection.
private final class Worker: SessionGuard, URLSessionDataDelegate, @unchecked Sendable {
    let index: Int
    private let limiters: [RateLimiter]
    private var session: URLSession!
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var waiter: CheckedContinuation<Void, Error>?
    private var handle: FileHandle?
    private var failure: DownloadError?
    private var onBytes: ((Int) -> Void)?
    private var answered = false
    private var partial = false
    private let interrupt = DispatchSemaphore(value: 0)

    // Guarded by the job's lock, except for being bumped here.
    private(set) var bytes: Int64 = 0
    var meter = SpeedMeter()

    init(_ spec: RequestSpec, index: Int, configuration: URLSessionConfiguration, limiters: [RateLimiter]) {
        self.index = index
        self.limiters = limiters
        super.init(spec)
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: q)
    }

    var info: ConnectionInfo {
        let (busy, answered) = lock.withLock { (task != nil, self.answered) }
        return ConnectionInfo(id: index, received: bytes, speed: busy ? meter.rate : 0, status: !busy ? .idle : answered ? .receiving : .connecting)
    }

    func close() { session.invalidateAndCancel(); interrupt.signal() }
    func abort() { lock.withLock { task }?.cancel(); interrupt.signal() }

    func fetch(_ request: URLRequest, to file: URL, expecting range: Range<Int64>?, onBytes: @escaping (Int) -> Void) async throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw DownloadError.cannotWrite("the folder isn't writable") }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var request = request
        request.timeoutInterval = 25
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let t = session.dataTask(with: request)
                let cancelled: Bool = lock.withLock {
                    if Task.isCancelled { return true }
                    task = t; waiter = c; self.handle = handle; failure = nil; self.onBytes = onBytes; answered = false; partial = range != nil
                    return false
                }
                if cancelled { c.resume(throwing: CancellationError()) } else { t.resume() }
            }
        } onCancel: { settle(CancellationError(), cancel: true) }
    }

    private func settle(_ error: Error?, cancel: Bool = false) {
        let (c, t): (CheckedContinuation<Void, Error>?, URLSessionDataTask?) = lock.withLock {
            defer { waiter = nil; task = nil; handle = nil; onBytes = nil }
            return (waiter, task)
        }
        if cancel { t?.cancel(); interrupt.signal() }
        if let error { c?.resume(throwing: error) } else { c?.resume() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let ok = lock.withLock { () -> Bool in
            answered = true
            // A server that ignores the range would hand us the whole file for every piece.
            if partial, status == 200 { failure = .unsupported("The server doesn't support downloading this video in parts."); return false }
            if (200..<300).contains(status) { return true }
            failure = .http(status)
            return false
        }
        completionHandler(ok ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (h, report) = lock.withLock { dataTask === task ? (handle, onBytes) : (nil, nil) }
        guard let h else { return }
        do { try h.write(contentsOf: data) } catch {
            lock.withLock { failure = .diskFull(needed: Int64(data.count)) }
            dataTask.cancel()
            return
        }
        bytes += Int64(data.count)
        report?(data.count)
        let wait = limiters.map { $0.charge(data.count) }.max() ?? 0
        if wait > 0.005 {
            while interrupt.wait(timeout: .now()) == .success {}
            _ = interrupt.wait(timeout: .now() + min(wait, 20))
        }
    }

    func urlSession(_ session: URLSession, task finished: URLSessionTask, didCompleteWithError error: Error?) {
        guard lock.withLock({ finished === task }) else { return }
        let why = lock.withLock { failure }
        // An abort (after sleep, say) is a reason to try again, not to give up.
        let cancelled = (error as NSError?)?.code == NSURLErrorCancelled
        settle(why ?? (cancelled ? DownloadError.network("The connection was reset.") : error))
    }
}

/// Encryption keys are small and shared by many pieces, so each is fetched once.
private actor KeyCache {
    private let fetcher: Fetcher
    private var keys: [URL: Task<Data, Error>] = [:]
    init(_ fetcher: Fetcher) { self.fetcher = fetcher }

    func key(_ url: URL) async throws -> Data {
        if let known = keys[url] { return try await known.value }
        let task = Task { [fetcher] in try await fetcher.get(url).0 }
        keys[url] = task
        return try await task.value
    }
}

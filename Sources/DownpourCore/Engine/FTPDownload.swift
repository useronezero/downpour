import CurlShim
import Foundation

/// Downloads a file from an FTP server over several connections. FTP is old and simple, so this is too: every
/// connection is a thread that fetches one range after another.
public final class FTPDownload: DownloadJob, @unchecked Sendable {
    public var onEvent: ((JobEvent) -> Void)?

    private let spec: RequestSpec
    /// Only the thread in charge changes it, with the `lock`.
    private var part: URL
    private let state: URL
    private let options: EngineOptions
    private let limiters: [RateLimiter]
    /// FTP servers rarely allow more, and the rest would only be refused.
    private static let limit = 8

    private let lock = NSLock()
    // Guarded by `lock`.
    private var map: SegmentMap?
    private var file: PartFile?
    private var streamed: Int64 = 0
    private var workers: [Worker] = []
    /// How many connections to use: as set, and as the server has put up with so far.
    private var most: Int
    private var wanted: Int
    private var growAt = 0.0
    /// The most that have been getting something at the same time.
    private var proven = 0
    /// How often the file had to be begun from its first byte, on servers that can't do otherwise.
    private var starts = 0
    /// How often there was another version of it before anything had arrived.
    private var renewals = 0
    /// Somebody has been given another version. From then on, whoever is still getting this one is left in peace.
    private var isOutdated = false
    /// It is another version every time, so somebody is still writing it.
    private var isGrowing = false
    private var isRunning = false
    private var phase = JobPhase.idle
    private var modified: String?
    private var canResume = true
    /// Whether anything has ever come from the middle of the file.
    private var hasSkipped = false
    /// The server wouldn't tell the size, so whether the file exists only shows when it arrives.
    private var isBlind = false
    private var isReady = false
    private var meter = SpeedMeter()
    private var failures = 0
    private var lastProblem: DownloadError?
    /// When something last came.
    private var lastNews = monotonicNow()
    private var stopping: [() -> Void] = []
    private var lastSave = 0.0

    public init(spec: RequestSpec, part: URL, state: URL, options: EngineOptions, limiters: [RateLimiter]) {
        self.spec = spec; self.part = part; self.state = state; self.options = options; self.limiters = limiters
        most = min(Self.limit, options.connections)
        wanted = most
    }

    // MARK: - Control

    public func start() {
        let mayStart: Bool = lock.withLock { defer { isRunning = true; phase = .connecting }; return !isRunning }
        if mayStart { Thread.detachNewThread { self.run() } }
    }

    public func stop(completion: (() -> Void)?) {
        let isIdle: Bool = lock.withLock {
            if !isRunning { return true }
            if let completion { stopping.append(completion) }
            isRunning = false
            return false
        }
        if isIdle { completion?() }
    }

    public func setConnections(_ count: Int) { lock.withLock { most = max(1, min(Self.limit, count)); wanted = most } }
    public func limitChanged() {}
    public func reconnect() {
        // What can only come in one go would have to begin again. If that connection is dead, it won't be long until somebody notices.
        lock.withLock { if map != nil, canResume { workers.forEach { $0.isCancelled = true } } }
    }

    public func snapshot() -> JobSnapshot {
        lock.withLock {
            var s = JobSnapshot()
            s.phase = phase
            s.received = map?.received ?? streamed
            s.total = map?.total
            s.resumable = map != nil && canResume
            if options.isListed { s.part = part }
            meter.sample(s.received)
            s.speed = phase == .downloading ? meter.rate : 0
            s.connections = workers.map { ConnectionInfo(id: $0.id, received: $0.bytes, speed: $0.meter.rate, status: $0.bytes > 0 ? .receiving : .connecting) }
            if let map, map.total > 0 {
                let total = Double(map.total)
                s.spans = map.segments.map { Stretch(start: Double($0.start) / total, filled: Double($0.written) / total, end: Double($0.end) / total, active: $0.owner != nil && !$0.isDone) }
            }
            return s
        }
    }

    // MARK: - The thread in charge

    private func run() {
        switch prepare() {
        case .failure(let error): return end(.failed(error))
        case .success: break
        }
        var id = 0
        while true {
            enum Step { case wait, more, again, done, stop, fail(DownloadError) }
            let step: Step = lock.withLock {
                let now = monotonicNow()
                workers.forEach { $0.meter.sample($0.bytes, at: now) }
                if !isRunning { return .stop }
                if map?.isComplete == true, workers.isEmpty { return .done }
                // Nothing of the old version is there yet, so it may as well be the new one.
                if lastProblem == .fileChanged, workers.isEmpty, map?.received == 0, !isGrowing {
                    renewals += 1; lastProblem = nil; failures = 0; isOutdated = false
                    if renewals <= 3 { file = nil; return .again }
                    // What comes in one go can't be a mixture of two versions. So that is how to get what was there a moment ago, whatever is added meanwhile.
                    isGrowing = true; canResume = false
                }
                if let lastProblem, workers.isEmpty, lastProblem.isPermanent || failures > 8 && now - lastNews > options.patience || starts > 5 { return .fail(lastProblem) }
                // One too many may have been a passing problem. Try again now and then.
                if wanted < most, now > growAt { wanted += 1; growAt = now + 10 }
                if map?.isComplete != true, workers.count < (map == nil || !canResume ? 1 : wanted), failures == 0 && !isOutdated || workers.isEmpty { return .more }
                return .wait
            }
            switch step {
            case .wait: Thread.sleep(forTimeInterval: 0.05)
            case .done: return end(.finished)
            case .stop:
                while lock.withLock({ !workers.isEmpty }) { Thread.sleep(forTimeInterval: 0.02) }
                return end(.stopped)
            case .fail(let error): return end(.failed(error))
            case .again: if case .failure(let error) = prepare() { return end(.failed(error)) }
            case .more:
                let count = lock.withLock { failures }
                if count > 0, !rest(after: count) { lock.withLock { failures = 1 } }
                id += 1
                let w = Worker(id: id, job: self)
                lock.withLock { workers.append(w) }
                Thread.detachNewThread { self.work(w) }
                // One after the other, as servers tend to dislike a crowd at the door.
                Thread.sleep(forTimeInterval: 0.03)
            }
            if lock.withLock({ monotonicNow() - lastSave > 2 }) { save(); if let why = follow() { return end(.failed(why)) } }
        }
    }

    /// Goes on with the file where it is by now, if somebody has renamed its folder or moved it.
    /// - Returns: what to say if it is gone.
    private func follow() -> DownloadError? {
        guard options.isListed, let file = lock.withLock({ file }) else { return nil }
        let place = file.place(after: part)
        if case .at(let url) = place { lock.withLock { part = url }; return nil }
        lock.withLock { workers.forEach { $0.isCancelled = true } }
        while lock.withLock({ !workers.isEmpty }) { Thread.sleep(forTimeInterval: 0.02) }
        // Out of the Trash it can be put back, and then it goes on.
        if place == .inTrash, lock.withLock({ canResume && map != nil }) { return .partGone(part) }
        // Nothing of what was noted down is true any more.
        lock.withLock { (map, streamed) = (nil, 0) }
        try? FileManager.default.removeItem(at: state)
        return .partDeleted(file: part.lastPathComponent)
    }

    /// Waits before another try, longer and longer. Without a network, only until there is one again, and that isn't the server's fault.
    /// - Returns: false if there was no network.
    private func rest(after failures: Int) -> Bool {
        let isOnline = Reachability.shared.isOnline, until = monotonicNow() + (isOnline ? min(20, 0.5 * pow(2, Double(failures - 1))) : 20)
        lock.withLock { phase = isOnline ? .retrying : .offline }
        while monotonicNow() < until, lock.withLock({ isRunning }), isOnline || !Reachability.shared.isOnline { Thread.sleep(forTimeInterval: 0.05) }
        if !isOnline { lock.withLock { phase = .connecting; lastNews = monotonicNow() } }
        return isOnline
    }

    private func end(_ last: JobPhase) {
        var last = last
        // A slow disk needs seconds to write down what came last. Whoever asks how far it is mustn't have to wait for that.
        if last == .finished {
            let (target, size) = lock.withLock { (file, map?.total ?? streamed) }
            target?.truncate(to: size)
            if target?.barrier() == false { last = .failed(.cannotWrite(String(cString: strerror(EIO)))) }
        }
        if let why = follow(), last == .finished { last = .failed(why) }
        // A disk that takes nothing any more may not have what it got just before that either.
        if case .failed(.cannotWrite) = last {} else if last != .finished { save() }
        let waiting: [() -> Void] = lock.withLock {
            file = nil
            phase = last
            isRunning = false
            defer { stopping = [] }
            return stopping
        }
        if last == .finished, !options.isListed { try? FileManager.default.removeItem(at: state) }
        waiting.forEach { $0() }
        if case .failed(let error) = last { onEvent?(.failed(error)) }
        if last == .finished { onEvent?(.finished(part)) }
    }

    /// Finds out how large the file is, and what is left of an earlier try.
    private func prepare() -> Result<Void, DownloadError> {
        // What is there already can be seen, even if it takes a while to reach the server. If that is everything, nobody has to be asked.
        if let saved = leftover() { lock.withLock { (map, modified) = (saved.map, saved.lastModified) }; if saved.map.isComplete { return .success(()) } }
        var look = ftp_result(), tries = 0
        while true {
            guard lock.withLock({ isRunning }) else { return .success(()) }
            look = fetch(from: 0, count: -1, onlyLook: true, Worker(id: 0, job: self))
            if look.code == 0 || error(for: look).isPermanent { break }
            tries += 1
            // Nobody should have to wait an hour to learn that a server doesn't exist. But one that has sent something before may only be away for a while.
            guard tries < 4 || lock.withLock({ map != nil && monotonicNow() - lastNews < options.patience }) else { break }
            if !rest(after: tries) { tries = 0 }
        }
        // That may have taken hours, so look again.
        let saved = leftover()
        if look.code == FTP_NO_SUCH_FILE, saved != nil { return .failure(.linkExpired(404)) }
        if look.code == FTP_NO_SUCH_FILE {
            // It may only mean that the server doesn't answer such questions. Ask for the file itself.
            do { let opened = try PartFile(url: part, size: nil, startOver: true); lock.withLock { map = nil; file = opened; isBlind = true } } catch { return .failure(DownloadError(error)) }
            return .success(())
        }
        guard look.code == 0 else { return lock.withLock { isRunning } ? .failure(error(for: look)) : .success(()) }
        let date = look.modified > 0 ? "\(look.modified)" : nil, size = look.size >= 0 ? look.size : nil

        do {
            if let saved {
                guard size == saved.map.total, saved.lastModified == nil || date == nil || saved.lastModified == date || options.ignoresDates else { return .failure(.fileChanged) }
                let opened = try PartFile(url: part, size: size, startOver: false)
                lock.withLock { map = saved.map; file = opened }
            } else {
                let opened = try PartFile(url: part, size: size, startOver: true)
                lock.withLock { map = size.map { SegmentMap(total: $0) }; file = opened }
            }
        } catch { return .failure(DownloadError(error)) }
        lock.withLock {
            if let file, map != nil { SegmentedDownload.keepTogether(&map!, in: file, options) }
            modified = date ?? saved?.lastModified
            phase = .downloading
            lastNews = monotonicNow()
        }
        onEvent?(.ready(ResourceInfo(finalURL: spec.url, total: size, mime: nil, dispositionName: nil, etag: nil, lastModified: date)))
        return .success(())
    }

    /// What is there from an earlier try.
    private func leftover() -> SegmentedDownload.SavedState? {
        guard var saved = (try? Data(contentsOf: state)).flatMap({ try? JSONDecoder().decode(SegmentedDownload.SavedState.self, from: $0) }), saved.keepOnly(whatIsIn: part) else { return nil }
        return saved
    }

    private func save() {
        let (current, target, date) = lock.withLock { lastSave = monotonicNow(); return (canResume ? map : nil, file, modified) }
        guard let current, let target, current.received > 0 else { return }
        if target.barrier(), let data = try? JSONEncoder().encode(SegmentedDownload.SavedState(map: current, etag: nil, lastModified: date, finalURL: spec.url)) { try? data.write(to: state, options: .atomic) }
    }

    // MARK: - One connection

    fileprivate final class Worker {
        let id: Int
        unowned let job: FTPDownload
        // Guarded by the job's lock.
        var bytes: Int64 = 0
        var meter = SpeedMeter()
        var isCancelled = false
        /// Up to where it has asked. Its range can end before that by now.
        var end: Int64 = 0
        // Only used by its own thread.
        var begin: Int64 = 0
        var position: Int64 = 0
        var problem: DownloadError?
        let session = ftp_open()
        init(id: Int, job: FTPDownload) { self.id = id; self.job = job }
        deinit { ftp_close(session) }
    }

    private func work(_ w: Worker) {
        defer { lock.withLock { map?.release(w.id); workers.removeAll { $0 === w } } }
        while true {
            enum Job { case range(Int64, Int64), whole, nothing }
            let next: Job = lock.withLock {
                guard isRunning, !w.isCancelled, workers.count <= max(1, wanted) else { return .nothing }
                guard map != nil, canResume else {
                    // Only one can do that. If others are still on their way, they leave as soon as they hear that they can't have what they have asked for.
                    if map?.isComplete == true || workers.count > 1 { return .nothing }
                    // In one go, and from the beginning every time: what an earlier try has left can't be added to.
                    starts += 1
                    streamed = 0
                    map = map.map { SegmentMap(total: $0.total) }
                    _ = map?.claim(by: w.id, minSplit: 1) { _ in nil }
                    return .whole
                }
                map!.release(w.id)
                let speeds = Dictionary(uniqueKeysWithValues: workers.map { ($0.id, $0.meter.rate) })
                // Nobody can help those who are still getting an old version.
                guard let claim = map!.claim(by: w.id, minSplit: 1 << 20, delay: isOutdated ? .infinity : 0, speedOf: { speeds[$0].flatMap { $0 > 0 ? $0 : nil } }) else { return .nothing }
                w.end = claim.segment.end
                return .range(claim.segment.written, claim.segment.end - claim.segment.written)
            }
            let result: ftp_result
            switch next {
            case .nothing: return
            case .whole:
                (w.begin, w.position) = (0, 0)
                result = fetch(from: 0, count: -1, onlyLook: false, w)
            case .range(let from, let count):
                (w.begin, w.position) = (from, from)
                result = fetch(from: from, count: count, onlyLook: false, w)
            }
            let isFinished: Bool = lock.withLock {
                guard map != nil else {
                    if result.code == 0 { map = SegmentMap(total: streamed); _ = map!.claim(by: w.id, minSplit: 1) { _ in nil }; _ = map!.reserve(0, count: Int(streamed), for: w.id); map!.commit(for: w.id) }
                    return result.code == 0
                }
                return map!.segment(ownedBy: w.id)?.isDone ?? true
            }
            if isFinished { lock.withLock { failures = 0; lastProblem = nil }; continue }

            let isOver = lock.withLock { !isRunning || w.isCancelled }
            if isOver { return }
            lock.withLock {
                // If several fail in the same moment, one of them has to be the last.
                map?.release(w.id)
                workers.removeAll { $0 === w }
                map?.takeBack { id in workers.first { $0.id == id }?.end ?? 0 }
                if result.has_changed { isOutdated = true }
                // If nothing has ever come from the middle, the server can't do that, and all of it has to come in one go. Whoever has begun at the front goes on just like that.
                if result.code == FTP_NO_RESUME, !canResume || workers.isEmpty || !hasSkipped && result.reply >= 500 { canResume = false; return }
                // As long as others are getting through, this only means one connection too many. Or there is a new version of the file, and they still get the old one.
                if !workers.isEmpty { wanted = min(wanted, workers.count); growAt = monotonicNow() + 10; return }
                // Nobody is, so it wasn't that.
                wanted = max(wanted, min(most, proven))
                // If all went well, and still something is missing, it has become shorter.
                lastProblem = w.problem ?? (result.has_changed || result.code == 0 ? .fileChanged : error(for: result, wasIn: true))
                failures = w.bytes > 0 ? 1 : failures + 1
            }
            return
        }
    }

    private func fetch(from: Int64, count: Int64, onlyLook: Bool, _ w: Worker) -> ftp_result {
        let user = spec.login?.user, password = spec.login?.password
        let proxy = options.proxy?.address
        return withExtendedLifetime(w) {
            spec.url.absoluteString.withCString { url in with(user) { user in with(password) { password in with(proxy) { proxy in
                // Whatever comes as a whole may have another date, but not another size, unless it has one every time.
                let size = onlyLook ? nil : lock.withLock { isGrowing ? nil : map?.total }, date = count < 0 || options.ignoresDates ? nil : lock.withLock { modified }.flatMap(Int64.init)
                var request = ftp_request(session: w.session, url: url, user: user, password: password, proxy: proxy, from: from, count: count, size: size ?? -1, modified: date ?? -1, only_look: onlyLook, skip_size: lock.withLock { isBlind }, patience: 25,
                    receive: { data, n, context in Unmanaged<Worker>.fromOpaque(context!).takeUnretainedValue().take(data!, n) },
                    go_on: { context in let w = Unmanaged<Worker>.fromOpaque(context!).takeUnretainedValue(); return w.job.lock.withLock { w.job.isRunning && !w.isCancelled } },
                    context: Unmanaged.passUnretained(w).toOpaque())
                return ftp_fetch(&request)
            } } } }
        }
    }

    private func with<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R { if let s { return s.withCString { body($0) } } else { return body(nil) } }

    fileprivate func received(_ data: UnsafeRawPointer, _ n: Int, _ w: Worker) -> Bool {
        lock.lock()
        guard isRunning, !w.isCancelled, let file else { lock.unlock(); return false }
        var count = n
        if map != nil {
            guard let accepted = map!.reserve(w.position, count: n, for: w.id) else { lock.unlock(); return false }
            count = accepted
        }
        lock.unlock()
        do { try file.write(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: data), count: n, deallocator: .none), count: count, at: w.position) } catch {
            w.problem = DownloadError(error)
            return false
        }
        if w.position == 0, lock.withLock({ defer { isReady = true }; return isBlind && !isReady }) {
            onEvent?(.ready(ResourceInfo(finalURL: spec.url, total: nil, mime: nil, dispositionName: nil, etag: nil, lastModified: nil)))
        }
        w.position += Int64(count)
        let isDone: Bool = lock.withLock {
            if w.bytes == 0 { proven = max(proven, workers.count { $0.bytes > 0 } + 1) }
            w.bytes += Int64(count)
            lastNews = monotonicNow()
            phase = .downloading
            if w.begin > 0 { hasSkipped = true }
            // It isn't one that only sends a little and then hangs up, so the others can come back.
            if w.bytes >= options.minSplit { failures = 0; lastProblem = nil }
            guard map != nil else { streamed += Int64(count); return false }
            return map!.commit(for: w.id)
        }
        let until = monotonicNow() + min(limiters.map { $0.charge(count) }.max() ?? 0, 10)
        // Bit by bit, so that neither a pause nor whoever takes the limit away has to wait for it.
        while case let wait = until - monotonicNow(), wait > 0, limiters.contains(where: { $0.limit > 0 }), lock.withLock({ isRunning && !w.isCancelled }) { Thread.sleep(forTimeInterval: min(wait, 0.1)) }
        // Someone else has taken over the rest of this range.
        return !(isDone && count < n)
    }

    /// - Parameter wasIn: whether the server has accepted the name and the password a moment ago, so that it can't be that.
    private func error(for r: ftp_result, wasIn: Bool = false) -> DownloadError {
        func text<T>(_ letters: T) -> String { withUnsafeBytes(of: letters) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        let message = text(r.message), isFull = Self.isFull(text(r.refusal)), full = DownloadError.network("The server is full. Trying again later may help.")
        switch r.code {
        case FTP_LOGIN_DENIED: return r.reply == 421 || isFull || wasIn ? full : .authRequired(nil)
        case FTP_NO_SUCH_FILE: return .http(404)
        case FTP_ACCESS_DENIED: return r.reply == 550 ? .http(404) : .network(message)
        default: return r.reply == 550 ? .http(404) : isFull ? full : .network(message)
        }
    }

    /// Some servers have the same number for having too many guests as for a wrong password. Only the words next to it tell the two apart.
    static func isFull(_ refusal: String) -> Bool {
        let words = refusal.lowercased()
        func has(_ some: String...) -> Bool { some.contains { words.contains($0) } }
        return has("too many", "maximum", "max ", "connect more than", "no more than", "already logged in", "already connected") && has("client", "user", "connect", "session", "login", "logged in") && !has("attempt", "tries", "fail", "incorrect", "password")
    }
}

extension FTPDownload.Worker {
    fileprivate func take(_ data: UnsafeRawPointer, _ n: Int) -> Bool { job.received(data, n, self) }
}

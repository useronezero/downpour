import Foundation

/// Downloads one file over many connections at once.
///
/// The first request doubles as the probe, so nothing is wasted finding out the size. As soon as the
/// server shows it supports ranges, more connections join and split the remaining work. Each uses its
/// own URLSession, which is what guarantees its own TCP connection even on HTTP/2.
///
/// Every join is checked. Requests overlap their neighbours by a few kilobytes, and the overlap has to
/// match what the neighbour received. A stream that lost or repeated some bytes on the way (faulty
/// proxies and network filters do that) no longer lines up at its end, and is fetched again.
///
/// Threading: decisions are made on `queue`. The data path runs on each connection's own queue and
/// only takes `lock` for the few instructions needed to reserve and commit a range.
public final class SegmentedDownload: DownloadJob, @unchecked Sendable {
    public var onEvent: ((JobEvent) -> Void)?

    private let spec: RequestSpec
    private let partURL: URL
    private let stateURL: URL
    private var options: EngineOptions
    private let limiters: [RateLimiter]
    private let jar: HTTPCookieStorage?

    private let queue = DispatchQueue(label: "downpour.job", qos: .userInitiated)
    private let saver = DispatchQueue(label: "downpour.saver", qos: .utility)
    private let lock = NSLock()

    // Guarded by `lock`.
    private var map: SegmentMap?
    private var file: PartFile?
    private var streamed: Int64 = 0
    private var seams: [Seam] = []
    private var tail: Data?
    private var repairCount = 0
    private var published = JobSnapshot()

    // Confined to `queue`.
    private enum RangeSupport { case unknown, yes, no }
    private var ranges = RangeSupport.unknown
    private var connections: [Connection] = []
    /// Never reused, so a late packet from a replaced connection can't pass for a new one's.
    private var nextIndex = 0
    private var running = false
    private var info: ResourceInfo?
    private var saved: SavedState?
    /// A server answer has confirmed that we are fetching the file we think we are.
    private var validated = false
    private var sendRangeHeader = true
    private var skipRedirectShortcut = false
    /// How many connections to use, given what the server has put up with so far.
    private var cap: Int
    /// The most connections that have worked at the same time.
    private var proven = 0
    private var growAt = 0.0
    private var refusals = 0
    private var lastRefusal = 0.0
    private var attempts = 0
    /// The server has turned everybody away, but has delivered before.
    private var isBusy = false
    /// Since when nobody has got anything new, although they keep asking.
    private var inVainSince: Double?
    private var startOvers = 0
    /// How long the server took for its last answers to new connections.
    private var answerTimes: [Double] = []
    /// The same for connections that were already open, which saves them the handshakes.
    private var quickAnswerTimes: [Double] = []
    /// Since when only web pages have come in place of the file.
    private var politeSince: Double?
    private var everAnswered = false
    private var nextTry: Double?
    /// The last bytes of the file are fetched separately, to check the range that has no neighbour.
    private var askedForTail = false
    private var tailTries = 0
    private var tailAt = 0.0
    private static let mostTailTries = 5
    private var completeSince: Double?
    private var mismatches = 0
    /// How many ranges have ended without anything to compare them with.
    private var reopened = 0
    /// The parts wouldn't fit together, so the file is being fetched in one go.
    private var inOneGo = false
    private var phase = JobPhase.idle
    private var meter = SpeedMeter()
    /// What was there a moment ago, and when that was new.
    private var receivedBefore: Int64 = 0, lastNews = monotonicNow()
    private var timer: DispatchSourceTimer?
    private var watcher: UUID?
    private var lastSave = 0.0
    private var lastSavedBytes: Int64 = -1

    /// Bytes that must be found at `at`. If they aren't, `suspect` arrived damaged.
    private struct Seam { var at: Int64; var bytes: Data; var suspect: Range<Int64>; var isChecked = false }
    private static let overlap: Int64 = 8 << 10

    struct SavedState: Codable {
        var map: SegmentMap
        var etag: String?
        var lastModified: String?
        var finalURL: URL
    }

    public init(spec: RequestSpec, part: URL, state: URL, options: EngineOptions = .init(), limiters: [RateLimiter] = []) {
        self.spec = spec
        partURL = part
        stateURL = state
        self.options = options
        self.limiters = limiters
        cap = options.connections
        jar = URLSessionConfiguration.ephemeral.httpCookieStorage
        spec.fill(jar)
    }

    // MARK: - Control

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            restoreProgress()
            phase = .connecting
            watcher = Reachability.shared.observe { [weak self] online in
                self?.queue.async { self?.networkChanged(online) }
            }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
            fill()
            publish()
        }
    }

    public func stop(completion: (() -> Void)? = nil) {
        queue.async { [self] in
            if running {
                shutDown()
                save(wait: true)
                phase = .stopped
                publish()
            }
            completion?()
        }
    }

    public func setConnections(_ count: Int) {
        queue.async { [self] in
            options.connections = max(1, count)
            cap = options.connections
            let extra = connections.filter(\.isBusy).dropFirst(allowed)
            extra.forEach { stop($0, .reconfigured) }
            fill()
        }
    }

    public func limitChanged() {
        queue.async { [self] in
            // Requests already in flight were sized for the old limit. One for the whole file just waits no longer.
            guard ranges == .yes else { return connections.forEach { $0.goOn() } }
            connections.filter(\.isBusy).forEach { stop($0, .reconfigured) }
        }
    }

    public func reconnect() {
        queue.async { [self] in
            guard running else { return }
            attempts = 0
            inVainSince = nil
            nextTry = nil
            replaceConnections()
            if lock.withLock({ tail == nil }) { askedForTail = false; tailTries = 0 }
            if ranges == .no { startOver() }
            fill()
        }
    }

    public func snapshot() -> JobSnapshot { lock.withLock { published } }
    /// How many times something arrived damaged and was fetched again.
    public var repairs: Int { lock.withLock { repairCount } }

    private func shutDown() {
        running = false
        timer?.cancel()
        timer = nil
        if let watcher { Reachability.shared.remove(watcher) }
        watcher = nil
        replaceConnections()
    }

    /// Stops what a connection is doing. One that waits for the speed limit has no request under way, so nobody would ever say that it has
    /// ended, and its range would stay with it for ever.
    private func stop(_ c: Connection, _ why: StopReason) {
        if c.isSleeping { lock.withLock { map?.release(c.index) } }
        c.cancel(why)
    }

    /// Late callbacks from connections dropped here are ignored, because they no longer own a range.
    private func replaceConnections() {
        let old = connections
        connections = []
        lock.withLock {
            for c in old {
                // Done, but its connection had no time to say so.
                if let mine = map?.segment(ownedBy: c.index), mine.isDone { map?.reopen(mine.start..<mine.end, last: Self.overlap) }
                map?.release(c.index)
            }
        }
        old.forEach { $0.close() }
    }

    private func fatal(_ error: DownloadError) {
        guard running else { return }
        shutDown()
        save(wait: true)
        phase = .failed(error)
        publish()
        onEvent?(.failed(error))
    }

    private func finish() {
        guard running else { return }
        shutDown()
        let size = lock.withLock { () -> Int64 in
            let size = map?.total ?? streamed
            file?.truncate(to: size)
            file?.barrier()
            file = nil
            return size
        }
        info?.total = size
        removeSavedState()
        phase = .finished
        publish()
        onEvent?(.finished(partURL))
    }

    /// Forgets everything received so far. Only when it cannot be continued.
    private func startOver(keepingTail: Bool = false) {
        replaceConnections()
        lock.withLock {
            map = nil; file = nil; streamed = 0; seams = []
            if !keepingTail { tail = nil }
        }
        askedForTail = keepingTail
        completeSince = nil
        saved = nil
        info = nil
        validated = false
        ranges = .unknown
        meter.reset()
        removeSavedState()
    }

    // MARK: - Handing out work

    private var isLimited: Bool { limiters.contains { $0.limit > 0 } }
    private var tightestLimit: Int64 { limiters.map(\.limit).filter { $0 > 0 }.min() ?? 0 }
    private var receiving: Int { connections.reduce(0) { $0 + ($1.isReceiving && !$1.isTail ? 1 : 0) } }

    /// How many connections may be open right now.
    private var allowed: Int {
        guard validated else { return 1 }
        switch ranges {
        case .no, .unknown: return 1
        case .yes:
            let most = max(1, min(cap, options.connections))
            return isLimited ? min(most, max(1, Int(tightestLimit / (48 << 10)))) : most
        }
    }

    /// How many are at work. Those who have been waiting for too long don't keep others from it.
    private var occupied: Int { connections.count { $0.isBusy && (!$0.isTail || ranges == .yes) } - lock.withLock { overdue().count } }

    private func fill() {
        guard running else { return }
        if let nextTry {
            if monotonicNow() < nextTry { return }
            inVainSince = nil
        }
        nextTry = nil
        if ranges == .unknown { askForTail() }
        // First everybody gets a range, and only then they ask for it. Whoever asks right away asks for more than what is left for
        // it once the others have their share, and then has to hang up in the middle.
        var chosen: [Connection] = []
        while occupied + chosen.count < allowed, let c = freeConnection(besides: chosen), claim(c) { chosen.append(c) }
        chosen.forEach(ask)
        if occupied < allowed { askForTail() }
    }

    private func freeConnection(evenIfFull: Bool = false, besides chosen: [Connection] = []) -> Connection? {
        let now = monotonicNow()
        let idle = connections.filter { c in !c.isBusy && c.retryAt <= now && !chosen.contains { $0 === c } }
        if let best = idle.first(where: { $0.failures == 0 }) ?? idle.first { return best }
        guard evenIfFull || connections.count < options.connections else { return nil }
        let c = Connection(index: nextIndex, job: self, configuration: .download(jar: jar, proxy: options.proxy, perHost: 1))
        nextIndex += 1
        connections.append(c)
        return c
    }

    /// Whether it is possible to ask for the end of the file, and worth it.
    private var canCheckEnd: Bool { ranges != .no && options.connections > 1 && lock.withLock { map?.total ?? 0 } >= 64 << 10 }

    /// Fetches the end of the file. Besides checking the last range, the answer shows whether a server
    /// that sent the whole file when asked for "everything from 0" can do ranges after all.
    /// For checking alone it isn't urgent. It goes to whoever has nothing to do, or is the first to be done with its range. If it
    /// came first, one connection would begin its range a round trip after the others, and everybody would wait for it in the end.
    /// - Parameter free: a connection that has just become free.
    /// - Returns: whether it has been asked for just now.
    @discardableResult
    private func askForTail(with free: Connection? = nil) -> Bool {
        guard validated, !askedForTail, monotonicNow() >= tailAt, canCheckEnd, let total = lock.withLock({ map?.total }),
              let c = free ?? freeConnection(evenIfFull: true) else { return false }
        askedForTail = true
        tailTries += 1
        c.patience = 1
        lock.withLock { map?.release(c.index) }
        c.open(request(from: total - Self.overlap, to: total), from: total - Self.overlap, to: total, isTail: true)
        return true
    }

    /// Gives a connection something to fetch. Returns false if there is nothing useful left.
    private func assign(_ c: Connection) -> Bool {
        guard claim(c) else { return false }
        ask(c)
        return true
    }

    /// Finds a range for a connection. Returns false if there is nothing useful left.
    private func claim(_ c: Connection) -> Bool {
        var evicted: Int?, isLate = false
        let isAlone = allowed == 1
        let found: Bool = lock.withLock {
            guard map != nil else { return true } // the first request asks for everything
            // A server that puts up with one connection only often counts the requests as well. So this one gets all that comes behind its range.
            if !isAlone, let mine = map!.segment(ownedBy: c.index), !mine.isDone { return true }
            map!.release(c.index)
            if isAlone { map!.joinFree() }
            let speeds = Dictionary(uniqueKeysWithValues: connections.map { ($0.index, $0.knownSpeed) }), late = c.failures == 0 || receiving == 0 ? overdue() : [:]
            // Who was turned away lately only gets what another one is waiting for if nobody does better.
            guard let claim = map!.claim(by: c.index, minSplit: options.minSplit, overdue: Set(late.keys), delay: delay(of: c), worth: worth, speedOf: { speeds[$0] ?? nil }) else { return false }
            // If this one has to wait as well, the server may just be slow. So everybody after it gets more time.
            c.patience = claim.evicted.flatMap { late[$0] }.map { $0 * 2 } ?? 1
            isLate = claim.evicted.map { late[$0] != nil } ?? false
            evicted = claim.evicted
            return true
        }
        if let evicted { connections.first { $0.index == evicted }?.cancel(isLate ? .overdue : .evicted) }
        return found
    }

    /// How long it will probably take until a connection gets something. A new one has to shake hands, and is slow at first.
    private func delay(of c: Connection) -> Double {
        func usual(_ times: [Double]) -> Double { times.isEmpty ? 0 : times.sorted()[times.count / 2] }
        return !c.isOpen ? usual(answerTimes) * 2 : quickAnswerTimes.isEmpty ? usual(answerTimes) / 2 : usual(quickAnswerTimes)
    }

    /// How many seconds of somebody's work there must be left to share it. A server that is near answers soon, so less is enough.
    private var worth: Double { quickAnswerTimes.isEmpty ? 1 : min(1, max(0.5, 4 * quickAnswerTimes.sorted()[quickAnswerTimes.count / 2])) }

    /// Asks the server for the range that this connection has got.
    private func ask(_ c: Connection) {
        var from: Int64 = 0
        var to: Int64?
        // Under a speed limit, ask for about a second's worth at a time. Otherwise the server would
        // pour megabytes into network buffers before the limit could take effect.
        let second = isLimited ? min(max(tightestLimit / Int64(max(1, allowed)), 32 << 10), 4 << 20) : .max
        let piece = sendRangeHeader ? min(second, options.largestRequest ?? .max) : .max, overlap = min(Self.overlap, piece / 32)

        let found: Bool = lock.withLock {
            guard let map else { // first request: ask for everything
                if piece < .max { to = piece }
                return true
            }
            guard let s = map.segment(ownedBy: c.index) else { return false } // a faster one has it now
            // Start a little early and end a little late, to check the joins on both sides.
            from = s.written - min(overlap, s.written - s.start)
            to = min(map.total, s.end + overlap)
            if piece < .max { to = min(to!, from + piece) }
            return true
        }
        if found { c.open(request(from: from, to: to), from: from, to: to, isTail: false) }
    }

    /// Connections that have been silent for longer than this server usually needs, with the patience that they were given.
    /// At the end of a file, everybody would be waiting for them. Call with `lock` held.
    private func overdue(isTail: Bool = false) -> [Int: Double] {
        guard !isLimited, !answerTimes.isEmpty else { return [:] }
        let now = monotonicNow(), usual = answerTimes.sorted()[answerTimes.count / 2]
        return Dictionary(uniqueKeysWithValues: connections.filter { c in
            c.isBusy && c.isTail == isTail && !c.isSleeping && c.reason == nil && now - c.lastActivity > min(options.stallTimeout, max(c.answered ? 3 : 1.5, usual * 2 * c.patience))
        }.map { ($0.index, $0.patience) })
    }

    private func request(from: Int64, to: Int64?) -> URLRequest {
        // Going straight to where the redirects led avoids repeating them for every connection.
        let target = skipRedirectShortcut ? spec.url : (info?.finalURL ?? saved?.finalURL ?? spec.url)
        let range = sendRangeHeader ? "bytes=\(from)-\(to.map { String($0 - 1) } ?? "")" : nil
        return spec.urlRequest(to: target, range: range)
    }

    // MARK: - Answers from the server

    /// Decides whether to accept a response. When it returns false, `c.failure` says why, if it matters.
    fileprivate func answered(_ http: HTTPURLResponse, on c: Connection) -> Bool {
        guard running, connections.contains(where: { $0 === c }) else { return false }
        everAnswered = true

        if c.isTail {
            let whole = lock.withLock { map?.total }
            let r = ContentRange(http.value(forHTTPHeaderField: "Content-Range"))
            let ok = http.statusCode == 206 && r?.start == c.from && (r?.total == nil || r?.total == whole)
            let isBusy = [408, 425, 429].contains(http.statusCode) || http.statusCode >= 500
            if ranges == .unknown, ok || !isBusy { ranges = ok ? .yes : .no }
            if !ok, !isBusy { c.failure = .cannotResume }
            return ok
        }

        switch http.statusCode {
        case 206: return acceptPart(http, on: c)
        case 200, 203: return acceptWhole(http, on: c)
        case 416:
            if lock.withLock({ map == nil }) {
                if ContentRange(http.value(forHTTPHeaderField: "Content-Range"))?.total == 0 {
                    c.failure = establish(ResourceInfo(http), size: 0)
                } else if sendRangeHeader {
                    sendRangeHeader = false // some servers cannot handle the header at all
                    c.reason = .reconfigured
                } else { c.failure = .http(416) }
            } else { c.failure = .fileChanged }
        case 401:
            c.failure = .authRequired(Site(http.url)?.text)
        case 407:
            c.failure = .unsupported("Your proxy server wants a user name and password. You can enter them in this Mac’s network settings.")
        case 400, 405, 501:
            if !validated, sendRangeHeader, saved == nil, !options.knowsRanges {
                sendRangeHeader = false
                c.reason = .reconfigured
            } else { c.failure = .http(http.statusCode) }
        default:
            c.failure = .http(http.statusCode)
            c.retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)?.within(0...600)
        }
        return false
    }

    private func acceptPart(_ http: HTTPURLResponse, on c: Connection) -> Bool {
        guard let r = ContentRange(http.value(forHTTPHeaderField: "Content-Range")), r.start == c.from else {
            c.failure = .network("The server sent the wrong part of the file.")
            return false
        }
        var candidate = ResourceInfo(http)
        candidate.total = r.total

        guard let expected = lock.withLock({ map?.total }) else {
            // Nobody knows how much is missing after the part that was asked for. So ask for the whole file.
            if r.total == nil, c.to != nil {
                sendRangeHeader = false
                c.reason = .reconfigured
                return false
            }
            c.failure = establish(candidate, size: r.total)
            guard c.failure == nil else { return false }
            ranges = r.total == nil ? .no : .yes
            begin(on: c)
            return true
        }
        if let total = r.total, total != expected { c.failure = .fileChanged; return false }
        if validated {
            // Mirrors behind one name often disagree about ETags for identical files, so an ETag
            // alone doesn't disqualify a connection. A different date as well does.
            if let info, info.differs(from: candidate, lenient: true) { c.failure = .network("A mirror has a different version of the file."); return false }
        } else {
            if let saved, ResourceInfo(saved).differs(from: candidate, lenient: options.ignoresDates) { c.failure = .fileChanged; return false }
            c.failure = reopen(candidate, size: expected)
            guard c.failure == nil else { return false }
        }
        ranges = .yes
        succeeded(c)
        return true
    }

    private func acceptWhole(_ http: HTTPURLResponse, on c: Connection) -> Bool {
        var candidate = ResourceInfo(http)
        // If the server compresses anyway, lengths and offsets describe the compressed form.
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
        let compressed = encoding != "identity" && encoding != ""
        candidate.total = compressed ? nil : http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)

        if lock.withLock({ map == nil }) {
            c.failure = establish(candidate, size: candidate.total)
            guard c.failure == nil else { return false }
            let refuses = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "none"
            ranges = candidate.total == nil || refuses || !sendRangeHeader ? .no : .unknown
            c.becameWhole()
            begin(on: c)
            return true
        }
        func isPage(_ mime: String?) -> Bool { mime?.lowercased().contains("html") == true }
        if isPage(candidate.mime), !isPage(info?.mime), !spec.url.pathExtension.lowercased().hasPrefix("htm"), validated ? ranges == .yes : saved != nil {
            // A page in place of the rest. A busy server may say so politely, but if it keeps doing that, the link has been used up.
            let now = monotonicNow()
            politeSince = politeSince ?? now
            c.failure = .http(now - politeSince! > 12 && receiving == 0 ? 403 : 503)
        } else if validated, ranges == .yes {
            c.failure = .http(503) // it does support ranges, just not on this connection
        } else if saved != nil {
            c.failure = .cannotResume
        } else {
            ranges = .no
            c.failure = .network("The connection was lost.")
        }
        return false
    }

    /// First contact: the file's size and name are now known.
    private func establish(_ candidate: ResourceInfo, size: Int64?) -> DownloadError? {
        do {
            let opened = try PartFile(url: partURL, size: size, startOver: true)
            lock.withLock { file = opened; streamed = 0 }
        } catch { return DownloadError(error) }
        info = candidate
        validated = true
        phase = .downloading
        if size == 0 { queue.async { self.finish() } }
        onEvent?(.ready(candidate))
        return nil
    }

    /// The server confirmed that a paused download can continue.
    private func reopen(_ candidate: ResourceInfo, size: Int64) -> DownloadError? {
        do {
            let opened = try PartFile(url: partURL, size: size, startOver: false)
            lock.withLock { file = opened }
        } catch { return DownloadError(error) }
        info = candidate
        validated = true
        phase = .downloading
        onEvent?(.ready(candidate))
        queue.async { self.fill() } // the others can join as soon as this answer has been dealt with
        return nil
    }

    private func begin(on c: Connection) {
        if let total = info?.total, total > 0 {
            lock.withLock {
                map = SegmentMap(total: total)
                _ = map!.claim(by: c.index, minSplit: options.minSplit) { _ in nil }
            }
        }
        succeeded(c)
        // Others can join as soon as this answer has been dealt with.
        queue.async { self.fill() }
    }

    private func succeeded(_ c: Connection) {
        c.failures = 0
        c.patience = 1
        c.noteAnswer()
        let took = monotonicNow() - c.openedAt
        if c.wasOpen { quickAnswerTimes = quickAnswerTimes.suffix(19) + [took] } else { answerTimes = answerTimes.suffix(19) + [took] }
        politeSince = nil
        phase = .downloading
        if receiving + 1 > proven { refusals = 0 } // it does allow more by now
        proven = max(proven, receiving + 1)
        cap = max(cap, proven)
    }

    // MARK: - Data

    /// - Parameter start: where in the file these bytes belong, counted from the start of the request.
    fileprivate func received(_ data: Data, at start: Int64, on c: Connection) {
        lock.lock()
        guard let file else { lock.unlock(); c.cancel(.superseded); return }
        c.lastActivity = monotonicNow()

        guard map != nil else { // nothing to divide: write it down as it comes
            let offset = streamed
            lock.unlock()
            guard write(data, skip: 0, count: data.count, at: offset, to: file) else { return }
            lock.withLock { streamed += Int64(data.count); c.bytes += Int64(data.count) }
            return hold(c, for: data.count)
        }
        guard let mine = map!.segment(ownedBy: c.index) else { lock.unlock(); c.cancel(.rangeDone); return }

        // The first bytes repeat the end of what is already there.
        var skip = 0
        if start < mine.written, !mine.isDone {
            skip = Int(min(Int64(data.count), mine.written - start))
            lock.unlock()
            guard file.matches(Data(data.prefix(skip)), at: start) else { c.cancel(.mismatch); return }
            if skip == data.count { return }
            lock.lock()
        }

        let position = start + Int64(skip)
        var count = 0
        while let wanted = map!.reserve(position + Int64(count), count: data.count - skip - count, for: c.index) {
            lock.unlock()
            guard write(data, skip: skip + count, count: wanted, at: position + Int64(count), to: file) else { return }
            lock.lock()
            guard map != nil else { lock.unlock(); return }
            map!.commit(for: c.index)
            c.bytes += Int64(wanted)
            count += wanted
            // There is more to come, and nobody else has any of it yet. So don't stop here.
            guard let end = map!.segment(ownedBy: c.index)?.end, c.to ?? .max > end + Self.overlap, let more = map!.extend(c.index) else { break }
            if let evicted = more.evicted { queue.async { self.evict(evicted) } }
        }

        guard let now = map!.segment(ownedBy: c.index), now.isDone else {
            lock.unlock()
            // Someone else has taken the range over, or these bytes don't belong where it continues.
            if count == 0 { c.cancel(.rangeDone) } else { hold(c, for: count) }
            return
        }
        // Past the end of the range, the bytes repeat the start of the next one. Keep a few to compare.
        let expected = Int(min(Self.overlap, map!.total - now.end))
        if c.seam.count < expected, position + Int64(count) == now.end + Int64(c.seam.count) {
            c.seam.append(data.dropFirst(skip + count).prefix(expected - c.seam.count))
        }
        let satisfied = c.seam.count >= expected
        lock.unlock()
        // The request may reach far beyond a range that was divided after it was sent. And some servers go on after the end of what they were asked
        // for, up to that of the file.
        if satisfied, start + Int64(data.count) != c.to { c.cancel(.rangeDone) }
        if count > 0 { hold(c, for: count) }
    }

    private func write(_ data: Data, skip: Int, count: Int, at offset: Int64, to file: PartFile) -> Bool {
        do {
            try file.write(data, skip: skip, count: count, at: offset)
            return true
        } catch {
            queue.async { self.fatal(DownloadError(error)) }
            return false
        }
    }

    /// Stops a connection that has lost its range. By now it may have got something else to do, and that must not be stopped.
    private func evict(_ index: Int) {
        guard let c = connections.first(where: { $0.index == index }), !c.isTail, lock.withLock({ map?.segment(ownedBy: index) == nil }) else { return }
        c.cancel(.evicted)
    }

    private func hold(_ c: Connection, for bytes: Int) {
        let wait = limiters.map { $0.charge(bytes) }.max() ?? 0
        if wait > 0 { c.throttle(wait) }
    }

    // MARK: - Checking joins

    /// Notes what the finished range should line up with. The other side may not have arrived yet.
    private func noteSeams(of c: Connection) {
        lock.withLock {
            defer { c.seam = Data() }
            guard let mine = map?.segment(ownedBy: c.index), mine.isDone else { return }
            // If it broke off right at the end of its range, there is nothing to compare. Then its last bytes are fetched once more, and
            // whoever does that compares what comes before them. Not without end, though: a server may always break off there.
            if mine.end < map!.total, c.seam.count < min(64, Int(map!.total - mine.end)), reopened < 50 {
                reopened += 1
                map!.reopen(mine.start..<mine.end, last: Self.overlap)
                return
            }
            if !c.seam.isEmpty { seams.append(Seam(at: mine.end, bytes: c.seam, suspect: mine.start..<mine.end)) }
            if mine.end == map!.total { seams.append(Seam(at: map!.total - Self.overlap, bytes: Data(), suspect: mine.start..<mine.end)) }
        }
    }

    /// Compares every join whose two sides are both in the file.
    private func checkSeams() {
        let (ready, target): ([Seam], PartFile?) = lock.withLock {
            guard let map else { return ([], nil) }
            var ready: [Seam] = []
            for i in seams.indices where !seams[i].isChecked {
                if seams[i].bytes.isEmpty { // the end of the file
                    guard let tail else { continue }
                    seams[i].bytes = tail
                }
                guard map.holds(seams[i].at..<seams[i].at + Int64(seams[i].bytes.count)) else { continue }
                seams[i].isChecked = true
                ready.append(seams[i])
            }
            return (ready, file)
        }
        for s in ready where target?.matches(s.bytes, at: s.at) == false {
            guard mismatch() else { return }
            lock.withLock {
                map?.discard(s.suspect)
                forget(s.suspect)
            }
            saveAtOnce()
        }
    }

    /// These bytes are about to be replaced, so joins that were compared with them have to be compared
    /// again. Call with `lock` held.
    private func forget(_ range: Range<Int64>) {
        seams.removeAll { $0.suspect.overlaps(range) }
        for i in seams.indices where seams[i].at < range.upperBound && seams[i].at + Self.overlap > range.lowerBound { seams[i].isChecked = false }
    }

    /// Returns true if fetching the damaged range again is enough. If the parts keep disagreeing, the
    /// server is probably handing out different versions, and only an uninterrupted stream will do.
    /// The end of the file, fetched earlier, still shows whether that one arrived whole.
    private func mismatch() -> Bool {
        mismatches += 1
        lock.withLock { repairCount += 1 }
        completeSince = nil
        // Without the end of the file, nothing could check what comes in one go. So that has to be there first, if it can be had at all.
        if !inOneGo, mismatches <= 24 || mismatches <= 48 && lock.withLock({ tail == nil }) { return true }
        if inOneGo, mismatches > 8 { fatal(.damaged); return false }
        if !inOneGo { mismatches = 0; inOneGo = true }
        startOver(keepingTail: true)
        sendRangeHeader = false
        queue.async { self.fill() }
        return false
    }

    /// Everything has arrived. Finishes once the joins have been checked too.
    private func finishIfSound() {
        checkSeams()
        // A range that still has an owner has been written but not yet noted for checking. Its
        // connection reports in a moment, and that brings us back here.
        guard running, lock.withLock({ map.map { m in m.isComplete && m.segments.allSatisfy { $0.owner == nil } } ?? false }) else { return }
        let now = monotonicNow()
        if completeSince == nil { completeSince = now; tailAt = 0 }
        askForTail() // if nobody has had the time for it so far
        // Only the end of the file can still be open. Not every server answers that question, so don't
        // wait for ever.
        let isComing = connections.contains { $0.isTail && $0.isBusy } || !askedForTail && canCheckEnd
        let waiting = lock.withLock { seams.contains { !$0.isChecked } } && isComing && now - completeSince! < 4
        if !waiting { finish() }
    }

    fileprivate func ended(_ c: Connection, error: Error?) {
        guard connections.contains(where: { $0 === c }) else { return }
        let (failure, reason) = c.takeOutcome()
        c.isOpen = error == nil // whoever hangs up in the middle of an answer has to dial again
        guard running else { return }

        if c.isTail {
            c.isTail = false
            let bytes = c.takeCollected()
            if bytes.count == Int(Self.overlap) { lock.withLock { tail = bytes } }
            // Stopped, broken off, or a server that is busy: that is no answer. And without one, nobody would notice that the end of
            // the file has arrived damaged.
            // So it is asked again, after longer and longer pauses as long as there is something else to do.
            else if failure == nil { askedForTail = false; tailAt = monotonicNow() + (reason != nil ? 0 : completeSince != nil ? 0.4 : min(8, 0.5 * pow(2, Double(min(tailTries, 5) - 1)))) }
            else if ranges == .unknown { ranges = .no }
            if lock.withLock({ map?.isComplete ?? false }) { finishIfSound() }
            return fill()
        }
        if reason == .mismatch {
            guard mismatch() else { return }
            lock.withLock {
                if let mine = map?.segment(ownedBy: c.index), mine.written > mine.start { forget(mine.start..<mine.written) }
                map?.rewind(c.index)
            }
            saveAtOnce()
            return next(c)
        }
        noteSeams(of: c)
        // Somebody else has its range now. It may have been one too many for the server.
        if reason == .overdue { return failed(c, .network("The server didn't answer."), beforeAnswer: !c.answered, gotSomething: false) }

        let (complete, mine, isStream) = lock.withLock {
            (map?.isComplete ?? false, map?.segment(ownedBy: c.index), map == nil && file != nil)
        }
        if complete {
            lock.withLock { map?.release(c.index) }
            finishIfSound()
            return fill() // in case something has to be fetched again
        }

        if isStream, reason == nil, failure == nil, error == nil { return finish() }

        // Stopped on purpose, or reached the end of what it was asked to fetch.
        let gotSomething = c.bytes > c.bytesAtOpen
        if failure == nil, reason != nil && reason != .stalled || error == nil && (gotSomething || mine == nil || mine!.isDone) {
            if gotSomething { attempts = 0; inVainSince = nil }
            c.failures = 0
            return next(c)
        }

        lock.withLock { map?.release(c.index) }
        // If it was silent for too long, the error only says that we have hung up.
        let why = failure ?? (reason == .stalled ? .network("The server didn't answer.") : error.map(DownloadError.init) ?? .network("The connection was closed early."))
        failed(c, why, beforeAnswer: !c.answered, gotSomething: gotSomething)
    }

    /// A connection is free: give it more, once any speed limit allows it.
    private func next(_ c: Connection) {
        guard occupied < allowed else {
            lock.withLock { map?.release(c.index) }
            return
        }
        if askForTail(with: c) { return }
        let wait = c.throttledUntil - monotonicNow()
        if wait > 0.005 {
            c.isSleeping = true
            queue.asyncAfter(deadline: .now() + wait) { [weak self, weak c] in
                guard let self, let c, self.running, c.isSleeping else { return }
                c.isSleeping = false
                if !self.assign(c) { self.fill() }
            }
        } else if assign(c) {
            fill()
        }
    }

    // MARK: - Trouble

    private func failed(_ c: Connection, _ error: DownloadError, beforeAnswer: Bool, gotSomething: Bool) {
        let now = monotonicNow()
        c.failures += 1
        if gotSomething { attempts = 0; inVainSince = nil }

        // Without range support a broken connection means starting again from nothing.
        if validated, ranges == .no {
            startOvers += 1
            guard startOvers <= 5 else { return fatal(error) }
            startOver()
            nextTry = now + Double(startOvers)
            phase = .retrying
            return
        }

        // Others are getting through, or may still do. But with a server that takes its time to say no, somebody is always waiting for an answer,
        // and all of them would go on like that for ever. So that only counts for a while.
        inVainSince = inVainSince ?? now
        let isInVain = now - inVainSince! > options.stallTimeout && !connections.contains { $0.isSleeping }

        // Others are getting through, so the file is fine and this server just has a limit.
        if receiving > 0, !isInVain {
            // An error page, a reset, or silence: all are ways of saying "too many connections".
            // Below a level that worked before, it more likely hasn't noticed yet that the previous
            // request is over, so just ask again. Unless it keeps saying no.
            if beforeAnswer, receiving >= proven || c.failures > 4 {
                if c.failures > 4 { proven = receiving }
                if now - lastRefusal > 1 { refusals += 1 } // sixteen at once are one refusal
                lastRefusal = now
                cap = max(1, proven)
                growAt = now + max(c.retryAfter ?? 0, min(600, 6 * pow(2, Double(min(refusals, 8)) - 1)))
            }
            // It has brought a good deal and then broke off. That is no way of saying no, so there is nothing to wait for.
            if gotSomething, c.bytes - c.bytesAtOpen >= options.minSplit { c.failures = 0; return fill() }
            c.retryAt = now + min(8, 0.2 * pow(2, Double(min(c.failures, 8) - 1)))
            return
        }
        // Some are still waiting for an answer. Theirs may be better. Or everybody is having a break already.
        if connections.contains(where: { $0 !== c && $0.isBusy }), !isInVain || nextTry != nil {
            c.retryAt = now + 1
            return
        }

        if !Reachability.shared.isOnline {
            phase = .offline
            nextTry = .infinity // until the network comes back
            return
        }
        attempts += 1
        // The address the redirects led to may be gone while the original link still works.
        if let shortcut = info?.finalURL ?? saved?.finalURL, shortcut != spec.url, !skipRedirectShortcut,
           error.isPermanent || attempts >= 2 {
            skipRedirectShortcut = true
            attempts = 0
            inVainSince = nil
            nextTry = nil
            return fill()
        }
        if error.isPermanent {
            if case .http(let code) = error, [401, 403, 404, 410].contains(code), lock.withLock({ (map?.received ?? 0) > 0 }) {
                return fatal(.linkExpired(code))
            }
            return fatal(error)
        }

        // Don't make someone wait minutes to learn that a server doesn't exist.
        // A server that is busy, or has been asked too often, will have time again, and has shown that it has the file.
        isBusy = if case .http(let code) = error { [429, 500, 502, 503, 504, 509].contains(code) && lock.withLock { (map?.received ?? 0) > 0 } } else { false }
        let isKnown = everAnswered || saved != nil, passes = if case .network = error { true } else { isBusy }
        guard attempts < (isKnown ? options.maxAttempts : 4) || isKnown && passes && now - lastNews < options.patience else { return fatal(error) }
        // Come back at the level that worked, or lower if the server is turning everything away.
        cap = max(1, min(proven, options.connections))
        if case .http = error { cap = max(1, cap / 2); proven = cap }
        phase = .retrying
        // Some only forgive when nobody has asked for minutes, and every question counts.
        nextTry = now + max(c.retryAfter ?? 0, min(isBusy ? max(30, options.patience / 12) : 30, 0.5 * pow(2, Double(min(attempts, 11) - 1))))
    }

    private func networkChanged(_ online: Bool) {
        guard running else { return }
        if online {
            attempts = 0
            inVainSince = nil
            nextTry = nil
            if phase == .offline { phase = .connecting }
            fill()
        }
    }

    // MARK: - Housekeeping

    private func tick() {
        guard running else { return }
        let now = monotonicNow()
        let anyReceiving = receiving > 0

        for c in connections where c.isBusy {
            let (bytes, quiet) = lock.withLock { (c.bytes, now - c.lastActivity) }
            if c.answered { c.meter.sample(bytes, at: now) }
            guard !c.isSleeping else { continue }
            let patience: Double
            if c.answered { patience = anyReceiving ? options.stallTimeout : options.stallTimeout * 2 }
            else { patience = !validated ? options.firstAnswerTimeout : anyReceiving ? options.stallTimeout : options.stallTimeout * 1.5 }
            if quiet > patience { c.cancel(.stalled) }
        }
        // Nobody should have to wait for the end of the file, which is only fetched to check it. So somebody else asks again.
        if ranges == .yes, tailTries < Self.mostTailTries { for index in lock.withLock({ overdue(isTail: true) }).keys { connections.first { $0.index == index }?.cancel(.overdue) } }
        let received = lock.withLock { map?.received ?? streamed }
        if received != receivedBefore { receivedBefore = received; lastNews = now; inVainSince = nil }
        meter.sample(received, at: now)

        // After a refusal, test now and then whether the server will allow one more.
        if cap < options.connections, now > growAt, receiving >= cap {
            cap += 1
            growAt = now + 2 // if it says no to this one, it's left in peace for a good deal longer
        }
        if now - lastSave > 2 { save(wait: false) }
        if lock.withLock({ map?.isComplete ?? false }) {
            // Don't let one slow connection hold up the end just for the few bytes used for checking, or one that waits for the speed limit.
            for c in connections where c.isBusy && !c.isTail && (c.isSleeping || now - lock.withLock({ c.lastActivity }) > 1.5) { stop(c, .rangeDone) }
            finishIfSound()
        } else { checkSeams() }
        guard running else { return }
        fill()
        publish()
    }

    private func publish() {
        var s = JobSnapshot()
        s.phase = phase
        s.speed = phase == .downloading ? meter.rate : 0
        s.resumable = validated || saved != nil ? (ranges == .no ? false : ranges == .yes || saved != nil ? true : nil) : nil
        s.connections = connections.map { $0.info }
        s.allowed = refusals > 0 && cap < options.connections ? cap : nil
        s.isBusy = isBusy && phase == .retrying
        lock.withLock {
            s.received = map?.received ?? streamed
            s.total = map?.total ?? info?.total
            if let map, map.total > 0 {
                let total = Double(map.total)
                s.spans = map.segments.map {
                    Stretch(start: Double($0.start) / total, filled: Double($0.written) / total,
                         end: Double($0.end) / total, active: $0.owner != nil && !$0.isDone)
                }
            }
            published = s
        }
    }

    // MARK: - Remembering progress

    private func restoreProgress() {
        guard let data = try? Data(contentsOf: stateURL), let state = try? JSONDecoder().decode(SavedState.self, from: data),
              let size = try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? Int64, size == state.map.total,
              state.map.received > 0
        else { return }
        saved = state
        // What was left out is only in the address that this one has been given.
        if options.isSecret { saved?.finalURL = spec.url }
        lock.withLock { map = state.map }
        if state.map.isComplete { queue.async { self.finish() } }
    }

    /// Changes what a paused download has noted down.
    static func edit(_ state: URL, _ change: (inout SavedState) -> Void) {
        guard let data = try? Data(contentsOf: state), var saved = try? JSONDecoder().decode(SavedState.self, from: data) else { return }
        change(&saved)
        try? JSONEncoder().encode(saved).write(to: state, options: .atomic)
    }

    /// How much of a paused download is there.
    static func received(_ state: URL) -> Int64 { (try? Data(contentsOf: state)).flatMap { try? JSONDecoder().decode(SavedState.self, from: $0) }?.map.received ?? 0 }

    private func removeSavedState() {
        saver.sync {} // a save that is under way would put the file straight back
        try? FileManager.default.removeItem(at: stateURL)
    }

    /// Something that was thought to be there isn't. The note on the disk must say so before anything new is written in its place: after a
    /// crash it would be believed, and a place that has been repaired already would make the rest look good as well.
    private func saveAtOnce() {
        lastSavedBytes = -1
        save(wait: true)
    }

    private func save(wait: Bool) {
        lastSave = monotonicNow()
        let (current, target) = lock.withLock { () -> (SegmentMap?, PartFile?) in
            // Joins that nobody has compared yet would be forgotten. So those ranges are noted down as not quite finished.
            var current = map
            for s in map?.segments ?? [] where s.isDone && s.owner != nil { current?.reopen(s.start..<s.end, last: Self.overlap) }
            for s in seams where !s.isChecked { current?.reopen(s.suspect, last: Self.overlap) }
            return (current, file)
        }
        guard let current, let info, ranges != .no, current.received != lastSavedBytes else {
            if wait { saver.sync {} } // the last one may still be on its way
            return
        }
        lastSavedBytes = current.received
        let state = SavedState(map: current, etag: info.etag, lastModified: info.lastModified, finalURL: options.isSecret ? info.finalURL.withoutQuery : info.finalURL)
        let work = { [stateURL] in
            // The bytes must reach the disk before the note that says they did.
            target?.barrier()
            guard let data = try? JSONEncoder().encode(state) else { return }
            try? data.write(to: stateURL, options: .atomic)
        }
        if wait { saver.sync(execute: work) } else { saver.async(execute: work) }
    }
}

// MARK: - One connection

private enum StopReason { case evicted, rangeDone, reconfigured, stalled, overdue, superseded, mismatch }

private final class Connection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let index: Int
    private weak var job: SegmentedDownload?
    private let jobQueue: DispatchQueue
    private var session: URLSession!

    // Guarded by the job's lock.
    var bytes: Int64 = 0
    var lastActivity = 0.0
    var seam = Data()

    // Confined to the job's queue.
    var meter = SpeedMeter()
    var from: Int64 = 0
    var isTail = false
    var answered = false
    var failure: DownloadError?
    var retryAfter: Double?
    var retryAt = 0.0
    var failures = 0
    var bytesAtOpen: Int64 = 0
    var isSleeping = false
    /// How many times longer than usual it may be silent.
    var patience = 1.0
    private(set) var openedAt = 0.0
    /// Whether the connection to the server probably still stands, and whether it did before the last request.
    var isOpen = false
    private(set) var wasOpen = false
    private var firstAnsweredAt = 0.0

    // Touched from both sides, so guarded by its own lock.
    private let own = NSLock()
    private var task: URLSessionDataTask?
    private var stop: StopReason?
    private var start: Int64 = 0
    private var arrived: Int64 = 0
    private var requestEnd: Int64?
    private var collected: Data?
    private var throttle = 0.0
    private let interrupt = DispatchSemaphore(value: 0)

    init(index: Int, job: SegmentedDownload, configuration: URLSessionConfiguration) {
        self.index = index
        self.job = job
        jobQueue = job.controlQueue
        super.init()
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: q)
    }

    var isBusy: Bool { isSleeping || own.withLock { task != nil } }
    var isReceiving: Bool { isSleeping || (answered && own.withLock { task != nil }) }
    var to: Int64? { own.withLock { requestEnd } }
    var throttledUntil: Double { own.withLock { throttle } }
    var reason: StopReason? {
        get { own.withLock { stop } }
        set { own.withLock { stop = newValue } }
    }

    /// Nil until there has been enough time to judge. Waiting for an answer says nothing about that.
    var knownSpeed: Double? {
        guard firstAnsweredAt > 0, monotonicNow() - firstAnsweredAt > 1 else { return nil }
        return meter.rate
    }

    func noteAnswer() {
        // How fast an earlier connection was says nothing about a new one, which may take another way through the net.
        if !wasOpen { firstAnsweredAt = monotonicNow(); meter.reset() }
        meter.pause()
    }

    var info: ConnectionInfo {
        let status: ConnectionInfo.Status = isSleeping ? .waiting : !isBusy ? .idle : answered ? .receiving : .connecting
        return ConnectionInfo(id: index, received: bytes, speed: status == .receiving || status == .waiting ? meter.rate : 0, status: status)
    }

    func open(_ request: URLRequest, from: Int64, to: Int64?, isTail: Bool) {
        self.from = from
        self.isTail = isTail
        answered = false
        failure = nil
        retryAfter = nil
        openedAt = monotonicNow()
        wasOpen = isOpen
        lastActivity = openedAt
        bytesAtOpen = bytes
        while interrupt.wait(timeout: .now()) == .success {}
        let t = session.dataTask(with: request)
        own.withLock { task = t; stop = nil; start = from; arrived = 0; requestEnd = to; collected = isTail ? Data() : nil }
        t.resume()
    }

    /// Asked for a piece, but the server is sending everything.
    func becameWhole() { own.withLock { requestEnd = nil } }

    func cancel(_ why: StopReason) {
        if isSleeping { isSleeping = false }
        own.withLock {
            if stop == nil { stop = why }
            task?.cancel()
        }
        interrupt.signal()
    }

    func close() {
        isSleeping = false
        session.invalidateAndCancel()
        interrupt.signal()
    }

    /// Holds this connection to a speed limit. With a bounded request the pause comes before the next
    /// one. An unbounded one has to stop reading, which makes the server slow down. (Suspending the
    /// task looks like the obvious way, but it lets buffered data through in bursts.)
    func throttle(_ seconds: Double) {
        let unbounded: Bool = own.withLock { throttle = monotonicNow() + seconds; return requestEnd == nil }
        guard unbounded, seconds > 0.005 else { return }
        job?.touch(self, ahead: seconds)
        _ = interrupt.wait(timeout: .now() + seconds)
    }

    /// Ends a pause that the speed limit has asked for.
    func goOn() { interrupt.signal() }

    func takeCollected() -> Data { own.withLock { defer { collected = nil }; return collected ?? Data() } }

    func takeOutcome() -> (DownloadError?, StopReason?) {
        defer { failure = nil }
        return own.withLock { () -> (DownloadError?, StopReason?) in
            defer { task = nil; stop = nil }
            return (failure, stop)
        }
    }

    // MARK: URLSession

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        jobQueue.async { [self] in
            guard let job, let http = response as? HTTPURLResponse else { return completionHandler(.cancel) }
            job.touch(self)
            let accepted = job.answered(http, on: self)
            if accepted { answered = true }
            completionHandler(accepted ? .allow : .cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let position: Int64? = own.withLock {
            // Anything that belongs to an earlier request is no longer wanted.
            guard dataTask === task else { return nil }
            if collected != nil { collected!.append(data); return nil }
            defer { arrived += Int64(data.count) }
            return start + arrived
        }
        if let position { job?.received(data, at: position, on: self) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        jobQueue.async { [self] in job?.ended(self, error: error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(job?.request.redirected(request, of: task.originalRequest))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        #if DEBUG
        // Lets the tests use a local https server with a home-made certificate.
        if let trust = challenge.protectionSpace.serverTrust, challenge.protectionSpace.host == "localhost",
           ProcessInfo.processInfo.environment["DOWNPOUR_TRUST_LOCALHOST"] != nil { return completionHandler(.useCredential, URLCredential(trust: trust)) }
        #endif
        if let answer = job?.request.answer(to: challenge) { completionHandler(.useCredential, answer) } else { completionHandler(.performDefaultHandling, nil) }
    }
}

extension SegmentedDownload {
    fileprivate var controlQueue: DispatchQueue { queue }
    fileprivate var request: RequestSpec { spec }
    fileprivate func touch(_ c: Connection, ahead: Double = 0) { lock.withLock { c.lastActivity = monotonicNow() + ahead } }
}

// MARK: - Helpers

struct ContentRange: Equatable {
    var start: Int64?
    var end: Int64?
    var total: Int64?

    /// Parses "bytes 0-99/1234", "bytes 0-99/*" and "bytes */1234".
    init?(_ header: String?) {
        guard let header, let space = header.firstIndex(where: { $0 == " " || $0 == "=" }),
              header[..<space].lowercased() == "bytes" else { return nil }
        let parts = header[header.index(after: space)...].split(separator: "/", maxSplits: 1)
        guard let first = parts.first else { return nil }
        let bounds = first.split(separator: "-")
        if bounds.count == 2 {
            start = Int64(bounds[0].trimmingCharacters(in: .whitespaces))
            end = Int64(bounds[1].trimmingCharacters(in: .whitespaces))
        }
        if parts.count == 2 { total = Int64(parts[1].trimmingCharacters(in: .whitespaces)).flatMap { $0 >= 0 ? $0 : nil } }
        if start == nil && total == nil { return nil }
    }
}

extension ResourceInfo {
    init(_ http: HTTPURLResponse) {
        self.init(finalURL: http.url ?? URL(string: "about:blank")!, total: nil,
                  mime: http.value(forHTTPHeaderField: "Content-Type"),
                  dispositionName: FileNaming.dispositionName(http.value(forHTTPHeaderField: "Content-Disposition")),
                  etag: http.value(forHTTPHeaderField: "ETag"), lastModified: http.value(forHTTPHeaderField: "Last-Modified"))
    }

    fileprivate init(_ s: SegmentedDownload.SavedState) {
        self.init(finalURL: s.finalURL, total: s.map.total, mime: nil, dispositionName: nil, etag: s.etag, lastModified: s.lastModified)
    }

    /// - Parameter lenient: a new date alone, without an ETag to confirm it, is no proof of a new file. Some
    ///   servers always say "just now".
    func differs(from other: ResourceInfo, lenient: Bool = false) -> Bool {
        // Mirrors can disagree about the date and still agree about the file, or the other way round.
        if let a = lastModified, let b = other.lastModified { return a != b && (other.etag == nil || etag == nil ? !lenient : etag != other.etag) }
        if let a = etag, let b = other.etag { return a != b }
        return false
    }
}

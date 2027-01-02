import Foundation

/// Downloads one file over many connections at once.
///
/// The first request doubles as the probe, so nothing is wasted finding out the size. As soon as the
/// server shows it supports ranges, more connections join and split the remaining work. Each uses a
/// `Wire`, or its own URLSession, which is what guarantees its own TCP connection even on HTTP/2.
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
    private var partURL: URL
    private let stateURL: URL
    private var options: EngineOptions
    private let limiters: [RateLimiter]
    private let cookies: Cookies

    private let queue = DispatchQueue(label: "downpour.job", qos: .userInitiated)
    private let saver = DispatchQueue(label: "downpour.saver", qos: .utility)
    private let lock = NSLock()

    // Guarded by `lock`.
    private var map: SegmentMap?
    private var file: PartFile?
    private var streamed: Int64 = 0
    /// Who brings all of it, as long as nobody knows how much that is. Nobody else may add anything to it.
    private var streamer: Int?
    /// How much an earlier try has left in the file before the server broke off. Whoever brings the same once more only adds what comes after that.
    private var kept: Int64?
    private var seams: [Seam] = []
    private var tail: Data?
    /// What the end of the file was the first time, while somebody fetches it once more, and after that.
    private var formerTail: Data?, otherTail: Data?
    private var repairCount = 0
    private var wireCount = 0
    private var published = JobSnapshot()
    /// Under which name everybody asks, and how often that has changed since it has last got the file.
    private var name = (isOwn: false, changes: 0)

    // Confined to `queue`.
    private enum RangeSupport { case unknown, yes, no }
    /// Where nobody can go on in the middle, what may have been noted down by then is of no use, and would only be believed the next time.
    private var ranges = RangeSupport.unknown { didSet { if ranges == .no { removeSavedState() } } }
    /// The server says that it gives out parts, but nobody has asked for one yet.
    private var promisesRanges = false
    /// Whether somebody else could go on where one has stopped.
    private var canGoOn: Bool { ranges == .yes || ranges == .unknown && promisesRanges }
    private var connections: [Connection] = []
    /// Never reused, so a late packet from a replaced connection can't pass for a new one's.
    private var nextIndex = 0
    /// Empties all connections that are our own.
    private lazy var pump = Pump()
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
    /// When the last step up was, whether there has been one, and whether that was all the way up at once.
    private var stepAt = 0.0, hasClimbed = false, hasJumped = false, isLooking = false
    private var lastRefusal = 0.0
    /// For a server that counts how often it is asked, and not by how many at once: how often it has said no in a row, and when somebody may ask again.
    private var counted: (inVain: Int, until: Double)?
    private var attempts = 0
    /// The server has turned everybody away, but has delivered before.
    private var isBusy = false
    /// Since when nobody has got anything new, although they keep asking.
    private var inVainSince: Double?
    private var startOvers = 0
    /// A stream has ended, and somebody is finding out whether that was all. And what the server has said about it the last time, and where it broke off, if it wasn't.
    private var isMakingSure = false, lastTime: (said: ResourceInfo?, count: Int64)?
    /// What the user should know about the file.
    private var note: String?
    /// How long the server took for its last answers to new connections.
    private var answerTimes: [Double] = []
    /// The same for connections that were already open, which saves them the handshakes.
    private var quickAnswerTimes: [Double] = []
    /// Since when only web pages, or all of the file, have come in place of the rest of it, and how often it was all of it.
    private var politeSince: Double?, wholes = 0
    /// Another version of the file than ours, if that is all that there has been lately: how often in a row, and since when.
    private var otherVersion: (said: ResourceInfo, times: Int, since: Double)?
    private var everAnswered = false
    /// Whether the name that asks first has got the file before, and whether that one has only been hung up on this time.
    private var isNameGood = false, wasHungUpOn = false
    private var nextTry: Double?
    /// How often the file has seemed to be another one, and somebody has looked what there is now.
    private var looks = 0
    /// The last bytes of the file are fetched separately, to check the range that has no neighbour.
    private var askedForTail = false
    private var tailTries = 0
    private var tailAt = 0.0
    private static let mostTailTries = 5
    /// The last range has disagreed with the end of the file, which has been asked for once more because of that.
    private var hasAskedAgain = false
    /// How many answers have brought what is there.
    private var answers = 0
    private var completeSince: Double?
    private var mismatches = 0
    /// How much had to be thrown away because of them, and how much was there when that was last little compared with what has come.
    private var damaged: Int64 = 0, soundBefore: Int64 = 0
    /// How many ranges have ended without anything to compare them with.
    private var reopened = 0
    /// The parts wouldn't fit together, so the file is being fetched in one go.
    private var inOneGo = false
    /// How this server gets on with wires: whether one has brought anything, whether one was refused before that, and how often in a
    /// row URLSession has managed what a wire hasn't, and when it last did.
    private var wires = (work: false, refused: false, doubts: 0, doubtedAt: 0.0)
    /// When one of them last got an answer that could be used.
    private var wiredAt = 0.0
    /// What URLSession was told the last time that it asked instead of a wire, and when.
    private var verdict: (no: DownloadError, at: Double)?
    private var phase = JobPhase.idle
    private var meter = SpeedMeter()
    /// What was there a moment ago, and when that was new.
    private var receivedBefore: Int64 = 0, lastNews = monotonicNow()
    /// When the Mac has last woken up in the middle of something that can't be taken up again.
    private var wokeAt = 0.0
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
        /// Whether the server has ever given out a part of the file. Versions up to 1.4.0 didn't note that down.
        var isProven: Bool?

        /// Forgets what was noted down, but isn't there. A disk that was unplugged, or had no power any more, can have lost what came last, although
        /// macOS had said that it was written.
        /// - Returns: whether there is something to go on with.
        mutating func keepOnly(whatIsIn file: URL) -> Bool {
            guard let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64, size <= map.total else { return false }
            for gap in PartFile.gaps(in: file) + (size < map.total ? [size..<map.total] : []) { map.discard(gap) }
            return map.received > 0
        }
    }

    public init(spec: RequestSpec, part: URL, state: URL, options: EngineOptions = .init(), limiters: [RateLimiter] = []) {
        var spec = spec
        // That name has got the file before. It may be that of an older version, and with a new link, it may be of no use.
        if spec.hasOwnName { (spec.userAgent, name.isOwn, isNameGood) = (nil, true, true) }
        self.spec = spec
        partURL = part
        stateURL = state
        self.options = options
        self.limiters = limiters
        cap = 1
        cookies = Cookies(spec)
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
            // Everything has come, and the server is only being asked whether that was all.
            if running, isMakingSure { finish(Self.unclear) }
            if running {
                _ = watched.map { follow($0.place(after: partURL)) }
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
            cap = min(cap, options.connections)
            // Whoever asks for more wants to know whether that is possible now.
            (refusals, growAt) = (0, 0)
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
            (attempts, startOvers) = (0, 0)
            inVainSince = nil
            nextTry = nil
            wires = (false, false, 0, 0)
            counted = nil
            if isMakingSure { return }
            // To hang up would cost everything that has come so far, and after a short sleep it often just goes on. If it doesn't, `tick` notices.
            if !canGoOn, let c = connections.first(where: { $0.answered && $0.isBusy && !$0.isTail }) {
                wokeAt = monotonicNow()
                return lock.withLock { c.lastActivity = max(c.lastActivity, wokeAt) }
            }
            replaceConnections()
            if lock.withLock({ tail == nil }) { askedForTail = false; tailTries = 0 }
            if ranges == .no { startOver() }
            fill()
        }
    }

    public func snapshot() -> JobSnapshot { lock.withLock { published } }
    /// How many times something arrived damaged and was fetched again.
    public var repairs: Int { lock.withLock { repairCount } }
    /// How many answers have come over wires.
    public var overWires: Int { lock.withLock { wireCount } }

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
                noteSeam(of: c)
                map?.release(c.index)
            }
        }
        old.forEach { $0.close() }
    }

    private func fatal(_ error: DownloadError) {
        guard running else { return }
        // Something has come from there before, and perhaps that was all. It is better than nothing. Only a disk that takes nothing more has to be heard.
        let isAboutDisk = switch error { case .diskFull, .cannotWrite: true; default: false }
        if !isAboutDisk, lock.withLock({ kept }) != nil { return finish(Self.cutOff) }
        note = nil
        shutDown()
        // A disk that takes nothing any more may not have what it got just before that either. The last note is from when all was well.
        if case .cannotWrite = error { saver.sync {} } else { save(wait: true) }
        phase = .failed(error)
        publish()
        onEvent?(.failed(error))
    }

    private func finish() {
        guard running else { return }
        if lock.withLock({ file })?.barrier() == false { return fatal(.cannotWrite(String(cString: strerror(EIO)))) }
        if let why = watched.flatMap({ follow($0.place(after: partURL)) }) { return fatal(why) }
        shutDown()
        let size = lock.withLock { () -> Int64 in
            let size = map?.total ?? streamed
            file?.truncate(to: size)
            file?.barrier()
            file = nil
            return size
        }
        info?.total = size
        if options.isListed { saver.sync {} } else { removeSavedState() }
        phase = .finished
        publish()
        onEvent?(.finished(partURL))
    }

    /// The file, if somebody can have moved it.
    private var watched: PartFile? { options.isListed ? lock.withLock { file } : nil }

    /// Asks where the file is by now. A slow disk takes a while to answer, and nobody else has to wait for that.
    private func lookForFile() {
        guard let file = watched else { return }
        saver.async { [self, partURL] in
            let place = file.place(after: partURL)
            queue.async { [self] in
                // It may have begun again meanwhile, and then the old one has been deleted on purpose.
                if running, watched === file, let why = follow(place) { fatal(why) }
            }
        }
    }

    /// Goes on with the file where it is now.
    /// - Returns: what to say if it is gone.
    private func follow(_ place: PartFile.Place) -> DownloadError? {
        if case .at(let url) = place { partURL = url; return nil }
        // Out of the Trash it can be put back, and then it goes on.
        if place == .inTrash, ranges != .no, lock.withLock({ map != nil }) { return .partGone(partURL) }
        // Nothing of what was noted down is true any more. If somebody finds a copy of it, that may lack what came last.
        lock.withLock { kept = nil }
        startOver()
        return .partDeleted(file: partURL.lastPathComponent)
    }

    private static let unclear = "The server didn’t say how large this file is, so Downpour can’t tell whether it’s complete."
    private static let cutOff = "The server broke off, so the end of this file may be missing."
    /// Takes what there is of a stream, although that may not be all.
    private func finish(_ doubt: String) {
        note = doubt
        let size = lock.withLock { () -> Int64 in
            streamed = max(streamed, kept ?? 0)
            kept = nil
            return streamed
        }
        if size > 0, lock.withLock({ file }) == nil, let old = try? PartFile(url: partURL, size: nil, startOver: false) { lock.withLock { file = old } }
        finish()
    }

    /// Forgets everything received so far. Only when it cannot be continued. If the file comes in one go because its parts didn't fit together, its end stays:
    /// nobody could fetch that any more, and there is nothing else to compare with.
    private func startOver() {
        replaceConnections()
        lock.withLock {
            if let old = kept { kept = max(old, streamed) }
            map = nil; file = nil; streamed = 0; streamer = nil; seams = []
            tail = inOneGo ? tail ?? formerTail : nil
            formerTail = nil
            if !inOneGo { otherTail = nil }
        }
        answers = 0
        askedForTail = inOneGo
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

    /// Where every question counts, one of them asks after the other, and nobody before the time that the server has named.
    private var mustWait: Bool {
        guard let counted else { return false }
        let now = monotonicNow()
        return now < counted.until || connections.contains { $0.isBusy && !$0.answered && now - $0.openedAt < 1 }
    }

    private func fill() {
        guard running else { return }
        if let nextTry {
            if monotonicNow() < nextTry { return }
            inVainSince = nil
        }
        nextTry = nil
        if mustWait { return }
        if ranges == .unknown { askForTail() }
        // First everybody gets a range, and only then they ask for it. Whoever asks right away asks for more than what is left for
        // it once the others have their share, and then has to hang up in the middle.
        var chosen: [Connection] = []
        while !isInDoubt, occupied + chosen.count < allowed, counted == nil || chosen.isEmpty, let c = freeConnection(besides: chosen), claim(c) { chosen.append(c) }
        chosen.forEach(ask)
        if occupied < allowed, !mustWait { askForTail() }
    }

    private func freeConnection(evenIfFull: Bool = false, besides chosen: [Connection] = []) -> Connection? {
        let now = monotonicNow()
        let idle = connections.filter { c in !c.isBusy && c.retryAt <= now && !chosen.contains { $0 === c } }
        if let best = idle.first(where: { $0.failures == 0 }) ?? idle.first { return best }
        guard evenIfFull || connections.count < options.connections else { return nil }
        let c = Connection(index: nextIndex, job: self, cookies: cookies, proxy: options.proxy, pump: pump)
        nextIndex += 1
        connections.append(c)
        return c
    }

    /// Whether it is possible to ask for the end of the file, and worth it. Where there is only one connection, its turn comes when it has nothing else to do, and only if the
    /// server can do that.
    private var canCheckEnd: Bool {
        let (total, isInDoubt) = lock.withLock { (map?.total ?? 0, formerTail != nil) }
        return (ranges != .no || inOneGo && isInDoubt) && (options.connections > 1 || completeSince != nil && (canGoOn || isInDoubt)) && total >= 64 << 10
    }

    /// Fetches the end of the file. Besides checking the last range, the answer shows whether a server
    /// that sent the whole file when asked for "everything from 0" can do ranges after all.
    /// Only for that, there may be one connection more than the user has set. For checking alone it isn't urgent. It goes to whoever has nothing to do, or is the first to be done with its range. If it
    /// came first, one connection would begin its range a round trip after the others, and everybody would wait for it in the end.
    /// - Parameter free: a connection that has just become free.
    /// - Returns: whether it has been asked for just now.
    @discardableResult
    private func askForTail(with free: Connection? = nil) -> Bool {
        guard validated, !askedForTail, monotonicNow() >= tailAt, canCheckEnd, let total = lock.withLock({ map?.total }),
              let c = free ?? freeConnection(evenIfFull: ranges == .unknown) else { return false }
        askedForTail = true
        tailTries += 1
        c.patience = 1
        lock.withLock { map?.release(c.index) }
        open(c, from: total - Self.overlap, to: total, isTail: true)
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
            guard map != nil else { return !validated } // the first request asks for everything, and once it has an answer, nobody can help it
            // A server that puts up with one connection only often counts the requests as well. So this one gets all that comes behind its range. Where they
            // certainly are counted, everybody does, and nobody shares what somebody else will have in a few seconds.
            if !isAlone, let mine = map!.segment(ownedBy: c.index), !mine.isDone { return true }
            map!.release(c.index)
            // On a disk without gaps, half of the file would be filled with zeros for the second one. There, everybody gets a larger piece instead.
            if isAlone || counted != nil && file.map({ Self.staysTogether(map!, in: $0, options) }) != true { map!.joinFree() } else if let file { Self.keepTogether(&map!, in: file, options, pieces: counted == nil ? 64 : 16) }
            let speeds = Dictionary(uniqueKeysWithValues: connections.map { ($0.index, $0.knownSpeed) }), ways = Dictionary(uniqueKeysWithValues: connections.map { ($0.index, wayToGo(of: $0)) }), late = c.failures == 0 || receiving == 0 ? overdue() : [:]
            // Who was turned away lately only gets what another one is waiting for if nobody does better.
            guard let claim = map!.claim(by: c.index, minSplit: options.minSplit, overdue: Set(late.keys), delay: delay(of: c), worth: counted == nil ? worth : 5, pending: { ways[$0] ?? 0 }, speedOf: { speeds[$0] ?? nil }) else { return false }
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
    private func delay(of c: Connection) -> Double { delay(isOpen: c.isOpen) }
    private func delay(isOpen: Bool) -> Double { !isOpen ? Self.usual(answerTimes) * 2 : quickAnswerTimes.isEmpty ? Self.usual(answerTimes) / 2 : Self.usual(quickAnswerTimes) }
    private static func usual(_ times: [Double]) -> Double { times.isEmpty ? 0 : times.sorted()[times.count / 2] }
    /// How much of that is still ahead of one that has asked already.
    private func wayToGo(of c: Connection) -> Double { !c.isBusy || c.answered || c.isSleeping ? 0 : max(0, delay(isOpen: c.wasOpen || c.cameAhead) - (monotonicNow() - c.openedAt)) }

    /// How many seconds of somebody's work there must be left to share it. A server that is near answers soon, so less is enough.
    private var worth: Double { quickAnswerTimes.isEmpty ? 1 : min(1, max(0.5, 4 * Self.usual(quickAnswerTimes))) }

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
        if found { open(c, from: from, to: to, isTail: false) }
    }

    private func open(_ c: Connection, from: Int64, to: Int64?, isTail: Bool) {
        let r = request(from: from, to: to, isTail: isTail)
        c.open(r, from: from, to: to, isTail: isTail, overWire: to != nil && mayUseWire(for: r, c))
    }

    // MARK: - Wires

    /// Wires are for the ordinary case: this very address has already given out a part of the file, nobody has to log in, and nothing
    /// is in between. And they are for servers that get along with them, which can't be known before one has tried.
    private func mayUseWire(for r: URLRequest, _ c: Connection) -> Bool {
        guard options.usesWires, validated, ranges == .yes, options.proxy == nil, spec.logins.isEmpty, wires.work || !wires.refused, !c.avoidsWire, c.isMoving || !c.keepsSession,
              let url = r.url, url == info?.finalURL, let site = Site(url), !Wire.isAvoided(site), let server = Wire.Address(r)?.server else { return false }
        return !Wire.isBehindProxy(url) && Detour.shared.isStraight(server) == true
    }

    /// Whether URLSession should ask the same again, after a wire has brought nothing that could be used. That way, neither the user nor
    /// the rest of the engine has to know. Only when others like it have been answered, a refusal is what it looks like.
    private func isForSession(_ c: Connection, _ error: Error?) -> Bool {
        guard running, c.isOverWire, !c.answered, c.reason == nil || c.reason == .wrongWay else { return false }
        // URLSession has asked meanwhile or a moment ago, and was turned away as well. When a link has died, nobody should have to say so twice to each of them.
        if let no = c.no, lastRefusal > c.openedAt || verdict.map({ $0.no == no && monotonicNow() - $0.at < 2 }) == true { c.failure = no; return false }
        if error is Wire.Odd { if let site = Site(info?.finalURL) { Wire.avoid(site) } } else if wires.work, !c.wasTurnedDown { return false }
        wires.refused = true
        c.avoidsWire = true
        return true
    }

    /// Wires have been turned away, and URLSession is finding out whether that was only because they are wires. Nobody else asks meanwhile.
    private var isInDoubt: Bool { wires.refused && !wires.work && connections.contains { $0.avoidsWire && $0.isBusy && !$0.answered } }

    private func askAgain(_ c: Connection, _ error: Error?) {
        let (_, reason) = c.takeOutcome(error), now = monotonicNow()
        if c.isTail, let total = lock.withLock({ map?.total }) { return open(c, from: total - Self.overlap, to: total, isTail: true) }
        // A server that says no to everybody shouldn't have to say it twice. So two of them find out, and the others wait for a moment.
        if !(error is Wire.Odd), connections.count(where: { $0 !== c && $0.isBusy && $0.avoidsWire && !$0.answered }) >= 2 {
            lock.withLock { map?.release(c.index) }
            // The two will hear of it about as late as this one has. If they are welcome, the others may ask at once.
            c.retryAt = now + max(0.3, reason == nil ? 2 * (now - c.openedAt) : 0)
            return
        }
        ask(c)
        if !c.isBusy { fill() } // somebody else has its range by now
    }

    /// Not a single wire has got an answer so far, although it should have by now. Perhaps URLSession does. But the server may just be slow, and
    /// then it shouldn't get everything twice. So two of them find out, and the others go on waiting until they have.
    private func recallWires() {
        guard !wires.work else { return }
        let late = lock.withLock { Set(overdue().keys).union(overdue(isTail: true).keys) }, scouts = connections.filter { $0.isBusy && $0.avoidsWire }
        let most = scouts.contains(where: \.answered) ? connections.count : max(0, 2 - scouts.count)
        for c in connections.filter({ late.contains($0.index) && $0.isOverWire && !$0.answered }).prefix(most) { c.cancel(.wrongWay) }
    }

    /// The first request always goes to URLSession, and would go on for as long as there is something for it. Once wires have shown that they
    /// work, one of them takes over. Costs a round trip, so there has to be enough left.
    private func moveOver() {
        // What comes in one go can't be taken up again in the middle. And links don't live for ever, so it has to have worked just now.
        guard wires.work, ranges == .yes, !inOneGo, monotonicNow() - wiredAt < 5, let c = connections.first(where: { $0.answered && $0.isBusy && !$0.isOverWire && !$0.isTail && !$0.avoidsWire && !$0.isSleeping }) else { return }
        let left = lock.withLock { map?.segment(ownedBy: c.index)?.remaining ?? 0 }
        guard left > max(8 << 20, Int64(c.meter.rate * 3)), monotonicNow() - c.openedAt > 1 else { return }
        c.isMoving = true
        stop(c, .reconfigured)
    }

    /// Keeps the books about what a request has come to, over a wire or with URLSession after a wire has failed.
    private func noteWire(_ c: Connection, _ failure: DownloadError?, _ reason: StopReason?, _ error: Error?) {
        guard c.isOverWire || c.avoidsWire else { return }
        let isFine = failure == nil && (reason.map { ![.stalled, .overdue, .mismatch].contains($0) } ?? (error == nil))
        if c.isOverWire {
            // Too many at once are too many for URLSession as well. Unless it is said again and again.
            if case .http = failure, c.failures < 2 { return }
            c.avoidsWire = !isFine
            if isFine { wires.doubts = 0 } else if !c.answered { wires.refused = true }
        } else if isFine, c.bytes > c.bytesAtOpen || c.isTail {
            c.avoidsWire = false
            // When the network is gone for a moment, all of them fail at once, and somebody has to be the first to get through again.
            let now = monotonicNow(), isNew = !wires.work || now - wires.doubtedAt > 1
            if isNew { wires.doubts += 1; wires.doubtedAt = now }
            if wires.doubts >= (wires.work ? 3 : 2), let site = Site(info?.finalURL) { Wire.avoid(site) }
        } else if !isFine {
            c.avoidsWire = false // URLSession doesn't get anything either
        }
    }

    /// Connections that have been silent for longer than this server usually needs, with the patience that they were given.
    /// At the end of a file, everybody would be waiting for them. But only where somebody else can go on in the middle. Anywhere else, a second one
    /// would begin at the front again, and what has come would be lost, or worse, mixed with that. Call with `lock` held.
    private func overdue(isTail: Bool = false) -> [Int: Double] {
        guard ranges == .yes, !isLimited, !answerTimes.isEmpty else { return [:] }
        let now = monotonicNow(), usual = Self.usual(answerTimes)
        return Dictionary(uniqueKeysWithValues: connections.filter { c in
            c.isBusy && c.isTail == isTail && !c.isSleeping && c.reason == nil && now - c.lastActivity > min(options.stallTimeout, max(c.answered ? 3 : 1.5, usual * 2 * c.patience))
        }.map { ($0.index, $0.patience) })
    }

    /// Going straight to where the redirects led avoids repeating them for every connection.
    private var target: URL { skipRedirectShortcut ? spec.url : (info?.finalURL ?? saved?.finalURL ?? spec.url) }

    private func request(from: Int64, to: Int64?, isTail: Bool = false) -> URLRequest {
        let range = sendRangeHeader || isTail ? "bytes=\(from)-\(to.map { String($0 - 1) } ?? "")" : nil
        return visitor.urlRequest(to: target, range: range)
    }

    // MARK: - Under which name

    /// A link that doesn't come from a browser is asked for the way a browser would, because some servers turn away everybody else. Others do the opposite:
    /// a browser that doesn't come from one of their pages gets a page around the file ("Your download starts in five seconds"), or nothing at all, and a
    /// program gets the file. So before that counts, Downpour asks once more under its own name. If that is of no use either, everything stays as it was.
    /// Whoever goes on under its own name does the same the other way round.
    fileprivate var visitor: RequestSpec {
        guard lock.withLock({ name.isOwn }) else { return spec }
        var own = spec
        own.userAgent = RequestSpec.ownName
        return own
    }

    /// - Parameter http: what the link has said to the one before, or nil if there was no answer.
    /// - Returns: whether to ask again, because somebody else may be told something else.
    private func changesName(after http: HTTPURLResponse?) -> Bool {
        guard !validated, target == spec.url, !options.isSecret, spec.userAgent == nil, spec.referrer == nil, spec.cookies.isEmpty, spec.logins.isEmpty else { return false }
        let isFine = http.map { (200..<300).contains($0.statusCode) } ?? false
        let isPage = http.map { Self.isPage($0.value(forHTTPHeaderField: "Content-Type")) && FileNaming.dispositionName($0.value(forHTTPHeaderField: "Content-Disposition")) == nil } ?? false && !spec.url.isPageItself
        return lock.withLock {
            switch name.changes {
            // One that has got the file before stays, even if the server is busy or the network has gone for a moment.
            case 0: guard http.map({ $0.statusCode == 403 || isFine && isPage }) ?? !(isNameGood || saved != nil) else { return false }
            // Where the first one was only hung up on, anything that the other one is told is news.
            case 1: if http != nil, isFine && !isPage || wasHungUpOn { return false }
            default: return false
            }
            if name.changes == 0 { wasHungUpOn = http == nil }
            name = (!name.isOwn, name.changes + 1)
            return true
        }
    }

    /// Whoever comes later has to say the same as the one that has got the file.
    private func signed(_ info: ResourceInfo) -> ResourceInfo {
        var info = info
        isNameGood = true
        if lock.withLock({ if name.isOwn { name.changes = 0 }; return name.isOwn }) { info.askedAs = RequestSpec.ownName }
        return info
    }

    private static func isPage(_ mime: String?) -> Bool { mime?.lowercased().contains("html") == true }
    /// Whether this is a page, and neither is ours nor does the link look as if it led to one.
    private func isPageInstead(_ mime: String?) -> Bool { Self.isPage(mime) && !Self.isPage(info?.mime) && !spec.url.isPageItself }

    // MARK: - Answers from the server

    /// Decides whether to accept a response. When it returns false, `c.failure` says why, if it matters.
    fileprivate func answered(_ http: HTTPURLResponse, on c: Connection) -> Bool {
        guard running, connections.contains(where: { $0 === c }) else { return false }
        everAnswered = true
        guard c.isOverWire else {
            let isFine = isWelcome(http, on: c)
            if !isFine, c.avoidsWire, let no = c.failure { verdict = (no, monotonicNow()) }
            // URLSession gets on with the server, so those who have been waiting for that can ask as well.
            if isFine, c.avoidsWire {
                for other in connections where other.avoidsWire && !other.isBusy && other.failures == 0 { other.retryAt = 0 }
                queue.async { self.recallWires(); self.fill() }
            }
            return isFine
        }
        // A busy server says so to everybody. For anything else that isn't what it should be, URLSession has the last word.
        let reason = c.reason, isFine = http.statusCode == 206 && isWelcome(http, on: c)
        if isFine { wires.work = true; wiredAt = monotonicNow(); lock.withLock { wireCount += 1 } }
        if isFine { return true }
        if Self.isBusy(http) {
            // Nobody asks the same again with URLSession then, which would hear of new cookies by itself. And without them, it may be busy for ever.
            if wires.work { cookies.keep(from: http, by: nil) }
            return isWelcome(http, on: c)
        }
        c.wasTurnedDown = true
        c.no = c.failure ?? (http.statusCode >= 400 ? .http(http.statusCode) : nil)
        c.failure = nil
        c.reason = reason
        return false
    }

    private static func isBusy(_ http: HTTPURLResponse) -> Bool { [408, 425, 429].contains(http.statusCode) || http.statusCode >= 500 }

    private func isWelcome(_ http: HTTPURLResponse, on c: Connection) -> Bool {
        if c.isTail {
            let whole = lock.withLock { map?.total }
            let r = ContentRange(http.value(forHTTPHeaderField: "Content-Range"))
            let isPart = http.statusCode == 206 && r?.start == c.from && (r?.total == nil || r?.total == whole) && !Self.isPacked(http)
            let isBusy = Self.isBusy(http)
            if ranges == .unknown, isPart || !isBusy { ranges = isPart ? .yes : .no }
            if !isPart, !isBusy { c.failure = .cannotResume }
            // That of another version would make ours look damaged. So it is asked again later. But some have another version for everybody who asks.
            let isOther = isPart && info?.differs(from: ResourceInfo(http), lenient: true) == true
            if isOther, tailTries > 3 { c.failure = .cannotResume }
            return isPart && !isOther
        }

        // Nobody may replace what has come before with a page, or with a few words about why there is nothing more.
        if !validated, http.statusCode < 300 || http.statusCode == 416, isSomethingElse(http) { c.failure = .cannotResume; return false }
        if changesName(after: http) {
            c.reason = .reconfigured
            return false
        }
        switch http.statusCode {
        case 206: return acceptPart(http, on: c)
        case 200, 203: return acceptWhole(http, on: c)
        case 416:
            if lock.withLock({ map == nil }) {
                if ContentRange(http.value(forHTTPHeaderField: "Content-Range"))?.total == 0 {
                    c.failure = establish(ResourceInfo(http), size: 0, on: c)
                } else if sendRangeHeader {
                    sendRangeHeader = false // some servers cannot handle the header at all
                    c.reason = .reconfigured
                } else { c.failure = .http(416) }
            } else { c.failure = .fileChanged }
        case 401:
            // Where a password helps, the server says so. Otherwise it is a link or a token that has run out, if it has been good for something before.
            let asks = http.value(forHTTPHeaderField: "WWW-Authenticate")?.lowercased() ?? "", helps = !spec.logins.isEmpty || ["basic", "digest", "ntlm", "negotiate"].contains(where: asks.contains)
            c.failure = helps || lock.withLock({ (map?.received ?? 0) == 0 }) ? .authRequired(Site(http.url)?.text) : .http(401)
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
        let isPacked = Self.isPacked(http)

        guard let expected = lock.withLock({ map?.total }) else {
            // Nobody knows how much is missing after the part that was asked for, or where these bytes belong once they are unpacked. So ask for the whole file.
            if isPacked || r.total == nil && c.to != nil {
                sendRangeHeader = false
                c.reason = .reconfigured
                return false
            }
            c.failure = establish(candidate, size: r.total, on: c)
            guard c.failure == nil else { return false }
            ranges = r.total == nil ? .no : .yes
            begin(on: c)
            return true
        }
        if let total = r.total, total != expected { c.failure = isPageInstead(candidate.mime) ? .http(403) : .fileChanged; return false }
        if isPacked {
            if validated { c.failure = .network("A mirror has a different version of the file."); return false }
            // What has been noted down came in the same way, and is no good.
            startOver()
            sendRangeHeader = false
            queue.async { self.fill() }
            return false
        }
        if validated {
            // Mirrors behind one name often disagree about ETags for identical files, so an ETag
            // alone doesn't disqualify a connection. A different date as well does.
            if let info, info.differs(from: candidate, lenient: true) { c.failure = refused(candidate); return false }
        } else {
            if isOther(candidate) { c.failure = .fileChanged; return false }
            c.failure = reopen(candidate, size: expected)
            guard c.failure == nil else { return false }
        }
        ranges = .yes
        succeeded(c)
        return true
    }

    /// Whether the server says that this is another version than the one of which there is a part. Many make up an ETag out of the date and the size, so both are
    /// new when somebody has only put the same file there again. The user can say so, and then only the size counts, and what is compared where the parts meet.
    private func isOther(_ now: ResourceInfo) -> Bool { !options.goesOnAnyway && saved.map { ResourceInfo($0).differs(from: now, lenient: options.ignoresDates) } ?? false }

    /// Somebody has got another version than the others. Where several servers share a name, the right one has its turn again before long. But if nobody gets
    /// anything else any more, the file has been replaced, and it is for the user to say whether it goes on.
    private func refused(_ other: ResourceInfo) -> DownloadError {
        let now = monotonicNow(), before = otherVersion.flatMap { $0.said.etag == other.etag && $0.said.lastModified == other.lastModified ? $0 : nil }
        otherVersion = (other, (before?.times ?? 0) + 1, before?.since ?? now)
        return receiving == 0 && otherVersion!.times > 8 && now - otherVersion!.since > options.stallTimeout / 2 ? .fileChanged : .network("A mirror has a different version of the file.")
    }

    /// Whether this can't be the file of which an earlier try has brought a part.
    private func isSomethingElse(_ http: HTTPURLResponse) -> Bool {
        guard let kept = lock.withLock({ kept }) else { return false }
        let size = Self.isPacked(http) ? nil : http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        return http.statusCode == 416 || lastTime?.said?.mime?.lowercased() != http.value(forHTTPHeaderField: "Content-Type")?.lowercased() || size.map { $0 < kept } ?? false
    }

    /// Whether the server counts in packed bytes, and macOS unpacks them before anybody gets to see them. It does so even if nobody has asked for it. Then it
    /// expects another number than the server has named: none at first, and that of the unpacked ones as soon as it has got them. Many a server calls an archive
    /// packed, and macOS leaves that as it is.
    private static func isPacked(_ http: HTTPURLResponse) -> Bool {
        !["", "identity"].contains(http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "") && http.expectedContentLength != http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
    }

    private func acceptWhole(_ http: HTTPURLResponse, on c: Connection) -> Bool {
        var candidate = ResourceInfo(http)
        // If the server compresses anyway, lengths and offsets describe the compressed form.
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
        let compressed = encoding != "identity" && encoding != ""
        candidate.total = compressed ? nil : http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        let isPage = isPageInstead(candidate.mime)

        // It was never more than a hope that this could go on, or hardly anything is lost. So it begins again, and this is already the beginning.
        if !validated, let old = saved, old.isProven.map({ !$0 }) ?? (old.map.received < 4 << 20), !isPage, candidate.total == old.map.total, !isOther(candidate) {
            removeSavedState()
            saved = nil
            lock.withLock { map = nil }
        }
        if lock.withLock({ map == nil }) {
            c.failure = establish(candidate, size: candidate.total, on: c)
            guard c.failure == nil else { return false }
            let says = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased()
            promisesRanges = says == "bytes"
            ranges = candidate.total == nil || says == "none" || !sendRangeHeader ? .no : .unknown
            c.becameWhole()
            begin(on: c)
            return true
        }
        let now = monotonicNow()
        if isPage, validated ? ranges == .yes : saved != nil {
            // A page in place of the rest. A busy server may say so politely, but if it keeps doing that, the link has been used up.
            politeSince = politeSince ?? now
            c.failure = .http(now - politeSince! > 12 && receiving == 0 ? 403 : 503)
        } else if validated, ranges == .yes {
            c.failure = .http(503) // it does support ranges, just not on this connection
        } else if let saved {
            // It has given out parts before. One of several servers behind a name, or a cache that hasn't got the file yet, may not do that just now. Unless a new link
            // leads to something else.
            politeSince = politeSince ?? now
            wholes += 1
            let isOurs = options.hasWorked || candidate.total == nil || candidate.total == saved.map.total
            // Some take long to answer, so the time alone says nothing.
            c.failure = isOurs && (wholes < 4 || now - politeSince! < options.stallTimeout * 0.7) ? .http(503) : .cannotResume
        } else {
            ranges = .no
            c.failure = .network("The connection was lost.")
        }
        return false
    }

    /// First contact: the file's size and name are now known.
    private func establish(_ candidate: ResourceInfo, size: Int64?, on c: Connection) -> DownloadError? {
        do {
            let goesOn = size == nil && lock.withLock({ kept }) != nil, opened = try PartFile(url: partURL, size: size, startOver: !goesOn)
            lock.withLock { file = opened; streamed = 0; streamer = size == nil ? c.index : nil; if !goesOn { kept = nil } }
        } catch { return DownloadError(error) }
        let candidate = signed(candidate)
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
            // What was complete before the pause has no neighbours to compare it with any more. So unless the server says that this is still the same file, somebody has to look.
            let isSame = saved.map { $0.etag != nil && $0.etag == candidate.etag || $0.lastModified != nil && $0.lastModified == candidate.lastModified } ?? false
            lock.withLock {
                file = opened
                if !isSame { map?.doubtAll(last: Self.overlap) }
                if map != nil { Self.keepTogether(&map!, in: opened, options) }
            }
            answers = 1 // what was there already
        } catch { return DownloadError(error) }
        let candidate = signed(candidate)
        info = candidate
        validated = true
        phase = .downloading
        onEvent?(.ready(candidate))
        queue.async { self.fill() } // the others can join as soon as this answer has been dealt with
        return nil
    }

    /// If the disk makes that necessary, see `SegmentMap.keepTogether`.
    private static func staysTogether(_ map: SegmentMap, in file: PartFile, _ options: EngineOptions) -> Bool { !file.hasGaps && map.total > options.mostFilled }
    static func keepTogether(_ map: inout SegmentMap, in file: PartFile, _ options: EngineOptions, pieces: Int64 = 64) {
        guard staysTogether(map, in: file, options) else { return }
        map.keepTogether(stride: max(options.minSplit, min(64 << 20, map.total / pieces)))
    }

    private func begin(on c: Connection) {
        if let total = info?.total, total > 0 {
            lock.withLock {
                map = SegmentMap(total: total)
                if let file { Self.keepTogether(&map!, in: file, options) }
                _ = map!.claim(by: c.index, minSplit: options.minSplit) { _ in nil }
            }
        }
        succeeded(c)
        // Others can join as soon as this answer has been dealt with.
        queue.async { self.fill() }
    }

    private func succeeded(_ c: Connection) {
        answers += 1
        c.failures = 0
        c.patience = 1
        c.noteAnswer()
        let took = monotonicNow() - c.openedAt
        // Whoever has dialled ahead was only a part of the way there. It takes others at least as long, and probably longer.
        if c.wasOpen { quickAnswerTimes = quickAnswerTimes.suffix(19) + [took] } else if !c.cameAhead || took > Self.usual(answerTimes) { answerTimes = answerTimes.suffix(19) + [took] }
        politeSince = nil
        otherVersion = nil
        phase = .downloading
        if receiving + 1 > proven {
            proven = receiving + 1
            if c.openedAt > lastRefusal { refusals = 0 } // it does allow more by now
            Manners.shared.note(server, takes: proven)
        }
        cap = max(cap, min(proven, options.connections))
        if counted != nil { counted = (0, 0) }
        queue.async { [weak self] in self?.climb(); if self?.counted != nil { self?.fill() } }
    }

    // MARK: - Data

    /// - Parameter start: where in the file these bytes belong, counted from the start of the request.
    fileprivate func received(_ data: Data, at start: Int64, on c: Connection) {
        lock.lock()
        guard let file else { lock.unlock(); c.cancel(.superseded); return }
        c.lastActivity = monotonicNow()

        guard map != nil else { // nothing to divide: write it down as it comes
            guard c.index == streamer else { lock.unlock(); c.cancel(.superseded); return }
            let offset = streamed, old = Int(min(Int64(data.count), max(0, (kept ?? 0) - offset)))
            lock.unlock()
            // What is there from the last time stays, as long as it is the same. So nothing is lost if this one doesn't get as far.
            var same = 0
            if old > 0 { if file.matches(Data(data.prefix(old)), at: offset) { same = old } else { lock.withLock { kept = nil } } }
            guard same == data.count || write(data, skip: same, count: data.count - same, at: offset + Int64(same), to: file) else { return }
            // A disk can take its time. If everything has begun again meanwhile, these bytes are in the old file and don't count for the new one.
            lock.lock()
            guard c.index == streamer else { lock.unlock(); c.cancel(.superseded); return }
            streamed += Int64(data.count)
            c.bytes += Int64(data.count)
            lock.unlock()
            return hold(c, for: data.count)
        }
        guard let mine = map!.segment(ownedBy: c.index) else { lock.unlock(); c.cancel(.rangeDone); return }

        // The first bytes repeat the end of what is already there.
        var skip = 0
        if start < mine.written, !mine.isDone {
            skip = Int(min(Int64(data.count), mine.written - start))
            lock.unlock()
            guard file.matches(Data(data.prefix(skip)), at: start) else { c.cancel(.mismatch); return }
            lock.lock()
            guard map != nil else { lock.unlock(); return } // everything has begun again meanwhile
            // So whatever is found to be damaged later came after this.
            if skip >= 64 { map!.confirm(c.index, upTo: start + Int64(skip)) }
            if skip == data.count { lock.unlock(); return }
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
    private func noteSeams(of c: Connection) { lock.withLock { noteSeam(of: c) } }

    /// The same, for those who have the lock already.
    private func noteSeam(of c: Connection) {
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

    /// Before everything stops, compares what can be compared by now. Otherwise it would all come again, only because nobody had the time for that. If something
    /// doesn't fit, or can't be read, nothing changes: it is noted down as not quite finished, and whoever goes on there finds out.
    private func settleSeams() {
        let (open, target, end) = lock.withLock { () -> ([Int], PartFile?, Data?) in
            guard let map else { return ([], nil, nil) }
            return (seams.indices.filter { i in
                let count = Int64(seams[i].bytes.isEmpty ? tail?.count ?? 0 : seams[i].bytes.count)
                return !seams[i].isChecked && count > 0 && map.holds(seams[i].at..<seams[i].at + count)
            }, file, tail)
        }
        for i in open {
            let s = seams[i]
            if let bytes = s.bytes.isEmpty ? end : s.bytes, target?.matches(bytes, at: s.at) == true { lock.withLock { seams[i].isChecked = true } }
        }
    }

    /// Compares every join whose two sides are both in the file.
    private func checkSeams() {
        let (ready, target, total): ([Seam], PartFile?, Int64) = lock.withLock {
            guard let map else { return ([], nil, 0) }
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
            return (ready, file, map.total)
        }
        for s in ready where target?.matches(s.bytes, at: s.at) == false {
            if s.suspect.upperBound == total {
                if let target, isMadeAnew(target, total) {
                    // In one piece, it is what anybody else would have got. Parts of several of them don't belong together.
                    if answers == 1 { continue }
                    if !inOneGo { return fetchInOneGo() }
                }
                if asksForEndAgain() { continue }
            }
            let lost = lock.withLock { () -> Int64 in
                let before = map?.received ?? 0
                map?.discard(s.suspect)
                forget(s.suspect)
                return before - (map?.received ?? 0)
            }
            guard mismatch(lost) else { return }
            saveAtOnce()
        }
    }

    /// Some servers make a file anew for everybody who asks for it, with the time in it, or a number of its own. So its end is another one every time. But around that, it is the
    /// same in two of them that have come by themselves. If it is that in ours as well, ours has arrived whole.
    private func isMadeAnew(_ file: PartFile, _ total: Int64) -> Bool {
        let (one, other) = lock.withLock { (tail, otherTail) }
        guard let one, let other, one != other, let mine = try? file.read(Int(total - Self.overlap)..<Int(total)) else { return false }
        return Self.areCopies(mine, [UInt8](one), [UInt8](other))
    }

    /// Whether these are the same but for a few short places where the last two differ. What is next to those doesn't count either, because times and numbers often have some of their
    /// digits in common. Anything that has been damaged or moved on the way differs in more than that.
    static func areCopies(_ mine: [UInt8], _ one: [UInt8], _ other: [UInt8]) -> Bool {
        guard mine.count == one.count, one.count == other.count else { return false }
        var isVague = [Bool](repeating: false, count: one.count), sure = 0, row = 0
        for i in one.indices where one[i] != other[i] { for k in max(0, i - 16)...min(one.count - 1, i + 16) { isVague[k] = true } }
        for i in one.indices {
            if isVague[i] { row += 1; if row > 512 { return false } } else { if mine[i] != one[i] { return false }; (row, sure) = (0, sure + 1) }
        }
        return sure >= 1024
    }

    /// The end of the file came all alone, and can be as wrong as anything else. If the last range disagrees with it, the end comes once more before that is
    /// thrown away. It is only a few kilobytes, and the range can be all of the file.
    /// - Returns: whether it does. Not twice in a row: then it is the range.
    private func asksForEndAgain() -> Bool {
        hasAskedAgain.toggle()
        guard hasAskedAgain else { return false }
        lock.withLock {
            (formerTail, tail) = (tail, nil)
            for i in seams.indices where seams[i].suspect.upperBound == map?.total { seams[i].bytes = Data(); seams[i].isChecked = false }
        }
        (askedForTail, tailTries, tailAt, completeSince) = (false, 0, 0, nil)
        return true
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
    /// - Parameter lost: how much has been thrown away.
    private func mismatch(_ lost: Int64) -> Bool {
        let sound = lock.withLock { repairCount += 1; return map?.received ?? 0 }
        completeSince = nil
        // Something on the way that damages a stream now and then does so for as long as the download takes. As long as it gets ahead by more than twice
        // of what that costs, it goes on. With two versions of a file behind one address, half of everything is lost, and that shows soon.
        damaged += lost
        if !inOneGo, sound - soundBefore > 2 * damaged { (mismatches, damaged, soundBefore) = (0, 0, sound) }
        mismatches += 1
        // Without the end of the file, nothing could check what comes in one go. So that has to be there first, if it can be had at all.
        if !inOneGo, mismatches <= 24 || mismatches <= 48 && lock.withLock({ tail == nil }) { return true }
        if inOneGo, mismatches > 8 { fatal(.damaged); return false }
        fetchInOneGo()
        return false
    }

    /// Begins again, and asks for all of it without any parts.
    private func fetchInOneGo() {
        if !inOneGo { mismatches = 0; inOneGo = true }
        startOver()
        sendRangeHeader = false
        queue.async { self.fill() }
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
        if waiting { return }
        // It doesn't come again. Then what it was the first time counts.
        if lock.withLock({ guard let formerTail else { return false }; (tail, self.formerTail) = (formerTail, nil); return true }) { askedForTail = true; return finishIfSound() }
        finish()
    }

    fileprivate func ended(_ c: Connection, error: Error?) {
        guard connections.contains(where: { $0 === c }) else { return }
        if isForSession(c, error) { return askAgain(c, error) }
        let (failure, reason) = c.takeOutcome(error)
        guard running else { return }
        noteWire(c, failure, reason, error)

        if c.isTail {
            c.isTail = false
            let bytes = c.takeCollected()
            if bytes.count == Int(Self.overlap) { lock.withLock { (tail, otherTail, formerTail) = (bytes, formerTail ?? otherTail, nil) } }
            // Stopped, broken off, or a server that is busy: that is no answer. And without one, nobody would notice that the end of
            // the file has arrived damaged.
            // So it is asked again, after longer and longer pauses as long as there is something else to do.
            else if failure == nil { askedForTail = false; tailAt = monotonicNow() + (reason != nil ? 0 : completeSince != nil ? 0.4 : min(8, 0.5 * pow(2, Double(min(tailTries, 5) - 1)))) }
            else if ranges == .unknown { ranges = .no }
            if lock.withLock({ map?.isComplete ?? false }) { finishIfSound() }
            climb()
            return fill()
        }
        if reason == .mismatch {
            let lost = lock.withLock { () -> Int64 in
                guard let range = map?.rewind(c.index), !range.isEmpty else { return 0 }
                forget(range)
                return Int64(range.count)
            }
            guard mismatch(lost) else { return }
            saveAtOnce()
            return next(c)
        }
        noteSeams(of: c)
        // Somebody else has its range now. It may have been one too many for the server.
        if reason == .overdue { return failed(c, .network("The server didn’t answer."), beforeAnswer: !c.answered, gotSomething: false) }

        let (complete, mine, isStream) = lock.withLock {
            (map?.isComplete ?? false, map?.segment(ownedBy: c.index), map == nil && file != nil)
        }
        if complete {
            lock.withLock { map?.release(c.index) }
            finishIfSound()
            return fill() // in case something has to be fetched again
        }

        if isStream, reason == nil, failure == nil, error == nil { return streamEnded(c) }

        // Stopped on purpose, or reached the end of what it was asked to fetch. What nobody knows the size of has no such end.
        let gotSomething = c.bytes > c.bytesAtOpen
        if failure == nil, !isStream, reason != nil && reason != .stalled || error == nil && (gotSomething || mine == nil || mine!.isDone) {
            if gotSomething { attempts = 0; inVainSince = nil }
            c.failures = 0
            return next(c)
        }

        lock.withLock { map?.release(c.index) }
        // If it was silent for too long, the error only says that we have hung up.
        let why = failure ?? (reason == .stalled ? .network("The server didn’t answer.") : error.map(DownloadError.init) ?? .network("The connection was closed early."))
        // Some hang up on browsers. Others hang up on programs, or never say a word to them, and then the browser takes what it was given.
        let isSecond = lock.withLock { name.changes == 1 }, isHungUpOn = reason == nil && (error as? URLError)?.code == .networkConnectionLost
        if failure == nil, !c.answered, isSecond ? Reachability.shared.isOnline && (isHungUpOn || reason == .stalled) : isHungUpOn && !everAnswered, changesName(after: nil) { return next(c) }
        failed(c, why, beforeAnswer: !c.answered, gotSomething: gotSomething)
    }

    /// Nobody knows how much there should have been, so this is all, unless the server has broken off. Newer versions of HTTP would say so. In the older one, an
    /// empty chunk comes last, and macOS doesn't tell when it is missing. But the connection does: it only stays open after a proper end.
    private func streamEnded(_ c: Connection) {
        switch c.end {
        case .certain: finish()
        case .unclear: finish(Self.unclear)
        case .open:
            isMakingSure = true
            c.isStillThere { [weak self] isThere in
                guard let self, running, isMakingSure else { return }
                isMakingSure = false
                switch isThere { case true?: finish(); case false?: brokeOff(); case nil: finish(Self.unclear) }
            }
        }
    }

    /// Perhaps all of it comes the next time. Until then, what is there stays where it is.
    private func brokeOff() {
        let count = lock.withLock { kept = max(kept ?? 0, streamed); return streamed }
        // Twice in the same place: either that was all, or nobody will ever get more.
        if count == lastTime?.count { return finish(Self.unclear) }
        startOvers += 1
        guard startOvers <= 5 else { return finish(Self.cutOff) }
        lastTime = (info, count)
        startOver()
        nextTry = monotonicNow() + Double(startOvers)
        phase = .retrying
    }

    /// A connection is free: give it more, once any speed limit allows it.
    private func next(_ c: Connection) {
        let wait = c.throttledUntil - monotonicNow()
        // The speed limit comes first. If this one were let go now, another one would have its turn without any pause, and then it again.
        guard occupied < allowed, wait > 0.005 || !mustWait else {
            lock.withLock { map?.release(c.index) }
            return
        }
        if !mustWait, askForTail(with: c) { return }
        if wait > 0.005 {
            c.isSleeping = true
            queue.asyncAfter(deadline: .now() + wait) { [weak self, weak c] in
                guard let self, let c, self.running, c.isSleeping else { return }
                c.isSleeping = false
                if self.mustWait { self.lock.withLock { self.map?.release(c.index) } } else if !self.assign(c) { self.fill() }
            }
        } else if assign(c) {
            fill()
        }
    }

    // MARK: - How many

    private var server: Site? { Site(info?.finalURL) }

    /// It begins with one connection, and doubles their number as long as nobody is turned away. A server that only allows a few takes a whole
    /// crowd for an attack, and some shut everybody out for minutes then. One that is known to put up with many gets them at once.
    private func climb() {
        let now = monotonicNow()
        guard running, ranges == .yes, validated, cap < options.connections, now >= growAt else { return }
        if isInDoubt { return }
        // After a refusal, just one more now and then. If the server says no to that as well, it's left in peace for a good deal longer.
        if refusals > 0 {
            guard receiving >= cap else { return }
            cap += 1
            growAt = now + 2
            return fill()
        }
        if !hasClimbed {
            hasClimbed = true
            lock.withLock {
                guard map != nil else { return }
                if let file { Self.keepTogether(&map!, in: file, options) }
                map!.divide(into: options.connections, minSplit: options.minSplit)
            }
            // That it takes this one is no news, and nothing to wait for.
            if let (most, isLimit, at) = Manners.shared.known(server), isLimit || most > cap {
                (cap, hasJumped) = (max(cap, min(most, options.connections)), !isLimit)
                // It may have changed its mind since then. The next download shouldn't have to wait longer than the one that was refused.
                if isLimit { (refusals, growAt) = (1, max(now + 5, at + 10)) }
                stepAt = now
                return fill()
            }
        }
        // Everybody has been let in, or it takes the server long to think. If it didn't want them, it would have said so by now: that takes no
        // more than going there and back a few times, to dial, to agree on a key, and to ask.
        // But not everybody is that quick to say no. So with eight on their way, some of them have to be let in before there are more.
        let patience = pump.trip.map { min(1, max(0.08, $0 * 4.5 + 0.03)) } ?? 1
        // And where nobody gets anything any more, it certainly isn't time for more of them.
        if receiving >= cap { hasJumped = false } else if receiving == 0 || now - stepAt < (cap < 8 || receiving >= cap / 2 ? patience : 1) { return }
        cap = min(above(cap), options.connections)
        stepAt = now
        fill()
        dialAhead()
        lookAgain()
    }

    /// The next step. Hardly any server puts up with one, but not with four. Far away, every step takes long, so there are fewer: the first answer has
    /// taken about four times there and back.
    private func above(_ count: Int) -> Int { count == 1 ? 4 : count * (isFar ? 4 : 2) }
    private var isFar: Bool { (pump.trip ?? (answerTimes.first ?? 0) / 4) > 0.1 }

    /// Those who come with the next step dial already, and ask once it is their turn. Getting to a server takes several times as long as asking it, and
    /// nobody minds a connection for a moment over which nothing is asked.
    private func dialAhead() {
        let next = min(above(cap), options.connections) - cap
        guard next > 0, !isInDoubt, lock.withLock({ (map?.total ?? 0) - (map?.received ?? 0) }) > (isFar ? 2 : 8) << 20 else { return }
        let r = request(from: 0, to: 1)
        var chosen: [Connection] = []
        while chosen.count < next, let c = freeConnection(besides: chosen), mayUseWire(for: r, c) {
            c.dialAhead(r)
            chosen.append(c)
        }
    }

    /// For as long as it climbs. After that, or if somebody has been turned away, `tick` is often enough.
    private func lookAgain() {
        guard !isLooking, running, cap < options.connections, refusals == 0, monotonicNow() - stepAt < 1.1 else { return }
        isLooking = true
        queue.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            guard let self else { return }
            isLooking = false
            climb()
            lookAgain()
        }
    }

    // MARK: - Trouble

    /// What servers say when a link that was good before no longer is.
    private static let meansExpired = [400, 401, 403, 404, 410]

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
                if error == .http(429) { counted = counted ?? (0, 0) }
                // Asking again and again only makes it worse, and there is no hurry, because the others go on.
                growAt = now + max(c.retryAfter ?? 0, min(600, 10 * pow(2, Double(min(refusals, 7)) - 1)))
                // It has taken more than this before, but perhaps not all of a sudden.
                if hasJumped { (hasJumped, refusals, growAt) = (false, 0, now + 2); Manners.shared.forget(server) } else { Manners.shared.note(server, refusesMoreThan: proven) }
            } else if beforeAnswer, error == .http(429) || c.retryAfter != nil {
                // Fewer are at work than it has put up with, so that isn't what it minds. Whoever goes on asking there only makes everybody wait longer.
                let n = counted?.inVain ?? 0
                counted = (n + 1, now + min(30, c.retryAfter ?? 0.2 * pow(2, Double(min(n, 6)))))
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

        // There is something from the last time, so nobody has to wait for long. The server may only be starting again.
        if lock.withLock({ kept }) != nil, error.isPermanent || !Reachability.shared.isOnline || now - lastNews > 60 { return fatal(error) }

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
        // In a hotel or on a train, somebody else answers in place of every server until one has signed in there. Nobody trusts them, and nothing is said to them, but that passes.
        let isStranger = if case .insecure = error { everAnswered } else { false }
        if error.isPermanent, !isStranger {
            if case .http(let code) = error, Self.meansExpired.contains(code), lock.withLock({ (map?.received ?? 0) > 0 }) {
                return fatal(.linkExpired(code))
            }
            if error == .fileChanged { return look() }
            return fatal(error)
        }

        // Don't make someone wait minutes to learn that a server doesn't exist.
        // A server that is busy, or has been asked too often, will have time again, and has shown that it has the file.
        isBusy = if case .http(let code) = error { [429, 500, 502, 503, 504, 509].contains(code) && lock.withLock { (map?.received ?? 0) > 0 } } else { false }
        let isKnown = everAnswered || saved != nil || options.hasWorked, passes = if case .network = error { true } else { isBusy || isStranger }
        guard attempts < (isKnown ? options.maxAttempts : 4) || isKnown && passes && now - lastNews < options.patience else { return fatal(error) }
        // Come back at the level that worked, or lower if the server is turning everything away.
        cap = max(1, min(proven, options.connections))
        if case .http = error { cap = max(1, cap / 2); proven = cap }
        phase = .retrying
        // Some only forgive when nobody has asked for minutes, and every question counts.
        nextTry = now + max(c.retryAfter ?? 0, min(isBusy ? max(30, options.patience / 12) : 30, 0.5 * pow(2, Double(min(attempts, 11) - 1))))
    }

    /// A link that has expired often leads to a page where people can log in. Where that is a file as well, asking for what comes after its end gets the same answer
    /// as if ours had become shorter. But with a new link, ours goes on, and nothing of it is lost.
    private func look() {
        looks += 1
        nextTry = .infinity
        Task { [weak self, visitor, proxy = options.proxy, looks] in
            var mime: String?, code = 0
            do { mime = try await Probe.look(visitor, proxy: proxy, timeout: 10).mime } catch DownloadError.http(let status) { code = status } catch {}
            self?.queue.async { [weak self, mime, code] in
                guard let self, running, looks == self.looks, nextTry == .infinity else { return } // or something has come up meanwhile
                fatal(isPageInstead(mime) ? .linkExpired(403) : Self.meansExpired.contains(code) ? .linkExpired(code) : .fileChanged)
            }
        }
    }

    private func networkChanged(_ online: Bool) {
        guard running else { return }
        if online {
            attempts = 0
            inVainSince = nil
            nextTry = nil
            wires = (false, false, 0, 0) // what has failed lately says nothing about this network
            (cap, proven, refusals, growAt, hasClimbed, hasJumped) = (1, 0, 0, 0, false, false)
            counted = nil
            if phase == .offline { phase = .connecting }
            fill()
        }
    }

    // MARK: - Housekeeping

    private func tick() {
        guard running else { return }
        let now = monotonicNow()
        // Whoever waits for the disk isn't to blame for the silence.
        if isDiskBusy { lock.withLock { connections.forEach { $0.lastActivity = now } } }
        // The other name is only a try. Some servers never answer anybody that they don't know, and somebody is waiting.
        let anyReceiving = receiving > 0, isSecond = lock.withLock { name.changes == 1 }

        for c in connections where c.isBusy {
            let (bytes, quiet, isAlive) = lock.withLock { (c.bytes, now - c.lastActivity, c.lastActivity > wokeAt) }
            if c.answered { c.meter.sample(bytes, at: now) }
            guard !c.isSleeping else { continue }
            let patience: Double
            // Whoever hangs up on a server that can't go on in the middle loses everything. To sit out a pause costs nothing. Only after the Mac has
            // slept, there is often nobody left. Then again, the server may have been trying less and less often to get through meanwhile.
            if c.answered { patience = !canGoOn ? min(options.longestPause, isAlive ? .infinity : options.stallTimeout * 3) : anyReceiving ? options.stallTimeout : options.stallTimeout * 2 }
            else { patience = !validated ? min(options.firstAnswerTimeout, isSecond ? 15 : .infinity) : anyReceiving ? options.stallTimeout : options.stallTimeout * 1.5 }
            if quiet > patience { c.cancel(.stalled) }
        }
        recallWires()
        moveOver()
        // Nobody should have to wait for the end of the file, which is only fetched to check it. So somebody else asks again.
        if ranges == .yes, tailTries < Self.mostTailTries { for index in lock.withLock({ overdue(isTail: true) }).keys { connections.first { $0.index == index }?.cancel(.overdue) } }
        let received = lock.withLock { map?.received ?? streamed }
        if received != receivedBefore { receivedBefore = received; lastNews = now; inVainSince = nil }
        meter.sample(received, at: now)

        climb()
        if now - lastSave > 2 { save(wait: false); lookForFile() }
        if lock.withLock({ map?.isComplete ?? false }) {
            // Don't let one slow connection hold up the end just for the few bytes used for checking, or one that waits for the speed limit.
            for c in connections where c.isBusy && !c.isTail && (c.isSleeping || now - lock.withLock({ c.lastActivity }) > 1.5) { stop(c, .rangeDone) }
            finishIfSound()
        } else { checkSeams() }
        guard running else { return }
        fill()
        publish()
    }

    private var isDiskBusy: Bool { lock.withLock { file }?.isBusy == true }

    /// The server has sent all of it and hasn't said whether it could also begin in the middle, and nobody will know that in a moment. Whoever pauses it has to expect
    /// that it begins again then.
    private var isPerhapsAllOrNothing: Bool {
        guard validated, ranges == .unknown, !promisesRanges else { return false }
        let now = monotonicNow()
        return !(tailTries == 1 && connections.contains { $0.isTail && $0.isBusy && now - $0.openedAt < options.stallTimeout / 5 })
    }

    private func publish() {
        var s = JobSnapshot()
        s.phase = phase == .downloading && isDiskBusy ? .processing(lock.withLock { map?.received ?? streamed } == 0 ? "Preparing the file" : "Waiting for the disk") : phase
        s.speed = phase == .downloading ? meter.rate : 0
        s.resumable = validated || saved != nil ? (ranges == .no || isPerhapsAllOrNothing ? false : ranges == .yes || saved != nil ? true : nil) : nil
        s.connections = connections.map { $0.info }
        s.allowed = refusals > 0 && cap < options.connections ? cap : nil
        s.isBusy = isBusy && phase == .retrying
        s.note = note
        if options.isListed { s.part = partURL }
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
        guard let data = try? Data(contentsOf: stateURL), var state = try? JSONDecoder().decode(SavedState.self, from: data), state.keepOnly(whatIsIn: partURL) else { return }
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
        if wait { settleSeams() }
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
        let state = SavedState(map: current, etag: info.etag, lastModified: info.lastModified, finalURL: options.isSecret ? info.finalURL.withoutQuery : info.finalURL, isProven: ranges == .yes)
        let work = { [stateURL] in
            // The bytes must reach the disk before the note that says they did.
            guard target?.barrier() != false, let data = try? JSONEncoder().encode(state) else { return }
            try? data.write(to: stateURL, options: .atomic)
        }
        if wait { saver.sync(execute: work) } else { saver.async(execute: work) }
    }
}

// MARK: - One connection

private enum StopReason { case evicted, rangeDone, reconfigured, stalled, overdue, superseded, mismatch, wrongWay }

private final class Connection: NSObject, URLSessionDataDelegate, WireUser, @unchecked Sendable {
    let index: Int
    private weak var job: SegmentedDownload?
    private let jobQueue: DispatchQueue
    private let cookies: Cookies
    private let proxy: ProxySettings?
    private let pump: Pump

    // Guarded by the job's lock.
    var bytes: Int64 = 0
    var lastActivity = 0.0
    var seam = Data()

    // Confined to the job's queue.
    var meter = SpeedMeter()
    var from: Int64 = 0
    var isTail = false
    var answered = false
    /// What the server has said to the last request that it has given something for.
    private var head: HTTPURLResponse?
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
    private(set) var isOpen = false
    private(set) var wasOpen = false
    /// Whether it has dialled before there was anything to ask for, and whether that was so with the present request.
    private var hasDialled = false
    private(set) var cameAhead = false
    private var firstAnsweredAt = 0.0
    // Both only exist once there is something for them to do.
    private var session: URLSession?
    private var wire: Wire?
    /// The cookies of the session.
    private var jar: HTTPCookieStorage?
    /// Which of the two has the present request, or had the last one.
    private(set) var isOverWire = false
    /// A wire has failed, so it is URLSession's turn.
    var avoidsWire = false
    /// The wire got an answer that is no use, and what it was.
    var wasTurnedDown = false, no: DownloadError?
    /// It has been told to go on with a wire.
    var isMoving = false

    // Touched from both sides, so guarded by its own lock.
    private let own = NSLock()
    private var task: (any Errand)?
    private var stop: StopReason?
    private var start: Int64 = 0
    private var arrived: Int64 = 0
    private var requestEnd: Int64?
    private var collected: Data?
    private var throttle = 0.0
    /// Which version of HTTP the last answer came in, when its last byte did, and how many there were on the way, where they may have been packed.
    private var version: String?, endedAt: Date?, carried: Int64 = 0
    private let interrupt = DispatchSemaphore(value: 0)

    init(index: Int, job: SegmentedDownload, cookies: Cookies, proxy: ProxySettings?, pump: Pump) {
        self.pump = pump
        self.index = index
        self.job = job
        self.cookies = cookies
        self.proxy = proxy
        jobQueue = job.controlQueue
    }

    private func makeSession() -> URLSession {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return URLSession(configuration: .download(jar: jar, proxy: proxy, perHost: 1), delegate: self, delegateQueue: q)
    }

    /// Its URLSession still has a connection to the server, and nothing speaks against using that again.
    var keepsSession: Bool { isOpen && !isOverWire && jar === cookies.jar }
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

    /// - Parameter request: only for where it leads.
    func dialAhead(_ request: URLRequest) {
        let w = wire ?? Wire(for: self, cookies: cookies, pump: pump)
        wire = w
        hasDialled = true
        w.dialAhead(for: request)
    }

    /// - Parameter overWire: unless it turns out that a wire can't do it.
    func open(_ request: URLRequest, from: Int64, to: Int64?, isTail: Bool, overWire: Bool) {
        self.from = from
        self.isTail = isTail
        isMoving = false
        answered = false
        (wasTurnedDown, no) = (false, nil)
        failure = nil
        retryAfter = nil
        openedAt = monotonicNow()
        lastActivity = openedAt
        bytesAtOpen = bytes
        while interrupt.wait(timeout: .now()) == .success {}
        var t: (any Errand)?
        if overWire, let to, to > from {
            let w = wire ?? Wire(for: self, cookies: cookies, pump: pump)
            wire = w
            t = w.fetch(request, from..<to)
        }
        if t == nil, session == nil || jar !== cookies.jar {
            session?.finishTasksAndInvalidate()
            jar = cookies.jar
            session = makeSession()
            if !isOverWire { isOpen = false }
        }
        // What was open belongs to the other one.
        wasOpen = isOpen && isOverWire == (t != nil)
        isOverWire = t != nil
        (cameAhead, hasDialled) = (hasDialled && isOverWire, false)
        let next: any Errand
        if let t { next = t } else { next = session!.dataTask(with: request) }
        own.withLock { task = next; stop = nil; start = from; arrived = 0; requestEnd = to; collected = isTail ? Data() : nil }
        next.resume()
    }

    /// Asked for a piece, but the server is sending everything, from the beginning.
    func becameWhole() {
        from = 0
        own.withLock { start = 0; requestEnd = nil }
    }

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
        session?.invalidateAndCancel()
        session = nil // whoever still wants to ask something over it would crash
        wire?.close()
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

    func takeOutcome(_ error: Error?) -> (DownloadError?, StopReason?) {
        defer { failure = nil }
        return own.withLock { () -> (DownloadError?, StopReason?) in
            defer { task = nil; stop = nil }
            isOpen = error == nil && (task as? Wire.Fetch)?.leavesOpen != false // whoever hangs up in the middle of an answer has to dial again
            return (failure, stop)
        }
    }

    // MARK: The end of a stream

    enum End { case certain, open, unclear }
    /// Whether the last answer was whole, now that it has ended without an error.
    var end: End {
        // Since HTTP/2, an end without a word is an error.
        if own.withLock({ version })?.hasPrefix("http/1") == false { return .certain }
        // That is what macOS leaves of "chunked".
        if head?.value(forHTTPHeaderField: "Transfer-Encoding") != nil { return Self.saysGoodbye(head) ? .unclear : .open }
        // So is anything less than the length.
        return head?.value(forHTTPHeaderField: "Content-Length") != nil ? .certain : .unclear
    }

    /// Whether the server has said that it will hang up after this.
    private static func saysGoodbye(_ http: HTTPURLResponse?) -> Bool { http?.value(forHTTPHeaderField: "Connection")?.lowercased().contains("close") == true }

    /// Asks the server for next to nothing, and looks whether that goes over the connection that the last answer came over.
    /// - Parameter then: called on the job's queue. Nil if that says nothing.
    func isStillThere(_ then: @escaping (Bool?) -> Void) {
        // No server keeps a connection for ever that nobody uses, and with many of them, it is for five seconds. Over a slow line, it is done long before the last
        // megabytes have got here, and with a low speed limit, they have been waiting here as well.
        let (ended, size) = own.withLock { (endedAt, carried) }, took = monotonicNow() - firstAnsweredAt
        let isLate = took * min(1, 4e6 / Double(max(1, size))) > 3 || ended.map { Date().timeIntervalSince($0) > 3 } ?? true
        askForNothing { [self] isThere, answer in
            guard isThere == false, !isLate, Reachability.shared.isOnline else { return then(isThere == true ? true : nil) }
            guard let answer, !Self.saysGoodbye(answer) else { return then(false) }
            // Some servers hang up after everything, without a word. Then it says nothing either. That takes a moment to arrive.
            jobQueue.asyncAfter(deadline: .now() + 0.3) { [self] in askForNothing { isThere, _ in then(isThere == false ? nil : false) } }
        }
    }

    private func askForNothing(_ then: @escaping (_ isSameWay: Bool?, _ answer: HTTPURLResponse?) -> Void) {
        guard let session, let url = head?.url, let target = URL(string: "/robots.txt", relativeTo: url)?.absoluteURL else { return then(nil, nil) }
        var r = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5)
        r.httpMethod = "HEAD"
        r.httpShouldHandleCookies = false
        r.setValue(job?.visitor.userAgent ?? RequestSpec.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        let scout = Scout(), question = session.dataTask(with: r) { [jobQueue] _, answer, _ in jobQueue.async { then(scout.isSameWay, answer as? HTTPURLResponse) } }
        question.delegate = scout
        question.resume()
    }

    // MARK: Whatever it comes from

    private func heard(_ http: HTTPURLResponse?, goOn: @escaping (Bool) -> Void) {
        jobQueue.async { [self] in
            guard let job, let http else { return goOn(false) }
            job.touch(self)
            let accepted = job.answered(http, on: self)
            if accepted { answered = true; head = http }
            goOn(accepted)
        }
    }

    private func take(_ data: Data, of errand: any Errand) {
        let position: Int64? = own.withLock {
            // Anything that belongs to an earlier request is no longer wanted.
            guard errand === task else { return nil }
            if collected != nil { collected!.append(data); return nil }
            defer { arrived += Int64(data.count) }
            return start + arrived
        }
        if let position { job?.received(data, at: position, on: self) }
    }

    // MARK: Wire

    func fetch(_ f: Wire.Fetch, answered http: HTTPURLResponse, goOn: @escaping (Bool) -> Void) { heard(http, goOn: goOn) }

    func fetch(_ f: Wire.Fetch, received data: Data) { take(data, of: f) }

    func fetch(_ f: Wire.Fetch, ended error: Error?) { jobQueue.async { [self] in job?.ended(self, error: error) } }

    // MARK: URLSession

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        Wire.Habits.current.learn(from: dataTask.currentRequest, of: dataTask.originalRequest)
        if let http = response as? HTTPURLResponse { cookies.keep(from: http, by: session) }
        heard(response as? HTTPURLResponse) { completionHandler($0 ? .allow : .cancel) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { take(data, of: dataTask) }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let last = metrics.transactionMetrics.last
        Wire.Habits.current.learn(from: last?.request, of: task.originalRequest)
        own.withLock { (version, endedAt, carried) = (last?.networkProtocolName, last?.responseEndDate, last?.countOfResponseBodyBytesReceived ?? 0) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        jobQueue.async { [self] in job?.ended(self, error: error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        cookies.keep(from: response, by: session)
        completionHandler(job?.visitor.redirected(request, of: task.originalRequest))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        #if DEBUG
        // Lets the tests use a local https server with a home-made certificate.
        if let trust = challenge.protectionSpace.serverTrust, challenge.protectionSpace.host == "localhost",
           ProcessInfo.processInfo.environment["DOWNPOUR_TRUST_LOCALHOST"] != nil { return completionHandler(.useCredential, URLCredential(trust: trust)) }
        #endif
        let (what, login) = job?.visitor.reply(to: challenge) ?? (.performDefaultHandling, nil)
        completionHandler(what, login)
    }
}

/// Looks which way a request has gone.
private final class Scout: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// Whether it was the same as that of the one before. Nil if the two can't be compared.
    private(set) var isSameWay: Bool?
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let first = metrics.transactionMetrics.first, first.networkProtocolName?.hasPrefix("http/1") != false else { return }
        isSameWay = first.isReusedConnection
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

extension SegmentedDownload {
    fileprivate var controlQueue: DispatchQueue { queue }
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

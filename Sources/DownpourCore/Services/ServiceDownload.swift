import Foundation

/// Downloads what a link service gets for the user: what is behind a link to a file host, or the files of a torrent. The
/// service may need some time first. Until then, Downpour says what it is doing.
final class ServiceDownload: DownloadJob, @unchecked Sendable {
    var onEvent: ((JobEvent) -> Void)?

    private let spec: RequestSpec
    private let order: ServiceOrder
    private let work: URL
    private let desk: ServiceDesk
    private let limiters: [RateLimiter]

    /// What has to be known after the app has been closed: who is at it, and what it is called there.
    private struct Note: Codable {
        var service: ServiceID?
        var ticket: String?
        var name: String?
        var size: Int64?
        var files: [RemoteFile] = []
        /// What there should be, if the service hasn't got all of it.
        var all: [RemoteFile]?
        /// The service knows which files the user wants. Whatever it has ready then is what they have asked for, even if it has
        /// packed several into one.
        var isTold: Bool?
    }

    private let lock = NSLock()
    // Guarded by `lock`.
    private var options: EngineOptions
    private var task: Task<Void, Never>?
    private var phase = JobPhase.idle
    private var stopping: [() -> Void] = []
    /// While the service is busy: how much of it is done.
    private var share: Double?, pace: Double?
    private var isWaiting = false, isAsking = false
    /// How often in a row it hasn't worked for a reason that passes by itself, and since when.
    private var setbacks = (count: 0, since: 0.0)
    /// When something last went on, and how much had arrived by then.
    private var news = (at: monotonicNow(), received: Int64(0))
    private var contents: [RemoteFile] = [], size: Int64?
    /// What there is to fetch, and which of it is being fetched now.
    private var parts: [JobSnapshot] = [], active: [Int: SegmentedDownload] = [:]
    /// How many connections the service allows for each of those.
    private var most: [Int: Int] = [:]
    /// The last address was of no use, or there was none.
    private var isInVain = false
    /// Files that it hasn't worked with yet, although that may still change. The others don't wait for them.
    private var stubborn = Set<URL>()
    /// The service has given out all but a few files. For those, others are only asked whether they have them ready.
    private var isMostlyHere = false
    private var isAnnounced = false, remark: String?
    /// What the file is called at the host, if it comes from there.
    private var given: String?
    /// Which files the user wants, by their paths, once they have said so. Nil for all.
    private var wanted: [String]?, isDecided: Bool

    /// - Parameter work: a folder for what arrives. It is kept when stopping, so the download can resume.
    init(spec: RequestSpec, order: ServiceOrder, work: URL, desk: ServiceDesk, options: EngineOptions, limiters: [RateLimiter]) {
        self.spec = spec; self.order = order; self.work = work; self.desk = desk; self.options = options; self.limiters = limiters
        wanted = order.files
        isDecided = !order.asksForFiles
    }

    // MARK: - Control

    func start() {
        lock.withLock {
            guard task == nil else { return }
            phase = .connecting
            task = Task(priority: .userInitiated) { [self] in
                do {
                    let result = try await run()
                    end(.finished)
                    onEvent?(.finished(result))
                } catch {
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
            isWaiting = false
            defer { stopping = [] }
            return stopping
        }
        waiting.forEach { $0() }
    }

    func stop(completion: (() -> Void)?) {
        let running: Task<Void, Never>? = lock.withLock {
            guard let task else { return nil }
            if let completion { stopping.append(completion) }
            return task
        }
        if let running { running.cancel() } else { completion?() }
    }

    func setConnections(_ count: Int) { lock.withLock { options.connections = max(1, count); return active.map { ($1, min(max(1, count), most[$0] ?? .max)) } }.forEach { $0.setConnections($1) } }
    func limitChanged() { lock.withLock { Array(active.values) }.forEach { $0.limitChanged() } }
    func reconnect() { lock.withLock { Array(active.values) }.forEach { $0.reconnect() } }

    /// The user doesn't want it after all. What was added for the sake of asking doesn't stay in their list at the service.
    /// - Parameter done: called when the service knows, or after a few seconds. An app that is about to quit can't wait for long.
    func takeBack(_ done: @escaping @Sendable () -> Void = {}) {
        guard order.isTorrent, let note = (try? Data(contentsOf: noteFile)).flatMap({ try? JSONDecoder().decode(Note.self, from: $0) }), let id = note.service, let ticket = note.ticket, let client = desk.client(id) else { return done() }
        Task {
            let told = Task { try? await client.remove(ticket) }, limit = Task { try await Task.sleep(for: .seconds(4)); told.cancel() }
            await told.value
            limit.cancel()
            done()
        }
    }

    /// The user has said which files they want. Nil for all of them.
    func decide(_ files: [String]?) { lock.withLock { wanted = files; isDecided = true } }

    // MARK: - Work

    private var link: URL? { if case .link(let url) = order.what { url } else { nil } }
    /// Reasons that pass by themselves. The service still has what it was busy with, so nobody has to begin again.
    private static let passing: Set<ServiceProblem.Kind> = [.network, .later, .tooFast, .tooMany]
    private var noteFile: URL { work.appendingPathComponent("service.json") }
    /// In a queue, the others have to wait for this one, and it gets another turn anyway. So it has less patience there.
    private var isQueued: Bool { lock.withLock { options.patience < 600 } }
    /// How many seconds are left in which something has to go on.
    private var timeLeft: Double {
        lock.withLock {
            let now = parts.indices.reduce(Int64(0)) { $0.plus(active[$1]?.snapshot().received ?? parts[$1].received) }
            if now - news.received > 1 << 20 { news = (monotonicNow(), now) } else { news.received = min(news.received, now) }
            return options.patience < 600 ? options.patience - (monotonicNow() - news.at) / desk.tempo : .infinity
        }
    }
    /// Where complete files are put together.
    private var folder: URL { work.appendingPathComponent("files", isDirectory: true) }
    static func torrentFile(in work: URL) -> URL { work.appendingPathComponent("source.torrent") }

    private func save(_ note: Note) {
        // After a restart, the one that has given out most of it goes on.
        if lock.withLock({ isMostlyHere }) { return }
        var note = note
        // Addresses don't last, and are nobody else's business.
        for i in note.files.indices { note.files[i].address = nil }
        for i in (note.all ?? []).indices { note.all![i].address = nil }
        try? JSONEncoder().encode(note).write(to: noteFile, options: .atomic)
        // The password of a link can be in there.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: noteFile.path)
    }

    private func run() async throws -> URL {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var note = (try? Data(contentsOf: noteFile)).flatMap { try? JSONDecoder().decode(Note.self, from: $0) } ?? Note()
        var refused: [ServiceID: ServiceProblem] = [:], arrived: Int64 = 0
        // What to do with what there is, if nobody has the rest. And who has been asked once more whether they still have it.
        var makeDo: (() -> URL)?, asked = Set<ServiceID>()
        while true {
            if let id = try await obtain(&note, &refused), let client = desk.client(id) {
                var some: (() -> URL)?
                do { return try await fetch(note, from: client, &some) } catch let p as ServiceProblem {
                    // For a file in a folder, it only says so now.
                    if p.kind == .password { throw DownloadError.passwordRequired }
                    lock.withLock {
                        let now = parts.reduce(Int64(0)) { $0.plus($1.received) }
                        if now - arrived > 1 << 20 { setbacks.count = 0 }
                        arrived = now
                    }
                    // Perhaps somebody has cleared the list there. Then the service gets it anew.
                    if p.kind == .gone, note.files.count > 1, asked.insert(id).inserted { continue }
                    // It had the file, but doesn't give it out. Perhaps the next one does.
                    desk.note(p, from: id, about: link)
                    refused[id] = p
                    if !Self.passing.contains(p.kind) { note = Note() }
                    if let some { makeDo = some; lock.withLock { isMostlyHere = true } }
                    continue
                }
            }
            if let makeDo { return makeDo() }
            if desk.inUse.isEmpty { throw DownloadError.service(order.isTorrent ? "Torrents need a link service, such as Real-Debrid or TorBox. You can add yours in the settings." : "No link service is set up any more.") }
            // Some of the reasons pass by themselves.
            let passing = refused.filter { Self.passing.contains($0.value.kind) }
            // Eight rounds take half an hour. What has begun to arrive gets an hour, like any other download.
            let rounds = lock.withLock { setbacks = (setbacks.count + 1, setbacks.count == 0 ? monotonicNow() : setbacks.since); return setbacks.count }
            let wish = passing.values.compactMap(\.pause).min() ?? 0, timeLeft = timeLeft
            guard !passing.isEmpty, rounds <= (arrived > 0 ? 12 : 8), wish < timeLeft else { return try await fetchOrdinarily(refused) }
            let pause = min(timeLeft, max(wish, min(600, 8 * pow(2, Double(rounds - 1)))))
            lock.withLock { isWaiting = true; share = nil; phase = Reachability.shared.isOnline ? .processing(ServiceRefusal(passing.first!.key, passing.first!.value).message + " Trying again soon.") : .offline }
            try await rest(pause)
            passing.keys.forEach { refused[$0] = nil }
        }
    }

    /// Sleeps, but no longer than it takes until the network is back. While the Mac is asleep, the time goes by as well.
    private func rest(_ seconds: Double) async throws {
        let wasOnline = Reachability.shared.isOnline, end = ContinuousClock.now + .seconds(max(1, seconds) * desk.tempo)
        // Whatever goes wrong without a network, no service is to blame for it.
        func isBack() { lock.withLock { setbacks.count = 0; news.at = monotonicNow() } }
        while ContinuousClock.now < end {
            try await Task.sleep(until: min(end, .now + .seconds(1)), clock: .continuous)
            if !wasOnline, Reachability.shared.isOnline { return isBack() }
        }
        guard !Reachability.shared.isOnline else { return }
        // Nobody knows now how far the service is.
        let before = lock.withLock { defer { phase = .offline }; return phase }
        defer { lock.withLock { if phase == .offline { phase = before } } }
        while !Reachability.shared.isOnline { try await Task.sleep(for: .seconds(1)) }
        isBack()
    }

    /// Whether to wait for the service that has begun with it, because whoever takes over begins from nothing. It may only have a bad moment. After a few minutes
    /// it is more than that, and the next one is asked as well.
    private func isWorthWaiting(_ why: ServiceProblem) -> Bool {
        let most = 240.0
        return Self.passing.contains(why.kind) && why.pause ?? 0 < min(most, timeLeft) && lock.withLock { setbacks.count == 0 || monotonicNow() - setbacks.since < most * desk.tempo }
    }

    /// Has the services try, one after the other. Returns the one that has it, with its files in the note.
    private func obtain(_ note: inout Note, _ refused: inout [ServiceID: ServiceProblem]) async throws -> ServiceID? {
        // Those who have just said that it's no use aren't bothered again.
        for (id, why) in desk.resting(for: link) where refused[id] == nil && id != note.service { refused[id] = why }
        var list = link.map(desk.services(for:)) ?? desk.inUse
        // The one that has begun with it goes on.
        if let mine = note.service, desk.inUse.contains(mine) { list = [mine] + list.filter { $0 != mine } }
        for id in list where refused[id] == nil {
            if let mine = note.service, mine != id, note.ticket != nil, let why = refused[mine], isWorthWaiting(why) { return nil }
            let client: any LinkService
            // The next download asks for the key again.
            do { client = try desk.client(for: id) } catch let p as ServiceProblem { refused[id] = p; continue }
            // Until this one has really taken it, it stays with the one that has begun.
            var own = note.service == id ? note : Note(service: id)
            let isKnown = own.ticket != nil
            desk.refresh([id])
            do {
                say("Asking \(id.name)")
                do { own.files = try await files(from: client, &own) } catch let p as ServiceProblem where p.kind == .gone && isKnown {
                    // Not known there any more? Then it is worth asking anew once. Not if it has just been added, and nobody has it.
                    own = Note(service: id)
                    own.files = try await files(from: client, &own)
                }
                save(own)
                note = own
                return id
            } catch let p as ServiceProblem {
                if p.kind == .password { throw DownloadError.passwordRequired }
                desk.note(p, from: id, about: link)
                refused[id] = p
                if Self.passing.contains(p.kind) { if own.ticket != nil { note = own } } else if note.service == id { note = Note() } else if note.ticket != nil { save(note) }
            }
        }
        return nil
    }

    private func files(from client: any LinkService, _ note: inout Note) async throws -> [RemoteFile] {
        var answer: ServiceAnswer
        if let link {
            // What the service was still busy with when the app was closed may be ready by now. What was ready then has new
            // addresses, and for those it has to be opened again. Unless the service has the file itself.
            var old: ServiceAnswer?
            if let ticket = note.ticket, !ticket.isEmpty, note.files.isEmpty || client.keeps(ticket) {
                do { old = try await client.look(atLink: ticket) } catch let p as ServiceProblem where !Self.passing.contains(p.kind) {}
            }
            if let old { answer = old } else { answer = try await client.open(link, password: order.password) }
        } else {
            if note.ticket == nil {
                note.ticket = try await client.add(source())
                save(note)
            }
            answer = try await client.look(atTorrent: note.ticket!)
        }
        var misses = 0
        let began = monotonicNow()
        while true {
            try Task.checkCancellation()
            var ticket = "", pause = 0.0
            switch answer {
            case .ready(let t, let files, let all):
                guard !files.isEmpty else { throw ServiceProblem(.gone) }
                (note.ticket, note.all) = (t, all)
                learn(files, called: note.name)
                return files
            case .choice(let t, let files):
                (ticket, note.ticket) = (t, t)
                learn(files, called: note.name)
                save(note)
                let chosen = try await choice(of: files, at: client.id)
                say("\(client.id.name) is getting ready")
                try await client.choose(chosen.map(\.id), of: t)
                note.isTold = true
                save(note)
            case .working(let t, let w):
                if lock.withLock({ isMostlyHere }), monotonicNow() - began > 60 * desk.tempo {
                    if order.isTorrent { try? await client.remove(t) }
                    throw ServiceProblem(.gone)
                }
                (ticket, note.ticket, pause) = (t, t, w.pause)
                lock.withLock { setbacks.count = 0; news.at = monotonicNow() }
                if let name = w.name, !name.isEmpty { note.name = name }
                if let size = w.size, size > 0 { note.size = size; lock.withLock { self.size = size } }
                save(note)
                say(Self.words(w, client.id.name), w.share, w.stage == .fetching ? w.bytesPerSecond : nil)
                announce(note.name)
            }
            try await rest(max(2, pause))
            do {
                answer = try await link == nil ? client.look(atTorrent: ticket) : client.look(atLink: ticket)
                misses = 0
            } catch let p as ServiceProblem where [.network, .later, .tooFast].contains(p.kind) && misses < 20 && p.pause ?? 0 < timeLeft {
                // It is still at it, even if it doesn't say so right now.
                misses += 1
                try await rest(max(p.pause ?? 0, min(60, 3 * Double(misses))))
                answer = .working(ticket: ticket, .init(stage: .fetching, share: lock.withLock { share }, pause: 2))
            }
        }
    }

    private func source() throws -> TorrentSource {
        if case .magnet(let url) = order.what { return .magnet(url) }
        guard let data = try? Data(contentsOf: Self.torrentFile(in: work)) else { throw DownloadError.unsupported("The .torrent file is missing.") }
        return .file(data, name: "download.torrent")
    }

    /// Which files the service is to fetch. As long as the user is being asked, this waits for them.
    private func choice(of files: [RemoteFile], at id: ServiceID) async throws -> [RemoteFile] {
        try await untilDecided()
        return try chosen(from: files, isTold: false, at: id)
    }
    private func untilDecided() async throws {
        guard !lock.withLock({ isDecided }) else { return }
        say("Waiting for your choice")
        lock.withLock { isAsking = true }
        defer { lock.withLock { isAsking = false } }
        while !lock.withLock({ isDecided }) { try await Task.sleep(for: .milliseconds(200)) }
    }

    private func chosen(from files: [RemoteFile], isTold: Bool, at id: ServiceID) throws -> [RemoteFile] {
        guard let wanted = lock.withLock({ wanted }) else { return files }
        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        let paths = Set(wanted), some = files.filter { paths.contains($0.path) }
        // Another service can have other names for the folders.
        let names = Set(wanted.map(name)), known = some.isEmpty ? files.filter { names.contains(name($0.path)) } : some
        // Whoever was told has nothing else. What isn't recognised then is called differently there, or has no name yet.
        if isTold, known.count < wanted.count { return files }
        // The next one may have them.
        guard !known.isEmpty else { throw ServiceProblem(.unsupported, "\(id.name) doesn’t have the files that you’ve chosen.") }
        return known
    }

    private func say(_ text: String, _ share: Double? = nil, _ pace: Double? = nil) { lock.withLock { phase = .processing(text); isWaiting = true; self.share = isMostlyHere ? nil : share; self.pace = pace } }

    private static func words(_ w: ServiceAnswer.Work, _ name: String) -> String {
        switch w.stage {
        case .looking: return "\(name) is looking for it"
        case .queued: return "Waiting for its turn at \(name)"
        case .stalled: return "\(name) is looking for someone who has it"
        case .finishing: return "\(name) is almost done"
        case .fetching: return "\(name) is fetching it"
        }
    }

    // MARK: - What there is

    private func learn(_ files: [RemoteFile], called name: String?) {
        lock.withLock { contents = files.map { RemoteFile(id: $0.id, path: $0.path, size: $0.size) } }
        announce(files.count == 1 ? (files[0].path as NSString).lastPathComponent : name ?? Self.title(of: files), files)
    }

    /// The folder that all of them are in, or the name of the only one.
    private static func title(of files: [RemoteFile]) -> String? {
        guard let first = files.first else { return nil }
        if files.count == 1 { return (first.path as NSString).lastPathComponent }
        return commonFolder(files.map(\.path)).map { $0 } ?? (first.path as NSString).deletingPathExtension
    }
    private static func commonFolder(_ paths: [String]) -> String? {
        let tops = Set(paths.map { $0.split(separator: "/").count > 1 ? String($0.split(separator: "/")[0]) : "" })
        return tops.count == 1 && tops.first != "" ? tops.first : nil
    }

    /// It is under way, and has a name.
    private func announce(_ name: String?, _ files: [RemoteFile] = []) {
        guard let name, !name.isEmpty, lock.withLock({ defer { isAnnounced = true }; return !isAnnounced }) else { return }
        let sizes = files.map(\.size), total = sizes.isEmpty || sizes.contains(nil) ? nil : sizes.reduce(Int64(0)) { $0.plus($1!) }
        onEvent?(.ready(ResourceInfo(finalURL: spec.url, total: total, mime: nil, dispositionName: name, etag: nil, lastModified: nil)))
    }

    // MARK: - Fetching

    /// - Parameter some: what to do with what there is, if that isn't all, and nobody else has the others.
    /// - Returns: the file, or a folder if there are several.
    private func fetch(_ note: Note, from client: any LinkService, _ some: inout (() -> URL)?) async throws -> URL {
        // A service that never asks which files are wanted has all of them.
        if note.files.count > 1 { try await untilDecided() }
        let files = try chosen(from: note.files, isTold: note.isTold == true, at: client.id), top = files.count > 1 ? Self.commonFolder(files.map(\.path)) : nil
        let all = note.all ?? [], due = (try? chosen(from: all, isTold: note.isTold == true, at: client.id).count) ?? 0
        // Whoever was told packs them as it likes. Anybody else has all that it lists.
        let missing = max(due, note.isTold == true ? 0 : lock.withLock { wanted?.count ?? 0 }) - files.count
        var taken = Set<String>()
        var targets = files.map { f -> URL in
            // The path is from outside, so each part of it is made safe.
            var steps = f.path.split(separator: "/").map { FileNaming.sanitize(String($0)) }
            if top != nil, steps.count > 1 { steps.removeFirst() }
            if files.count == 1 { steps = [steps.last ?? "download"] }
            var target = steps.reduce(folder) { $0.appendingPathComponent($1) }, n = 1
            // Mac disks don't tell "A" from "a".
            while !taken.insert(target.path.lowercased()).inserted { n += 1; target = target.deletingLastPathComponent().appendingPathComponent(FileNaming.numbered(steps.last ?? "download", n)) }
            return target
        }
        func isThere(_ n: Int) -> Bool { FileManager.default.fileExists(atPath: targets[n].path) }
        lock.withLock {
            phase = .downloading
            isWaiting = false
            share = nil
            parts = files.indices.map { n in Self.expected(files[n], isThere(n) ? targets[n] : nil, received: SegmentedDownload.received(state(targets[n]))) }
        }
        let places = targets, needed = files.indices.filter { !isThere($0) }.reduce(Int64(0)) { $0.plus(files[$1].size ?? 0) }
        if needed > 0 { try PartFile.makeSure(of: needed - lock.withLock { parts.reduce(0) { $0.plus($1.received) } }, in: work) }

        let late = lock.withLock { stubborn }
        var left = (files.indices.filter { !isThere($0) && !late.contains(targets[$0]) } + files.indices.filter { !isThere($0) && late.contains(targets[$0]) })[...]
        var refusals: [ServiceProblem] = []
        if let first = left.popFirst() {
            // Where a service allows only a few connections for a file, several files are fetched side by side.
            let allowed = Answer<Int>(), isOne = files.count == 1
            try await withThrowingTaskGroup(of: ServiceProblem?.self) { group in
                group.addTask { [self] in try await get(files[first], to: places[first], first, isOne: isOne, from: client) { allowed.give(.success($0 ?? .max)) } }
                var lanes = 1, since = monotonicNow()
                if !left.isEmpty, let each = try? await withCheckedThrowingContinuation({ allowed.wait($0) }) {
                    lanes = min(3, max(1, lock.withLock { options.connections } / max(1, each)))
                }
                while lanes > 1, let next = left.popFirst() { lanes -= 1; group.addTask { [self] in try await get(files[next], to: places[next], next, isOne: isOne, from: client) } }
                while let refusal = try await group.next() {
                    if let refusal { refusals.append(refusal) } else { since = monotonicNow() }
                    // When there has been nothing but refusals for a minute, it isn't about single files.
                    if refusals.isEmpty || monotonicNow() - since < 60, let next = left.popFirst() { group.addTask { [self] in try await get(files[next], to: places[next], next, isOne: isOne, from: client) } }
                }
            }
        }
        let end = { [self] () -> URL in
            let lost = files.indices.filter { !isThere($0) }.count
            // Now that nothing more will come, each gets the name that it has brought.
            for n in files.indices where files[n].isNamed == false {
                guard let own = try? String(contentsOf: name(targets[n]), encoding: .utf8) else { continue }
                let place = FileNaming.unique(own, in: targets[n].deletingLastPathComponent())
                if (try? FileManager.default.moveItem(at: targets[n], to: place)) != nil { targets[n] = place }
            }
            // If the service has packed some of it, nobody can tell from the number.
            let isPacked = targets.contains { RealDebrid.isArchive(RemoteFile(id: "", path: $0.lastPathComponent, size: nil), of: all) }, count = lost + (isPacked ? 0 : max(0, missing))
            if count > 0 {
                let why = count == lost && refusals.allSatisfy { $0.kind == .blocked } ? "isn’t allowed to fetch" : "didn’t have"
                lock.withLock { remark = (count == 1 ? "One file is missing. \(client.id.name) \(why) it." : "\(count) files are missing. \(client.id.name) \(why) them.") }
            }
            return files.count == 1 ? targets[0] : folder
        }
        guard let why = refusals.first(where: { $0.kind == .gone }) ?? refusals.first else { return end() }
        if left.isEmpty, files.indices.contains(where: isThere) { some = end }
        throw why
    }

    /// - Returns: why the service doesn't give out this one. If there are others, those may be another matter.
    private func get(_ f: RemoteFile, to target: URL, _ n: Int, isOne: Bool, from client: any LinkService, onAddress: (Int?) -> Void = { _ in }) async throws -> ServiceProblem? {
        do { try await fetch(f, to: target, n, from: client, onAddress: onAddress) } catch let p as ServiceProblem where !isOne {
            if [.gone, .blocked, .unsupported].contains(p.kind) { return p }
            lock.withLock { _ = stubborn.insert(target) }
            throw p
        }
        return nil
    }

    private func part(_ target: URL) -> URL { work.appendingPathComponent("part-\(mark(target)).part") }
    private func state(_ target: URL) -> URL { work.appendingPathComponent("part-\(mark(target)).state") }
    private func name(_ target: URL) -> URL { work.appendingPathComponent("part-\(mark(target)).name") }
    /// The same file can have another number with another service, but its place stays. Its name isn't enough: several can have the same.
    private func mark(_ target: URL) -> String { String(target.path.dropFirst(folder.path.count).utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }, radix: 36) }

    private func fetch(_ f: RemoteFile, to target: URL, _ n: Int, from client: any LinkService, onAddress: (Int?) -> Void = { _ in }) async throws {
        var fruitless = 0, isFirst = true, early: DirectAddress?, asked = Date()
        defer { if isFirst { onAddress(nil) } }
        while true {
            let address: DirectAddress
            do { if let known = early ?? (isFirst ? f.address : nil) { address = known } else { address = try await client.address(of: f); asked = Date() } } catch let p as ServiceProblem where [.network, .later, .tooFast].contains(p.kind) && fruitless < 6 && p.pause ?? 0 < timeLeft {
                fruitless += 1
                lock.withLock { isInVain = true }
                try await rest(max(p.pause ?? 0, 5 * Double(fruitless)))
                continue
            }
            if isFirst { onAddress(address.connections); isFirst = false }
            early = nil
            if f.isNamed == false, let own = address.name { try? Data(FileNaming.sanitize(own).utf8).write(to: name(target)) }
            // Nothing that the browser said to the file host is meant for this server. And if it says no, the service has another address, so nobody asks
            // there again under another name.
            let request = RequestSpec(url: address.url, userAgent: RequestSpec.defaultUserAgent)
            SegmentedDownload.edit(state(target)) { saved in
                if saved.finalURL.host != address.url.host { saved.etag = nil; saved.lastModified = nil }
                saved.finalURL = address.isSecret == true ? address.url.withoutQuery : address.url
            }
            var o = lock.withLock { options }
            o.isSecret = address.isSecret == true
            // Whoever says how many may come at once has parts for them.
            o.knowsRanges = (address.connections ?? 1) > 1
            o.connections = min(o.connections, max(1, address.connections ?? .max))
            o.ignoresDates = true
            // The service has other servers. So rather than wait for one for an hour, it is asked for another address.
            o.patience = 180
            // In a queue, there is only time for a few of them.
            if isQueued { (o.patience, o.maxAttempts) = (45, 4) }
            let job = SegmentedDownload(spec: request, part: part(target), state: state(target), options: o, limiters: limiters), before = SegmentedDownload.received(state(target))
            lock.withLock { active[n] = job; most[n] = max(1, address.connections ?? .max); isInVain = false }
            defer { lock.withLock { if let s = active.removeValue(forKey: n)?.snapshot() { parts[n].received = s.received } } }
            do {
                let file = try await job.run { [self] info in
                    // An explanation for people, in place of the file.
                    if info.mime?.lowercased().contains("html") == true, !f.path.lowercased().hasSuffix("html"), !f.path.lowercased().hasSuffix("htm") { throw DownloadError.http(403) }
                    lock.withLock { parts[n].total = info.total ?? parts[n].total }
                }
                // The address can be there before the file is. Then nothing comes.
                let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64, due = address.size ?? f.size ?? 0
                if due > 0, size == 0 { throw DownloadError.http(503) }
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: file, to: target)
                lock.withLock {
                    parts[n] = Self.expected(f, target, received: 0)
                    // The server may not have said whether that is all. Often the service has.
                    if size != due, let doubt = job.snapshot().note { remark = parts.count == 1 ? doubt : "“\(target.lastPathComponent)”: \(doubt)" }
                }
                return
            } catch let e as DownloadError {
                let got = job.snapshot().received
                lock.withLock { parts[n].received = got; isInVain = true }
                switch e {
                // To TorBox, an address that has expired is a bad request, and so is one that is so new that its servers haven't heard of it. They have in a second.
                case .http(400) where address.isSecret == true && Date().timeIntervalSince(asked) < 60, .linkExpired(400) where address.isSecret == true && Date().timeIntervalSince(asked) < 60: early = address
                // Each of them has its own way to say that an address is too old. For TorBox, it is 400. And somebody who doesn't answer isn't the only one they have.
                case .http, .linkExpired, .authRequired, .cannotResume, .insecure, .network, .sizeMismatch: break
                case .fileChanged where got < 1 << 20:
                    for u in [part(target), state(target)] { try? FileManager.default.removeItem(at: u) }
                default: throw e
                }
                // Addresses expire. Asking again gives a new one, and what has arrived is still good.
                fruitless = got - before > 1 << 20 ? 0 : fruitless + 1
                guard fruitless < 4 else { throw Self.problem(e) }
                // Nobody knows where the next address would have led.
                guard timeLeft > 0 else { throw ServiceProblem(.network) }
                try await rest(Double(fruitless) * 2)
            }
        }
    }

    /// What it means for a service if none of its addresses leads to the file.
    static func problem(_ e: DownloadError) -> ServiceProblem {
        if case .network = e { return ServiceProblem(.network) }
        return ServiceProblem(e.isPermanent ? .gone : .later)
    }

    /// No service can do it. Some hosts let everybody have the file, if perhaps slowly.
    private func fetchOrdinarily(_ refused: [ServiceID: ServiceProblem]) async throws -> URL {
        // What the user can do something about comes first.
        let reasons = desk.inUse.compactMap { id in refused[id].map { ServiceRefusal(id, $0) } }, reason = reasons.first(where: \.isAboutAccount) ?? reasons.first
        // What passes by itself is worth another turn.
        let isLater = isQueued && refused.values.contains { Self.passing.contains($0.kind) }
        let failure = reason.map { isLater ? DownloadError.network($0.message) : .service($0.message) } ?? .unsupported("None of your link services can fetch this.")
        guard let link else { throw failure }
        let f = RemoteFile(id: "", path: FileNaming.name(disposition: nil, url: link, mime: nil), size: nil), target = folder.appendingPathComponent(FileNaming.sanitize(f.path))
        lock.withLock { phase = .connecting; isWaiting = false; parts = [Self.expected(f, nil, received: 0)] }
        // What a service has begun can go on here, but its server must not hear what the browser has said to the file host.
        SegmentedDownload.edit(state(target)) { $0.finalURL = link; $0.etag = nil; $0.lastModified = nil }
        let job = SegmentedDownload(spec: spec, part: part(target), state: state(target), options: lock.withLock { options }, limiters: limiters)
        lock.withLock { active = [0: job]; most = [:] }
        defer { lock.withLock { active = [:] } }
        do {
            let file = try await job.run { [self] info in
                if info.mime?.lowercased().contains("html") == true { throw failure }
                lock.withLock { phase = .downloading; remark = reason.map { $0.message + " It was downloaded the ordinary way." }; given = info.suggestedName }
                announce(info.suggestedName)
            }
            if let doubt = job.snapshot().note { lock.withLock { remark = (remark.map { $0 + " " } ?? "") + doubt } }
            // The host says more than the link about what it is.
            let place = lock.withLock { given }.map { folder.appendingPathComponent(FileNaming.sanitize($0)) } ?? target
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: place)
            try FileManager.default.moveItem(at: file, to: place)
            return place
        } catch is DownloadError { throw failure }
    }

    // MARK: - Progress

    private static func expected(_ f: RemoteFile, _ file: URL?, received: Int64) -> JobSnapshot {
        var s = JobSnapshot()
        if let file {
            s.received = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? f.size ?? 0
            s.total = s.received
            s.spans = [Stretch(start: 0, filled: 1, end: 1, active: false)]
        } else { s.total = f.size; s.received = received }
        s.resumable = true
        return s
    }

    func snapshot() -> JobSnapshot {
        lock.withLock {
            var all = parts
            for (n, job) in active where all.indices.contains(n) {
                let expected = all[n].total
                all[n] = job.snapshot()
                if all[n].total == nil { all[n].total = expected; all[n].totalIsExact = false }
            }
            var s = JobSnapshot.together(all)
            s.phase = phase
            s.contents = contents
            s.isAsking = isAsking
            s.note = remark
            s.resumable = true
            // While the service has a bad moment, what has arrived here is still here.
            guard isWaiting, share != nil || s.received == 0 else {
                if phase != .downloading { s.speed = 0; s.connections = [] }
                // As long as nothing flows, what the one connection is doing is what the whole is doing.
                if phase == .downloading, s.speed == 0, let one = active.values.first.map({ $0.snapshot().phase }), active.count == 1, [.retrying, .offline].contains(one) { s.phase = one }
                if phase == .downloading, active.isEmpty, isInVain { s.phase = .retrying }
                return s
            }
            s.isElsewhere = true
            s.speedElsewhere = pace.flatMap { $0 >= 1000 ? $0.within(0...1e12) : nil }
            s.fraction = share
            s.received = 0
            s.total = size ?? s.total
            s.totalIsExact = false
            s.speed = 0
            s.connections = []
            s.spans = [Stretch(start: 0, filled: share ?? 0, end: 1, active: false)]
            return s
        }
    }
}

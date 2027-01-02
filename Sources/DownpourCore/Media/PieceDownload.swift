import CryptoKit
import Foundation

/// Fetches what is served as many small pieces: HLS and DASH video, and stretches of a ZIP archive. The pieces come in any
/// order. When its turn has come, each is added to the file of its track, so nothing is on the disk twice.
///
/// Next to that file is a ledger. It says what the pieces are, and then has a line with the size of each piece that is in
/// the file. After a crash, whatever the ledger doesn't know of is cut off again.
final class PieceDownload: PartJob, @unchecked Sendable {
    private enum Piece: Equatable { case waiting, active, here(Int64), added(Int64), missing }
    private struct Place: Hashable { var track: Int, index: Int }
    /// How often a piece has been tried in vain, how often of that it did come but was no good, when to try again, and whether another one could be had meanwhile.
    private struct Trouble { var tries = 0, spoiled = 0, again = 0.0, isAlone = false, print: SHA256.Digest? }

    /// So little that nobody minds fetching it again.
    static let little: Int64 = 1 << 20
    private static let most = 32
    /// A film that comes in one piece can be as large as that. One of many can't.
    private static let largest: Int64 = 64 << 30

    private let tracks: [StreamPlan.Track]
    private let parts: [[StreamPlan.Part]]
    private let work: URL
    private let limiters: [RateLimiter]
    private let proxy: ProxySettings?
    private let keys: KeyCache
    /// The tracks of which some pieces are only encrypted inside. In those, every piece is looked at.
    private let isInside: [Bool]
    private let patience: Double, isRenewed: Bool, pause: Double, lull: Double, stall: Double

    private let lock = NSLock()
    // Guarded by `lock`.
    private var connections: Int
    private var workers: [Worker] = []
    private var pieces: [[Piece]] = []
    /// How many of each track are in its file, or never will be.
    private var added: [Int] = []
    /// How many are still to be fetched, and whether any has come since everything was looked up.
    private var left = 0, hasNews = false
    private var received: Int64 = 0
    private var meter = SpeedMeter()
    /// How large a piece is, and how long the server takes for it, going by the last few. Zero if nobody knows, because the speed limit is all that they wait for.
    private var usual = (size: 0.0, time: 0.0)
    private var trouble: [Place: Trouble] = [:]
    /// What looks like damage, but is how this site makes its pieces.
    private var habits = Set<PieceCheck.Flaw>()
    /// When something useful last came, from anywhere.
    private var alive: Double?
    /// For how long nothing has come since then. The time without a network doesn't count, because that is nobody's fault.
    private var silence = 0.0, tickedAt = monotonicNow()
    /// How many connections the server puts up with, as far as we know. The first one has to work before others join.
    private var allowed = 1, proven = 1, growAt = 0.0
    private var isOffline = false
    /// How many have come away with nothing since something last came, how often everybody has had a break since then, and how long this one lasts.
    private var inVain = 0, breaks = 0, breakUntil = 0.0
    /// Whether the server has ever given out a part of a file.
    private var hasRanges = false
    /// What the openings say about the encryption of the pieces that follow. Those that are on the disk don't say it any more.
    private var openings: [Place: MP4Joiner.Opening] = [:]

    /// - Parameters:
    ///   - tracks: all for the same visitor.
    ///   - patience: see `EngineOptions`.
    ///   - isRenewed: see `StreamPlan`.
    ///   - pause: half of what a piece has to wait after it has failed for the first time. It is twice as long every time. Tests are in a hurry.
    ///   - lull: for how long nothing may come before nobody counts as getting through any more.
    ///   - stall: for how long a wire may bring nothing.
    init(_ tracks: [StreamPlan.Track], work: URL, connections: Int, proxy: ProxySettings?, limiters: [RateLimiter], patience: Double = 180, isRenewed: Bool = false, pause: Double = 0.25, lull: Double = 3, stall: Double = 25) {
        self.tracks = tracks; self.work = work; self.connections = connections; self.proxy = proxy; self.limiters = limiters; self.patience = patience; self.isRenewed = isRenewed; self.pause = pause; self.lull = lull; self.stall = stall
        parts = tracks.map { $0.parts ?? [] }
        isInside = parts.map { $0.contains { $0.key?.method.isInside == true } }
        keys = KeyCache(Fetcher(tracks[0].request, proxy: proxy))
    }

    /// How many pieces the server didn't have, and of how many.
    var lost: (Int, of: Int) { lock.withLock { (pieces.indices.reduce(0) { $0 + lost(in: $1) }, pieces.joined().count) } }
    /// Without a guess that was wrong. With the lock.
    private func lost(in t: Int) -> Int { zip(pieces[t], parts[t]).count { $0 == .missing && !$1.isGuess } }
    private func mostLost(in t: Int) -> Int { max(1, parts[t].count / 100) }

    func setConnections(_ count: Int) { lock.withLock { connections = count } }
    func limitChanged() { lock.withLock { workers }.forEach { $0.goOn() } }
    func reconnect() { lock.withLock { workers }.forEach { $0.abort() } }

    /// - Parameter onReady: called once it is clear that what is there already can be used.
    /// - Returns: a file for each track.
    func run(onReady: () throws -> Void) async throws -> [URL] {
        try restore()
        let who = tracks[0].request, cookies = Cookies(who), pump = Pump()
        let crew = (0..<Self.most).map { Worker(who, index: $0, cookies: cookies, proxy: proxy, pump: pump, limiters: limiters, stall: stall) }
        lock.withLock { workers = crew }
        defer { crew.forEach { $0.close() } }
        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                self?.tick()
            }
        }
        defer { ticker.cancel() }

        try await compare(using: crew[0])
        try onReady()
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for worker in crew { group.addTask { try await self.keepFetching(worker) } }
                group.addTask { try await self.keepAdding() }
                // Not `waitForAll`: that would leave the others waiting for work after one has failed.
                while try await group.next() != nil {}
            }
        } catch DownloadError.diskFull(let needed) {
            // That was just one piece. The others are still to come, and joining takes a second copy.
            let s = snapshot(), total = s.total ?? s.received
            throw DownloadError.diskFull(needed: max(needed, total.plus(total - s.received)))
        }
        return tracks.indices.map(file)
    }

    private func tick() {
        lock.withLock {
            let now = monotonicNow(), isHeldUp = workers.contains(where: \.holdsUpOthers)
            if Reachability.shared.isOnline { silence += now - tickedAt }
            tickedAt = now
            meter.sample(received, at: now)
            workers.forEach { $0.meter.sample($0.bytes, at: now); $0.look(at: now, isHeldUp: isHeldUp) }
            proven = max(proven, workers.count { $0.isReceiving })
            // After a refusal, test now and then whether the server will allow one more.
            if allowed < Self.most, now > growAt, alive != nil { allowed += 1; growAt = now + 8 }
        }
    }

    // MARK: - On the disk

    private func file(_ t: Int) -> URL { work.appendingPathComponent(tracks[t].name + ".part") }
    private func ledger(_ t: Int) -> URL { work.appendingPathComponent(tracks[t].name + ".ledger") }
    private func file(_ place: Place) -> URL { work.appendingPathComponent(tracks[place.track].name + String(format: ".%06d", place.index)) }
    private static func size(_ file: URL) -> Int64? { try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64 }

    /// What has to be the same for the pieces of an earlier run to be of any use. Their addresses are no help: many sites give
    /// out new ones every time.
    /// - Parameter isOld: as earlier versions wrote it when they had counted one piece too many.
    private func layout(_ t: Int, isOld: Bool = false) -> String {
        let parts = parts[t] + (isOld ? parts[t].suffix(1) : [])
        var hash = SHA256()
        for p in parts { hash.update(data: Data("\(p.duration) \(p.range?.lowerBound ?? 0) \(p.range?.upperBound ?? 0) \(p.isHead)\n".utf8)) }
        return "\(tracks[t].container) \(parts.count) " + hash.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Where in the finished file of a track something else begins, according to the playlist. A piece that was lost doesn't take up any room.
    static func turns(in file: URL, of track: StreamPlan.Track, _ work: URL) -> [Int] {
        guard let parts = track.parts, parts.contains(where: \.isTurn), let noted = try? String(contentsOf: work.appendingPathComponent(track.name + ".ledger"), encoding: .utf8) else { return [] }
        let sizes = noted.split(separator: "\n").dropFirst().map { max(0, Int64($0) ?? 0) }
        guard sizes.count == parts.count, sizes.reduce(0, { $0.plus($1) }) == size(file) else { return [] }
        var end: Int64 = 0, turns: [Int] = []
        for (part, size) in zip(parts, sizes) {
            if part.isTurn, end > 0 { turns.append(Int(end)) }
            end += size
        }
        return turns
    }

    /// Finds out what an earlier run has left behind.
    private func restore() throws {
        var found: [[Piece]] = []
        for t in tracks.indices {
            let layout = layout(t), noted = (try? String(contentsOf: ledger(t), encoding: .utf8)) ?? ""
            // Without its end, a line may be cut off.
            var lines = noted.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
            if lines.first != layout, lines.first != self.layout(t, isOld: true) {
                if !noted.isEmpty || Self.size(file(t)) != nil { try clear(t) }
                lines = []
            }
            let there = Self.size(file(t)) ?? 0
            var list: [Piece] = [], end: Int64 = 0
            for line in lines.dropFirst().prefix(parts[t].count) {
                let size = Int64(line)
                guard end + (size ?? 0) <= there else { break }
                end += size ?? 0
                list.append(size.map(Piece.added) ?? .missing)
            }
            let file = try PartFile(url: file(t), size: nil, startOver: false)
            file.truncate(to: end)
            do { try ([layout] + list.map(Self.line)).map { $0 + "\n" }.joined().write(to: ledger(t), atomically: true, encoding: .utf8) } catch { throw DownloadError.cannotWrite(error.localizedDescription) }
            added.append(list.count)
            for i in list.count..<parts[t].count {
                // After a power cut, a file can be there without its contents.
                let size = Self.size(self.file(Place(track: t, index: i))) ?? 0
                list.append(size > 0 ? .here(size) : .waiting)
            }
            found.append(list)
        }
        lock.withLock {
            pieces = found
            left = found.reduce(0) { $0 + $1.count { $0 == .waiting } }
            received = found.reduce(0) { $0 + Self.sum($1) }
        }
    }

    /// Throws away what belongs to something else. Unless it is so much that the user should decide.
    private func clear(_ t: Int) throws {
        let files = ((try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.hasPrefix(tracks[t].name + ".") }
        // What was on its way when the power went is no loss.
        guard files.reduce(0, { $0 + ($1.pathExtension == "tmp" ? 0 : Self.size($1) ?? 0) }) < Self.little else { throw DownloadError.fileChanged }
        files.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    private static func line(_ p: Piece) -> String { if case .added(let size) = p { "\(size)" } else { "-" } }
    private static func sum(_ list: some Sequence<Piece>) -> Int64 { list.reduce(0) { switch $1 { case .here(let n), .added(let n): $0 + n; default: $0 } } }

    /// What is continued has to be the same video in the same quality. Neither the number of its pieces nor their names tell,
    /// so one of them is fetched once more. An archive has checksums for that.
    private func compare(using worker: Worker) async throws {
        for t in tracks.indices where tracks[t].entries.isEmpty && Self.sum(pieces[t]) > 0 {
            // The opening alone doesn't tell, and that of another quality would spoil everything that follows.
            if let place = sample(of: t), try await isSame(place, using: worker) { continue }
            try clear(t)
            added = []
            try restore()
        }
    }

    /// Whether the server still has the same piece.
    private func isSame(_ place: Place, using worker: Worker) async throws -> Bool {
        var tries = 0
        while true {
            do {
                let fresh = try await again(place, using: worker), list = pieces[place.track], isAdded = place.index < added[place.track]
                let old = try PartFile(url: isAdded ? file(place.track) : file(place), size: nil, startOver: false)
                return Int64(fresh.count) == Self.sum([list[place.index]]) && old.matches(fresh, at: isAdded ? Self.sum(list[..<place.index]) : 0)
            } catch {
                try Task.checkCancellation()
                if Reachability.shared.isOnline { tries += 1 }
                let e = DownloadError(error)
                guard !e.isPermanent, tries < 6 else { throw e }
                try await Task.sleep(for: .seconds(0.5 * pow(2, Double(tries))))
            }
        }
    }

    /// One of the pieces that are there. With the lock, unless nobody else is at work.
    private func sample(of t: Int) -> Place? {
        parts[t].indices.last { i in !parts[t][i].isHead && parts[t][i].bytes == nil && Self.sum([pieces[t][i]]) > 0 }.map { Place(track: t, index: $0) }
    }

    private func again(_ place: Place, using worker: Worker) async throws -> Data {
        let copy = work.appendingPathComponent(tracks[place.track].name + ".again-\(worker.index)")
        defer { try? FileManager.default.removeItem(at: copy) }
        _ = try await load(place, to: copy, using: worker) { _ in }
        lock.withLock { trouble[place] = nil; hear() }
        return try Data(contentsOf: copy)
    }

    /// Adds pieces to the file of their track, for as long as there are any to come.
    private func keepAdding() async throws {
        while true {
            let isLast = lock.withLock { left == 0 }
            for t in tracks.indices { try add(t) }
            if isLast { return }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    private func add(_ t: Int) throws {
        let list = lock.withLock { pieces[t] }, next = list[added[t]...].prefix { switch $0 { case .here, .missing: true; default: false } }
        guard !next.isEmpty else { return }
        let output = try PartFile(url: file(t), size: nil, startOver: false)
        var end = Self.sum(list[..<added[t]]), new: [Piece] = []
        for (i, piece) in zip(next.indices, next) {
            try Task.checkCancellation()
            guard case .here = piece else { new.append(.missing); continue }
            let data = try Data(contentsOf: file(Place(track: t, index: i)), options: .mappedIfSafe)
            try output.write(data, count: data.count, at: end)
            end += Int64(data.count)
            new.append(.added(Int64(data.count)))
        }
        // The bytes must reach the disk before the note that says they did.
        output.barrier()
        let notes = try PartFile(url: ledger(t), size: nil, startOver: false), lines = Data(new.map { Self.line($0) + "\n" }.joined().utf8)
        try notes.write(lines, count: lines.count, at: Self.size(ledger(t)) ?? 0)
        lock.withLock {
            pieces[t].replaceSubrange(next.indices, with: new)
            added[t] += new.count
        }
        for i in next.indices { try? FileManager.default.removeItem(at: file(Place(track: t, index: i))) }
    }

    // MARK: - Fetching

    private func keepFetching(_ worker: Worker) async throws {
        while let place = try await next(for: worker) {
            var counted: Int64 = 0
            do {
                let size = try await load(place, to: file(place), using: worker) { [self] n in
                    lock.withLock {
                        received += Int64(n); counted += Int64(n)
                        // So little could be a message, or the opening of the video, which many servers give to everybody.
                        if counted > 1 << 16 { hear() }
                    }
                }
                lock.withLock {
                    pieces[place.track][place.index] = .here(size); trouble[place] = nil; left -= 1; hasNews = true
                    guard !parts[place.track][place.index].isHead else { return }
                    hear()
                    usual.size = usual.size == 0 ? Double(size) : usual.size + (Double(size) - usual.size) / 4
                    if let time = worker.lasted { usual.time = usual.time == 0 ? time : usual.time + (time - usual.time) / 4 }
                    // The server has become quicker, or so many have got theirs at once that it takes seconds to pay for them.
                    else if worker.owed > 3 { usual.time /= 2 }
                }
            } catch {
                let isSilent = counted == 0 && !DownloadError(error).isPermanent
                guard try lock.withLock({ received -= counted; return try failed(place, error, came: counted > 0) }) else { continue }
                guard let sample = lock.withLock({ sample(of: place.track) }) else {
                    // The others are still on their way. Once one of them is there, it will show.
                    if lock.withLock({ alive != nil && pieces[place.track].contains(.active) }) { continue }
                    throw error
                }
                do { _ = try await again(sample, using: worker) } catch {
                    // For a while, that can be the network. After that, nothing works any more. If this one doesn't say anything either, `failed` knows how long that is.
                    if DownloadError(error).isPermanent || !isSilent && lock.withLock({ trouble[place]?.tries ?? 0 }) > 20 { throw error }
                    continue
                }
                try lock.withLock {
                    // The network may have come back just in between. So if the server hasn't said anything, this one gets another chance.
                    if isSilent, trouble[place]?.isAlone == false { trouble[place]!.isAlone = true } else { try goWithout(place, or: error) }
                }
            }
        }
    }

    /// The server gives out pieces, so the others can join. With the lock.
    private func hear() {
        if alive == nil { allowed = Self.most }
        alive = monotonicNow()
        inVain = 0; breaks = 0; breakUntil = 0; silence = 0
    }

    /// Waits until there is something to do. Nil once everything is there.
    private func next(for worker: Worker) async throws -> Place? {
        while true {
            try Task.checkCancellation()
            let isOnline = Reachability.shared.isOnline, now = monotonicNow()
            let (place, isDone): (Place?, Bool) = lock.withLock {
                isOffline = !isOnline
                guard left > 0 else { return (nil, true) }
                // A piece comes as fast as the line can bring it, whatever the limit is. So nobody gets another one before the last ones are nearly paid for, and
                // only so many are asked for at once as the limit allows in the time that they take, or in a second.
                let limit = limiters.map(\.limit).filter { $0 > 0 }.min()
                let few = limit.map { usual.size == 0 ? 1 : Int((Double($0) / usual.size * max(1, usual.time)).rounded().within(1...Double(Self.most))) } ?? .max
                guard isOnline, now >= breakUntil, worker.index < min(connections, allowed, few), limit == nil || workers.allSatisfy({ $0.owes(at: now) < 1 }) else { return (nil, false) }
                for t in pieces.indices {
                    for i in added[t]..<pieces[t].count where pieces[t][i] == .waiting {
                        let place = Place(track: t, index: i)
                        if let again = trouble[place]?.again, again > now { continue }
                        pieces[t][i] = .active
                        return (place, false)
                    }
                }
                return (nil, false)
            }
            if place != nil || isDone { return place }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Decides what a failure means. Throws if there is no point in going on. With the lock.
    /// - Parameter came: whether any of it did.
    /// - Returns: true if the piece may be lost. Then again, some servers answer like that when an address has expired. If one
    ///   of the pieces that are there can still be had, it isn't that.
    private func failed(_ place: Place, _ error: Error, came: Bool) throws -> Bool {
        pieces[place.track][place.index] = .waiting
        if Task.isCancelled { throw CancellationError() }
        guard Reachability.shared.isOnline else { return false }
        let e = DownloadError(error), now = monotonicNow()
        var t = trouble[place] ?? Trouble()
        t.tries += 1
        if came { t.spoiled += 1 }
        t.again = now + min(10, pause * pow(2, Double(t.tries)))
        trouble[place] = t
        // There is always another piece to ask for. So when nobody gets anything any more, all of them have a break, and a longer one every time.
        // Otherwise a server that is busy, or has had enough, would be asked for one after the other as fast as it can say no.
        if now >= breakUntil {
            inVain += 1
            if inVain >= max(4, min(connections, allowed)) { inVain = 0; breakUntil = now + min(30, 0.5 * pow(2, Double(breaks))); breaks += 1 }
        }
        // Others are getting through, so it isn't the address, and the server just has a limit.
        let othersWork = alive.map { now - $0 < lull } ?? false
        switch e {
        case .http(404) where canDoWithout(place): return t.tries > 3
        case .http(let code):
            // Some say so when a piece is gone, and others when an address has expired. Then a new one brings it. So it is only given up at the very end, when
            // everything has just been looked up again, and that hasn't helped.
            let mayBeGone = [403, 410].contains(code) && canDoWithout(place)
            if mayBeGone, isRenewed, !hasNews, isNearlyDone { return t.tries > 3 }
            proven = max(proven, workers.count { $0.isReceiving })
            allowed = max(1, othersWork ? min(allowed, proven) : allowed / 2)
            growAt = now + 8
            // If it is just this one, it can wait for the others. Whoever begins anew throws away what is on its way.
            if othersWork, t.tries < 8 || mayBeGone && areFew(in: place.track) { return false }
        case .network, .sizeMismatch:
            // For about a minute, it has come every time and was never any good. It would go on like that for ever.
            if t.spoiled > 9 { if canDoWithout(place) { return true }; throw e }
        default: throw e
        }
        // As long as the regular engine would keep trying. Nobody wants to wait minutes for a server that doesn't exist.
        let most = switch e { case .network, .http(429), .http(503): patience; default: 180.0 }
        if e.isPermanent || t.tries > 3 && silence > (received > 0 ? most : 10) { throw e }
        // Hardly anything else is missing, and for a minute, nobody has got this one. One that is there will show whether it is the network.
        return t.tries > 2 && canDoWithout(place) && isNearlyDone && (t.isAlone || silence > min(60, patience / 3))
    }

    /// Whether only so few fail again and again that one could do without them. With the lock.
    private func areFew(in t: Int) -> Bool { lost(in: t) + trouble.count { $0.key.track == t && $0.value.tries > 3 && !parts[t][$0.key.index].isGuess } <= mostLost(in: t) }
    /// Whether no more is missing than that, in any of the tracks. With the lock.
    private var isNearlyDone: Bool { pieces.indices.allSatisfy { t in zip(pieces[t], parts[t]).count { Self.sum([$0]) == 0 && !$1.isGuess } <= mostLost(in: t) } }

    /// One lost piece is a small jump in the picture. Many means something is wrong. With the lock.
    private func goWithout(_ place: Place, or error: Error) throws {
        guard pieces[place.track][place.index] == .waiting else { return } // somebody else has it by now
        guard parts[place.track][place.index].isGuess || lost(in: place.track) < mostLost(in: place.track) else { throw error }
        pieces[place.track][place.index] = .missing
        trouble[place] = nil
        left -= 1
    }

    /// The first and the only one are too much to lose, and an archive has to be complete.
    private func canDoWithout(_ place: Place) -> Bool {
        let parts = parts[place.track], first = parts.firstIndex { !$0.isHead } ?? 0
        return tracks[place.track].entries.isEmpty && !parts[place.index].isHead && place.index > first
    }

    private func load(_ place: Place, to target: URL, using worker: Worker, onBytes: @escaping (Int) -> Void) async throws -> Int64 {
        let part = parts[place.track][place.index], fm = FileManager.default
        if let bytes = part.bytes {
            do { try bytes.write(to: target, options: .atomic) } catch { throw DownloadError.diskFull(needed: Int64(bytes.count)) }
            onBytes(bytes.count)
            return Int64(bytes.count)
        }
        let scratch = target.appendingPathExtension("tmp")
        defer { try? fm.removeItem(at: scratch) }
        // The key comes first. Without it, the piece would be fetched for nothing. The same goes for what the opening says about it,
        // which has usually just come. After a restart, it is fetched once more.
        var cipher: PieceCipher?, opening = MP4Joiner.Opening()
        if let k = part.key { cipher = PieceCipher(k, key: try await keys.key(k)) }
        if isInside[place.track], !part.isHead, let i = parts[place.track][..<place.index].lastIndex(where: \.isHead) {
            let head = Place(track: place.track, index: i)
            if lock.withLock({ openings[head] }) == nil { _ = try await again(head, using: worker) }
            opening = lock.withLock { openings[head] } ?? opening
        }
        let request = tracks[0].request.urlRequest(to: part.url, range: part.range.map { "bytes=\($0.lowerBound)-\($0.upperBound - 1)" })
        let (isKnown, hasRanges) = lock.withLock { (alive != nil, self.hasRanges) }
        try await worker.fetch(request, to: scratch, range: part.range, most: Self.largest / Int64(min(32, parts[place.track].count)), isKnown: isKnown, hasRanges: hasRanges, onBytes: onBytes)
        if part.range != nil { lock.withLock { self.hasRanges = true } }
        let raw = try Data(contentsOf: scratch, options: .mappedIfSafe)
        // A range of a file is what it says. Any other answer can be anything, and still be called a success.
        if part.range == nil {
            if raw.isEmpty { throw DownloadError.http(404) }
            if PieceCheck.isMessage(raw), tracks[place.track].container != "vtt" { throw DownloadError.http(403) }
        }
        var flaws = Set<PieceCheck.Flaw>()
        if PieceCheck.isRepeated(raw) { flaws.insert(.repeated) }
        do {
            // The playlist can say that the opening is encrypted like the rest when it isn't.
            let isOpen = part.isHead && (Muxer.container(of: scratch) == "mp4" || raw[0] == 0x47 && raw.count % 188 == 0)
            if let cipher, !cipher.method.isInside, !isOpen, try !cipher.openAll(scratch) { flaws.insert(.unpadded) }
            let plain = try Data(contentsOf: scratch, options: .mappedIfSafe)
            if flaws.contains(.unpadded) || cipher?.method == .numbered, Muxer.container(of: scratch) == nil, ContentFinder.contents(plain) == nil { flaws.insert(.strange) }
            // In an archive, there can be anything.
            if tracks[place.track].entries.isEmpty, PieceCheck.isUneven(plain) { flaws.insert(.uneven) }
            if !flaws.isEmpty { try makeSure(of: place, flaws, plain) }
            if isInside[place.track] {
                let inner = cipher.flatMap { $0.method.isInside ? $0 : nil }
                if Muxer.container(of: scratch) == "mp4" { opening = try MP4Joiner.open(scratch, with: inner, after: opening) } else if !part.isHead { try inner?.openStream(scratch) }
                if part.isHead { lock.withLock { openings[place] = opening } }
            }
        } catch DownloadError.damaged {
            // If it comes just like that once more, it lies on the server like that, and asking on and on would fetch the whole film ten times.
            try makeSure(of: place, [.strange], try Data(contentsOf: scratch, options: .mappedIfSafe))
            throw DownloadError.network(DownloadError.damaged.message)
        }
        try? fm.removeItem(at: target)
        try fm.moveItem(at: scratch, to: target)
        return Self.size(target) ?? 0
    }

    /// Something may have happened to it on its way. So it is fetched again, and only believed if it comes just like that once more.
    private func makeSure(of place: Place, _ flaws: Set<PieceCheck.Flaw>, _ data: Data) throws {
        if lock.withLock({ flaws.isSubset(of: habits) }) { return }
        let print = SHA256.hash(data: data)
        try lock.withLock {
            guard trouble[place]?.print == print else {
                trouble[place, default: Trouble()].print = print
                throw DownloadError.network(DownloadError.damaged.message)
            }
            // One of many is as good as lost. But without the first, there is no film.
            if flaws.contains(.strange) { throw canDoWithout(place) ? DownloadError.http(404) : DownloadError.wrongKey }
            habits.formUnion(flaws.subtracting([.repeated]))
        }
    }

    // MARK: - Progress

    /// Known when every piece is a range of bytes.
    private lazy var exactTotal: Int64? = {
        let sizes = parts.flatMap { $0 }.map { p in p.bytes.map { Int64($0.count) } ?? (p.key == nil ? p.range.map { Int64($0.count) } : nil) }
        return sizes.contains(nil) ? nil : sizes.reduce(Int64(0)) { $0.plus($1!) }
    }()

    func snapshot() -> JobSnapshot {
        lock.withLock {
            var s = JobSnapshot()
            s.phase = isOffline ? .offline : alive == nil ? .connecting : !trouble.isEmpty && monotonicNow() - alive! > 5 ? .retrying : .downloading
            s.received = received
            s.resumable = true
            s.totalIsExact = exactTotal != nil
            s.speed = meter.rate
            s.connections = workers.prefix(min(connections, Self.most)).map(\.info)
            guard !pieces.isEmpty else { return s }

            let all = pieces.flatMap { $0 }, count = Double(max(1, all.count))
            if let exactTotal { s.total = exactTotal }
            else {
                let known = pieces.map { list in (sum: Self.sum(list), count: list.count { switch $0 { case .here, .added: true; default: false } }) }
                if zip(known, pieces).allSatisfy({ $0.count > 0 || $1.isEmpty }) {
                    s.total = max(received, zip(known, pieces).reduce(Int64(0)) { $0.plus(Int64(checked: Double($1.0.sum) * Double($1.1.count) / Double(max(1, $1.0.count))) ?? 0) })
                }
                s.fraction = Double(all.count { switch $0 { case .waiting, .active: false; default: true } }) / count
            }
            // Neighbouring pieces in the same state are drawn as one.
            var i = 0
            while i < all.count {
                func kind(_ p: Piece) -> Int { switch p { case .waiting: 0; case .active: 1; default: 2 } }
                var j = i
                while j < all.count, kind(all[j]) == kind(all[i]), kind(all[i]) != 1 || j == i { j += 1 }
                s.spans.append(Stretch(start: Double(i) / count, filled: Double(kind(all[i]) == 2 ? j : i) / count, end: Double(j) / count, active: kind(all[i]) == 1))
                i = j
            }
            return s
        }
    }
}

/// Fetches one piece at a time into a file, over its own connection.
private final class Worker: SessionGuard, URLSessionDataDelegate, WireUser, @unchecked Sendable {
    let index: Int
    private let limiters: [RateLimiter], cookies: Cookies, proxy: ProxySettings?, pump: Pump, stall: Double
    private var session: URLSession?, jar: HTTPCookieStorage?
    private var wire: Wire?
    private let lock = NSLock()
    private var task: (any Errand)?
    /// What a wire has been asked for. If it gets nothing that could be used, URLSession asks the same.
    private var request: URLRequest?
    private var hasFailed = false, isFirst = true, lastAt = 0.0, site: Site?
    /// A wire has been cut off in the middle of a piece, so the next one is for URLSession.
    private var avoidsWire = false
    private var waiter: CheckedContinuation<Void, Error>?
    private var output: PartFile?, written: Int64 = 0
    private var failure: DownloadError?
    private var onBytes: ((Int) -> Void)?
    private var answered = false
    private var range: Range<Int64>?, hasRanges = false
    /// How many more bytes there may be.
    private var room: Int64 = 0
    private let interrupt = DispatchSemaphore(value: 0)
    /// When all that it has brought is paid for, if there is a speed limit, whether it waits for that now, and how long it has done so for this piece.
    private var paidAt = 0.0, isPaying = false, waited = 0.0
    /// How many seconds that was in the end, and how long it took until the last piece was here. Nil if it was there long before it was paid for.
    private(set) var owed = 0.0, lasted: Double?

    // Guarded by the job's lock, except for being bumped here.
    private(set) var bytes: Int64 = 0
    var meter = SpeedMeter()

    init(_ spec: RequestSpec, index: Int, cookies: Cookies, proxy: ProxySettings?, pump: Pump, limiters: [RateLimiter], stall: Double) {
        self.index = index
        self.limiters = limiters; self.cookies = cookies; self.proxy = proxy; self.pump = pump; self.stall = stall
        super.init(spec)
    }

    private func overSession(_ request: URLRequest) -> any Errand {
        let now = cookies.jar
        if let session, jar === now { return session.dataTask(with: request) }
        session?.finishTasksAndInvalidate()
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        let new = URLSession(configuration: .download(jar: now, proxy: proxy, perHost: 1), delegate: self, delegateQueue: q)
        (session, jar) = (new, now)
        return new.dataTask(with: request)
    }

    /// Wires don't hold anybody back in the middle of a piece, and nobody has to log in for them.
    private func overWire(_ request: URLRequest, _ range: Range<Int64>?) -> (any Errand)? {
        guard proxy == nil, spec.logins.isEmpty, limiters.allSatisfy({ $0.limit == 0 }), Wire.isFor(request) else { return nil }
        let w = wire ?? Wire(for: self, cookies: cookies, pump: pump)
        wire = w
        return w.fetch(request, range)
    }

    var isReceiving: Bool { lock.withLock { task != nil && answered } }
    var info: ConnectionInfo {
        let (busy, answered) = lock.withLock { (task != nil, self.answered) }
        return ConnectionInfo(id: index, received: bytes, speed: busy ? meter.rate : 0, status: !busy ? .idle : answered ? .receiving : .connecting)
    }

    func close() { session?.invalidateAndCancel(); wire?.close(); interrupt.signal() }
    func abort() { lock.withLock { request = nil; return task }?.cancel(); interrupt.signal() }
    /// What a wire brings is saved on a queue that they all share. So if that has to wait, for the speed limit or for the disk, all of them do.
    var holdsUpOthers: Bool { let (output, isPaying) = lock.withLock { (request == nil ? nil : self.output, request != nil && self.isPaying) }; return isPaying || output?.isBusy == true }
    /// For how many seconds it has had more than the speed limit allows.
    func owes(at now: Double) -> Double { lock.withLock { paidAt - now } }
    /// URLSession notices by itself when nothing comes any more. As long as no wire has got a piece from this server, it may be that none ever will.
    /// - Parameter isHeldUp: all wires wait for one of them. That silence isn't the server's.
    func look(at now: Double, isHeldUp: Bool) {
        lock.withLock {
            if isHeldUp { lastAt = now }
            return request != nil && now - lastAt > (answered || site.map(Wire.isTrusted) == true ? stall : min(5, stall)) ? task : nil
        }?.cancel()
    }
    /// Ends a pause that the speed limit has asked for.
    func goOn() { lock.withLock { paidAt = 0 }; interrupt.signal() }

    /// - Parameters:
    ///   - range: what was asked for, if that isn't all of it.
    ///   - isKnown: the server has given out a piece before.
    ///   - hasRanges: and it was a part of a file.
    func fetch(_ request: URLRequest, to file: URL, range: Range<Int64>?, most: Int64, isKnown: Bool, hasRanges: Bool, onBytes: @escaping (Int) -> Void) async throws {
        let output = try PartFile(url: file, size: nil, startOver: true)
        var request = request
        let began = monotonicNow()
        request.timeoutInterval = 25
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let isInstead = lock.withLock { avoidsWire }, w = isKnown && !isInstead ? overWire(request, range) : nil, t = w ?? overSession(request)
                let cancelled: Bool = lock.withLock {
                    if Task.isCancelled { return true }
                    task = t; waiter = c; self.output = output; written = 0; waited = 0; failure = nil; self.onBytes = onBytes; answered = false; self.range = range; self.hasRanges = hasRanges; room = range.map { Int64($0.count) } ?? most
                    self.request = w == nil ? nil : request; hasFailed = isInstead; isFirst = true; lastAt = monotonicNow(); site = w == nil && !isInstead ? nil : Site(request.url)
                    return false
                }
                if cancelled { c.resume(throwing: CancellationError()) } else { t.resume() }
            }
        } onCancel: { settle(CancellationError(), cancel: true) }
        guard range == nil || lock.withLock({ room == 0 }) else { throw DownloadError.network("The connection was lost.") }
        let time = monotonicNow() - began
        lasted = lock.withLock { waited } < 0.9 * time ? time : nil
    }

    private func settle(_ error: Error?, cancel: Bool = false) {
        let (c, t): (CheckedContinuation<Void, Error>?, (any Errand)?) = lock.withLock {
            defer { waiter = nil; task = nil; output = nil; onBytes = nil; request = nil }
            return (waiter, task)
        }
        if cancel { t?.cancel(); interrupt.signal() }
        if let error { c?.resume(throwing: error) } else { c?.resume() }
    }

    // MARK: Whatever it comes from

    /// - Returns: whether that is what was asked for.
    private func heard(_ http: HTTPURLResponse?) -> Bool {
        let status = http?.statusCode ?? 0
        return lock.withLock { () -> Bool in
            answered = true
            lastAt = monotonicNow()
            if let range {
                // A page says that it is busy, or wants to see a login. One that has given out parts before can have a bad moment. And a server that ignores the range
                // would hand us the whole file for every piece.
                if status == 200 { failure = http?.mimeType == "text/html" ? .http(403) : hasRanges ? .http(503) : .unsupported("This server only sends whole files, so Downpour can’t take parts of one.") }
                else if status == 206 { if ContentRange(http?.value(forHTTPHeaderField: "Content-Range"))?.start != range.lowerBound { failure = .network("The server sent the wrong part of the file.") } }
                else { failure = .http(status) }
            } else if !(200..<300).contains(status) { failure = .http(status) }
            return failure == nil
        }
    }

    private func take(_ data: Data, of errand: any Errand) {
        let (output, at, report) = lock.withLock { () -> (PartFile?, Int64, ((Int) -> Void)?) in
            guard errand === task else { return (nil, 0, nil) }
            isFirst = false
            lastAt = monotonicNow()
            room -= Int64(data.count)
            if room < 0 { failure = .network("The server sent more than it was asked for.") }
            defer { written += Int64(data.count) }
            return (self.output, written, onBytes)
        }
        guard let output else { return }
        guard lock.withLock({ failure == nil }) else { return errand.cancel() }
        do { try output.write(data, count: data.count, at: at) } catch {
            lock.withLock { failure = DownloadError(error) }
            errand.cancel()
            return
        }
        bytes += Int64(data.count)
        report?(data.count)
        let wait = limiters.map { $0.charge(data.count) }.max() ?? 0
        owed = wait
        if wait > 0.005 {
            let from = monotonicNow()
            while interrupt.wait(timeout: .now()) == .success {}
            lock.withLock { (paidAt, isPaying) = (from + wait, true) }
            let isOver = interrupt.wait(timeout: .now() + min(wait, 20)) == .success
            lock.withLock { isPaying = false; waited += monotonicNow() - from; if isOver { paidAt = 0 } }
        }
    }

    private func finished(_ errand: AnyObject, _ error: Error?) {
        guard lock.withLock({ errand === task }) else { return }
        // A wire has got nothing. That can be its own fault, so URLSession has the last word.
        let left = lock.withLock { () -> URLRequest? in defer { request = nil }; return error != nil && failure == nil ? request : nil }
        if let again = left, lock.withLock({ isFirst }) {
            if error is Wire.Odd, let site = Site(again.url) { Wire.avoid(site) }
            let t = overSession(again)
            lock.withLock { task = t; answered = false; hasFailed = true; lastAt = monotonicNow() }
            return t.resume()
        }
        // If only a part has come, that can be its fault as well. The next piece will show, because URLSession fetches that.
        lock.withLock { avoidsWire = left != nil }
        if error == nil, let site { hasFailed ? Wire.doubt(site) : Wire.trust(site) }
        let why = lock.withLock { failure }
        // An abort (after sleep, say) is a reason to try again, not to give up.
        let cancelled = (error as NSError?)?.code == NSURLErrorCancelled
        settle(why ?? (cancelled ? DownloadError.network("The connection was reset.") : error))
    }

    // MARK: Wire

    func fetch(_ f: Wire.Fetch, answered http: HTTPURLResponse, goOn: @escaping (Bool) -> Void) { goOn(f.isAnswered(by: http.statusCode) && heard(http)) }
    func fetch(_ f: Wire.Fetch, received data: Data) { take(data, of: f) }
    func fetch(_ f: Wire.Fetch, ended error: Error?) { finished(f, error) }

    // MARK: URLSession

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        Wire.Habits.current.learn(from: dataTask.currentRequest, of: dataTask.originalRequest)
        if let http = response as? HTTPURLResponse { cookies.keep(from: http, by: session); Wire.learn(from: http) }
        completionHandler(heard(response as? HTTPURLResponse) ? .allow : .cancel)
    }

    override func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        cookies.keep(from: response, by: session)
        super.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { take(data, of: dataTask) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) { Wire.Habits.current.learn(from: metrics.transactionMetrics.last?.request, of: task.originalRequest) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { finished(task, error) }
}

/// Encryption keys are small and shared by many pieces, so each is fetched once.
private actor KeyCache {
    private let fetcher: Fetcher
    private var keys: [URL: SharedWork<Data>] = [:]
    init(_ fetcher: Fetcher) { self.fetcher = fetcher }

    func key(_ k: StreamPlan.Key) async throws -> Data {
        let url = k.url, work = keys[url] ?? SharedWork { [fetcher] in
            // The playlist can have it in it.
            let isHere = url.scheme?.lowercased() == "data", key = isHere ? (try? Data(contentsOf: url)) ?? Data() : try await fetcher.get(url).0
            // Some sites send a page when they want to see a login, and call it a success. Anything else is for a system of its own.
            guard key.count == k.method.keySize else { throw !isHere && (key.isEmpty || PieceCheck.isMessage(key)) ? DownloadError.http(403) : DownloadError.protected }
            return key
        }
        keys[url] = work
        // One that didn't come is asked for again with the next piece.
        do { return try await work.value() } catch { if keys[url] === work { keys[url] = nil }; throw error }
    }
}

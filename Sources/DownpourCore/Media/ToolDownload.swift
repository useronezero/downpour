import Foundation

/// Has yt-dlp do the fetching as well as the looking. It is slower at that than Downpour, but knows a few protocols
/// that aren't worth building in, and some servers let nobody else in.
///
/// A film in pieces takes some care. yt-dlp leaves out what it can't get, and doesn't mention it. And with several connections, what it
/// notes down about an unfinished film can be wrong, so that whole stretches are missing if it goes on from there. That is why it has to keep
/// every piece until the end. Whenever it starts, it puts the film together anew from those that are there.
final class ToolDownload: PartJob, @unchecked Sendable {
    private let page: URL, item: Int
    private let visitor: RequestSpec
    private let tracks: [StreamPlan.Track], files: [URL]
    private let work: URL
    private let limiters: [RateLimiter]
    private let proxy: ProxySettings?
    private let patience: Double

    private let lock = NSLock()
    private var connections: Int
    private var state = JobSnapshot()
    /// When it last had something to say about how far it is.
    private var heardAt = 0.0
    /// The files are fetched one after the other. This counts the ones that are finished.
    private var earlier: Int64 = 0
    /// The pieces of each film that were there before yt-dlp was started. It doesn't count those.
    private var kept: [String: (count: Int64, size: Int64)] = [:]
    /// The film that it is at: how many pieces there are, which ones the server has refused, with what answer, and which are left out.
    private var count = 0, refused = Set<Int>(), refusal = 404, skipped = Set<Int>()
    /// The pieces that it has to do without, because the server only has a message in their place.
    private var gone = Set<String>()
    /// The films that it has put together, and what it has left out of them because the server doesn't have it.
    private var films: [String: (file: URL, skipped: Set<Int>, refused: Set<Int>, count: Int)] = [:]
    /// How many pieces each film had the first time.
    private var counts: [String: Int] = [:]
    /// Whether something has come this time, and whether that was without the cookies.
    private var hasHeard = false, isStranger: Bool?
    private var missing = (lost: 0, of: 0)
    /// Why there is no point in going on, and how to stop.
    private var verdict: DownloadError?, stop: (() -> Void)?

    /// - Parameters:
    ///   - item: which of the videos on the page.
    ///   - files: where to put each of the tracks. What is there already isn't fetched again.
    ///   - patience: see `EngineOptions`.
    init(page: URL, item: Int, as visitor: RequestSpec, _ tracks: [StreamPlan.Track], to files: [URL], work: URL, connections: Int, proxy: ProxySettings?, limiters: [RateLimiter], patience: Double) {
        self.page = page; self.item = item; self.visitor = visitor; self.tracks = tracks; self.files = files
        self.work = work; self.connections = connections; self.proxy = proxy; self.limiters = limiters; self.patience = patience
        state.phase = .connecting
        state.resumable = true
        state.totalIsExact = false
    }

    /// How many pieces the server didn't have, and of how many.
    var lost: (Int, of: Int) { lock.withLock { (missing.lost, missing.of) } }

    // These count from the next time it is started.
    func setConnections(_ count: Int) { lock.withLock { connections = count } }
    func limitChanged() {}
    func reconnect() {}

    func snapshot() -> JobSnapshot {
        lock.withLock {
            var s = state
            // It says nothing while it waits before it tries a piece again.
            if s.phase == .downloading, monotonicNow() - heardAt > 5 { s.phase = Reachability.shared.isOnline ? .retrying : .offline }
            if s.phase != .downloading { s.speed = 0 }
            return s
        }
    }

    /// Returns once all of the files are where they belong.
    func run() async throws {
        let fm = FileManager.default
        func left() -> [Int] { files.indices.filter { !fm.fileExists(atPath: files[$0].path) } }
        func there() -> Int64 { clearUp().plus(PartFile.size(of: files)) }
        guard !left().isEmpty else { return }
        try await EngineRoom.shared.ready()
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        // An unfinished film takes as much room as its pieces, and is of no use.
        defer { clearUp() }
        if let known = try? JSONDecoder().decode([String: Int].self, from: Data(contentsOf: note)) { lock.withLock { counts = known } }

        var most = there(), news = monotonicNow(), tries = 0, leavesOut = false, before = Set<Int>(), suspects = Set<String>(), divisor = 1
        while true {
            let many = max(1, lock.withLock { connections } / divisor), result: Tool.Result
            // It leaves out a piece with nothing in it.
            for name in gone { fm.createFile(atPath: work.appendingPathComponent(name).path, contents: nil) }
            do { result = try await fetch(left(), over: many, leavesOut: leavesOut, isNew: most == 0) } catch DownloadError.fileChanged where most < PieceDownload.little {
                // So little can be fetched again.
                try? fm.removeItem(at: work)
                try fm.createDirectory(at: work, withIntermediateDirectories: true)
                (most, tries, leavesOut) = (there(), 0, false)
                lock.withLock { counts = [:]; gone = [] }
                continue
            }
            // Some sites send a page or a message in place of a piece, and call it a success. yt-dlp would put that into the film.
            let messages = Set(names.filter { Self.isPiece($0) && (try? Data(contentsOf: work.appendingPathComponent($0), options: .mappedIfSafe)).map(PieceCheck.isMessage) == true })
            for name in messages { try? fm.removeItem(at: work.appendingPathComponent(name)) }
            // Once may have been a bad moment. What is a message twice in a row stays one.
            let hopeless = messages.intersection(suspects); suspects = messages
            // If it had to stop at the first piece that it can't get, and didn't, all of them are in the film. If it may leave some out, that is only
            // certain with a single connection. With several, it can put another piece in the place of a missing one.
            for t in left() {
                guard let film = lock.withLock({ films[tracks[t].id] }), !messages.contains(where: { Self.film(of: $0) == film.file.lastPathComponent }), leavesOut ? many == 1 && film.skipped.isSubset(of: film.refused) && Self.isBearable(film.skipped, of: film.count) : result.status == 0 else { continue }
                try put(film.file, t)
                lock.withLock { missing = (missing.lost + film.skipped.count, missing.of + film.count) }
            }
            if left().isEmpty { try? fm.removeItem(at: work); return }

            let trouble = EngineRoom.explain(result.errors), code = trouble.code ?? (messages.isEmpty && gone.isEmpty ? nil : 403), isOnline = Reachability.shared.isOnline, now = there()
            var refused = lock.withLock { self.refused }
            // With the first message, the server had had enough. The others only follow from that.
            if let first = messages.compactMap(Self.number).min() { refused.insert(first) }
            if now > most { (most, news, tries) = (now, monotonicNow(), 0) } else if isOnline { tries += 1 }
            if result.errors.contains("No space left on device") {
                let s = snapshot(), total = s.total ?? 0, needed = total > 0 ? max(1, total - s.received).plus(total) : 0
                // Perhaps macOS only has to clear something away first.
                if most == 0 || tries > 3 { throw DownloadError.diskFull(needed: needed) }
                try PartFile.makeSure(of: needed, in: work)
            }
            if !isOnline || trouble.isTemporary || leavesOut && result.status == 0 && many == 1 && messages.isEmpty {
                // As long as the regular engine would keep trying. Nobody wants to wait minutes for a server that has never sent anything.
                guard !isOnline || monotonicNow() - news < (most > 0 ? patience : min(patience, 30)) else { throw trouble.code.map(DownloadError.http) ?? .network("The site can’t be reached at the moment.") }
                leavesOut = false
                lock.withLock { gone = [] }
                // It has had enough. Perhaps it puts up with fewer connections.
                if trouble.code != nil, tries > 0, many > 1 { divisor *= 2 }
            } else if leavesOut, result.status == 0, messages.isDisjoint(with: gone) {
                // Everything else is here now, and only has to be put together.
                divisor = .max
                lock.withLock { gone.formUnion(hopeless) }
            } else if !leavesOut, !refused.isEmpty, most > 0 {
                // Addresses expire, and it gets new ones every time it starts. If the same pieces are refused again, it isn't that. Then they are gone,
                // or the server puts up with fewer connections.
                if !refused.isDisjoint(with: before) || tries > 2 {
                    if code == 404 || code == 410 || many == 1 || tries > 1 {
                        leavesOut = true
                        lock.withLock { gone = hopeless }
                        // If nothing stopped it, everything else is here.
                        if result.status == 0 { divisor = .max }
                    } else { divisor *= 2 }
                }
                before = refused
            } else if most == 0 || tries > (code == nil ? 6 : 1) {
                if most == 0, !messages.isEmpty { throw Self.onlyAPage }
                // It says nothing about one of several files that isn't on offer.
                if messages.isEmpty, result.status == 0 || result.errors.contains("Requested format is not available") { throw StreamPlan.gone }
                throw code.map(DownloadError.http) ?? trouble.asDownloadError
            } else if code == nil {
                // Something has come from this page before, so part of the site may be in trouble. Or it can't go on with a piece that was cut off.
                for name in names where name.hasSuffix(".part") && Self.film(of: name) != nil { try? fm.removeItem(at: work.appendingPathComponent(name)) }
            }
            let isBusy = trouble.code == 429 || trouble.code == 503
            lock.withLock { state.phase = isOnline ? .retrying : .offline; state.isBusy = isBusy }
            repeat { try await Task.sleep(for: .seconds(min(isBusy ? max(30, patience / 12) : 30, 0.5 * pow(2, Double(tries))))) } while !Reachability.shared.isOnline
            if !isOnline { news = monotonicNow() }
        }
    }

    /// Starts yt-dlp and waits until it is done.
    /// - Parameters:
    ///   - leavesOut: whether to do without pieces that can't be had.
    ///   - isNew: nothing has ever come from there.
    private func fetch(_ left: [Int], over connections: Int, leavesOut: Bool, isNew: Bool) async throws -> Tool.Result {
        var options = [
            "--no-playlist", "--playlist-items", "\(item)", "--newline", "--no-color", "--no-mtime", "--continue", "--no-warnings", "--no-quiet",
            // Each by itself, with a comma. Downpour joins them, and also does what yt-dlp would have ffmpeg do.
            "-f", left.map { tracks[$0].id }.joined(separator: ","), "-o", work.appendingPathComponent("video.%(format_id)s.%(ext)s").path, "--fixup", "never", "--progress",
            "--progress-template", "download:DP|%(progress.status)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s|%(progress.fragment_index)s|%(progress.fragment_count)s|%(progress.filename)s",
            "--print", "after_move:FILE|%(format_id)s|%(filepath)s", "--keep-fragments",
            // Without a break in between, it would use up all of its tries within a second.
            "--retry-sleep", "http:exp=1:20", "--retry-sleep", "fragment:exp=1:20", "--retries", isNew ? "3" : "10", "--fragment-retries", leavesOut ? "2" : isNew ? "3" : "5",
        ]
        if !leavesOut { options.append("--abort-on-unavailable-fragments") }
        var many = connections
        if let limit = limiters.map(\.limit).filter({ $0 > 0 }).min() {
            // To yt-dlp, a limit is for each connection, and a file that comes as a whole only has one.
            many = left.contains { tracks[$0].parts == nil } ? 1 : min(many, max(1, Int(limit / (256 << 10))))
            options += ["-r", "\(max(1, limit / Int64(many)))"]
        }
        options += ["-N", "\(many)"]

        let there = names.filter(Self.isPiece).reduce(into: [String: (count: Int64, size: Int64)]()) { all, name in
            let film = Self.film(of: name)!, old = all[film] ?? (0, 0)
            all[film] = (old.count + 1, old.size + size(of: [name]))
        }
        let done = PartFile.size(of: files), chosen = options
        func start(as who: RequestSpec?) async throws -> Tool.Result {
            lock.withLock { verdict = nil; films = [:]; refused = []; skipped = []; count = 0; kept = there; earlier = done; hasHeard = false }
            let job = Task { [self] in try await EngineRoom.run(page, as: who, chosen, in: work, proxy: proxy, onLine: { self.heard($0) }) }
            lock.withLock { stop = job.cancel }
            let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
            try Task.checkCancellation()
            try lock.withLock {
                stop = nil
                if let verdict { throw verdict }
                if hasHeard { isStranger = who?.cookies.isEmpty ?? true }
            }
            return try result.get()
        }
        // Somebody else may get something else under the same name.
        if let isStranger = lock.withLock({ isStranger }) { return try await start(as: isStranger ? nil : visitor) }
        var first: Tool.Result?
        return try await EngineRoom.attempt(page, as: visitor) { who in
            // Nor is a bad connection the cookies' fault.
            if let first, case let why = EngineRoom.explain(first.errors), lock.withLock({ isStranger }) != nil || why.isTemporary && why.code == nil { return first }
            first = try await start(as: who)
            return first!
        }
    }

    // MARK: - On the disk

    private var note: URL { work.appendingPathComponent("counts") }
    private var names: [String] { (try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? [] }
    private func size(of names: [String]) -> Int64 { PartFile.size(of: names.map { work.appendingPathComponent($0) }) }
    /// Whether all of it is there. A part of one has another ending.
    private static func isPiece(_ name: String) -> Bool { name.range(of: #"\.part-Frag\d+$"#, options: .regularExpression) != nil }
    private static func film(of piece: String) -> String? { piece.range(of: ".part-Frag").map { String(piece[..<$0.lowerBound]) } }
    private static func number(of piece: String) -> Int? { piece.range(of: ".part-Frag").flatMap { Int(piece[$0.upperBound...]) } }

    /// Takes away everything that nobody can rely on. What is left are the pieces, and the beginnings of plain files.
    /// - Returns: how much that is.
    @discardableResult
    private func clearUp() -> Int64 {
        let names = names, isPlain = tracks.allSatisfy { $0.parts == nil }
        let films = Set(names.compactMap { $0.hasSuffix(".ytdl") ? String($0.dropLast(5)) : Self.film(of: $0) })
        for name in names where films.contains(where: { name == $0 || name == $0 + ".part" || name == $0 + ".ytdl" })
            // Without its pieces, a film comes from an earlier version, and may have holes.
            || !isPlain && name.hasPrefix("video.") && !name.contains(".part")
            // After a power cut, a piece can be there without its contents.
            || Self.isPiece(name) && size(of: [name]) == 0 { try? FileManager.default.removeItem(at: work.appendingPathComponent(name)) }
        return size(of: names.filter { $0.hasPrefix("video.") })
    }

    /// Puts a file that is whole where it belongs.
    private func put(_ file: URL, _ t: Int) throws {
        let isPage = Muxer.isWebPage(file)
        if isPage { try? FileManager.default.removeItem(at: file) } else { try FileManager.default.moveItem(at: file, to: files[t]) }
        for name in names where name.hasPrefix(file.lastPathComponent + ".part-Frag") { try? FileManager.default.removeItem(at: work.appendingPathComponent(name)) }
        if isPage { throw Self.onlyAPage }
    }
    private static let onlyAPage = DownloadError.unsupported("The site sent a web page instead of the video.")

    /// One lost piece is a small jump in the picture. Many means something is wrong, and without the first there is no film.
    private static func isBearable(_ lost: Set<Int>, of count: Int) -> Bool { lost.count <= max(1, count / 100) && lost.allSatisfy { $0 > 2 } }

    // MARK: - Listening

    private func heard(_ line: String) {
        if line.hasPrefix("DP|") { return heardProgress(line.split(separator: "|", maxSplits: 8, omittingEmptySubsequences: false).map(String.init)) }
        if line.hasPrefix("FILE|") {
            let f = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 3, case let file = URL(fileURLWithPath: f[2]), file.path.hasPrefix(work.path + "/"), let t = tracks.firstIndex(where: { $0.id == f[1] }) else { return }
            if lock.withLock({ count > 0 }) || FileManager.default.fileExists(atPath: file.path + ".part-Frag1") { return lock.withLock { films[f[1]] = (file, skipped, refused, count); (count, refused, skipped) = (0, [], []) } }
            // A plain file is whole as soon as it has its name, whatever becomes of the next one.
            do { try put(file, t) } catch { lock.withLock { verdict = DownloadError(error); stop?() } }
            return
        }
        // "[download] Got error: HTTP Error 404: Not Found. Retrying fragment 11 (1/5)..." and "[download] fragment not found; Skipping fragment 11 ..."
        guard let r = line.range(of: #"(?<=(Retrying|Skipping) fragment )\d+"#, options: .regularExpression), let n = Int(line[r]) else { return }
        lock.withLock {
            guard line.contains("Skipping") else { if let code = EngineRoom.explain("ERROR: " + line).code, DownloadError.http(code).isPermanent { refused.insert(n); refusal = code }; return }
            skipped.insert(n)
            if !Self.isBearable(skipped.intersection(refused), of: count) { verdict = .http(refusal); stop?() }
        }
    }

    private func heardProgress(_ f: [String]) {
        func number(_ i: Int) -> Int64? { i < f.count ? Double(f[i]).flatMap { Int64(checked: max(0, $0)) } : nil }
        guard f.count > 5 else { return }
        lock.withLock {
            heardAt = monotonicNow()
            state.phase = .downloading
            state.isBusy = false
            let now = number(2) ?? 0, all = number(7) ?? 0
            if now > 0 { hasHeard = true }
            var got = now, whole = number(3) ?? number(4) ?? 0
            if all > 0, f.count > 8 {
                let film = (f[8] as NSString).lastPathComponent, old = kept[film] ?? (0, 0)
                got = old.size.plus(now)
                whole = Int64(checked: Double(got) / Double(max(old.count, number(6) ?? 0) + 1) * Double(all)) ?? got
                if count == 0 {
                    count = Int(all)
                    let lost = gone.filter { Self.film(of: $0) == film }.compactMap(Self.number)
                    if !lost.isEmpty { refused.formUnion(lost); skipped.formUnion(lost); refusal = 403 }
                    if !Self.isBearable(skipped.intersection(refused), of: count) { verdict = .http(refusal); stop?() }
                    // The site has another film now, or other adverts in it. Their pieces don't fit together.
                    if let first = counts[film] { if first != count { verdict = .fileChanged; stop?() } } else {
                        counts[film] = count
                        try? JSONEncoder().encode(counts).write(to: note, options: .atomic)
                    }
                }
            }
            state.received = earlier.plus(got)
            state.total = earlier.plus(max(whole, got))
            state.speed = Double(number(5) ?? 0)
            state.spans = [Stretch(start: 0, filled: state.progress ?? 0, end: 1, active: true)]
            guard f[1] == "finished" else { return }
            earlier = earlier.plus(max(whole, now))
            // Until the next one begins, there is nothing to hear.
            state.phase = .connecting
        }
    }
}

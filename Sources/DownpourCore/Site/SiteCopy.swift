import CryptoKit
import Foundation

/// Saves a website with everything its pages show, and points the links at each other so that it can be
/// read without a connection.
final class SiteCopy: DownloadJob, @unchecked Sendable {
    var onEvent: ((JobEvent) -> Void)?

    private let spec: RequestSpec
    private let work: URL
    private let limiters: [RateLimiter]
    private let session: URLSession
    private let patience: Double
    /// Seconds without anything new until a request is given up.
    private let silence: Double
    /// Requests at a time. With more than there are connections to a server, some would only wait for one, which looks just like silence.
    private static let most = 6
    private static let mostItems = 20_000
    /// Bytes. Nothing that belongs to a page is larger, but a radio station never ends.
    private static let largest: Int64 = 200 << 20, tooLarge = DownloadError.unsupported("Too large for a page.")

    enum Kind: String, Codable {
        case page, style, other
        /// Something like "john.smith", which can be a page or a file. That shows when it comes.
        case unsure
    }
    struct Item: Codable {
        var url: URL
        var kind: Kind
        var depth: Int
        var from: URL?
        /// Where it was saved, below the folder "site". Nil if it hasn't been, or couldn't be.
        var path: String?
        var size: Int64 = 0
        var isDone = false
        /// It didn't work, but might later.
        var tries: Int?
    }

    private let lock = NSLock()
    // Guarded by `lock`.
    private var plan: GrabPlan
    private var items: [Item] = []
    private var places: [URL: Int] = [:]
    /// Lowercase, because Mac disks don't tell "A" from "a".
    private var taken = Set<String>()
    /// All the folders that those are in.
    private var folders = Set<String>()
    /// What is still to be fetched, in this order.
    private var waiting: [Int] = []
    private var active = 0
    private var connections: Int
    private var phase = JobPhase.idle
    private var received: Int64 = 0
    private var speeds = SpeedMeter()
    /// Goes up when there is no point in waiting any longer, because there is another speed limit or another network.
    private var news = 0
    /// What it turned out to be where the address doesn't say it.
    private var seen = Lookalikes()
    /// What the website has turned away since it last gave out a page. It may be us that it doesn't want any more, and not these.
    private var refused: [Refusal] = []
    private struct Refusal { var index: Int, at: Double, isFirm: Bool }
    /// How many of those it takes to find out which of the two it is. Some sites have hundreds of pages that only their members may see.
    private var mostRefused = few
    private static let few = 5
    /// Somebody is finding out, and the others wait for that.
    private var isHeld = false
    /// Why nothing comes in the meantime.
    private var trouble: DownloadError?
    /// How often it has let us in again and then not given out a single page.
    private var returns = 0
    /// Seconds between two requests, once it has been asked too quickly, and how often that was.
    private var pause = 0.0, warnings = 0
    /// What the user should know about the finished copy.
    private var remark: String?
    private var task: Task<Void, Never>?
    private var stopping: [() -> Void] = []

    init(spec: RequestSpec, plan: GrabPlan, work: URL, options: EngineOptions, limiters: [RateLimiter]) {
        self.spec = spec; self.plan = plan; self.work = work; self.limiters = limiters
        connections = min(Self.most, options.connections)
        patience = options.patience
        silence = options.stallTimeout * 3
        let jar = URLSessionConfiguration.ephemeral.httpCookieStorage
        spec.fill(jar)
        session = URLSession(configuration: .download(jar: jar, proxy: options.proxy, perHost: Self.most), delegate: SessionGuard(spec), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    // MARK: - Control

    func start() {
        lock.withLock {
            guard task == nil else { return }
            phase = .connecting
            task = Task { [self] in
                do {
                    let folder = try await run()
                    end(.finished)
                    onEvent?(.finished(folder))
                } catch is CancellationError { save(); end(.stopped) } catch {
                    save()
                    let e = DownloadError(error)
                    end(.failed(e))
                    onEvent?(.failed(e))
                }
            }
        }
    }

    func stop(completion: (() -> Void)?) {
        let running: Task<Void, Never>? = lock.withLock {
            if task != nil, let completion { stopping.append(completion) }
            return task
        }
        if let running { running.cancel() } else { completion?() }
    }

    private func end(_ last: JobPhase) {
        let waiting: [() -> Void] = lock.withLock {
            phase = last
            task = nil
            defer { stopping = [] }
            return stopping
        }
        waiting.forEach { $0() }
    }

    func setConnections(_ count: Int) { lock.withLock { connections = max(1, min(Self.most, count)) } }
    func limitChanged() { lock.withLock { news += 1 } }
    func reconnect() { lock.withLock { news += 1 } }

    func snapshot() -> JobSnapshot {
        lock.withLock {
            var s = JobSnapshot()
            s.phase = trouble == nil || phase == .offline ? phase : .retrying
            if case .http = trouble { s.isBusy = true }
            s.note = remark
            s.received = received
            s.resumable = true
            s.totalIsExact = false
            speeds.sample(received)
            s.speed = s.phase == .downloading ? speeds.rate : 0
            guard !items.isEmpty else { return s }
            let done = items.lazy.filter(\.isDone).count
            s.fraction = Double(done) / Double(items.count)
            s.total = done == 0 ? nil : max(received, received * Int64(items.count) / Int64(done))
            s.spans = [Stretch(start: 0, filled: s.fraction ?? 0, end: 1, active: s.phase == .downloading)]
            return s
        }
    }

    // MARK: - Fetching

    private var folder: URL { work.appendingPathComponent("site", isDirectory: true) }
    /// Pages and style sheets as they came, so that their links can be worked out again after an interruption.
    private var originals: URL { work.appendingPathComponent("originals", isDirectory: true) }
    private static func note(in work: URL) -> URL { work.appendingPathComponent("site.json") }
    private static func items(in work: URL) -> [Item]? { (try? Data(contentsOf: note(in: work))).flatMap { try? JSONDecoder().decode([Item].self, from: $0) }.flatMap { $0.isEmpty ? nil : $0 } }

    /// The user makes do with what is there. So all that is left for the next run is to link the pages.
    static func makeDo(in work: URL) {
        guard var items = items(in: work) else { return }
        for i in items.indices where !items[i].isDone { (items[i].isDone, items[i].tries) = (true, 1) }
        if let data = try? JSONEncoder().encode(items) { try? data.write(to: note(in: work), options: .atomic) }
    }

    private func run() async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = Self.items(in: work)
        lock.withLock {
            items = saved ?? [Item(url: plan.start, kind: .page, depth: 0)]
            // Nothing can be below a file. Older versions of the app didn't see to that, so this is fetched once more, and gets another place.
            let files = Set(items.compactMap { $0.path?.lowercased() })
            for i in items.indices { if let path = items[i].path, Self.folders(of: path).contains(where: files.contains) { (items[i].path, items[i].size, items[i].isDone) = (nil, 0, false) } }
            // Nor did they know how people sign out or delete something in other languages.
            for i in items.indices.dropFirst() where !items[i].isDone && [.page, .unsure].contains(items[i].kind) && SiteGrabber.isRisky(items[i].url) { (items[i].isDone, items[i].tries) = (true, nil) }
            places = Dictionary(items.enumerated().map { ($1.url, $0) }, uniquingKeysWith: { a, _ in a })
            taken = Set(items.compactMap { $0.path?.lowercased() })
            folders = Set(taken.flatMap(Self.folders))
            received = items.reduce(0) { $0 + $1.size }
            waiting = items.indices.filter { !items[$0].isDone }
            // Whatever was wrong the last time, today is another day.
            for i in waiting { items[i].tries = nil }
            if items[0].path != nil, let address = items[0].from { arrive(at: address) }
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 0..<Self.most { group.addTask { try await self.keepFetching(n) } }
            // Not `waitForAll`: that would leave the others waiting for work after one has failed.
            while try await group.next() != nil {}
        }

        save()
        lock.withLock { phase = .processing("Linking pages"); remark = whatIsMissing }
        guard let first = lock.withLock({ items[0].path }) else { throw DownloadError.unsupported("The first page couldn’t be saved.") }
        try link()
        let start = folder.appendingPathComponent("index.html")
        if !FileManager.default.fileExists(atPath: start.path) {
            let target = Self.relative(first, from: "index.html")
            try "<!doctype html><meta charset=\"utf-8\"><meta http-equiv=\"refresh\" content=\"0; url=\(target)\"><a href=\"\(target)\">Open the site</a>\n".write(to: start, atomically: true, encoding: .utf8)
        }
        return folder
    }

    /// The address that was typed can lead on to another website, and then that is the one that is meant. With the lock.
    private func arrive(at address: URL) {
        plan.arrival = address
        if places[address] == nil { places[address] = 0 }
    }

    private func keepFetching(_ worker: Int) async throws {
        enum Step { case fetch(Int), findOut, wait, end }
        while true {
            try Task.checkCancellation()
            let step: Step = lock.withLock {
                if isHeld { return .wait }
                let isLast = waiting.isEmpty && active == 0
                if refused.count >= (isLast ? Self.few : mostRefused) { isHeld = true; return .findOut }
                if isLast { settle(isClear: false) { _ in true } }
                // Another worker may still find something new.
                guard !waiting.isEmpty, worker < (pause > 0 ? 1 : connections) else { return isLast && waiting.isEmpty ? .end : .wait }
                active += 1
                return .fetch(waiting.removeFirst())
            }
            switch step {
            case .end: return
            case .wait: try await Task.sleep(for: .milliseconds(100))
            case .findOut: try await findOut()
            case .fetch(let index):
                defer { lock.withLock { active -= 1 } }
                do { try await fetch(index) } catch {
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    // A missing picture is no reason to give up on the site. A missing first page is.
                    if index == 0 { throw error }
                    if case .diskFull = DownloadError(error) { throw error }
                    if case .cannotWrite = DownloadError(error) { throw error }
                    lock.withLock { miss(index, DownloadError(error)) }
                }
                if index % 50 == 49 { save() }
                try await rest(lock.withLock { pause })
            }
        }
    }

    /// With the lock.
    private func miss(_ index: Int, _ e: DownloadError) {
        // What is gone isn't on the website either, so nobody misses it in the copy.
        if [.http(404), .http(410)].contains(e) { (items[index].isDone, items[index].tries) = (true, nil); return }
        items[index].tries = (items[index].tries ?? 0) + 1
        refused.append(Refusal(index: index, at: monotonicNow(), isFirm: e.isPermanent))
        // Other websites have reasons of their own.
        if e == Self.tooLarge || !plan.isHome(items[index].url) { settle(isClear: true) { $0.index == index } }
    }

    /// Something else has come since these were turned away, so it isn't us. With the lock.
    /// - Parameter isClear: somebody has made sure of that, and a firm no is the last word.
    private func settle(isClear: Bool, _ isMeant: (Refusal) -> Bool) {
        for r in refused where isMeant(r) {
            // Once more when everything else is done. After that, its links lead to the web.
            if items[r.index].tries ?? 0 > 1 || isClear && r.isFirm { items[r.index].isDone = true } else { waiting.append(r.index) }
        }
        refused.removeAll(where: isMeant)
    }

    /// So much has been turned away in a row that it may be us. Then the first page can't be had any more either, although we already have it. In that case, nothing
    /// that was turned away counts, and the website gets a break.
    private func findOut() async throws {
        let began = monotonicNow()
        var tries = 0
        defer { lock.withLock { isHeld = false; trouble = nil } }
        while true {
            let asked = monotonicNow()
            var wish = 0.0
            func knock(_ url: URL, from page: URL?) async throws {
                var request = request(url, from: page)
                request.timeoutInterval = silence
                let (body, response) = try await session.bytes(for: request)
                body.task.cancel()
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode), ![404, 410].contains(http.statusCode) { wish = Self.wish(http); throw DownloadError.http(http.statusCode) }
            }
            do {
                let (first, last) = lock.withLock { (items[0], refused.last(where: \.isFirm).map { items[$0.index] }) }
                try await knock(first.url, from: nil)
                // It may have been over before anybody could ask. Then what has just been turned away can be had as well.
                var wasUs = tries > 0
                if !wasUs, let last { wasUs = (try? await knock(last.url, from: last.from)) != nil }
                try Task.checkCancellation()
                return lock.withLock {
                    guard wasUs, returns < 3 else { mostRefused *= 2; return settle(isClear: true) { $0.at < asked } }
                    returns += 1
                    for r in refused { items[r.index].tries = nil }
                    waiting.insert(contentsOf: refused.map(\.index), at: 0)
                    refused = []
                    if case .network = trouble { return }
                    pause = min(4, max(0.25, pause * 2)); warnings += 1
                }
            } catch {
                try Task.checkCancellation()
                if try await waitForNetwork() { continue }
                // As long as the other engines would.
                let e = DownloadError(error), most = switch e { case .network, .http(429), .http(503): patience; default: min(180, patience) }
                let wait = max(wish, min(max(30, patience / 12), pow(2, Double(tries))))
                if monotonicNow() - began + wait > most { throw giveUp(e) }
                lock.withLock { trouble = e }
                try await rest(wait)
                tries += 1
            }
        }
    }

    /// How long the server wants to be left alone, if it says so.
    private static func wish(_ http: HTTPURLResponse) -> Double { http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)?.within(0...3600) ?? 0 }

    /// - Returns: whether there was anything to wait for.
    private func waitForNetwork() async throws -> Bool {
        if Reachability.shared.isOnline { return false }
        lock.withLock { phase = .offline }
        while !Reachability.shared.isOnline { try await Task.sleep(for: .milliseconds(500)) }
        lock.withLock { phase = items[0].path == nil ? .connecting : .downloading }
        return true
    }

    /// All but those that are gone from the website, and how many of them are here. With the lock.
    private var pages: (here: Int, all: Int) { let all = items.filter { $0.kind == .page && ($0.path != nil || !$0.isDone || $0.tries != nil) }; return (all.count { $0.path != nil }, all.count) }

    /// What has come stays, and the next try goes on from there.
    private func giveUp(_ e: DownloadError) -> DownloadError {
        let (here, all) = lock.withLock { pages }
        let why = if case .http = e { "The website doesn’t give out any more for now." } else { "The website can’t be reached any more." }
        let what = here < all ? "\(here) of \(all) pages are here." : all == 1 ? "The page is here, but not everything on it." : "All \(all) pages are here, but not everything on them."
        return .network("\(why) \(what) Try again later, and it goes on from there.")
    }

    /// With the lock.
    private var whatIsMissing: String? {
        let (here, all) = pages, missing = all - here
        if items.count(where: { $0.kind == .page }) >= plan.mostPages { return "Stopped after \(all) pages" + (missing > 0 ? ", \(missing) of which couldn’t be saved" : "") + ". Links to others lead to the web." }
        return missing == 0 ? nil : "\(missing) of \(all) pages couldn’t be saved. Links to \(missing == 1 ? "it" : "them") lead to the web."
    }

    private func save() {
        let list = lock.withLock { items }
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: Self.note(in: work), options: .atomic) }
    }

    private func request(_ url: URL, from page: URL?) -> URLRequest {
        var request = spec.urlRequest(to: url)
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(page.flatMap { RequestSpec.referrer(from: $0, to: url) }, forHTTPHeaderField: "Referer")
        return request
    }

    private func fetch(_ index: Int) async throws {
        let item = lock.withLock { items[index] }, file = work.appendingPathComponent("\(index).part")
        defer { try? FileManager.default.removeItem(at: file) }

        var attempt = 0
        while true {
            let watch = Watch(spec, silence)
            let timer = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    watch.look(most: Self.largest)
                }
            }
            defer { timer.cancel() }
            let asked = monotonicNow()
            var count: Int64 = 0, wish = 0.0
            do {
                let (body, response) = try await session.bytes(for: request(item.url, from: item.from), delegate: watch)
                watch.hear()
                guard let http = response as? HTTPURLResponse else { throw DownloadError.network("Unexpected answer.") }
                guard (200..<300).contains(http.statusCode) else { body.task.cancel(); wish = Self.wish(http); throw DownloadError.http(http.statusCode) }
                // It is a file after all, of a kind that nobody has heard of, or a way to another website. That doesn't belong in a copy, and can be large. Or it is
                // only a page about the file, and too far away to be read.
                let isHTML = http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("html") == true
                if item.kind == .unsure && (!isHTML || lock.withLock { !plan.mayRead(http.url ?? item.url) }) || item.kind == .other && isHTML && GrabPlan.guess(item.url) == .about {
                    body.task.cancel()
                    return lock.withLock { seen.note(item.url, isPage: isHTML); items[index].isDone = true }
                }
                try await take(body, into: file, watch, &count)
                try keep(file, http, index, asked)
                return
            } catch {
                lock.withLock { received -= count }
                try Task.checkCancellation()
                if let problem = watch.problem, problem.isPermanent { throw problem }
                if try await waitForNetwork() { continue }
                let e = watch.problem ?? DownloadError(error)
                attempt += 1
                // Whoever wants to be left alone for longer than that is asked again when everything else is done.
                if e.isPermanent || attempt >= 4 || wish > 30 { throw e }
                try await rest(max(wish, pow(2, Double(attempt - 1))))
            }
        }
    }

    /// Puts what comes into a file. With a speed limit, it waits after every piece, so that other downloads get their turn in between.
    private func take(_ body: URLSession.AsyncBytes, into file: URL, _ watch: Watch, _ count: inout Int64) async throws {
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var piece: [UInt8] = [], isLast = false, bytes = body.makeAsyncIterator()
        piece.reserveCapacity(32 << 10)
        while !isLast {
            while piece.count < 32 << 10 { if let byte = try await bytes.next() { piece.append(byte) } else { isLast = true; break } }
            try handle.write(contentsOf: piece)
            count += Int64(piece.count)
            let before = lock.withLock { received += Int64(piece.count); return news }
            watch.hear()
            let pause = limiters.map { $0.charge(piece.count) }.max() ?? 0
            if pause > 0 { watch.hold(true); try await rest(pause, since: before); watch.hold(false) }
            piece.removeAll(keepingCapacity: true)
        }
    }

    /// - Parameter since: when the time was worked out. The speed limit can change right after that.
    private func rest(_ seconds: Double, since: Int? = nil) async throws {
        let before = since ?? lock.withLock { news }, end = monotonicNow() + seconds
        while monotonicNow() < end, lock.withLock({ news }) == before { try await Task.sleep(for: .seconds(min(0.2, max(0, end - monotonicNow())))) }
    }

    /// Ends requests that would never end by themselves, and those from which nothing comes any more. URLSession could do that as well, but it would also take it
    /// for silence when the speed limit holds one back. Here, only time counts in which something could have come.
    private final class Watch: SessionGuard, @unchecked Sendable {
        private let lock = NSLock(), silence: Double
        private var task: URLSessionTask?, isHeld = false
        /// When it last looked, and how much had come by then.
        private var last = monotonicNow(), count: Int64 = 0
        /// For how long it has been going on, and for how long nothing has come.
        private var age = 0.0, quiet = 0.0
        private var reason: DownloadError?
        /// Why it was ended.
        var problem: DownloadError? { lock.withLock { reason } }

        init(_ spec: RequestSpec, _ silence: Double) { self.silence = silence; super.init(spec) }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { lock.withLock { self.task = task } }
        func hear() { lock.withLock { quiet = 0 } }
        func hold(_ on: Bool) { lock.withLock { isHeld = on } }

        /// To be called once a second. If it has been a lot longer than that, the Mac itself has stood still, and couldn't have heard anybody.
        func look(most: Int64) {
            let end: URLSessionTask? = lock.withLock {
                let now = monotonicNow(), passed = isHeld ? 0 : min(2, now - last)
                last = now
                guard let task, reason == nil else { return nil }
                let expected = task.countOfBytesExpectedToReceive
                age += passed
                quiet = task.countOfBytesReceived == count ? quiet + passed : 0
                count = task.countOfBytesReceived
                if count > most || expected > most || expected < 0 && age > 90 { reason = SiteCopy.tooLarge }
                else if quiet > silence { reason = .network("The connection was lost.") }
                return reason == nil ? nil : task
            }
            end?.cancel()
        }
    }

    /// - Parameter asked: when it was asked for.
    private func keep(_ file: URL, _ http: HTTPURLResponse, _ index: Int, _ asked: Double) throws {
        let item = lock.withLock { items[index] }
        let type = http.value(forHTTPHeaderField: "Content-Type"), address = http.url ?? item.url
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
        let isPage = [.page, .unsure].contains(item.kind) && type?.lowercased().contains("html") ?? (GrabPlan.guess(item.url) != .about)
        let path = claimPath(address, type: isPage ? "text/html" : type, isStyle: item.kind == .style)
        let isText = isPage || item.kind == .style, target = (isText ? originals : folder).appendingPathComponent(path)
        if index == 0 { lock.withLock { arrive(at: address) } }
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if isText {
                // Kept as UTF-8, so that positions found now are still right when the links are changed.
                let text = PageScan.text(of: try Data(contentsOf: file), contentType: type)
                try text.write(to: target, atomically: true, encoding: .utf8)
                discover(isPage ? PageScan.html(text, at: address).references : PageScan.css(text, at: address), from: address, depth: item.depth)
            } else {
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: file, to: target)
            }
        } catch let e as CocoaError where e.code == .fileWriteOutOfSpace { throw DownloadError.diskFull(needed: size) }

        let isFirst: Bool = lock.withLock {
            items[index].path = path
            items[index].kind = isPage ? .page : isText ? .style : .other
            items[index].size = size
            items[index].isDone = true
            // Links are relative to where the server sent us, not to where we asked.
            items[index].from = address
            if GrabPlan.guess(item.url) == .about { seen.note(item.url, isPage: isPage) }
            // Here is a page that it has given out. So it isn't us.
            if isPage { settle(isClear: false) { $0.at < asked }; (mostRefused, returns) = (Self.few, 0) }
            // Once, it may only have had a bad moment. Whoever says it twice means it.
            if warnings < 2 { pause = pause < 0.05 ? 0 : pause * 0.9 }
            defer { phase = .downloading }
            return phase == .connecting
        }
        if isFirst { onEvent?(.ready(ResourceInfo(finalURL: address, total: nil, mime: nil, dispositionName: nil, etag: nil, lastModified: nil))) }
    }

    private static let readable: Set<String> = Set(Category.defaults.filter { ["pictures", "documents"].contains($0.id) }.flatMap(\.extensions))

    private func discover(_ references: [PageScan.Reference], from page: URL, depth: Int) {
        let touchy = SiteGrabber.risky(references)
        lock.withLock {
            var known = Dictionary(items.map { ($0.kind, 1) }, uniquingKeysWith: +)
            for r in references where r.instead == nil && places[r.url] == nil && items.count < Self.mostItems {
                if [.link, .frame].contains(r.kind), touchy.contains(r.url) { continue }
                let ext = r.url.pathExtension.lowercased()
                var item = Item(url: r.url, kind: .other, depth: depth, from: page)
                switch r.kind {
                case .link, .frame:
                    let guess = GrabPlan.guess(r.url), isReadable = Self.readable.contains(ext), level = depth + (r.kind == .frame ? 0 : 1)
                    // What is too far away to be read as a page about a file can still be the file itself.
                    if guess == .file || guess == .about && level > plan.depth && !seen.isPage(r.url) { guard isReadable, plan.mayRead(r.url) else { continue }; break }
                    item.kind = guess == .page || GrabPlan.isPage(r.url) || guess == .about && isReadable ? .page : .unsure
                    item.depth = level
                    guard level <= plan.depth, plan.mayRead(r.url), item.kind == .page || !SiteGrabber.isRisky(r.url, asPage: guess == .either), known[item.kind, default: 0] < plan.mostPages else { continue }
                case .style: item.kind = .style
                case .picture, .media, .script: break
                case .other: continue
                }
                places[r.url] = items.count
                waiting.append(items.count)
                items.append(item)
                known[item.kind, default: 0] += 1
            }
        }
    }

    // MARK: - Names on disk

    /// "https://example.com/a/b?c=1" → "example.com/a/b-3f2a.html"
    private func claimPath(_ url: URL, type: String?, isStyle: Bool) -> String {
        var parts = url.path.split(separator: "/").map { FileNaming.sanitize(String($0)) }
        if url.path.hasSuffix("/") || parts.isEmpty { parts.append("index") }
        var name = parts.removeLast()
        var ext = (name as NSString).pathExtension.lowercased()
        let mime = type?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let wanted = mime == "text/html" ? "html" : isStyle ? "css" : ext.isEmpty || GrabPlan.pages.contains(ext) ? mime.flatMap(FileNaming.preferredExtension) ?? ext : ext
        if ext == wanted || ext == "htm" && wanted == "html" { name = (name as NSString).deletingPathExtension } else { ext = wanted }
        if let query = url.query, !query.isEmpty {
            name += "-" + SHA256.hash(data: Data(query.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        }
        return lock.withLock {
            // "/docs/report.pdf" can be a file, and "/docs/report.pdf/view" the page about it. On a disk, only one of them gets the name.
            var folder = FileNaming.sanitize(url.host ?? "site")
            for part in parts {
                var name = part
                while taken.contains((folder + "/" + name).lowercased()) { name += "_" }
                folder += "/" + name
            }
            for n in 0... {
                let path = folder + "/" + name + (n == 0 ? "" : "-\(n)") + (ext.isEmpty ? "" : "." + ext)
                if !folders.contains(path.lowercased()), taken.insert(path.lowercased()).inserted { folders.formUnion(Self.folders(of: path)); return path }
            }
            return folder
        }
    }

    /// Everything that a file is in, in small letters: "A/b/c.html" → "a", "a/b".
    private static func folders(of path: String) -> [String] {
        let steps = path.lowercased().split(separator: "/")
        return steps.indices.dropFirst().map { steps[..<$0].joined(separator: "/") }
    }

    // MARK: - Links

    private func link() throws {
        var (items, places) = lock.withLock { (self.items, self.places) }
        /// Something can be in the way that nobody knows of, if the app was ended before it could write that down. That costs one page, to which the links
        /// then lead on the web. It is only the end if the disk is full or locked.
        func orDoWithout(_ i: Int, _ body: () throws -> Void) throws {
            do { try body() } catch {
                if i == 0 || [.fileWriteOutOfSpace, .fileWriteNoPermission, .fileWriteVolumeReadOnly].contains((error as? CocoaError)?.code) { throw error }
                items[i].path = nil
            }
        }
        for (i, item) in items.enumerated() where item.isDone && item.kind != .other {
            guard let path = item.path else { continue }
            try orDoWithout(i) { try FileManager.default.createDirectory(at: folder.appendingPathComponent(path).deletingLastPathComponent(), withIntermediateDirectories: true) }
        }
        for (i, item) in items.enumerated() where item.isDone && item.kind != .other {
            try Task.checkCancellation()
            guard let path = item.path, let address = item.from else { continue }
            guard let text = try? String(contentsOf: originals.appendingPathComponent(path), encoding: .utf8) else { continue }
            let isPage = item.kind == .page
            let page = isPage ? PageScan.html(text, at: address) : PageScan.Page(references: PageScan.css(text, at: address))

            var changes = page.obstacles.map { ($0, "") }
            for r in page.references where !r.place.isEmpty {
                let fragment = r.fragment.map { "#" + $0 } ?? ""
                let new = places[r.instead ?? r.url].flatMap { items[$0].path }.map { Self.relative($0, from: path) + fragment } ?? r.url.absoluteString + fragment
                changes.append((r.place, isPage ? new.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;") : new))
            }
            let bytes = Array(text.utf8)
            var out: [UInt8] = [], at = 0
            for (place, new) in changes.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) where place.lowerBound >= at {
                out += bytes[at..<place.lowerBound]
                out += Array(new.utf8)
                at = place.upperBound
            }
            out += bytes[at...]
            // The original may have named another character set, but the copy is UTF-8. The first one counts.
            var data = Data(out)
            if isPage { data = Data([0xEF, 0xBB, 0xBF]) + data }
            try orDoWithout(i) { try data.write(to: folder.appendingPathComponent(path), options: .atomic) }
        }
    }

    /// The way from one saved file to another.
    static func relative(_ target: String, from page: String) -> String {
        let a = page.split(separator: "/").dropLast(), b = target.split(separator: "/")
        let shared = zip(a, b.dropLast()).prefix { $0 == $1 }.count
        let parts = Array(repeating: "..", count: a.count - shared) + b.dropFirst(shared).map(String.init)
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "&'():;")
        return parts.map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0 }.joined(separator: "/")
    }
}

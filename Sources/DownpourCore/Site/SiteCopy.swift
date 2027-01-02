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
    /// Seconds without anything new until a request is given up.
    private let silence: Double
    /// Requests at a time. With more than there are connections to a server, some would only wait for one, which looks just like silence.
    private static let most = 6
    private static let mostItems = 20_000
    /// Bytes. Nothing that belongs to a page is larger, but a radio station never ends.
    private static let largest: Int64 = 200 << 20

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
    /// Goes up when there is no point in waiting any longer, because there is another speed limit.
    private var news = 0
    private var task: Task<Void, Never>?
    private var stopping: [() -> Void] = []

    init(spec: RequestSpec, plan: GrabPlan, work: URL, options: EngineOptions, limiters: [RateLimiter]) {
        self.spec = spec; self.plan = plan; self.work = work; self.limiters = limiters
        connections = min(Self.most, options.connections)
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
    func reconnect() {}

    func snapshot() -> JobSnapshot {
        lock.withLock {
            var s = JobSnapshot()
            s.phase = phase
            s.received = received
            s.resumable = true
            s.totalIsExact = false
            speeds.sample(received)
            s.speed = phase == .downloading ? speeds.rate : 0
            guard !items.isEmpty else { return s }
            let done = items.lazy.filter(\.isDone).count
            s.fraction = Double(done) / Double(items.count)
            s.total = done == 0 ? nil : max(received, received * Int64(items.count) / Int64(done))
            s.spans = [Stretch(start: 0, filled: s.fraction ?? 0, end: 1, active: phase == .downloading)]
            return s
        }
    }

    // MARK: - Fetching

    private var folder: URL { work.appendingPathComponent("site", isDirectory: true) }
    /// Pages and style sheets as they came, so that their links can be worked out again after an interruption.
    private var originals: URL { work.appendingPathComponent("originals", isDirectory: true) }
    private var note: URL { work.appendingPathComponent("site.json") }

    private func run() async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = (try? Data(contentsOf: note)).flatMap { try? JSONDecoder().decode([Item].self, from: $0) }
        lock.withLock {
            items = saved ?? [Item(url: plan.start, kind: .page, depth: 0)]
            // Nothing can be below a file. Older versions of the app didn't see to that, so this is fetched once more, and gets another place.
            let files = Set(items.compactMap { $0.path?.lowercased() })
            for i in items.indices { if let path = items[i].path, Self.folders(of: path).contains(where: files.contains) { (items[i].path, items[i].size, items[i].isDone) = (nil, 0, false) } }
            places = Dictionary(items.enumerated().map { ($1.url, $0) }, uniquingKeysWith: { a, _ in a })
            taken = Set(items.compactMap { $0.path?.lowercased() })
            folders = Set(taken.flatMap(Self.folders))
            received = items.reduce(0) { $0 + $1.size }
            waiting = items.indices.filter { !items[$0].isDone }
            if items[0].path != nil, let address = items[0].from { arrive(at: address) }
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 0..<Self.most { group.addTask { try await self.keepFetching(n) } }
            // Not `waitForAll`: that would leave the others waiting for work after one has failed.
            while try await group.next() != nil {}
        }

        save()
        lock.withLock { phase = .processing("Linking pages") }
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
        while true {
            try Task.checkCancellation()
            // Nil means wait: another worker may still find something new.
            let job: Int?? = lock.withLock {
                if waiting.isEmpty { return active == 0 ? .some(nil) : nil }
                guard worker < connections else { return nil }
                active += 1
                return .some(waiting.removeFirst())
            }
            guard let job else { try await Task.sleep(for: .milliseconds(100)); continue }
            guard let index = job else { return }
            defer { lock.withLock { active -= 1 } }
            do { try await fetch(index) } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                // A missing picture is no reason to give up on the site. A missing first page is.
                if index == 0 { throw error }
                if case .diskFull = DownloadError(error) { throw error }
                if case .cannotWrite = DownloadError(error) { throw error }
                lock.withLock {
                    let tries = (items[index].tries ?? 0) + 1
                    items[index].tries = tries
                    // Once more when everything else is done. After that, its links lead to the web.
                    if DownloadError(error).isPermanent || tries > 1 { items[index].isDone = true } else { waiting.append(index) }
                }
            }
            if index % 50 == 49 { save() }
        }
    }

    private func save() {
        let list = lock.withLock { items }
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: note, options: .atomic) }
    }

    private func fetch(_ index: Int) async throws {
        let item = lock.withLock { items[index] }, file = work.appendingPathComponent("\(index).part")
        defer { try? FileManager.default.removeItem(at: file) }
        var request = spec.urlRequest(to: item.url)
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(item.from.flatMap { RequestSpec.referrer(from: $0, to: item.url) }, forHTTPHeaderField: "Referer")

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
            var count: Int64 = 0
            do {
                let (body, response) = try await session.bytes(for: request, delegate: watch)
                watch.forgive(0) // it has said something
                guard let http = response as? HTTPURLResponse else { throw DownloadError.network("Unexpected answer.") }
                guard (200..<300).contains(http.statusCode) else { body.task.cancel(); throw DownloadError.http(http.statusCode) }
                // It is a file after all, of a kind that nobody has heard of, or a way to another website. That doesn't belong in a copy, and can be large.
                if item.kind == .unsure, http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("html") != true || lock.withLock({ !plan.mayRead(http.url ?? item.url) }) {
                    body.task.cancel()
                    return lock.withLock { items[index].isDone = true }
                }
                try await take(body, into: file, watch, &count)
                try keep(file, http, index)
                return
            } catch {
                lock.withLock { received -= count }
                try Task.checkCancellation()
                if let problem = watch.problem, problem.isPermanent { throw problem }
                if !Reachability.shared.isOnline {
                    lock.withLock { phase = .offline }
                    while !Reachability.shared.isOnline { try await Task.sleep(for: .milliseconds(500)) }
                    lock.withLock { phase = .downloading }
                    continue
                }
                let e = watch.problem ?? DownloadError(error)
                attempt += 1
                if e.isPermanent || attempt >= 4 { throw e }
                try await Task.sleep(for: .seconds(pow(2, Double(attempt - 1))))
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
            lock.withLock { received += Int64(piece.count) }
            let pause = limiters.map { $0.charge(piece.count) }.max() ?? 0
            if pause > 0 { watch.forgive(pause); try await rest(pause) }
            piece.removeAll(keepingCapacity: true)
        }
    }

    private func rest(_ seconds: Double) async throws {
        let before = lock.withLock { news }, end = monotonicNow() + seconds
        while monotonicNow() < end, lock.withLock({ news }) == before { try await Task.sleep(for: .seconds(min(0.2, max(0, end - monotonicNow())))) }
    }

    /// Ends requests that would never end by themselves, and those from which nothing comes any more. URLSession could do that as well, but it would also take it
    /// for silence when the speed limit holds one back.
    private final class Watch: SessionGuard, @unchecked Sendable {
        private let lock = NSLock(), silence: Double
        private var task: URLSessionTask?
        private var began = monotonicNow(), heard = monotonicNow(), count: Int64 = 0
        private var reason: DownloadError?
        /// Why it was ended.
        var problem: DownloadError? { lock.withLock { reason } }

        init(_ spec: RequestSpec, _ silence: Double) { self.silence = silence; super.init(spec) }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { lock.withLock { self.task = task } }
        /// For so long, it is only held back.
        func forgive(_ seconds: Double) { lock.withLock { began += seconds; heard = monotonicNow() + seconds } }

        func look(most: Int64) {
            let end: URLSessionTask? = lock.withLock {
                guard let task, reason == nil else { return nil }
                let now = monotonicNow(), expected = task.countOfBytesExpectedToReceive
                if task.countOfBytesReceived != count { (count, heard) = (task.countOfBytesReceived, max(heard, now)) }
                if count > most || expected > most || expected < 0 && now - began > 90 { reason = .unsupported("Too large for a page.") }
                else if now - heard > silence { reason = .network("The connection was lost.") }
                return reason == nil ? nil : task
            }
            end?.cancel()
        }
    }

    private func keep(_ file: URL, _ http: HTTPURLResponse, _ index: Int) throws {
        let item = lock.withLock { items[index] }
        let type = http.value(forHTTPHeaderField: "Content-Type"), address = http.url ?? item.url
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
        let isPage = [.page, .unsure].contains(item.kind) && type?.lowercased().contains("html") != false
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
            defer { phase = .downloading }
            return phase == .connecting
        }
        if isFirst { onEvent?(.ready(ResourceInfo(finalURL: address, total: nil, mime: nil, dispositionName: nil, etag: nil, lastModified: nil))) }
    }

    private static let readable: Set<String> = Set(Category.defaults.filter { ["pictures", "documents"].contains($0.id) }.flatMap(\.extensions))

    private func discover(_ references: [PageScan.Reference], from page: URL, depth: Int) {
        lock.withLock {
            var known = Dictionary(items.map { ($0.kind, 1) }, uniquingKeysWith: +)
            for r in references where r.instead == nil && places[r.url] == nil && items.count < Self.mostItems {
                if [.link, .frame].contains(r.kind), SiteGrabber.isRisky(r.url) { continue }
                let ext = r.url.pathExtension.lowercased()
                var item = Item(url: r.url, kind: .other, depth: depth, from: page)
                switch r.kind {
                case .link, .frame:
                    let guess = GrabPlan.guess(r.url)
                    if guess == .file { guard Self.readable.contains(ext), plan.mayRead(r.url) else { continue }; break }
                    item.kind = guess == .page || GrabPlan.isPage(r.url) ? .page : .unsure
                    item.depth = depth + (r.kind == .frame ? 0 : 1)
                    guard item.depth <= plan.depth, plan.mayRead(r.url), item.kind == .page || !SiteGrabber.isRisky(r.url, asPage: true), known[item.kind, default: 0] < plan.mostPages else { continue }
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

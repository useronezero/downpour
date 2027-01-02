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
    private static let mostItems = 20_000
    /// Bytes. Nothing that belongs to a page is larger, but a radio station never ends.
    private static let largest: Int64 = 200 << 20

    enum Kind: String, Codable { case page, style, other }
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
    private var task: Task<Void, Never>?
    private var stopping: [() -> Void] = []

    init(spec: RequestSpec, plan: GrabPlan, work: URL, options: EngineOptions, limiters: [RateLimiter]) {
        self.spec = spec; self.plan = plan; self.work = work; self.limiters = limiters
        connections = min(8, options.connections)
        let jar = URLSessionConfiguration.ephemeral.httpCookieStorage
        spec.fill(jar)
        session = URLSession(configuration: .download(jar: jar, proxy: options.proxy, perHost: 6), delegate: SessionGuard(spec), delegateQueue: nil)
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

    func setConnections(_ count: Int) { lock.withLock { connections = max(1, min(8, count)) } }
    func limitChanged() {}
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
            for n in 0..<8 { group.addTask { try await self.keepFetching(n) } }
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
        let item = lock.withLock { items[index] }
        var request = spec.urlRequest(to: item.url)
        request.timeoutInterval = 30
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(item.from.flatMap { RequestSpec.referrer(from: $0, to: item.url) }, forHTTPHeaderField: "Referer")

        var attempt = 0
        while true {
            let watch = Watch(spec)
            let timer = Task {
                let began = monotonicNow()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    watch.look(after: monotonicNow() - began, most: Self.largest)
                }
            }
            defer { timer.cancel() }
            do {
                let (file, response) = try await session.download(for: request, delegate: watch)
                defer { try? FileManager.default.removeItem(at: file) }
                guard let http = response as? HTTPURLResponse else { throw DownloadError.network("Unexpected answer.") }
                guard (200..<300).contains(http.statusCode) else { throw DownloadError.http(http.statusCode) }
                var pause = try keep(file, http, index)
                while pause > 0 { try await Task.sleep(for: .seconds(min(pause, 1))); pause -= 1 }
                return
            } catch {
                try Task.checkCancellation()
                if watch.hasGivenUp { throw DownloadError.unsupported("Too large for a page.") }
                if !Reachability.shared.isOnline {
                    lock.withLock { phase = .offline }
                    while !Reachability.shared.isOnline { try await Task.sleep(for: .milliseconds(500)) }
                    lock.withLock { phase = .downloading }
                    continue
                }
                let e = DownloadError(error)
                attempt += 1
                if e.isPermanent || attempt >= 4 { throw e }
                try await Task.sleep(for: .seconds(pow(2, Double(attempt - 1))))
            }
        }
    }

    /// Ends requests that would never end by themselves.
    private final class Watch: SessionGuard, @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var gaveUp = false
        var hasGivenUp: Bool { lock.withLock { gaveUp } }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { lock.withLock { self.task = task } }

        func look(after seconds: Double, most: Int64) {
            guard let task = lock.withLock({ self.task }) else { return }
            let isEndless = task.countOfBytesExpectedToReceive < 0 && seconds > 90
            guard isEndless || task.countOfBytesReceived > most || task.countOfBytesExpectedToReceive > most else { return }
            lock.withLock { gaveUp = true }
            task.cancel()
        }
    }

    /// Returns how many seconds to wait, to stay within a speed limit.
    private func keep(_ file: URL, _ http: HTTPURLResponse, _ index: Int) throws -> Double {
        let item = lock.withLock { items[index] }
        let type = http.value(forHTTPHeaderField: "Content-Type"), address = http.url ?? item.url
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
        let isPage = item.kind == .page && type?.lowercased().contains("html") != false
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
            received += size
            defer { phase = .downloading }
            return phase == .connecting
        }
        if isFirst { onEvent?(.ready(ResourceInfo(finalURL: address, total: nil, mime: nil, dispositionName: nil, etag: nil, lastModified: nil))) }
        return limiters.map { $0.charge(Int(size)) }.max() ?? 0
    }

    private static let readable: Set<String> = Set(Category.defaults.filter { ["pictures", "documents"].contains($0.id) }.flatMap(\.extensions))

    private func discover(_ references: [PageScan.Reference], from page: URL, depth: Int) {
        lock.withLock {
            for r in references where r.instead == nil && places[r.url] == nil && items.count < Self.mostItems {
                if [.link, .frame].contains(r.kind), SiteGrabber.isRisky(r.url) { continue }
                let ext = r.url.pathExtension.lowercased()
                var item = Item(url: r.url, kind: .other, depth: depth, from: page)
                switch r.kind {
                case .link, .frame:
                    if GrabPlan.isPage(r.url) {
                        item.kind = .page
                        item.depth = depth + (r.kind == .frame ? 0 : 1)
                        guard item.depth <= plan.depth, plan.mayRead(r.url), items.lazy.filter({ $0.kind == .page }).count < plan.mostPages else { continue }
                    } else { guard Self.readable.contains(ext), plan.mayRead(r.url) else { continue } }
                case .style: item.kind = .style
                case .picture, .media, .script: break
                case .other: continue
                }
                places[r.url] = items.count
                waiting.append(items.count)
                items.append(item)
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

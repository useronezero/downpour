import Foundation

public struct Category: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var symbol: String
    public var extensions: [String]
    /// Nil means a folder with the category's name inside the main download folder.
    public var folder: String?

    public init(id: String, name: String, symbol: String, extensions: [String], folder: String? = nil) {
        self.id = id; self.name = name; self.symbol = symbol; self.extensions = extensions; self.folder = folder
    }

    public static let other = Category(id: "other", name: "Other", symbol: "doc", extensions: [])
    public static let defaults: [Category] = [
        Category(id: "video", name: "Video", symbol: "film", extensions: words("mp4 mkv mov avi webm m4v wmv flv mpg mpeg ts m2ts 3gp ogv vob rm rmvb asf")),
        Category(id: "music", name: "Music", symbol: "music.note", extensions: words("mp3 m4a flac wav aac ogg opus wma aiff aif weba alac mid")),
        Category(id: "pictures", name: "Pictures", symbol: "photo", extensions: words("jpg jpeg png gif webp avif heic heif svg bmp tif tiff ico psd raw cr2 cr3 nef arw dng")),
        Category(id: "programs", name: "Programs", symbol: "macwindow", extensions: words("dmg pkg mpkg xip iso img exe msi apk ipa deb rpm appimage jar bin run vsix")),
        Category(id: "compressed", name: "Compressed", symbol: "archivebox", extensions: words("zip rar 7z tar gz tgz bz2 xz zst lz lzma cab arj sit sitx z")),
        Category(id: "documents", name: "Documents", symbol: "doc.text", extensions: words("pdf doc docx xls xlsx ppt pptx txt rtf csv epub mobi azw3 pages numbers key odt ods odp djvu md")),
        other,
    ]
    private static func words(_ s: String) -> [String] { s.split(separator: " ").map(String.init) }
}

/// What to do once there is nothing left to download.
public enum WhenDone: String, Codable, CaseIterable, Sendable { case nothing, open, quit, sleep, shutDown }

public struct Schedule: Codable, Equatable, Hashable, Sendable {
    public var isOn = false
    /// Minutes after midnight.
    public var start = 2 * 60
    public var stop: Int? = 7 * 60
    /// 1 is Sunday, as in Calendar.
    public var days: Set<Int> = [1, 2, 3, 4, 5, 6, 7]
    /// Minutes between runs, until the stop time, or until midnight if there is none. Nil means one run.
    public var every: Int?
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        c.read(.isOn, &isOn); c.read(.start, &start); c.read(.days, &days)
        // Missing means the default, while null means there is none.
        if c.contains(.stop) { stop = try? c.decodeIfPresent(Int.self, forKey: .stop) }
        every = try? c.decodeIfPresent(Int.self, forKey: .every)
    }

    /// When the latest run was due to begin, if that was after `last` and no later than `now`.
    func start(after last: Date, until now: Date, calendar: Calendar = .current) -> Date? {
        latest(until: now, calendar) { day in
            guard let first = Self.time(start, on: day, calendar), first <= now else { return nil }
            guard let every, every > 0, let end = end(of: day, calendar) else { return first }
            let step = Double(every * 60)
            return first.addingTimeInterval(max(0, (min(now, end.addingTimeInterval(-1)).timeIntervalSince(first) / step).rounded(.down)) * step)
        }.flatMap { last < $0 ? $0 : nil }
    }

    /// The same for when it was due to stop.
    func stop(after last: Date, until now: Date, calendar: Calendar = .current) -> Date? {
        stop == nil ? nil : latest(until: now, calendar) { end(of: $0, calendar) }.flatMap { last < $0 ? $0 : nil }
    }

    /// When the next run begins, if that is today or tomorrow.
    func next(after now: Date, calendar: Calendar = .current) -> Date? {
        guard isOn else { return nil }
        // Yesterday's may still be at it.
        for day in [-1, 0, 1].compactMap({ calendar.date(byAdding: .day, value: $0, to: now) }) where days.contains(calendar.component(.weekday, from: day)) {
            guard let first = Self.time(start, on: day, calendar) else { continue }
            if first > now { return first }
            guard let every, every > 0, let end = end(of: day, calendar) else { continue }
            let step = Double(every * 60), run = first.addingTimeInterval(((now.timeIntervalSince(first) / step).rounded(.down) + 1) * step)
            if run < end { return run }
        }
        return nil
    }

    /// The last of these times that isn't still to come. A Mac can have been asleep for days, and a run can belong to the evening before.
    /// - Parameter time: what belongs to the run that begins on this day.
    private func latest(until now: Date, _ calendar: Calendar, _ time: (Date) -> Date?) -> Date? {
        guard isOn else { return nil }
        for back in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: -back, to: now), days.contains(calendar.component(.weekday, from: day)), let t = time(day), t <= now else { continue }
            return t
        }
        return nil
    }

    /// When the run that begins on this day is over. With a stop time that isn't later than the start, that is on the day after it.
    private func end(of day: Date, _ calendar: Calendar) -> Date? {
        let next = calendar.date(byAdding: .day, value: 1, to: day) ?? day
        return stop.map { Self.time($0, on: $0 > start ? day : next, calendar) } ?? calendar.startOfDay(for: next)
    }

    private static func time(_ minutes: Int, on day: Date, _ calendar: Calendar) -> Date? {
        calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day)
    }
}

/// Downloads that wait their turn, and when that is.
public struct Queue: Codable, Equatable, Hashable, Identifiable, Sendable {
    public static let main = "main"
    public var id = UUID().uuidString
    public var name: String
    /// How many run at the same time.
    public var maxActive = 4
    /// How often a failed download goes back to the end of the queue before it is given up.
    public var retries = 3
    public var schedule = Schedule()
    public var after = WhenDone.nothing
    /// The file or app to open, for `WhenDone.open`.
    public var opens: String?
    /// Every run also checks finished files, and fetches those that have changed on the server.
    public var keepsUpToDate = false

    public init(id: String = UUID().uuidString, name: String) { self.id = id; self.name = name }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id), name: try c.decode(String.self, forKey: .name))
        c.read(.maxActive, &maxActive); c.read(.retries, &retries); c.read(.schedule, &schedule); c.read(.after, &after)
        c.read(.keepsUpToDate, &keepsUpToDate)
        opens = try? c.decodeIfPresent(String.self, forKey: .opens)
    }
}

/// For connections that slow down or cost extra after a certain amount of data.
public struct Quota: Codable, Equatable, Sendable {
    public var isOn = false
    public var bytes: Int64 = 10_000_000_000
    public var hours = 24
    public init() {}
}

/// A site that works best with its own number of connections.
public struct SiteRule: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var host: String
    public var connections: Int
    public init(host: String, connections: Int) { self.host = host; self.connections = connections }

    func covers(_ name: String) -> Bool {
        let host = host.lowercased(), name = name.lowercased()
        return !host.isEmpty && (name == host || name.hasSuffix("." + host))
    }
}

extension KeyedDecodingContainer {
    /// Keeps the current value when a setting is missing or unreadable, so files written by older and
    /// newer versions still open.
    func read<T: Decodable>(_ key: Key, _ target: inout T) { if let v = try? decodeIfPresent(T.self, forKey: key) { target = v } }
}

public struct Settings: Codable, Equatable, Sendable {
    public var connections = 16
    public var sites: [SiteRule] = []
    public var queues = [Queue(id: Queue.main, name: "Main queue")]
    public var folder: String
    public var sortByCategory = true
    public var categories = Category.defaults

    public var askBeforeDownload = true
    public var showProgressWindow = true
    public var showCompleteWindow = true
    public var playSound = true
    public var showMenuBarIcon = true
    public var showDropTarget = false
    public var resumeAtLaunch = true
    /// Whether the file goes to the Trash when its download is deleted from the list. Nil: that is asked each time.
    public var deletesFiles: Bool?
    /// Whether the Mac stays awake until everything has been downloaded.
    public var staysAwake = true
    /// Even with its lid closed, as long as it is plugged in.
    public var staysAwakeClosed = false
    /// Whether it is put to sleep after that, unless somebody is using it.
    public var sleepsWhenDone = false
    /// Whether a small card offers what could be downloaded as soon as it is copied. On for new users only, see below.
    public var watchClipboard = true
    public var checkForUpdates = true
    /// Whether yt-dlp may be renewed on its own.
    public var updatesEngine = true
    /// The link services, in the order in which they are asked.
    public var services = ServiceChoice.complete([])
    /// Whether a .torrent file goes to one of them, instead of being saved.
    public var sendsTorrents = true
    /// Whether a click on a link to a file host goes to Downpour, if one of them can fetch it.
    public var catchesHosts = true
    /// A program that gets the path of every finished file, such as a virus scanner.
    public var script: String?

    public var limitOn = false
    /// Bytes per second.
    public var limit: Int64 = 2_000_000
    public var quota = Quota()
    public var proxy: ProxySettings?

    public var captureOn = true
    public var captureVideo = true
    /// Bytes. Smaller files are left to the browser.
    public var captureMinimum: Int64 = 0
    public var skipHosts: [String] = []
    /// Pictures and pages are usually being looked at or saved one by one, so the browser keeps them.
    public var skipExtensions = ["htm", "html", "mhtml"]

    public init() {
        folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? NSHomeDirectory() + "/Downloads"
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Whoever has settings from before there was this one hasn't asked for it.
        watchClipboard = false
        c.read(.connections, &connections); c.read(.sites, &sites); c.read(.queues, &queues); c.read(.folder, &folder)
        c.read(.sortByCategory, &sortByCategory); c.read(.categories, &categories); c.read(.askBeforeDownload, &askBeforeDownload)
        c.read(.showProgressWindow, &showProgressWindow); c.read(.showCompleteWindow, &showCompleteWindow); c.read(.playSound, &playSound)
        c.read(.showMenuBarIcon, &showMenuBarIcon); c.read(.showDropTarget, &showDropTarget); c.read(.resumeAtLaunch, &resumeAtLaunch); c.read(.watchClipboard, &watchClipboard)
        c.read(.staysAwake, &staysAwake); c.read(.staysAwakeClosed, &staysAwakeClosed); c.read(.sleepsWhenDone, &sleepsWhenDone)
        c.read(.checkForUpdates, &checkForUpdates); c.read(.updatesEngine, &updatesEngine); c.read(.services, &services); c.read(.sendsTorrents, &sendsTorrents); c.read(.catchesHosts, &catchesHosts); c.read(.limitOn, &limitOn); c.read(.limit, &limit); c.read(.quota, &quota)
        c.read(.captureOn, &captureOn); c.read(.captureVideo, &captureVideo); c.read(.captureMinimum, &captureMinimum)
        c.read(.skipHosts, &skipHosts); c.read(.skipExtensions, &skipExtensions)
        script = try? c.decodeIfPresent(String.self, forKey: .script); deletesFiles = try? c.decodeIfPresent(Bool.self, forKey: .deletesFiles)
        proxy = try? c.decodeIfPresent(ProxySettings.self, forKey: .proxy)
        services = ServiceChoice.complete(services)
        // What had been written there as "https://example.com/" or ".zip" was kept like that, and had no effect.
        for i in sites.indices { sites[i].host = Self.host(in: sites[i].host) }
        skipHosts = skipHosts.map(Self.host).filter { !$0.isEmpty }; skipExtensions = Self.types(in: skipExtensions.joined(separator: " "))
        if let host = proxy?.host { proxy?.understand(host) }
        if categories.isEmpty { categories = Category.defaults }
        // The one from before had a dot on it that looked like a message waiting.
        for i in categories.indices where categories[i].id == "programs" && categories[i].symbol == "app.badge" { categories[i].symbol = "macwindow" }
        if !categories.contains(where: { $0.id == Category.other.id }) { categories.append(.other) }
        if !queues.contains(where: { $0.id == Queue.main }) { queues.insert(Queue(id: Queue.main, name: "Main queue"), at: 0) }
    }

    // MARK: What somebody has written

    /// The websites in it. Some copy the address of a page, and others write "*.example.com" for everything that belongs to a site. Each name stands for all of
    /// that anyway, and so that "www.example.com" does as well, it goes without the "www.".
    public static func websites(in text: String) -> [String] {
        unique(text.split { $0.isWhitespace || $0 == "," || $0 == ";" }.map { let name = host(in: String($0)); return name.hasPrefix("www.") ? String(name.dropFirst(4)) : name })
    }

    /// The types of files: "zip", ".zip" and "*.zip" are all the same.
    public static func types(in text: String) -> [String] { unique(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)) }

    /// The name of a website the way browsers say it, with nothing around it. Empty if there is none that any site could have.
    private static func host(in word: String) -> String {
        var name = (URLComponents(string: word.contains("://") ? word : "https://" + word)?.encodedHost ?? word).lowercased()
        while name.hasPrefix(".") || name.hasPrefix("*.") { name.removeFirst() }
        while name.hasSuffix(".") { name.removeLast() }
        return name.contains("*") ? "" : name
    }

    private static func unique(_ words: [String]) -> [String] { var seen = Set([""]); return words.filter { seen.insert($0).inserted } }

    // MARK: Queues

    /// The queue with this name tag, or the main one if it has been deleted.
    public func queue(_ id: String) -> Queue { queues.first { $0.id == id } ?? queues[0] }
    public mutating func change(queue id: String, _ body: (inout Queue) -> Void) {
        if let i = queues.firstIndex(where: { $0.id == id }) { body(&queues[i]) }
    }

    // MARK: Sites

    /// How many connections to use for a host. The most specific rule wins.
    public func connections(for host: String?) -> Int {
        guard let host else { return connections }
        return sites.filter { $0.covers(host) }.max { $0.host.count < $1.host.count }?.connections ?? connections
    }

    // MARK: Types

    public func category(for name: String) -> Category {
        let ext = FileNaming.fileType(of: name)
        return categories.first { $0.extensions.contains(ext) } ?? categories.first { $0.id == Category.other.id } ?? .other
    }

    public func category(id: String) -> Category { categories.first { $0.id == id } ?? .other }

    public func folder(for category: Category) -> URL {
        if let custom = category.folder { return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true) }
        let base = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true)
        return sortByCategory && category.id != Category.other.id ? base.appendingPathComponent(category.name, isDirectory: true) : base
    }
}

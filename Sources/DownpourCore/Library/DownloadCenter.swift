import Foundation
import Observation
import os
import UniformTypeIdentifiers

/// Owns every download: starts, stops, queues and remembers them.
@MainActor @Observable
public final class DownloadCenter {
    public private(set) var downloads: [Download] = []
    /// The queues that are at work.
    public private(set) var runningQueues = Set<String>() { didSet { if runningQueues != oldValue { dirty = true; quiet.formIntersection(runningQueues.union(pausedQueues)) } } }
    public private(set) var speed: Double = 0
    /// Total speed over the last minute and a half, oldest first.
    public private(set) var history: [Double] = []
    /// Set once the data limit has been used up: when downloading goes on.
    public private(set) var dataLimitUntil: Date?
    public private(set) var wakefulness = Wakefulness.asUsual
    public var settings: Settings { didSet { if settings != oldValue { settingsChanged(from: oldValue) } } }

    // The app hangs its windows, sounds and notifications on these.
    @ObservationIgnored public var onReady: ((Download, ResourceInfo) -> Void)?
    @ObservationIgnored public var onFinished: ((Download) -> Void)?
    @ObservationIgnored public var onFailed: ((Download, DownloadError) -> Void)?
    @ObservationIgnored public var onQueueDone: ((Queue) -> Void)?
    @ObservationIgnored public var onAdded: (([Download]) -> Void)?
    /// What was started together has come to its end: what a queue has worked through, or a few files that the user has chosen at once.
    /// Without a queue for those.
    @ObservationIgnored public var onBatchDone: ((_ arrived: [Download], _ failed: [Download], Queue?) -> Void)?
    /// Everything is done, and the user wanted this to happen next: quit, sleep or shut down.
    @ObservationIgnored public var onAllDone: ((WhenDone) -> Void)?
    /// Everything is done, and the user hasn't asked for anything in particular to happen next.
    @ObservationIgnored public var onNothingLeft: (() -> Void)?
    /// What the user wanted in another folder isn't there, and why. All that were chosen together come together. Without a reason, it hasn't been where it
    /// was saved for a while.
    @ObservationIgnored public var onUnmoved: (([(download: Download, why: String?)]) -> Void)?
    @ObservationIgnored public var onOpen: ((URL) -> Void)?
    @ObservationIgnored public var onSettings: ((Settings) -> Void)?
    /// Looks up a saved login for a server.
    @ObservationIgnored public var credentials: ((Site) -> (user: String, password: String)?)?
    /// Looks up the user's key for a link service.
    @ObservationIgnored public var serviceKey: (@Sendable (ServiceID) throws -> String?)? { didSet { useServices() } }
    /// Knows which link service can fetch what.
    @ObservationIgnored public let desk: ServiceDesk
    /// How files are thrown away. The tests have a bin of their own.
    @ObservationIgnored package var trash: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    @ObservationIgnored private let home: URL
    @ObservationIgnored private let limiter = RateLimiter()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var activity: (options: ProcessInfo.ActivityOptions, reason: String, token: NSObjectProtocol)?
    @ObservationIgnored var power: () -> PowerSource = { .current }
    /// Whether anybody can see a window. If not, only the menu bar and the Dock have to be kept up to date, once a second.
    @ObservationIgnored public var isWatched = true
    @ObservationIgnored private var dirty = false
    /// Something has arrived since the list was last saved.
    @ObservationIgnored private var isMoving = false
    @ObservationIgnored private var ticks = 0
    /// The queues that "Pause all" stopped. The buttons depend on it.
    private var pausedQueues = Set<String>()
    /// What ran outside of a queue when "Pause all" stopped it, and what it has left behind in queues that have gone on for others since.
    @ObservationIgnored private var pausedTogether = Set<UUID>()
    /// What is there for later, in queues that are only at work for others.
    @ObservationIgnored private var parked = Set<UUID>()
    /// What was in a queue until somebody paused it.
    @ObservationIgnored private var taken = Set<UUID>()
    /// What was still running when its queue was stopped, because it would have to begin again.
    @ObservationIgnored private var spared = Set<UUID>()
    /// How many finished files each queue is checking for changes.
    @ObservationIgnored private var checking: [String: Int] = [:]
    @ObservationIgnored private var farewell: WhenDone?
    /// Which queue wanted that, if it was one.
    @ObservationIgnored private var farewellQueue: String?
    /// The same while it waits for somebody who has paused or stopped the last ones, which those were, and when that was.
    @ObservationIgnored private var calledOff: (action: WhenDone, queue: String?, ids: Set<UUID>, at: Date)?
    /// Something has come to its end since there was last nothing to do, and not because somebody stopped it.
    @ObservationIgnored private var hasEnded = false
    /// Queues that have downloaded something since they were started.
    @ObservationIgnored private var busyQueues = Set<String>()
    /// When each queue was started, and when each server last had an answer for somebody.
    @ObservationIgnored private var starts: [String: Double] = [:]
    @ObservationIgnored private var answers: [Site?: Double] = [:]
    /// Some are only waiting because there was nobody to be reached.
    @ObservationIgnored private var isCut = false
    /// A server that only has so many places for one visitor.
    private struct Crowd {
        /// How many of ours are in there, and when somebody last was.
        var count = 0, seen = 0.0
        /// When the next one may ask, and how long the others wait if there is no place for that one either.
        var next = 0.0, pause = 0.0
        /// While nobody is in there, they ask one by one. Otherwise it could be the others again.
        var isAsked = false
    }
    @ObservationIgnored private var crowds: [Site: Crowd] = [:]
    /// Servers that have turned away some of the connections that one of ours wanted. So these count them.
    @ObservationIgnored private var counting = Set<Site>()
    /// Who was last let in by each server, or has last left it, and when.
    @ObservationIgnored private var entries: [Site: (id: UUID, at: Double)] = [:]
    /// Those that were turned away, perhaps only because of others, and what the server said. They have no job until they ask again.
    @ObservationIgnored private var turnedAway: [UUID: DownloadError] = [:]
    /// Those that couldn't be saved, perhaps only because their disk is gone, what was said then, and when that was. They have no job until it is clear.
    @ObservationIgnored private var unsaved: [UUID: (error: DownloadError, at: Double)] = [:]
    /// Since when a queue has had nothing to do but to wait for a disk.
    @ObservationIgnored private var stranded: [String: Double] = [:]
    /// Queues that only go on because a disk is there again. Nobody has started them, so nothing follows from that.
    @ObservationIgnored private var quiet = Set<String>()
    /// For how long a disk may be away before somebody has to know.
    @ObservationIgnored var diskPatience: TimeInterval = 10
    /// Downloads that were started together. All of them end with one message, and not each with its own.
    private struct Batch { var queue: String?; var ids: Set<UUID> }
    @ObservationIgnored private var batches: [Batch] = []
    @ObservationIgnored private var queuesToAdvance = Set<String>()
    /// Downloads whose last job is still putting its things away, whether to go on after that, and what else
    /// is waiting for it.
    @ObservationIgnored private var stopping: [UUID: (goesOn: Bool, next: [@MainActor () -> Void])] = [:]
    @ObservationIgnored private var data = DataUse()
    @ObservationIgnored var retryDelay: TimeInterval = 30
    /// For how long the Mac waits for something that gets nowhere. TorBox only looks every three hours whose turn it is.
    @ObservationIgnored var patience: TimeInterval = 4 * 3600
    /// For how long a queue goes on trying while nobody can be reached. Downloads outside of queues do that for as long.
    @ObservationIgnored var longestCut: TimeInterval = 3600
    @ObservationIgnored private var lastSave = Date.distantPast
    @ObservationIgnored private var lastScheduleCheck = Date()
    /// For schedules. The tests don't wait until two at night.
    @ObservationIgnored var clock: () -> Date = { Date() } { didSet { lastScheduleCheck = clock() } }
    /// Downloads waiting for the browser to hand over a new link to the same file.
    @ObservationIgnored private var awaitingLink: [UUID: Date] = [:]

    /// - Parameter startsWorking: false to only show what there is, until `startWorking` is called. Two copies of
    ///   the app must not work on the same files.
    public init(home: URL? = nil, startsWorking: Bool = true, desk: ServiceDesk? = nil) {
        self.home = home ?? Self.defaultHome
        self.desk = desk ?? ServiceDesk(home: self.home)
        _ = Self.moreOpenFiles
        try? FileManager.default.createDirectory(at: self.home.appendingPathComponent("State"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let decoder = JSONDecoder()
        var chosen = (try? Data(contentsOf: self.home.appendingPathComponent("settings.json"))).flatMap { try? decoder.decode(Settings.self, from: $0) }
        if chosen == nil {
            chosen = Settings()
            // Whoever has a list, but has never changed a setting, isn't new, and hasn't asked for anything to look at what they copy.
            if FileManager.default.fileExists(atPath: self.home.appendingPathComponent("downloads.json").path) { chosen!.watchClipboard = false }
        }
        settings = chosen!
        if let data = try? Data(contentsOf: self.home.appendingPathComponent("downloads.json")) {
            if let records = try? decoder.decode([Record].self, from: data) {
                downloads = records.map(Download.init)
                busyBefore = Set(downloads.filter { $0.record.inQueue && ($0.status == .running || $0.record.waitsForData) }.map(\.record.queue))
                catchUp()
            } else {
                // Never lose the list to a damaged file: set it aside.
                try? data.write(to: self.home.appendingPathComponent("downloads-unreadable.json"))
            }
        } else {
            // Nor to one that is there, but closed to us. Usually, there is just none yet.
            try? FileManager.default.moveItem(at: self.home.appendingPathComponent("downloads.json"), to: self.home.appendingPathComponent("downloads-unreadable.json"))
        }
        // If the settings couldn't be read, their queues are gone. What waits in one that doesn't exist would be shown nowhere.
        for d in downloads where !settings.queues.contains(where: { $0.id == d.record.queue }) { d.record.queue = Queue.main }
        // Older versions have forgotten that these belong to a queue. In the main one, nobody can tell them from what was never in any.
        for d in downloads where !d.record.inQueue && !d.record.comesBack && d.record.queue != Queue.main { if d.status == .finished { d.record.inQueue = true } else { d.record.comesBack = true } }
        limiter.limit = settings.limitOn ? settings.limit : 0
        ProxySettings.current = settings.proxy
        if let saved = (try? Data(contentsOf: self.home.appendingPathComponent("data-use.json"))).flatMap({ try? decoder.decode(DataUse.self, from: $0) }) { data = saved }
        if settings.quota.isOn, data.used >= settings.quota.bytes, data.ends(settings.quota) > Date() { dataLimitUntil = data.ends(settings.quota) }

        interrupted = downloads.filter { $0.status == .running || $0.record.waitsForData }
        interrupted.forEach { $0.record.status = $0.record.inQueue ? .queued : .paused }
        if startsWorking { DispatchQueue.main.async { MainActor.assumeIsolated { self.startWorking() } } }
    }

    @ObservationIgnored private var interrupted: [Download] = []
    /// The queues that something was running in, although that may have arrived since.
    @ObservationIgnored private var busyBefore = Set<String>()

    /// Takes up what was going on when the app was last closed.
    public func startWorking() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common) // keeps updating while a menu is open or a window is resized
        timer = t
        // With a list, somebody who has never changed a setting no longer looks like a new user. What they have now is to stay.
        if !FileManager.default.fileExists(atPath: home.appendingPathComponent("settings.json").path) { write(settings, to: "settings.json") }
        clearStreams()
        // Complete, but the app was closed before they had been put in their place.
        downloads.filter { $0.status == .finished && $0.record.ready != nil }.forEach(settle)
        let list = interrupted, notes = (try? Data(contentsOf: home.appendingPathComponent("queues.json"))).flatMap { try? JSONDecoder().decode(QueueNotes.self, from: $0) }
        interrupted = []
        // What was due while Downpour was closed counts as if the Mac had been asleep.
        if let notes {
            let known = downloads.map(\.id)
            (lastScheduleCheck, pausedQueues) = (min(notes.checked, clock()), notes.paused)
            (parked, taken, spared) = (notes.parked.intersection(known), notes.taken.intersection(known), notes.spared.intersection(known))
        }
        let over = Set(settings.queues.filter { isDue($0) == false }.map(\.id))
        checkSchedules()
        // Older versions haven't noted down which queues were at work.
        let atWork = notes?.running ?? busyBefore, goOn = atWork.subtracting(over)
        // The limit that they were waiting for is over. What has to begin again still does that one after the other, if it goes on by itself at all.
        func takesTurns(_ d: Download) -> Bool { settings.resumeAtLaunch && d.resumable == false && (isOnItsOwn(d, atWork.union(over)) || goOn.contains(d.record.queue)) }
        if dataLimitUntil == nil { for d in list where d.record.waitsForData && !takesTurns(d) { d.record.waitsForData = false } }
        guard settings.resumeAtLaunch else { return pausedQueues.formUnion(goOn.subtracting(runningQueues)) }
        for d in list where isOnItsOwn(d, atWork.union(over)) && (dataLimitUntil != nil || !isHeldBack(d)) { begin(d) }
        goOn.forEach(run)
        // These go on as soon as their disk is there.
        for d in downloads where d.status == .failed { if let disk = Self.disk(of: place(of: d)), d.record.error == Self.isAway(disk) { d.missingDisk = disk } }
    }

    /// Whether it goes on by itself, and not when its queue does. Somebody can have started one by hand while its queue wasn't at work. But what was only
    /// left running there begins again with its queue.
    private func isOnItsOwn(_ d: Download, _ atWork: Set<String>) -> Bool { !d.record.inQueue || !atWork.contains(d.record.queue) && !spared.contains(d.id) }

    /// What the queues were doing when the list was last saved.
    private struct QueueNotes: Codable {
        /// Up to when everything has been done that was due.
        var checked: Date
        var running, paused: Set<String>, parked, taken, spared: Set<UUID>
    }

    /// Videos arrive in folders that nobody gets to see, and what has arrived of each file is noted down, with its address. Some of
    /// that can belong to nothing in the list, such as a video that the user was still being asked about when the app crashed.
    private func clearStreams() {
        let leftovers = leftovers
        DispatchQueue.global(qos: .utility).async { leftovers.halves.forEach { try? FileManager.default.removeItem(at: $0) }; leftovers.works.forEach(Self.clear) }
        markWhatIsThere()
        if !noted.isEmpty { dirty = true }
        let known = Set(downloads.flatMap { [$0.record.part.lastPathComponent, state($0).lastPathComponent] })
        // What was in a list that couldn't be read may still be wanted.
        guard !FileManager.default.fileExists(atPath: home.appendingPathComponent("downloads-unreadable.json").path) else { return }
        let lost = ["Streams", "State"].map(home.appendingPathComponent).flatMap { folder in ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !known.contains($0) }.map(folder.appendingPathComponent) }
        DispatchQueue.global(qos: .utility).async { lost.forEach { try? FileManager.default.removeItem(at: $0) } }
    }

    /// Where something that is complete is going. That is noted down first, because the list is only saved every now and then. If the app ended without a
    /// word, everything that had just arrived would be fetched again. It takes the place of the note on what has come so far, which nobody needs any more.
    private struct Way: Codable {
        var from: URL, to: URL
        func note(at place: URL) { try? JSONEncoder().encode(self).write(to: place, options: .atomic) }
    }
    /// Those with such a note that the list knows more about. Once that is saved, they can go.
    @ObservationIgnored private var noted = Set<UUID>()
    /// What a crash has left behind: half copies on other disks, and the folders of what has arrived.
    @ObservationIgnored private var leftovers: (halves: [URL], works: [URL]) = ([], [])
    /// What was found in its place. Up to version 1.4.0, it was only marked there, and the app may have ended before that.
    @ObservationIgnored private var found: [(file: URL, source: URL, page: URL?)] = []
    private func markWhatIsThere() {
        let list = found
        found = []
        DispatchQueue.global(qos: .userInitiated).async { for f in list { Provenance.mark(f.file, source: f.source, page: f.page, onlyIfMissing: true) } }
    }

    /// Finds out what had become of them when the app ended without a word. Nothing is changed on the disk here, because another copy of the app may be
    /// running.
    private func catchUp() {
        let notes = Set((try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("State").path)) ?? [])
        for d in downloads where notes.contains(state(d).lastPathComponent) {
            guard let way = (try? Data(contentsOf: state(d))).flatMap({ try? JSONDecoder().decode(Way.self, from: $0) }) else { continue }
            noted.insert(d.id)
            if !FileManager.default.fileExists(atPath: way.from.path), Self.isDiskThere(way.from) {
                hasArrived(d, at: way.to)
                if d.record.source != nil { leftovers.works.append(d.record.part) }
            } else if d.status != .finished || d.record.ready != nil {
                // It has still to go there, and that begins again.
                (d.record.status, d.record.ready, d.record.error) = (.finished, way.from, nil)
            } else {
                // Somebody wanted to have it somewhere else. It just stays where it is.
                leftovers.halves.append(Self.onTheWay(to: way.to, d.id))
            }
        }
    }

    /// It is in its place, although nobody has noted that down.
    private func hasArrived(_ d: Download, at target: URL) {
        let size = isFolder(target) ? Self.size(ofFolder: target) : SavedFile(target)?.size
        if let size { d.record.total = size; d.record.received = size }
        d.record.status = .finished
        d.record.finished = d.record.finished ?? Date()
        d.record.error = nil
        d.record.after = .nothing
        d.record.folder = target.deletingLastPathComponent()
        found.append((target, d.record.request.url, d.record.page ?? d.record.request.referrer.flatMap(URL.init(string:))))
        put(d, target, SavedFile(target))
        comeBack(d)
    }
    private func comeBack(_ d: Download) { if d.record.comesBack { (d.record.inQueue, d.record.comesBack) = (true, false) } }

    /// Every connection and every unfinished file counts as an open file, and macOS allows an app only 256 of
    /// them unless it asks for more.
    private nonisolated static let moreOpenFiles: Void = {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < 10_240 else { return }
        limit.rlim_cur = min(10_240, limit.rlim_max)
        setrlimit(RLIMIT_NOFILE, &limit)
    }()

    public nonisolated static var defaultHome: URL {
        if let custom = ProcessInfo.processInfo.environment["DOWNPOUR_HOME"] { return URL(fileURLWithPath: custom, isDirectory: true) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Downpour", isDirectory: true)
    }

    public subscript(id: UUID) -> Download? { downloads.first { $0.id == id } }
    /// Everything the user has agreed to.
    public var visible: [Download] { downloads.filter { !$0.isProvisional } }
    public var active: [Download] { downloads.filter { $0.isRunning && !$0.isProvisional } }

    // MARK: - Adding

    public struct Offer: Sendable {
        public var request: RequestSpec
        public var name: String?
        public var size: Int64?
        public var source: MediaSource?
        public var page: URL?
        /// Where to save it, if not in the folder for its type.
        public var folder: URL?
        /// See `Record`.
        public var needsTitle: Bool
        /// Whether a link service may get it. Not if the browser already has the file itself at this address.
        public var mayUseService = true
        /// The contents of a .torrent file, for a link service.
        public var torrent: Data?
        public init(request: RequestSpec, name: String? = nil, size: Int64? = nil, source: MediaSource? = nil, page: URL? = nil, folder: URL? = nil, needsTitle: Bool = false, torrent: Data? = nil) {
            self.torrent = torrent
            self.request = request; self.name = name; self.size = size; self.source = source; self.page = page; self.folder = folder; self.needsTitle = needsTitle
        }
    }

    /// - Parameter provisional: start fetching, but keep it out of the list until `confirm`.
    @discardableResult
    public func add(_ offer: Offer, provisional: Bool = false) -> Download {
        var taken = parts, numbers: [String: Int] = [:]
        let d = make(offer, &taken, &numbers)
        d.isProvisional = provisional
        // Whoever is being asked about a torrent can also say which of its files they want.
        if provisional, case .service(var order) = d.record.source, order.isTorrent { order.asksForFiles = true; d.record.source = .service(order: order) }
        downloads.append(d)
        dirty = true
        onAdded?([d])
        return d
    }

    /// Many at once, which is a lot quicker than one by one.
    public func add(_ offers: [Offer]) -> [Download] {
        var taken = parts, numbers: [String: Int] = [:]
        let list = offers.map { make($0, &taken, &numbers) }
        downloads += list
        dirty = true
        onAdded?(list)
        return list
    }

    /// - Parameter numbers: How far the numbers behind each name have got, in each folder.
    private func make(_ offer: Offer, _ taken: inout Set<String>, _ numbers: inout [String: Int]) -> Download {
        let name = (offer.name ?? offer.request.url.magnetName).map(FileNaming.sanitize) ?? (offer.request.url.isMagnet ? "Torrent" : FileNaming.name(disposition: nil, url: offer.request.url, mime: nil))
        let category = settings.category(for: name)
        let folder = offer.folder ?? settings.folder(for: category)
        let id = UUID()
        var request = offer.request, source = offer.source
        // First of all: a login in the address is for the server, and not for a service or the list.
        request.separateLogin()
        if source == nil {
            if offer.torrent != nil { source = .service(order: ServiceOrder(.torrentFile)) }
            // Without a service, it says that this takes one.
            else if request.url.isMagnet { source = .service(order: ServiceOrder(.magnet(request.url))) }
            else if offer.mayUseService { source = desk.order(for: request.url).map { .service(order: $0) } }
        }
        if case .site(var plan) = source { plan.start = plan.start.separated.url; source = .site(plan: plan) }
        var record = Record(id: id, request: request, source: source, page: offer.page?.separated.url, name: name, folder: folder, category: category.id, part: folder)
        record.part = source.map { work(id, for: $0, in: folder) } ?? freePart(name, in: folder, taken, from: &numbers[folder.path + "/" + name, default: 0])
        taken.insert(record.part.path.lowercased())
        if let torrent = offer.torrent { keep(torrent, in: record.part) }
        record.total = offer.size
        record.needsTitle = offer.needsTitle
        return Download(record)
    }

    /// Where something that isn't simply a file keeps its things until it is complete. What a service gets can be larger than the room on
    /// the startup disk, so that is on the disk where it is meant to be.
    private func work(_ id: UUID, for source: MediaSource, in folder: URL) -> URL {
        if case .service = source, Self.volume(folder) != Self.volume(home) { return folder.appendingPathComponent(".\(id.uuidString).downpour", isDirectory: true) }
        return home.appendingPathComponent("Streams/\(id.uuidString)", isDirectory: true)
    }

    private func keep(_ torrent: Data, in work: URL) {
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try? torrent.write(to: ServiceDownload.torrentFile(in: work), options: .atomic)
    }

    /// Where unfinished files are, ignoring case, as Mac disks do.
    private var parts: Set<String> { Set(downloads.map { $0.record.part.path.lowercased() }) }

    /// Where an unfinished file can live without getting in the way of another one, finished or not.
    private func freePart(_ name: String, in folder: URL) -> URL {
        var number = 0
        return freePart(name, in: folder, parts, from: &number)
    }

    private func freePart(_ name: String, in folder: URL, _ taken: Set<String>, from number: inout Int) -> URL {
        FileNaming.unique(name + ".downpour", in: folder, from: &number) { taken.contains($0.path.lowercased()) }
    }

    /// Something already in the list that came from the same address.
    public func twin(of d: Download) -> Download? {
        func kind(_ d: Download) -> MediaSource? { if case .service(let order) = d.record.source { .service(order: ServiceOrder(order.what)) } else { d.record.source } }
        return downloads.last { $0 !== d && !$0.isProvisional && $0.record.request.url == d.record.request.url && kind($0) == kind(d) }
    }

    /// What a download will be called if somebody types this. It keeps its type, unless they have typed another.
    public func name(of d: Download, typed: String) -> String {
        // Once a link service has said that there is only one file, that one says what it is.
        if let only = d.contents.first, d.contents.count == 1, typed != d.record.name { return FileNaming.renaming((only.path as NSString).lastPathComponent, to: typed, types: settings.categories) }
        // A torrent, a website and a choice out of a ZIP can all be folders, where a dot means nothing.
        return d.record.source?.isVideo == false ? FileNaming.flat(typed) : FileNaming.renaming(d.record.name, to: typed, types: settings.categories)
    }

    /// The user agreed to a provisional download, perhaps with changes.
    /// - Parameters:
    ///   - queue: the queue to wait in, for "Download later".
    ///   - files: which files of a torrent they want, by their paths. Nil for all of them.
    public func confirm(_ d: Download, name: String, folder: URL, later: Bool, queue: String = Queue.main, files: [String]? = nil) {
        d.isProvisional = false
        if case .service(var order) = d.record.source {
            order.files = files
            order.asksForFiles = false
            d.record.source = .service(order: order)
            (d.job as? ServiceDownload)?.decide(files)
        }
        let isElsewhere = isOnAnotherDisk(d, than: folder) && !isWellUnderWay(d, stops: later)
        // Until the server has answered, there is only the link to go by, and that may not say what kind of file it is.
        if d.record.source == nil, d.record.version == nil, name != d.record.name, nameIsGuess(d) { d.typed = name }
        d.record.name = FileNaming.sanitize(self.name(of: d, typed: name))
        d.record.needsTitle = false
        d.record.folder = folder
        d.record.category = settings.category(for: d.record.name).id
        dirty = true
        if d.status == .finished { return settle(d) } // it was quicker than the user
        if isElsewhere { takeAlong(d, to: folder) { [self] in if later { enqueue([d], to: queue) } else { begin(d) } } }
        else if later {
            if d.status == .running { halt(d) { [self] in enqueue([d], to: queue) } } else { enqueue([d], to: queue) }
        } else if d.status != .running { begin(d) }
    }

    /// Where there is no room for a file, or nothing can be saved, another folder may do.
    public func begin(_ d: Download, in folder: URL) {
        guard d.record.source == nil || d.record.ready != nil else { return }
        // It was on a disk that has gone.
        if d.record.source == nil, let file = d.record.ready, !FileManager.default.fileExists(atPath: file.path) { d.record.ready = nil }
        // What is complete only has to be put there.
        let isElsewhere = d.record.ready == nil && isOnAnotherDisk(d, than: folder)
        d.record.folder = folder
        dirty = true
        if isElsewhere { takeAlong(d, to: folder) { [self] in begin(d) } } else { begin(d) }
    }

    /// Whether it is under way on another disk than the one where it is meant to be now.
    private func isOnAnotherDisk(_ d: Download, than folder: URL) -> Bool {
        // Where nothing could be saved, nothing will be, although it may be on the same disk. That is where the unfinished file is, whatever folder has been chosen since.
        if d.record.source == nil, d.status == .failed, case .cannotWrite? = d.record.error { return !grows(d, in: folder) }
        // The disk that is full is the one with the unfinished file on it, whatever folder has been chosen since.
        return d.growsInItsFolder && Self.volume(folder) != Self.volume(d.record.source == nil && d.lacksRoom != nil ? d.record.part : d.record.folder)
    }

    /// Whether it is less trouble to copy the whole file at the end than to fetch again what has arrived, if the link works a second time at all. A server
    /// that only sends it from the beginning may have to make it anew. What a link service gets isn't fetched again but taken along, and everything else
    /// waits for that. Where nothing more can be saved, there is no choice.
    private func isWellUnderWay(_ d: Download, stops: Bool) -> Bool {
        if case .cannotWrite? = d.record.error { return false }
        if d.lacksRoom != nil { return false }
        if d.resumable == false { return d.isRunning && !stops }
        // Otherwise this disk would need room for all of it as well, and whether there is enough on the other one would only show in the end.
        let tenth = d.total.map { $0 / 10 }
        return d.received > (d.record.source == nil ? tenth ?? 500_000_000 : min(50_000_000, tenth ?? .max))
    }

    /// Finishing on another disk would mean copying the whole file at the end, so it goes there now.
    private func takeAlong(_ d: Download, to folder: URL, then next: @escaping @MainActor () -> Void) {
        let old = d.record.part, source = d.record.source
        halt(d) { [self] in
            if let source {
                let new = work(d.id, for: source, in: folder)
                try? FileManager.default.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
                // Little has arrived by now. If it can't be moved, it stays where it is.
                if (try? FileManager.default.moveItem(at: old, to: new)) != nil { d.record.part = new }
            } else {
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.removeItem(at: state(d))
                d.record.received = 0
                d.record.part = freePart(d.record.name, in: folder)
            }
            next()
        }
    }

    /// Whether the unfinished file is in this folder. It stays where it is when somebody chooses another one.
    private func grows(_ d: Download, in folder: URL) -> Bool { d.record.part.deletingLastPathComponent().path == folder.path }

    /// How much room there is in a folder, which may not be there yet: right now, and once macOS has cleared away what it doesn't need. And how much of
    /// that the downloads that are under way will still take. Nil if the disk doesn't say.
    public nonisolated static func room(in folder: URL) -> (now: Int64, most: Int64, taken: Int64)? {
        var at = folder.standardizedFileURL
        while at.path != "/", !FileManager.default.fileExists(atPath: at.path) { at.deleteLastPathComponent() }
        // A URL remembers the answer, so this takes a new one.
        guard let space = try? URL(fileURLWithPath: at.path).resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]), let now = space.volumeAvailableCapacity.map(Int64.init) else { return nil }
        return (now, max(now, space.volumeAvailableCapacityForImportantUsage ?? 0), PartFile.promised(in: at))
    }

    /// The user only wants some of the files in a ZIP. What has arrived of the archive is of no use for that.
    /// - Parameter name: what the window says. Unless somebody has typed another there, that is the name of the archive.
    public func confirm(_ d: Download, picking entries: [ZipIndex.Entry], name: String? = nil, folder: URL, later: Bool, queue: String = Queue.main) {
        guard !entries.isEmpty else { return }
        d.isProvisional = false
        let old = d.record.part, typed = name == d.record.name ? nil : name
        halt(d) { [self] in
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.removeItem(at: state(d))
            if let whole = d.record.ready { try? FileManager.default.removeItem(at: whole) }
            d.record.ready = nil
            d.record.replaces = nil
            d.record.name = self.name(of: entries, in: d.record.name, typed: typed)
            d.record.category = settings.category(for: d.record.name).id
            d.record.source = .zip(entries: entries)
            d.record.part = home.appendingPathComponent("Streams/\(d.id.uuidString)", isDirectory: true)
            d.record.folder = folder
            d.record.total = entries.reduce(0) { $0.plus($1.packedSize) }
            d.record.received = 0
            d.record.status = .paused
            d.record.version = nil
            d.live = JobSnapshot()
            if later { enqueue([d], to: queue) } else { begin(d) }
        }
        dirty = true
    }

    /// One file goes by its own name, several into a folder named after the archive. Or by what somebody has typed, but the “.zip” behind that is only what was there before.
    private func name(of entries: [ZipIndex.Entry], in archive: String, typed: String?) -> String {
        var new = (typed ?? "").trimmingCharacters(in: .whitespacesAndNewlines), folder = (archive as NSString).deletingPathExtension
        if new.lowercased().hasSuffix(".zip") { new.removeLast(4) }
        if entries.count == 1 { return FileNaming.sanitize(FileNaming.renaming(entries[0].name, to: new, types: settings.categories)) }
        // “Tool.app.zip” has an app in it. A folder called “Tool.app” would be taken for that, and couldn’t be opened.
        if folder.lowercased().hasSuffix(".app"), !entries.contains(where: { $0.path.hasPrefix("Contents/") }) { folder.removeLast(4) }
        return new.allSatisfy { ". ".contains($0) } ? folder : FileNaming.sanitize(FileNaming.flat(new))
    }

    /// What is in an archive that is on its way. Some servers count the connections, and the download usually has all that there are. So for as long as this takes,
    /// it makes do with one less.
    public func lookInside(_ d: Download) async throws -> ZipIndex {
        let most = d.live.allowed ?? 1
        if most > 1 { d.job?.setConnections(most - 1) }
        defer { if most > 1 { d.job?.setConnections(d.record.connections ?? settings.connections(for: d.record.request.url.host)) } }
        return try await ZipIndex.read(d.record.request, proxy: settings.proxy)
    }

    /// Which disk something is on, or will be on once it exists.
    private nonisolated static func volume(_ url: URL) -> dev_t? {
        var u = url, info = stat()
        while stat(u.path, &info) != 0 { if u.path == "/" { return nil }; u.deleteLastPathComponent() }
        return info.st_dev
    }

    // MARK: - Running

    public func begin(_ d: Download) {
        // One that has been removed can still have something waiting to be done with it.
        guard d.job == nil, d.status != .finished, downloads.contains(where: { $0 === d }) else { return }
        taken.remove(d.id); spared.remove(d.id)
        turnedAway[d.id] = nil; unsaved[d.id] = nil
        if d.missingDisk != nil { d.missingDisk = nil }
        if let wish = calledOff, wish.ids.contains(d.id) {
            calledOff = nil
            // Unless the queue has been told otherwise since, or that was the evening before.
            let isSame = wish.queue == nil || settings.queues.contains { $0.id == wish.queue && $0.after == wish.action }
            if farewell == nil, isSame, clock().timeIntervalSince(wish.at) < 6 * 3600 { (farewell, farewellQueue) = (wish.action, wish.queue) }
        }
        // Everything is there. Only moving it to its folder went wrong. Unless the disk has gone at that moment, and lost what came last.
        if let file = d.record.ready, FileManager.default.fileExists(atPath: file.path), d.record.source != nil || PartFile.gaps(in: file).isEmpty { d.record.status = .finished; d.record.error = nil; return settle(d) }
        // Or it hadn't, and only the list didn't hear of it.
        if let file = d.record.ready, !FileManager.default.fileExists(atPath: file.path), let there = SavedFile(d.record.file), there.size == d.record.total, !isTaken(d) { dirty = true; hasArrived(d, at: d.record.file); return markWhatIsThere() }
        if noted.remove(d.id) != nil { try? FileManager.default.removeItem(at: state(d)) }
        if dataLimitUntil != nil, !d.isProvisional {
            d.record.waitsForData = true
            d.record.status = d.record.inQueue ? .queued : .paused
            d.record.error = nil
            dirty = true
            return
        }
        if stopping[d.id] != nil {
            // Two jobs must not work on the same files.
            stopping[d.id]!.goesOn = true
            d.record.status = .running
            d.live.phase = .connecting
            return
        }
        d.record.waitsForData = false
        d.record.notBefore = nil
        // With nothing noted down, it begins from the beginning. So it does that where it is meant to be by now, and not in the folder that it had at first, which may be gone.
        if d.record.source == nil, d.record.ready == nil, !grows(d, in: d.record.folder), SegmentedDownload.received(state(d)) == 0 {
            unlink(d.record.part.path)
            d.record.part = freePart(d.record.name, in: d.record.folder)
        }
        useSavedLogin(d)
        var options = EngineOptions()
        options.connections = d.record.connections ?? settings.connections(for: d.record.request.url.host)
        options.proxy = settings.proxy
        options.ignoresDates = d.record.ignoresDates
        options.goesOnAnyway = d.record.ignoresDates
        // Videos and link services have other addresses to try, and a new link may be a wrong one.
        options.hasWorked = d.record.source == nil && d.record.previousRequest == nil && (d.record.version != nil || d.record.received > 0)
        options.isListed = d.record.source == nil
        // In a queue, the others would have to wait for it, and it gets another turn anyway.
        options.patience = d.record.inQueue ? 180 : 3600
        let limiters = [limiter, d.limiter]
        if let lost = lostPart(of: d) { return failed(d, .partGone(lost)) }
        do {
            try FileManager.default.createDirectory(at: d.record.part.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return failed(d, .cannotWrite(error.localizedDescription))
        }
        d.record.ready = nil

        let job: any DownloadJob
        switch d.record.source {
        case nil where ["ftp", "ftps"].contains(d.record.request.url.scheme?.lowercased()):
            job = FTPDownload(spec: d.record.request, part: d.record.part, state: state(d), options: options, limiters: limiters)
        case nil:
            job = SegmentedDownload(spec: d.record.request, part: d.record.part, state: state(d), options: options, limiters: limiters)
        case .service(let order):
            job = ServiceDownload(spec: d.record.request, order: order, work: d.record.part, desk: desk, options: options, limiters: limiters)
        case .site(let plan):
            job = SiteCopy(spec: d.record.request, plan: plan, work: d.record.part, options: options, limiters: limiters)
        case .some(let source):
            job = StreamDownload(spec: d.record.request, source: source, work: d.record.part, options: options, limiters: limiters)
        }
        job.onEvent = { [weak self, weak d, weak job] event in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                // A stopped job can still have an event on its way here.
                guard let self, let d, let job, d.job === job else { return }
                self.handle(event, d)
            } }
        }
        d.job = job
        d.live = JobSnapshot()
        d.live.phase = .connecting
        d.news = (0, nil, monotonicNow())
        d.begun = monotonicNow()
        d.isLetIn = false
        let others = downloads.filter { $0 !== d && isThere($0) && site(of: $0) == site(of: d) }
        d.isAlone = others.isEmpty
        others.forEach { $0.isAlone = false }
        if let site = site(of: d), crowds[site]?.count == 0 { crowds[site]?.isAsked = true }
        d.isStuck = false
        d.record.status = .running
        d.record.error = nil
        dirty = true
        job.start()
        updateActivity()
    }

    /// What has arrived of a file, if it isn't where it was. To begin again without a word would throw all of it away, and the folder that is made for that
    /// would be in the way of whoever wants to put it back. A disk that isn't there is another matter. What Downpour keeps in a place of its own, nobody
    /// moves.
    private func lostPart(of d: Download) -> URL? {
        let file = d.record.ready ?? d.record.part
        guard d.record.source == nil, !FileManager.default.fileExists(atPath: file.path), d.record.ready != nil || SegmentedDownload.received(state(d)) > 0 else { return nil }
        return Self.isDiskThere(file) ? file : nil
    }

    private nonisolated static func isDiskThere(_ file: URL) -> Bool { missingDisk(of: file) == nil }

    /// The name of the disk that it is on, unless that is the startup disk.
    private nonisolated static func disk(of file: URL) -> String? {
        let path = file.standardizedFileURL.pathComponents
        return path.count > 2 && path[1] == "Volumes" ? path[2] : nil
    }
    /// The same if that disk isn't connected. One in the network can take minutes to answer, so this only asks macOS which ones there are.
    nonisolated static func missingDisk(of file: URL, among disks: Set<String>? = nil) -> String? {
        guard let disk = disk(of: file), !(disks ?? connected()).contains("/Volumes/\(disk)".lowercased()) else { return nil }
        // Without a disk, there can be a link, as for the startup disk, or a folder that somebody has made.
        return (try? FileManager.default.destinationOfSymbolicLink(atPath: "/Volumes/" + disk)) != nil || Darwin.access("/Volumes/" + disk, W_OK) == 0 ? nil : disk
    }
    private nonisolated static func connected() -> Set<String> {
        var list = Array<statfs>(repeating: statfs(), count: max(0, Int(getfsstat(nil, 0, MNT_NOWAIT))) + 8)
        let count = max(0, Int(getfsstat(&list, Int32(list.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)))
        return Set(list.prefix(count).map { withUnsafeBytes(of: $0.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }.lowercased() })
    }
    private static func isAway(_ disk: String) -> DownloadError { .cannotWrite("The disk “\(disk)” isn’t connected.") }

    /// Where the next of it goes.
    private func place(of d: Download) -> URL { d.record.ready != nil || d.record.received == 0 ? d.record.folder : d.record.part }

    /// A disk that is pulled out is still in the list of macOS for a moment. And if it is back soon, nobody needs to hear of it. After that, whatever was to go
    /// there still does once it is connected.
    private func lookForDisks() {
        let list = downloads.filter { unsaved[$0.id] != nil || $0.missingDisk != nil }
        guard !list.isEmpty else { return }
        let disks = Self.connected(), now = monotonicNow()
        var back: [Download] = []
        for d in list {
            let was = d.missingDisk, missing = Self.missingDisk(of: place(of: d), among: disks)
            if missing != was { d.missingDisk = missing }
            if was != nil, missing == nil, unsaved[d.id] != nil { begin(d); continue }
            if was != nil, missing == nil, d.status == .failed { back.append(d) }
            guard let (error, at) = unsaved[d.id] else { continue }
            if missing != nil, d.record.inQueue, runningQueues.contains(d.record.queue) { unsaved[d.id] = nil; d.record.status = .queued; advanceSoon(d.record.queue) }
            else if now - at > (missing == nil ? min(2, diskPatience) : diskPatience) {
                unsaved[d.id] = nil
                d.record.error = missing.map(Self.isAway) ?? error
                giveUp(d, d.record.error ?? error)
            }
        }
        for (id, list) in Dictionary(grouping: back, by: \.record.queue) {
            // A queue that has hours keeps to them.
            let queue = settings.queue(id), waits = queue.schedule.isOn && !runningQueues.contains(id) && !isOpen(queue)
            if waits { for d in list where d.record.inQueue { d.record.status = .queued; d.record.error = nil } }
            let (some, others) = split(waits ? list.filter { !$0.record.inQueue } : list)
            if !some.isEmpty, !runningQueues.contains(id) { quiet.insert(id) }
            takeTurns(some)
            others.forEach(begin)
        }
    }

    /// Fills in what the user has told us before: for the server in the link, and for others that they have signed
    /// in to for this very download. A server that a redirect leads to doesn't get to use a login by itself.
    private func useSavedLogin(_ d: Download) {
        if d.record.request.login?.password == nil, let site = Site(d.record.request.url), let saved = credentials?(site) { d.record.request.use(Login(site: site, user: saved.user, password: saved.password)) }
        for login in d.record.request.logins where login.password == nil {
            if let saved = credentials?(login.site), saved.user == login.user { d.record.request.use(Login(site: login.site, user: saved.user, password: saved.password)) }
        }
    }

    /// Starts one that was waiting in a queue. From now on it is on its own.
    public func startNow(_ d: Download) {
        if d.record.inQueue { (d.record.inQueue, d.record.comesBack) = (false, true) }
        leaveBatch([d])
        begin(d)
    }

    private func handle(_ event: JobEvent, _ d: Download) {
        switch event {
        case .ready(let info):
            heard(from: d)
            d.isLetIn = true
            if let site = site(of: d) { entries[site] = (d.id, monotonicNow()); crowds[site]?.next = 0; crowds[site]?.pause = 0 }
            d.record.previousRequest = nil
            d.record.previousSource = nil
            if d.record.source == nil, info.askedAs != nil || d.record.request.hasOwnName { d.record.request.userAgent = info.askedAs }
            d.mime = info.mime
            if d.record.source == nil {
                // The window of a new download says so, and whoever goes on there wants the page.
                d.isPageInstead = !d.isProvisional && isPageInstead(info, of: d)
                d.record.version = FileVersion(etag: info.etag, lastModified: info.lastModified, size: info.total, type: d.isPageInstead ? nil : info.mime)
                if let total = info.total { d.record.total = total }
                // The browser's name wins. Otherwise use the server's, now that it is known.
                var name = (d.isProvisional || d.record.received == 0) && nameIsGuess(d) ? info.suggestedName : nil
                // Somebody has typed one before that. Then only the ending is missing, if the server has one.
                if let typed = d.typed, FileNaming.stem(of: info.suggestedName) != info.suggestedName { name = FileNaming.sanitize(FileNaming.renaming(info.suggestedName, to: typed, types: settings.categories)) }
                d.typed = nil
                if let name, !d.isPageInstead {
                    // The user agreed to replace a file with the old name, not one with this.
                    if name != d.record.name { d.record.replaces = nil }
                    d.record.name = name
                    let category = settings.category(for: d.record.name)
                    if d.record.folder == settings.folder(for: settings.category(id: d.record.category)) { d.record.folder = settings.folder(for: category) }
                    d.record.category = category.id
                }
            } else if case .service(let order) = d.record.source {
                if let total = info.total { d.record.total = total }
                // What the service calls it says more than the link does.
                if let title = info.dispositionName, nameIsGuess(d) || d.record.name == d.suggested || order.isTorrent && d.isProvisional { rename(d, to: title, isGuess: true) }
            } else if d.record.needsTitle, let title = info.dispositionName { rename(d, to: ContentFinder.file(title, (d.record.name as NSString).pathExtension)) }
            onReady?(d, info)
        case .finished(let file):
            finished(d, file)
        case .failed(let error):
            failed(d, error)
        }
    }

    private func nameIsGuess(_ d: Download) -> Bool {
        d.record.name == FileNaming.name(disposition: nil, url: d.record.request.url, mime: nil) || d.record.request.url.isMagnet && d.record.name == (d.record.request.url.magnetName.map(FileNaming.sanitize) ?? "Torrent")
    }

    /// Whether a web page is coming in place of a file. Whoever asks for a page gets one, and what the server itself has a name for is a file, whatever it
    /// says besides.
    private func isPageInstead(_ info: ResourceInfo, of d: Download) -> Bool {
        func isPage(_ type: String?) -> Bool { ContentFinder.isPage(ContentFinder.bare(type)) }
        guard isPage(info.mime), info.dispositionName == nil, !d.record.request.url.isPageItself, !isPage(d.record.version?.type) else { return false }
        // The version that is there knows best what it should be. Otherwise there is only the name: "rain.zip", "rain.7z.002". "Node.js" can just as well be
        // a page about that.
        if let old = d.status == .finished ? d.record.file : d.record.replaces, FileManager.default.fileExists(atPath: old.path) { return !Muxer.isWebPage(old) }
        let files = Set(settings.categories.flatMap(\.extensions)).union(["torrent"]).subtracting(["htm", "html"])
        return d.record.name.dropFirst(FileNaming.stem(of: d.record.name).count).lowercased().split(separator: ".").contains { files.contains(String($0)) }
    }

    /// The same for what has arrived, now that it can be looked at. In place of a newer version of an archive, a few words are of no more use than a page.
    private func isSomethingElse(_ file: URL, than d: Download) -> Bool {
        guard d.record.source == nil, Self.isWords(file) else { return false }
        if d.record.savedAs != nil, let old = d.record.replaces, FileManager.default.fileExists(atPath: old.path), !Self.isWords(old) { return true }
        return d.isPageInstead && (Muxer.isWebPage(file) || UTType(filenameExtension: (d.record.name as NSString).pathExtension)?.conforms(to: .text) != true)
    }
    /// Whether there is nothing in it but words, or nothing at all.
    private nonisolated static func isWords(_ file: URL) -> Bool {
        let kind = Muxer.kind(of: file)
        return kind == "text/html" || kind == "text/plain" || kind == nil && SavedFile(file)?.size == 0
    }

    /// Everything that it takes to try again stays, and so does the version that was to be replaced.
    private func turnDown(_ d: Download, _ file: URL) {
        for u in [file, state(d)] { try? FileManager.default.removeItem(at: u) }
        d.job = nil
        d.record.received = 0
        d.record.total = nil
        d.record.version = nil
        d.record.note = nil
        d.live = JobSnapshot()
        failed(d, .sentPage)
    }

    /// A .torrent file is of no use by itself. If the user has a link service, it goes there, and this download becomes that of
    /// what the torrent holds.
    private func isForService(_ d: Download, _ file: URL) -> Bool {
        guard d.record.source == nil, settings.sendsTorrents, desk.isOpen, (d.record.name as NSString).pathExtension.lowercased() == "torrent" || d.mime?.lowercased().hasPrefix("application/x-bittorrent") == true,
              let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count < 20 << 20, data.first == UInt8(ascii: "d") else { return false }
        var order = ServiceOrder(.torrentFile)
        order.asksForFiles = d.isProvisional
        let source = MediaSource.service(order: order), work = work(d.id, for: source, in: d.record.folder)
        keep(data, in: work)
        try? FileManager.default.removeItem(at: file)
        d.job = nil
        d.record.source = source
        d.record.part = work
        d.record.name = (d.record.name as NSString).deletingPathExtension
        d.suggested = d.record.name // until the service says what is in it
        d.record.category = settings.category(for: d.record.name).id
        d.record.version = nil
        d.record.replaces = nil
        d.record.received = 0
        d.record.total = nil
        d.record.activeSeconds = 0
        d.record.status = .paused
        d.live = JobSnapshot()
        d.recent = (nil, 0)
        dirty = true
        begin(d)
        return true
    }

    private func finished(_ d: Download, _ file: URL) {
        let last = d.job?.snapshot() ?? d.live
        heard(from: d)
        count(last, for: d)
        absorb(last, into: d)
        leaves(d)
        if isForService(d, file) { return }
        if !d.isProvisional, isSomethingElse(file, than: d) { return turnDown(d, file) }
        if d.isPageInstead { d.record.version?.type = d.mime }
        d.job = nil
        d.record.status = .finished
        d.record.finished = Date()
        d.record.error = nil
        d.record.waitsForData = false // the limit may have come in the very same moment
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? d.live.received
        d.record.total = size
        d.record.received = size
        d.record.note = d.live.note ?? d.record.note
        if d.record.source?.isVideo == true {
            // Joining may have produced a different container than expected.
            let stem = (d.record.name as NSString).deletingPathExtension
            let wanted = (d.record.name as NSString).pathExtension
            let actual = file.pathExtension
            if !(wanted == "m4a" && actual == "mp4"), wanted.lowercased() != actual { d.record.name = stem + "." + actual }
        }
        if case .service(let order) = d.record.source, order.isTorrent, !isFolder(file) {
            // One file goes by its own name and not by that of the torrent, unless the user has given it another.
            let own = file.lastPathComponent, ending = (own as NSString).pathExtension
            if nameIsGuess(d) || d.record.name == d.suggested { call(d, own) }
            else if !ending.isEmpty, (d.record.name as NSString).pathExtension.lowercased() != ending.lowercased() { call(d, d.record.name + "." + ending) }
        }
        d.record.ready = file
        dirty = true
        if !d.isProvisional { settle(d) }
        advance(d.record.queue)
        // Only now: moving the file belongs to it.
        updateActivity()
    }

    /// Now that it is known what kind of file it is. The folder follows from that, unless the user has chosen another.
    private func call(_ d: Download, _ name: String) {
        let goesByType = d.record.folder == settings.folder(for: settings.category(id: d.record.category))
        d.record.name = name
        d.record.category = settings.category(for: name).id
        if goesByType { d.record.folder = settings.folder(for: settings.category(id: d.record.category)) }
    }

    /// Names promised to files that are still on their way to their folder.
    @ObservationIgnored private var destinations: [UUID: URL] = [:]
    /// Those that were removed from the list while they were on their way, and whether the user wants the files to go as well.
    @ObservationIgnored private var removed: [UUID: (download: Download, isUnwanted: Bool)] = [:]

    private func isFolder(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }

    /// Moves a complete file to where the user wants it.
    private func settle(_ d: Download) {
        guard let file = d.record.ready, destinations[d.id] == nil else { return }
        if case .service(let order) = d.record.source, !order.isTorrent, !isFolder(file) {
            // The address at a file host rarely says what the file is, and somebody may have typed a name before the service has said it.
            let name = FileNaming.sanitize(FileNaming.renaming(file.lastPathComponent, to: d.record.name, types: settings.categories))
            if name != d.record.name { call(d, name) }
        }
        let wanted = d.record.file, folder = d.record.folder, isFolder = isFolder(file)
        let replaces = d.record.replaces?.path.lowercased() == wanted.path.lowercased(), staysCurrent = staysCurrent(d)
        let taken = Set(destinations.values.map { $0.path.lowercased() })
        // Ignoring case, as Mac disks do.
        let free = FileNaming.unique(d.record.name, in: folder, isFolder: isFolder) { taken.contains($0.path.lowercased()) }
        destinations[d.id] = replaces ? wanted : free
        d.isMoving = Self.volume(file) != Self.volume(folder)
        let source = d.record.request.url, page = d.record.page ?? d.record.request.referrer.flatMap(URL.init(string:)), old = d.record.savedAs, trash = trash
        let work = d.record.source == nil ? nil : d.record.part, id = d.id, note = state(d), isSure = d.record.note == nil
        // Between two disks this is a copy, which can take a while.
        DispatchQueue.global(qos: .userInitiated).async {
            var target = replaces ? wanted : free, problem: String?
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                // Without the new one, the old one stays.
                if replaces, FileManager.default.fileExists(atPath: target.path), FileManager.default.fileExists(atPath: file.path) {
                    // An outdated copy that nobody has touched since isn't missed, unless there was much more in it, or the new one may not be
                    // complete. Anything else can be fetched back out of the Trash. Where there is no Trash, both stay.
                    if staysCurrent, isSure, let old, SavedFile(target) == old, let new = SavedFile(file), new.size > old.size / 2 { try FileManager.default.removeItem(at: target) }
                    else { do { try trash(target) } catch { target = free } }
                }
                Way(from: file, to: target).note(at: note)
                try Self.moveSafely(file, to: target, id: id) { Provenance.mark($0, source: source, page: page) }
                if let work { Self.clear(work) }
            } catch { problem = error.localizedDescription }
            let saved = problem == nil ? SavedFile(target) : nil, size = problem == nil && isFolder ? Self.size(ofFolder: target) : nil
            DispatchQueue.main.async { [self] in MainActor.assumeIsolated {
                destinations[d.id] = nil
                d.isMoving = false
                noted.insert(d.id)
                if let isUnwanted = removed.removeValue(forKey: d.id)?.isUnwanted {
                    // If they want its files to go as well, they are thrown away from wherever they are by now.
                    if isUnwanted ? (try? trash(problem == nil ? target : file)) != nil : problem == nil {
                        if let work { try? FileManager.default.removeItem(at: work) }
                        if !isUnwanted, let script = settings.script { Tool.handOver(target, to: script) }
                        return
                    }
                    // It is still somewhere, and something has to lead to it.
                    downloads.append(d)
                }
                if let problem { return failed(d, .cannotWrite(problem)) }
                put(d, target, saved)
                if let size { d.record.total = size; d.record.received = size }
                dirty = true
                hasEnded = true
                onFinished?(d)
                comeBack(d)
                if let script = settings.script { Tool.handOver(target, to: script) }
                let next = d.record.after
                d.record.after = .nothing
                carryOn(with: next, open: target)
            } }
        }
    }

    /// Without the .torrent file, nobody could download it again.
    private nonisolated static func clear(_ work: URL) {
        let torrent = ServiceDownload.torrentFile(in: work), hasOne = FileManager.default.fileExists(atPath: torrent.path)
        for u in hasOne ? (try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)) ?? [] : [work] where u.lastPathComponent != torrent.lastPathComponent { try? FileManager.default.removeItem(at: u) }
    }

    /// Whether its queue looks for newer versions of it, as in `lookForChanges`.
    private func staysCurrent(_ d: Download) -> Bool { d.record.source == nil && (d.record.inQueue || d.record.comesBack) && settings.queue(d.record.queue).keepsUpToDate }

    /// Writes into the list that it is there now.
    private func put(_ d: Download, _ target: URL, _ saved: SavedFile?) {
        d.record.name = target.lastPathComponent
        d.record.ready = nil
        d.record.replaces = nil
        d.record.savedAs = saved
        if staysCurrent(d) { return }
        // Nothing more to fetch, so don't keep the keys to the user's accounts around.
        d.record.request.cookies = []
        d.record.request.headers = [:]
        d.record.request.others = []
        d.record.request.logins = []
        if case .service(var order) = d.record.source { order.password = nil; d.record.source = .service(order: order) }
    }

    /// A move to another disk is a copy. If that is cut short, there must be no half file that looks whole.
    /// - Parameters:
    ///   - id: gives the copy a name of its own while it is under way. Several can be.
    ///   - mark: tells macOS that it is from the internet. It has to know that before anybody can find it under its name. Otherwise it would open a program
    ///     without asking, and for good if the app ended or the disk went away before that was done.
    nonisolated static func moveSafely(_ file: URL, to target: URL, id: UUID, mark: (URL) -> Void = { _ in }) throws {
        let fm = FileManager.default
        if volume(file) == volume(target.deletingLastPathComponent()) {
            mark(file)
            try fm.moveItem(at: file, to: target)
            // Another disk may be pulled out as soon as we say that it is there. Until then, it would still have its old name.
            if volume(target) != homeDisk { _ = isWrittenOut(target) }
            return
        }
        let onTheWay = onTheWay(to: target, id)
        try? fm.removeItem(at: onTheWay)
        do {
            try fm.copyItem(at: file, to: onTheWay)
            mark(onTheWay)
            // First what is in it, and then its name. Otherwise, half of it could look like all of it.
            guard isWrittenOut(onTheWay) else { throw CocoaError(.fileWriteUnknown) }
            try fm.moveItem(at: onTheWay, to: target)
        } catch { try? fm.removeItem(at: onTheWay); throw error }
        guard isWrittenOut(target) else { try? fm.removeItem(at: target); throw CocoaError(.fileWriteUnknown) }
        try? fm.removeItem(at: file)
    }
    private nonisolated static let homeDisk = volume(URL(fileURLWithPath: NSHomeDirectory()))
    private nonisolated static func onTheWay(to target: URL, _ id: UUID) -> URL { target.deletingLastPathComponent().appendingPathComponent(".\(id.uuidString).moving") }

    /// Waits until the disk really has all that it was given, this file or folder among it. macOS keeps what is new in memory for up to half a minute, and
    /// the disk in one of its own. If somebody pulls it out before that, it is gone. Once is enough for all who are waiting, or thousands of small files
    /// would take minutes.
    /// - Returns: false if the disk has gone. Some can't do this, and then there is nothing more to be done.
    private nonisolated static func isWrittenOut(_ file: URL) -> Bool {
        let since = monotonicNow(), disk = volume(file) ?? 0, turn = turns.withLock { all in all[disk] ?? { all[disk] = $0; return $0 }(Turn()) }
        turn.lock.lock(); defer { turn.lock.unlock() }
        if turn.began <= since {
            turn.began = monotonicNow()
            turn.isThere = sync_volume_np(file.path, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT) == 0 || ![EIO, ENXIO].contains(errno)
        }
        return turn.isThere && FileManager.default.fileExists(atPath: file.path)
    }
    private final class Turn: @unchecked Sendable { let lock = NSLock(); var began = 0.0, isThere = true }
    private nonisolated static let turns = OSAllocatedUnfairLock(uncheckedState: [dev_t: Turn]())

    private nonisolated static func size(ofFolder folder: URL) -> Int64 {
        var total: Int64 = 0
        let inside = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        while let next = inside?.nextObject() as? URL { total = total.plus(Int64((try? next.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)) }
        return total
    }

    private func failed(_ d: Download, _ reason: DownloadError) {
        // The browser, or a window with a question in it, wants to know right now.
        let isUrgent = d.isProvisional || d.record.previousRequest != nil, had = d.record.received
        var error = reason
        d.writeDown()
        if let old = d.record.previousRequest {
            // The updated link was no good. Go back to the old one, so nothing has been lost.
            if d.record.received > 0 {
                d.record.request = old; d.record.source = d.record.previousSource ?? d.record.source
                // What is there belongs to that one, in the version that it was.
                if d.record.source == nil, let v = d.record.version { SegmentedDownload.edit(state(d)) { ($0.finalURL, $0.etag, $0.lastModified) = (old.url, v.etag, v.lastModified) } }
            }
            d.record.previousRequest = nil
            d.record.previousSource = nil
            if reason == .fileChanged || reason == .cannotResume { error = .differentFile }
        }
        if let s = d.job?.snapshot(), s.received > 0 || d.record.received == 0 { count(s, for: d); absorb(s, into: d) }
        d.job = nil
        d.record.error = error
        if case .partDeleted = error { d.record.received = 0 }
        // It is so large that nothing of it has arrived, not even how large it is.
        if case .diskFull(let needed) = error, needed > 0, d.record.source == nil, d.record.total == nil, d.record.received == 0 { d.record.total = needed }
        dirty = true
        updateActivity()
        switch error { case .http, .linkExpired, .authRequired: heard(from: d); default: break }
        if !isUrgent, isPerhapsTurnedAway(d, error, had) {
            // That shows within a moment.
            turnedAway[d.id] = error
            d.record.error = nil
            var live = d.live
            (live.phase, live.isBusy, live.isRefused, live.speed, live.received) = (.retrying, !error.isPermanent, error.isPermanent, 0, d.record.received)
            d.live = live
        } else if !isUrgent, isPerhapsAway(d, error) {
            unsaved[d.id] = (error, monotonicNow())
            d.record.status = .running
            d.record.error = nil
            var live = d.live
            (live.phase, live.speed, live.received) = (.retrying, 0, d.record.received)
            d.live = live
        } else { giveUp(d, error) }
    }
    private func isPerhapsAway(_ d: Download, _ error: DownloadError) -> Bool {
        switch error { case .cannotWrite, .partGone: Self.disk(of: place(of: d)) != nil; default: false }
    }

    /// Nobody else is to blame for it.
    private func giveUp(_ d: Download, _ error: DownloadError) {
        // In a hotel or on a train, somebody else answers in place of every server until one has signed in there. Nobody trusts them, but that passes.
        let queue = settings.queue(d.record.queue), isStranger = if case .insecure = error { true } else { false }
        if d.record.inQueue, runningQueues.contains(queue.id), !error.isPermanent || isStranger, d.record.tries < queue.retries || queue.retries > 0 && isCutOff(d, error, in: queue.id) {
            // Perhaps the server is only having a bad moment. Let the others go first.
            d.record.tries += 1
            d.record.status = .queued
            if d.record.tries > queue.retries { isCut = true }
            // While nobody can be reached, the pauses get longer, up to five minutes.
            d.record.notBefore = Date().addingTimeInterval(retryDelay * min(10, pow(2, Double(max(0, d.record.tries - queue.retries)))))
            if let i = downloads.firstIndex(where: { $0 === d }) { downloads.append(downloads.remove(at: i)) }
        } else {
            d.record.status = .failed
            if !d.isProvisional { hasEnded = true }
            onFailed?(d, error)
        }
        // Not right now: if every download in the queue fails at once, each would start the next from in here.
        advanceSoon(d.record.queue)
    }

    /// A server has answered. So nobody has to wait any longer only because there was none to be reached.
    private func heard(from d: Download) {
        answers[Site(d.record.request.url)] = monotonicNow()
        guard isCut else { return }
        isCut = false
        for other in downloads where other.status == .queued && runningQueues.contains(other.record.queue) && other.record.tries > settings.queue(other.record.queue).retries {
            (other.record.tries, other.record.notBefore) = (0, nil)
            advanceSoon(other.record.queue)
        }
    }

    /// Whether nobody at all has got an answer for as long as this one has tried. Then that isn't its fault: the line is down, or its server is away for a
    /// while. Both are worth waiting for.
    private func isCutOff(_ d: Download, _ error: DownloadError, in id: String) -> Bool {
        let last = answers.values.max() ?? 0, start = starts[id] ?? 0, silence = monotonicNow() - max(last, start)
        switch error { case .network, .insecure: break; default: return false }
        guard last < d.begun, !downloads.contains(where: { $0 !== d && $0.isRunning && $0.live.speed > 0 }) else { return false }
        if d.record.version != nil || d.record.received > 0 { return silence < longestCut }
        // A server that has never answered this one may not exist, and nobody should have to wait for that. It takes others that fail as well.
        guard downloads.contains(where: { $0 !== d && $0.record.tries > 0 && $0.record.inQueue && $0.record.queue == id && ($0.isRunning || $0.status == .queued) }) else { return false }
        if answers[Site(d.record.request.url)] != nil { return silence < longestCut }
        // Since the queue was started, no server at all has answered. Perhaps none of them exists, so this doesn't last as long.
        return last < start && silence < longestCut / 4
    }

    /// Where it needs a place. Link services and the video engine have servers of their own.
    private func site(of d: Download) -> Site? { switch d.record.source { case nil, .zip: Site(d.record.request.url); default: nil } }

    /// Whether it may have got nothing only because others of ours have taken all the places. Every server says that in its own way: with 403, with 503, or by
    /// hanging up. One that was let in, and has got nothing all the same, has another problem.
    private func isPerhapsTurnedAway(_ d: Download, _ error: DownloadError, _ had: Int64) -> Bool {
        switch error { case .http(403), .linkExpired(403), .network: break; case .http where !error.isPermanent: break; default: return false }
        guard let site = site(of: d), !d.isLetIn || d.record.received > had else { return false }
        // Where a connection breaks off, some servers go on counting it for a while.
        if d.isLetIn, d.live.allowed != nil, crowds[site] == nil { crowds[site] = Crowd(seen: monotonicNow()) }
        return crowds[site] != nil || !d.isAlone || wereThere(site, before: d)
    }
    /// Whether another one has been there since it began to ask, or only just before. Small files are soon gone again, and some servers count them for a little longer.
    private func wereThere(_ site: Site, before d: Download) -> Bool { entries[site].map { $0.id != d.id && $0.at > d.begun - 0.5 } ?? false }
    private func leaves(_ d: Download) { if d.isLetIn, let site = site(of: d) { entries[site] = (d.id, monotonicNow()) } }
    /// Whether it shouldn't ask there for the moment. Whoever hasn't done that yet only waits while somebody has to ask alone. Otherwise a few bad ones would be in
    /// the way of all the good ones behind them.
    private func isFull(_ d: Download) -> Bool {
        guard !crowds.isEmpty, let site = site(of: d), let c = crowds[site] else { return false }
        return c.isAsked || turnedAway[d.id] != nil && c.next > monotonicNow()
    }
    private func isInside(_ d: Download) -> Bool { if case .processing = d.phase { false } else { d.job != nil && (d.isLetIn || d.phase == .downloading) } }
    /// In there, or waiting for the first answer.
    private func isThere(_ d: Download) -> Bool { d.job != nil && d.phase == .connecting || isInside(d) }

    /// Those that were turned away ask again when one of the others is done, and now and then before that. What the server says is only meant for them if none
    /// of ours has been there for a while, and they have asked alone.
    private func lookAtCrowds() {
        guard !turnedAway.isEmpty || !crowds.isEmpty else { return }
        let now = monotonicNow(), today = Date(), grace = retryDelay / 3, list = Dictionary(grouping: downloads.filter { $0.job != nil || turnedAway[$0.id] != nil }) { site(of: $0) }
        for site in Set(list.keys.compactMap { $0 }).union(crowds.keys) {
            let all = list[site] ?? [], inside = all.filter(isInside), isAsked = all.contains { isThere($0) && !isInside($0) }
            // One of ours alone has many connections there, and none has ever been turned away. So there are places enough. Unless somebody has chosen just that many,
            // who may know how many there are.
            let isRoomy = !counting.contains(site) && inside.contains { d in
                let n = d.live.connections.count { $0.status == .receiving }, most = d.record.connections ?? settings.connections(for: d.record.request.url.host)
                return n > 4 && (n < most || most >= 16) && now - d.begun > 3
            }
            for d in all where d.isRunning && turnedAway[d.id] != nil && d.record.notBefore == nil {
                let error = turnedAway[d.id]!, isMeant = error.isPermanent && isRoomy
                var c = crowds[site] ?? Crowd(count: inside.count)
                if !inside.isEmpty || wereThere(site, before: d) { c.seen = now }
                // Somebody else may still get in.
                else if isAsked, crowds[site] == nil { continue }
                let isCrowd = now - c.seen < grace
                if isMeant || !isCrowd && (d.isAlone || !error.isPermanent) {
                    turnedAway[d.id] = nil
                    d.record.error = error
                    giveUp(d, error)
                    continue
                }
                // Whoever asks again and again only makes it worse.
                if isCrowd { (c.next, c.pause) = (now + c.pause, min(retryDelay, max(1, c.pause * 2))) }
                crowds[site] = c
                d.record.notBefore = today.addingTimeInterval(inside.isEmpty ? 0 : retryDelay)
                if d.record.inQueue, runningQueues.contains(d.record.queue) { d.record.status = .queued; advanceSoon(d.record.queue) }
            }
            guard var c = crowds[site] else { continue }
            let waiting = all.filter { turnedAway[$0.id] != nil && $0.record.notBefore != nil }, hasLeft = c.count - inside.count
            if hasLeft > 0 {
                (c.next, c.pause) = (now, 0)
                waiting.prefix(inside.isEmpty ? .max : hasLeft).forEach { $0.record.notBefore = today }
            }
            (c.count, c.isAsked) = (inside.count, inside.isEmpty && isAsked)
            if !inside.isEmpty { c.seen = now }
            if now - c.seen > grace { c.next = 0; waiting.forEach { $0.record.notBefore = today } }
            crowds[site] = now - c.seen > grace && waiting.isEmpty && !isAsked ? nil : c
            for d in waiting where d.isRunning && c.next <= now && d.record.notBefore ?? .distantFuture <= today && crowds[site]?.isAsked != true { begin(d) }
        }
    }

    private func advanceSoon(_ id: String) {
        guard queuesToAdvance.insert(id).inserted else { return }
        DispatchQueue.main.async { [self] in MainActor.assumeIsolated { queuesToAdvance.remove(id); advance(id) } }
    }

    /// The job has ended, so all that is known about it goes into the record.
    private func absorb(_ s: JobSnapshot, into d: Download) {
        show(s, of: d)
        d.writeDown()
        if let total = s.total { d.record.total = total }
    }

    private func show(_ s: JobSnapshot, of d: Download) {
        d.live = s
        if s.received > 0 || s.phase == .downloading { d.recent.received = s.received }
        // How large a video will be is estimated anew with every piece of it.
        if let total = s.total, total != d.record.total, s.totalIsExact || abs(Double(total - (d.record.total ?? 0))) > Double(total) * 0.05 { d.record.total = total }
        // That it can't go on later is only certain once something arrives.
        if let r = s.resumable, r != d.record.resumable, r || s.phase == .downloading { d.record.resumable = r }
        if let note = s.note, note != d.record.note { d.record.note = note }
        if let part = s.part, part != d.record.part { follow(d, to: part) }
    }

    /// Somebody has renamed the folder of a file that is still arriving, or has moved it. Then the finished one belongs there as well, unless it was to go
    /// somewhere else anyway.
    private func follow(_ d: Download, to part: URL) {
        if d.record.folder.path == d.record.part.deletingLastPathComponent().path { d.record.folder = part.deletingLastPathComponent() }
        d.record.part = part
        dirty = true
    }

    public func pause(_ d: Download) { pause([d]) }
    /// All at once. One after the other, each would give its place to the next, only for that to be stopped as well.
    public func pause(_ list: [Download]) {
        guard !list.isEmpty else { return }
        leaveBatch(list)
        for d in list {
            if d.record.inQueue { taken.insert(d.id); (d.record.inQueue, d.record.comesBack) = (false, true) }
            d.record.waitsForData = false
            if d.status == .queued { turnedAway[d.id] = nil; if runningQueues.contains(d.record.queue) { hasEnded = false }; d.record.status = .paused; dirty = true } else { halt(d) {} }
        }
        callOff(list)
        Set(list.map(\.record.queue)).forEach(advance)
    }

    /// Whether there is something for `resumeAll` to do.
    public var canResumeAll: Bool { downloads.contains { isLeftOff($0) || isLeftBehind($0) } || pausedQueues.contains { !turns(in: $0).isEmpty } }

    /// Whether it was stopped, and can simply go on. Some need something from the user first, and others go on by themselves.
    private func isLeftOff(_ d: Download) -> Bool {
        !d.isProvisional && (d.status == .paused && !d.record.waitsForData || d.status == .failed && d.record.error?.needsFreshLink != true && !isTooLarge(d))
    }

    /// Whether "Pause all" has stopped it in a queue that has only gone on for others since.
    private func isLeftBehind(_ d: Download) -> Bool { d.status == .queued && parked.contains(d.id) && pausedTogether.contains(d.id) }

    /// Undoes `pauseAll`. Downloads parked for later stay parked, unless their queue was running.
    public func resumeAll() {
        let back = downloads.filter(isLeftBehind)
        parked.subtract(back.map(\.id))
        pausedQueues.union(back.map(\.record.queue)).forEach(run)
        let list = downloads.filter(isLeftOff), (some, others) = split(list.filter { !pausedTogether.contains($0.id) })
        list.filter { pausedTogether.contains($0.id) }.forEach(begin)
        pausedTogether = []
        takeTurns(some)
        others.forEach(begin)
    }

    /// Goes on with those that somebody has chosen. Those that take turns do that before whatever else is waiting.
    public func resume(_ list: [Download]) {
        let (some, others) = split(list), ids = Set(some.map(\.id)), chosen = downloads.filter { ids.contains($0.id) }
        if !chosen.isEmpty {
            downloads.removeAll { ids.contains($0.id) }
            downloads.insert(contentsOf: chosen, at: downloads.firstIndex { $0.status == .queued } ?? downloads.endIndex)
            takeTurns(chosen)
        }
        others.forEach(startNow)
    }

    /// A few simply start. More from a queue than run at a time take turns in it again. But what was never in one stays out of it, because what goes for the
    /// queue isn't meant for that, such as its hours, or that the Mac shuts down once it is through.
    private func split(_ list: [Download]) -> (turns: [Download], others: [Download]) {
        func isFromQueue(_ d: Download) -> Bool { d.record.inQueue || taken.contains(d.id) }
        let some = list.filter(isFromQueue)
        return some.count > settings.queue(Queue.main).maxActive ? (some, list.filter { !isFromQueue($0) }) : ([], list)
    }

    /// Each has its turn in the queue that it is from. What is only there for later stays where it is, and so does what "Pause all" has stopped.
    private func takeTurns(_ list: [Download]) {
        for (id, some) in Dictionary(grouping: list, by: \.record.queue) {
            if pausedQueues.contains(id) { pausedTogether.formUnion(turns(in: id).map(\.id)) }
            pausedTogether.subtract(some.map(\.id))
            if !runningQueues.contains(id) { parked.formUnion(waiting(in: id).map(\.id)) }
            enqueue(some, to: id)
            run(id)
        }
    }

    /// What would have to begin again goes on. Whoever wants to end that can remove it.
    public func pauseAll() {
        // Not only those of this time. It can be pressed again before anybody has resumed the others.
        pausedQueues.formUnion(runningQueues)
        let list = downloads.filter { $0.isRunning && !$0.isProvisional && !$0.isAllOrNothing }, queued = runningQueues.flatMap(turns)
        for d in list {
            let isTurn = d.record.inQueue && runningQueues.contains(d.record.queue)
            if !isTurn { pausedTogether.insert(d.id) }
            halt(d, leaving: isTurn ? .queued : .paused) {}
        }
        // Nor does anything begin by itself that is still held back after the data limit.
        for d in downloads where d.record.waitsForData && d.status == .paused { d.record.waitsForData = false; pausedTogether.insert(d.id) }
        runningQueues.forEach(forgetTries)
        runningQueues = []
        batches = []
        callOff(list + queued)
    }

    /// Somebody has stopped or removed something that was still to come. That isn't the end of it, so nothing follows: a queue that has nothing left now
    /// isn't through because of that, and if the Mac was only waiting for this one before it shuts down, it stays on.
    /// - Parameter stopped: those that can go on. Once one of them does, what was to follow is as true as before.
    private func callOff(_ stopped: [Download] = []) {
        func putOff(_ action: WhenDone, _ queue: String?) { if !stopped.isEmpty, [.quit, .sleep, .shutDown].contains(action) { calledOff = (action, queue, Set(stopped.map(\.id)), clock()) } }
        for id in runningQueues where checking[id] == nil && !queuesToAdvance.contains(id) && turns(in: id).isEmpty && !downloads.contains(where: { isAtWork($0, in: id) }) {
            runningQueues.remove(id)
            if busyQueues.remove(id) != nil, waiting(in: id).isEmpty { putOff(settings.queue(id).after, id) }
        }
        if let action = farewell, !isBusy, !isAwaited { farewell = nil; putOff(action, farewellQueue) }
    }

    /// What would be lost by quitting now. Hardly anything isn't worth a question, and neither is what nobody can finish anyway.
    public var atStake: [Download] { active.filter { $0.isAllOrNothing && !$0.isStuck && $0.received > 1_000_000 } }

    private func halt(_ d: Download, leaving status: Record.Status = .paused, then next: @escaping @MainActor () -> Void) {
        if stopping[d.id] != nil {
            // Changed their mind before it had even stopped.
            if stopping[d.id]!.goesOn { stopping[d.id]!.goesOn = false; d.record.status = status; dirty = true }
            stopping[d.id]!.next.append(next)
            return
        }
        if turnedAway.removeValue(forKey: d.id) != nil || unsaved.removeValue(forKey: d.id) != nil { (d.record.status, d.record.notBefore, hasEnded, dirty) = (status, nil, false, true) }
        guard let job = d.job else { return next() }
        leaves(d)
        if !d.isProvisional { hasEnded = false }
        d.job = nil
        d.isStuck = false
        d.writeDown()
        d.record.status = status
        dirty = true
        stopping[d.id] = (false, [next])
        job.stop { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.stopped(d, job) } }
        }
    }

    private func stopped(_ d: Download, _ job: any DownloadJob) {
        let last = job.snapshot(), (goesOn, next) = stopping.removeValue(forKey: d.id) ?? (false, [])
        count(last, for: d)
        absorb(last, into: d)
        updateActivity()
        next.forEach { $0() }
        // It was done in the very moment in which it was stopped, and nobody has heard that. Its notes are gone, so going on would mean fetching all of it again.
        if last.phase == .finished, d.job == nil, d.record.source == nil, d.status != .finished, downloads.contains(where: { $0 === d }), FileManager.default.fileExists(atPath: d.record.part.path) { return finished(d, d.record.part) }
        if goesOn, d.job == nil, d.status == .running { d.record.status = .paused; begin(d) }
    }

    /// Throws away what has been downloaded and starts again. More than run at a time take turns.
    public func startOver(_ list: [Download]) {
        let (some, others) = split(list)
        some.forEach { startOver($0, inTurn: true) }
        others.forEach { startOver($0, inTurn: false) }
    }
    public func startOver(_ d: Download) { startOver(d, inTurn: false) }
    private func startOver(_ d: Download, inTurn: Bool) {
        halt(d) { [self] in
            let torrent = try? Data(contentsOf: ServiceDownload.torrentFile(in: d.record.part))
            try? FileManager.default.removeItem(at: d.record.part)
            try? FileManager.default.removeItem(at: state(d))
            if let torrent { keep(torrent, in: d.record.part) }
            d.record.received = 0
            d.record.ready = nil
            d.record.status = .paused
            d.record.finished = nil
            d.record.activeSeconds = 0
            d.record.note = nil
            d.live = JobSnapshot()
            if inTurn { takeTurns([d]) } else { begin(d) }
        }
    }

    /// - Parameter left: gets those whose files are still there although they should have gone to the Trash. With a reason, they couldn't, and are still in
    ///   the list. Without one, they aren't what was downloaded any more.
    public func remove(_ list: [Download], deleteFiles: Bool, left: ([(download: Download, why: String?)]) -> Void = { _ in }) {
        let still = deleteFiles ? throwAway(list.filter { $0.status == .finished && $0.record.ready == nil && destinations[$0.id] == nil }) : []
        let stuck = Set(still.filter { $0.why != nil }.map(\.download.id)), list = list.filter { !stuck.contains($0.id) }
        defer { if !still.isEmpty { left(still) } }
        let wasToCome = list.contains { !$0.isProvisional && ($0.isRunning || $0.status == .queued || $0.record.waitsForData) }
        for d in list {
            let wasFinished = d.status == .finished && d.record.ready == nil
            awaitingLink[d.id] = nil
            if destinations[d.id] != nil { removed[d.id] = (d, deleteFiles) }
            // Whoever is taking it to its folder for the first time needs all of it until the end, and clears up after that.
            if destinations[d.id] != nil, d.record.ready != nil { continue }
            if d.isProvisional { (d.job as? ServiceDownload)?.takeBack() }
            halt(d) { [self] in
                if !wasFinished || d.record.source != nil { try? FileManager.default.removeItem(at: d.record.part) }
                if let orphan = d.record.ready { try? FileManager.default.removeItem(at: orphan) }
                try? FileManager.default.removeItem(at: state(d))
            }
        }
        let ids = Set(list.map(\.id))
        downloads.removeAll { ids.contains($0.id) }
        dirty = true
        if wasToCome { callOff() }
        runningQueues.forEach(advance)
    }

    /// - Returns: what is still there, see `remove`.
    private func throwAway(_ list: [Download]) -> [(download: Download, why: String?)] {
        var still: [(download: Download, why: String?)] = []
        let others = list.filter(isTaken)
        for d in list where !others.contains(where: { $0 === d }) {
            let file = d.record.file
            guard let now = SavedFile(file) else {
                if !Self.isDiskThere(file) { still.append((d, "The disk isn’t connected.")) }
                continue
            }
            // Somebody has gone on working with it, or has put something else there.
            if let old = d.record.savedAs, old.size != now.size, !isFolder(file) { still.append((d, nil)); continue }
            do { try trash(file) } catch { still.append((d, error.localizedDescription)) }
        }
        return still + others.filter { FileManager.default.fileExists(atPath: $0.record.file.path) }.map { ($0, nil) }
    }

    /// Whether another download has the place of this one by now. Once the first file is somewhere else, or was replaced, its name is free for the next.
    private func isTaken(_ d: Download) -> Bool {
        let place = d.record.file.path.lowercased()
        guard let now = SavedFile(d.record.file), now != d.record.savedAs else { return false }
        return downloads.contains { other in
            guard other !== d, other.record.savedAs == now || other.status == .finished && other.record.ready == nil && other.record.finished ?? .distantPast > d.record.finished ?? .distantPast else { return false }
            return other.record.file.path.lowercased() == place
        }
    }

    // MARK: - Adjusting

    public func setConnections(_ n: Int, for d: Download) {
        d.record.connections = n
        d.job?.setConnections(n)
        dirty = true
    }

    public func setLimit(_ bytes: Int64, for d: Download) {
        d.record.limit = bytes
        d.limiter.limit = bytes
        d.job?.limitChanged()
        dirty = true
    }

    public func rename(_ d: Download, to name: String) { rename(d, to: name, isGuess: false) }
    /// - Parameter isGuess: nobody has chosen it, so the folder can still follow from it.
    private func rename(_ d: Download, to name: String, isGuess: Bool) {
        let clean = FileNaming.sanitize(name), goesByType = isGuess && d.record.folder == settings.folder(for: settings.category(id: d.record.category))
        d.record.needsTitle = false
        if !isGuess { d.typed = nil }
        guard clean != d.record.name else { return }
        if d.status == .finished {
            let target = FileNaming.unique(clean, in: d.record.folder)
            guard (try? FileManager.default.moveItem(at: d.record.file, to: target)) != nil else { return }
            d.record.name = target.lastPathComponent
        } else { d.record.name = clean }
        d.record.category = settings.category(for: d.record.name).id
        if goesByType { d.record.folder = settings.folder(for: settings.category(id: d.record.category)) }
        if isGuess { d.suggested = clean }
        dirty = true
    }

    /// Puts it in another folder: the file itself if it is finished, otherwise once it is.
    public func move(_ d: Download, to folder: URL) {
        guard folder != d.record.folder, destinations[d.id] == nil else { return }
        guard d.status == .finished, d.record.ready == nil else { d.record.folder = folder; dirty = true; return }
        let file = d.record.file, target = FileNaming.unique(d.record.name, in: folder, isFolder: isFolder(file)) { url in destinations.values.contains { $0.path.lowercased() == url.path.lowercased() } }
        destinations[d.id] = target
        d.isMoving = Self.volume(file) != Self.volume(folder)
        moves += 1
        let id = d.id, isThere = !isTaken(d) && FileManager.default.fileExists(atPath: file.path), note = state(d)
        DispatchQueue.global(qos: .userInitiated).async {
            var problem: String?
            if isThere { do { Way(from: file, to: target).note(at: note); try Self.moveSafely(file, to: target, id: id) } catch { problem = error.localizedDescription } } else if !Self.isDiskThere(file) { problem = "The disk isn’t connected." }
            let why = problem, hasMoved = isThere && why == nil, saved = SavedFile(target)
            DispatchQueue.main.async { [self] in MainActor.assumeIsolated {
                destinations[d.id] = nil
                d.isMoving = false
                moves -= 1
                if isThere { noted.insert(d.id); dirty = true }
                if hasMoved {
                    d.record.name = target.lastPathComponent
                    d.record.folder = folder
                    d.record.savedAs = saved
                    dirty = true
                }
                // In the meantime, somebody may have removed it with its file.
                let isUnwanted = removed.removeValue(forKey: d.id)?.isUnwanted == true
                if isUnwanted, isThere, (try? trash(d.record.file)) == nil { downloads.append(d) }
                if !isUnwanted, !hasMoved { unmoved.append((d, why)) }
                guard moves == 0, !unmoved.isEmpty else { return }
                defer { unmoved = [] }
                onUnmoved?(unmoved)
            } }
        }
    }
    /// How many are on their way because the user wants them in another folder, and which of them haven't got there.
    @ObservationIgnored private var moves = 0
    @ObservationIgnored private var unmoved: [(download: Download, why: String?)] = []

    public func setAfter(_ action: WhenDone, for d: Download) { d.record.after = action; dirty = true }
    /// Lets it take the place of this file. Only that one: if the download ends up with another name, both stay.
    public func setReplaces(_ file: URL?, for d: Download) { d.record.replaces = file; dirty = true }

    /// Supplies the password of a file on a file host, and tries again.
    public func unlock(_ d: Download, password: String) {
        guard case .service(var order) = d.record.source else { return }
        order.password = password
        d.record.source = .service(order: order)
        begin(d)
    }

    /// Hands the link services to those who need them, whenever the user has changed something about them.
    private func useServices() {
        guard let serviceKey else { return }
        desk.use(settings.services.filter(\.isOn).map { s in (s.id, { try serviceKey(s.id) }) }, proxy: settings.proxy)
    }
    /// The key of a service that is in use is another one now.
    public func servicesChanged() { useServices() }

    /// Goes on although the server gives the file a new date.
    public func continueAnyway(_ d: Download) { d.record.ignoresDates = true; begin(d) }

    /// A website doesn't give out the rest. What there is of it can still be read, and links to what is missing lead to the web.
    public func makeDo(_ d: Download) {
        halt(d) { [self] in
            SiteCopy.makeDo(in: d.record.part)
            d.record.status = .paused
            begin(d)
        }
    }

    /// Supplies the password that a server asked for, and tries again.
    public func signIn(_ d: Download, user: String, password: String, at site: Site?) {
        if let site = site ?? Site(d.record.request.url) { d.record.request.use(Login(site: site, user: user, password: password)) }
        begin(d)
    }

    /// Sockets rarely survive sleep. Waiting for them to time out would waste a minute.
    public func reconnectAll() { downloads.forEach { $0.job?.reconnect() } }

    // MARK: - Fresh links

    /// The next matching link the browser sends will be used to continue this download.
    public func awaitLink(for d: Download) { awaitingLink[d.id] = Date().addingTimeInterval(15 * 60) }
    public func isAwaitingLink(_ d: Download) -> Bool { (awaitingLink[d.id] ?? .distantPast) > Date() }

    public func claimFreshLink(_ offer: Offer) -> Download? {
        awaitingLink = awaitingLink.filter { $0.value > Date() }
        let match = downloads.first { d in
            guard awaitingLink[d.id] != nil else { return false }
            if let size = offer.size, size > 0, let total = d.record.total, d.record.source == nil { return size == total }
            // Nobody knows the size. Then it should at least have the same name, or be from the same website.
            let name = offer.name.map(FileNaming.sanitize) ?? FileNaming.name(disposition: nil, url: offer.request.url, mime: nil)
            if name == d.record.name { return true }
            let homes = [d.record.request.url, d.record.page].compactMap { $0?.host.map(GrabPlan.domain) }
            return awaitingLink.count == 1 && homes.contains(GrabPlan.domain(offer.request.url.host ?? ""))
        }
        guard let match else { return nil }
        awaitingLink[match.id] = nil
        // A link that was refused from the start has never said what the file is called.
        if match.record.received == 0, nameIsGuess(match) { rename(match, to: offer.name ?? FileNaming.name(disposition: nil, url: offer.request.url, mime: nil), isGuess: true) }
        replaceLink(match, with: offer.request)
        return match
    }

    /// The addresses of a video that comes from a player only last for a while. When the user picks the same one again in the
    /// browser, it goes on with the new ones. The engine checks that it is the same video before adding to it.
    public func claimStream(_ offer: Offer) -> Download? {
        guard let source = offer.source, source.needsBrowser, let page = offer.page?.separated.url else { return nil }
        let name = offer.name.map(FileNaming.sanitize), match = downloads.last { d in
            guard d.record.page == page, d.record.name == name, !d.isProvisional, [.paused, .failed].contains(d.status), let old = d.record.source else { return false }
            switch (old, source) {
            case (.hls, .hls): return true
            // A manifest has names for the qualities. Another version of Downpour may have picked another sound, which is soon there again.
            case (.dash(_, let video, let audio), .dash(_, let newVideo, let newAudio)): return video == newVideo && (video != nil || audio == newAudio)
            default: return false
            }
        }
        guard let match else { return nil }
        replaceLink(match, with: offer.request, source: source)
        return match
    }

    /// Continues an unfinished download from a link the user pasted. Everything already downloaded is
    /// kept, and the engine checks that the new link leads to the same file before adding to it.
    public func updateLink(_ d: Download, to url: URL) {
        var request = d.record.request
        request.url = url
        // A new address may well mean a new login token, but the site's cookies are still good.
        request.headers = request.headers.filter { $0.key.lowercased() != "authorization" }
        request.separateLogin()
        // Tokens for the old server are none of a new one's business.
        if Site(request.url) != Site(d.record.request.url) {
            let login = request.login
            request = d.record.request.aimed(at: request.url, from: d.record.page)
            if let login { request.use(login) } // written in the new link itself
        }
        replaceLink(d, with: request)
    }

    /// - Parameter source: for a video that isn't simply a file.
    public func replaceLink(_ d: Download, with request: RequestSpec, source: MediaSource? = nil) {
        guard d.status != .finished else { return }
        awaitingLink[d.id] = nil
        halt(d) { [self] in
            d.record.previousRequest = d.record.request
            if let source { d.record.previousSource = d.record.source; d.record.source = source }
            d.record.request = request
            d.record.request.separateLogin()
            // The old redirect target is what expired. Another server has its own idea of how old the file is, and FTP writes that down in its own way. So then its
            // size counts, and what is in it.
            func isWeb(_ u: URL) -> Bool { u.scheme?.lowercased().hasPrefix("http") == true }
            SegmentedDownload.edit(state(d)) {
                if $0.finalURL.host != request.url.host || isWeb($0.finalURL) != isWeb(request.url) { ($0.etag, $0.lastModified) = (nil, nil) }
                $0.finalURL = request.url
            }
            begin(d)
        }
    }

    // MARK: - Queues

    public func isRunning(queue id: String) -> Bool { runningQueues.contains(id) }
    /// What a queue still has to do, in the order it will do it.
    public func waiting(in id: String) -> [Download] { downloads.filter { $0.status == .queued && $0.record.queue == id } }
    /// The same without what is only there for later.
    private func turns(in id: String) -> [Download] { waiting(in: id).filter { !parked.contains($0.id) } }
    /// The others don't have to wait for one that gets nowhere.
    private func isAtWork(_ d: Download, in id: String) -> Bool { d.isRunning && !d.isStuck && d.record.inQueue && d.record.queue == id }

    public func enqueue(_ list: [Download], to id: String = Queue.main) {
        parked.subtract(list.map(\.id))
        for d in list where d.status != .running && d.status != .finished {
            d.record.status = .queued
            (d.record.inQueue, d.record.comesBack) = (true, false)
            d.record.queue = settings.queue(id).id
            d.record.tries = 0
            d.record.notBefore = nil
            d.record.error = nil
            turnedAway[d.id] = nil
        }
        dirty = true
        advance(id)
    }

    /// Files that the user wants now. A few simply start. More than run at a time take their turn in the main queue, and
    /// then what was waiting there already starts as well.
    public func download(_ list: [Download]) {
        if list.count > settings.queue(Queue.main).maxActive { enqueue(list); return startQueue() }
        if list.count > 1 { leaveBatch(list); batches.append(Batch(queue: nil, ids: Set(list.map(\.id)))) }
        list.forEach(begin)
    }

    /// Whether it is one of several that were started together. Then nothing is said about it alone.
    public func isInBatch(_ d: Download) -> Bool { batches.contains { $0.ids.contains(d.id) } }

    private func leaveBatch(_ list: [Download]) { for i in batches.indices { batches[i].ids.subtract(list.map(\.id)) } }

    /// Once a queue is through, its last file can still be on its way to its folder.
    private func closeBatches() {
        for b in batches where b.queue.map(runningQueues.contains) != true {
            let list = downloads.filter { b.ids.contains($0.id) }
            // One that is starting over has no job for a moment.
            guard !list.contains(where: { $0.isRunning && !$0.isStuck || stopping[$0.id] != nil || destinations[$0.id] != nil || $0.record.waitsForData }) else { continue }
            batches.removeAll { $0.queue == b.queue && $0.ids == b.ids }
            let arrived = list.filter { $0.status == .finished }, failed = list.filter { $0.status == .failed }
            if !arrived.isEmpty || !failed.isEmpty { onBatchDone?(arrived, failed, b.queue.map(settings.queue)) }
        }
    }

    public func startQueue(_ id: String = Queue.main) {
        parked.subtract(waiting(in: id).map(\.id))
        quiet.remove(id)
        run(id)
    }

    private func run(_ id: String) {
        pausedQueues.remove(id)
        stranded[id] = nil
        if runningQueues.insert(id).inserted { busyQueues.remove(id); starts[id] = monotonicNow() }
        forgetTries(in: id)
        if settings.queue(id).keepsUpToDate { lookForChanges(in: id) }
        advance(id)
    }

    /// The next time that it is at work, a queue begins to count anew. Until then, nothing is tried again, and nobody should say so.
    private func forgetTries(in id: String) {
        for d in waiting(in: id) where d.record.tries > 0 || d.record.notBefore != nil { (d.record.tries, d.record.notBefore) = (0, nil); turnedAway[d.id] = nil }
    }

    public func stopQueue(_ id: String = Queue.main) { stop(id); callOff(waiting(in: id)) }

    /// Nothing new begins. What would have to begin again runs to its end, or a file that takes longer than the queue has time would never arrive.
    private func stop(_ id: String) {
        pausedQueues.remove(id)
        if runningQueues.remove(id) != nil { hasEnded = false }
        batches.removeAll { $0.queue == id }
        for d in downloads where d.isRunning && d.record.inQueue && d.record.queue == id {
            // Before anything has come, nothing is lost.
            if d.isAllOrNothing, d.live.received > 0 { spared.insert(d.id); continue }
            halt(d, leaving: .queued) {}
        }
        forgetTries(in: id)
        pausedTogether.subtract(waiting(in: id).map(\.id))
        for d in waiting(in: id) where d.record.waitsForData { d.record.waitsForData = false }
    }

    /// Whatever a queue has dealt with belongs to its message at the end.
    private func take(_ d: Download, into id: String) {
        if !quiet.contains(id) { busyQueues.insert(id) }
        leaveBatch([d])
        if let i = batches.firstIndex(where: { $0.queue == id }) { batches[i].ids.insert(d.id) } else { batches.append(Batch(queue: id, ids: [d.id])) }
    }

    private func advance(_ id: String) {
        guard runningQueues.contains(id) else { return }
        let queue = settings.queue(id), now = Date()
        var running = downloads.count { isAtWork($0, in: id) }
        var isWaiting = checking[id, default: 0] > 0, isStranded = false
        lazy var disks = Self.connected()
        for d in turns(in: id) where d.job == nil && d.status == .queued {
            if isHeldBack(d) || d.record.notBefore ?? .distantPast > now || isFull(d) { isWaiting = true; continue }
            guard running < queue.maxActive else { return }
            let place = place(of: d), missing = Self.disk(of: place) == nil ? nil : Self.missingDisk(of: place, among: disks)
            if missing != d.missingDisk { d.missingDisk = missing }
            if missing != nil { isStranded = true; continue }
            take(d, into: id)
            begin(d)
            if d.isRunning { running += 1 }
        }
        stranded[id] = running == 0 && !isWaiting && isStranded ? stranded[id] ?? monotonicNow() : nil
        if let since = stranded[id], monotonicNow() - since > longestCut {
            // Otherwise the queue would never be through, and what is to follow never come. They go on all the same once their disk is there.
            for d in turns(in: id) {
                guard let disk = d.missingDisk else { continue }
                take(d, into: id)
                d.record.error = Self.isAway(disk)
                giveUp(d, Self.isAway(disk))
            }
        }
        guard running == 0, !isWaiting, !isStranded, !queuesToAdvance.contains(id) else { return }
        runningQueues.remove(id)
        onQueueDone?(queue)
        // A queue that had nothing to do is no reason to shut the Mac down, and neither is one in which something is left for later.
        if busyQueues.remove(id) != nil, waiting(in: id).isEmpty { carryOn(with: queue.after, open: queue.opens.map { URL(fileURLWithPath: $0) }, of: id) }
    }

    /// Asks the servers about every finished file in a queue, a few at a time, and downloads those that are out
    /// of date.
    private func lookForChanges(in id: String) {
        guard checking[id, default: 0] == 0 else { return }
        let list = downloads.filter { d in
            d.status == .finished && d.record.ready == nil && d.record.inQueue && d.record.queue == id && d.record.source == nil && d.record.version != nil && d.record.request.url.scheme?.hasPrefix("http") == true
        }
        guard !list.isEmpty else { return }
        list.forEach(useSavedLogin)
        checking[id] = list.count
        let proxy = settings.proxy, jobs = list.map { ($0.id, $0.record.request) }
        Task { [weak self] in
            await withTaskGroup(of: (UUID, ResourceInfo?).self) { group in
                var next = jobs.makeIterator()
                func more() { if let (id, request) = next.next() { group.addTask { (id, try? await Probe.look(request, proxy: proxy)) } } }
                for _ in 0..<4 { more() }
                for await (download, info) in group {
                    self?.compare(download, info, in: id)
                    more()
                }
            }
        }
    }

    private func compare(_ download: UUID, _ now: ResourceInfo?, in id: String) {
        checking[id, default: 1] -= 1
        if let now, let d = self[download], d.status == .finished, let known = d.record.version {
            // The file stays as it is then. Whoever wonders why there is never a newer one finds that next to it. Versions up to 1.4.0 haven't noted down
            // that some servers call every list a page. Whether it is one shows once it is here.
            let isPage = isPageInstead(now, of: d) && !(known.type == nil && Muxer.kind(of: d.record.file) == "text/plain")
            if isPage, d.record.note == nil { d.record.note = Self.noNews } else if !isPage, d.record.note == Self.noNews { d.record.note = nil }
            if !isPage, known.differs(from: FileVersion(etag: now.etag, lastModified: now.lastModified, size: now.total)) {
                d.record.replaces = d.record.file
                d.record.part = freePart(d.record.name, in: d.record.folder)
                d.record.received = 0
                d.record.total = now.total
                d.record.activeSeconds = 0
                d.record.note = nil
                d.record.status = .queued
                dirty = true
            }
        }
        if checking[id] == 0 { checking[id] = nil }
        advance(id)
    }

    private static let noNews = "Couldn’t check for a newer version. The server sent a web page, so you may have to sign in there and download it again."

    // MARK: - Afterwards

    private func carryOn(with action: WhenDone, open file: URL?, of queue: String? = nil) {
        switch action {
        case .nothing: break
        case .open: if let file { onOpen?(file) }
        case .quit, .sleep, .shutDown: (farewell, farewellQueue) = (action, queue)
        }
    }

    /// Something new has begun before that could happen, so it has to wait once more.
    /// - Parameter action: nil if the user hasn't asked for anything in particular.
    public func postpone(_ action: WhenDone?) { if let action { farewell = farewell ?? action } else { hasEnded = true } }
    /// Whether the queue that has asked for this wants something else by now. If that is anything of the kind, it comes next.
    @discardableResult public func takeBack(_ action: WhenDone) -> Bool {
        guard let id = farewellQueue else { return false }
        let wish = settings.queues.first { $0.id == id }?.after ?? .nothing
        guard wish != action else { return false }
        farewell = [.quit, .sleep, .shutDown].contains(wish) ? wish : nil
        return true
    }
    /// What the user has asked for happens within a minute.
    public var isLeaving = false { didSet { if isLeaving != oldValue { updateActivity() } } }

    /// Nobody wants their Mac to go to sleep under a download that has nothing to do with it.
    private func sayGoodbyeIfIdle() {
        guard farewell != nil || hasEnded, runningQueues.isEmpty, destinations.isEmpty, !Tool.isHandingOver, !downloads.contains(where: isUnderWay) else { return }
        if let action = farewell {
            guard !isAwaited else { return }
            farewell = nil
            hasEnded = false
            onAllDone?(action)
        } else if !isExpecting, !downloads.contains(where: { $0.record.waitsForData }) {
            hasEnded = false
            onNothingLeft?()
        }
    }

    /// Whether something goes on by itself later. A queue only counts if the Mac stays awake for it, because it would be missed otherwise.
    private var isAwaited: Bool { downloads.contains { $0.record.waitsForData } || isExpecting && settings.staysAwake && power().isPluggedIn }

    // MARK: - Data limit

    /// What has been downloaded since the current period began.
    struct DataUse: Codable, Equatable {
        var began = Date.distantPast
        var used: Int64 = 0
        func ends(_ quota: Quota) -> Date { began.addingTimeInterval(Double(quota.hours) * 3600) }
    }

    public var dataUsed: Int64 { data.ends(settings.quota) > Date() ? data.used : 0 }

    /// Adds what arrived since the last look.
    private func count(_ s: JobSnapshot, for d: Download) {
        let before = d.recent.received ?? d.record.received
        guard settings.quota.isOn, s.received > before else { return }
        if data.ends(settings.quota) <= Date() { data = DataUse(began: Date()) }
        data.used += s.received - before
    }

    private func checkDataLimit() {
        if let until = dataLimitUntil, Date() >= until { return liftDataLimit() }
        if dataLimitUntil == nil {
            guard settings.quota.isOn, data.used >= settings.quota.bytes, data.ends(settings.quota) > Date() else { return }
            dataLimitUntil = data.ends(settings.quota)
        }
        for d in downloads where d.job != nil && !d.isProvisional {
            // One that has everything only needs a moment to finish.
            if case .processing = d.live.phase { continue }
            if let total = d.live.total, d.live.totalIsExact, d.live.received >= total { continue }
            let status = d.record.inQueue ? Record.Status.queued : .paused
            if d.isAllOrNothing, isTooLarge(d) { halt(d, leaving: status) { [self] in failed(d, Self.tooLarge) }; continue }
            d.record.waitsForData = true
            halt(d, leaving: status) {}
        }
    }

    /// The server only sends it from the beginning, and the data limit ends before it does. So it would use all of that up again and again.
    private func isTooLarge(_ d: Download) -> Bool {
        settings.quota.isOn && d.resumable == false && (d.total.map { $0 > settings.quota.bytes } ?? (d.received >= settings.quota.bytes))
    }
    private static let tooLarge = DownloadError.unsupported("This file is larger than your data limit, and the server only sends it from the beginning. Raise the limit in Settings > Speed, then try again.")

    /// The period is over, or the user doesn't want to wait.
    public func liftDataLimit(startingAgain: Bool = true) {
        if startingAgain { data = DataUse() }
        dataLimitUntil = nil
        letGo()
        runningQueues.forEach(advance)
        dirty = true
    }

    /// Whether it still has to wait because of the data limit. When that is over, those that have to begin again go on one after the other: together, they can need
    /// more than there is in one period. Then the limit would stop them every time, and none of them would ever arrive.
    private func isHeldBack(_ d: Download) -> Bool {
        dataLimitUntil != nil || settings.quota.isOn && d.record.waitsForData && d.resumable == false && downloads.contains { $0.isRunning && $0.resumable == false && !$0.isStuck }
    }
    private func letGo() {
        for d in downloads where d.record.waitsForData && !isHeldBack(d) {
            // These begin when it is their turn.
            if d.resumable == false, d.record.inQueue, runningQueues.contains(d.record.queue) { continue }
            d.record.waitsForData = false
            if isOnItsOwn(d, runningQueues) { begin(d) }
        }
    }

    /// Reorders the list, which is also the order the queue works in.
    public func move(_ ids: Set<UUID>, by offset: Int) {
        let order = offset < 0 ? Array(downloads.indices) : downloads.indices.reversed(), step = offset < 0 ? -1 : 1
        for i in order where ids.contains(downloads[i].id) {
            // Between those that wait in the same queue, there can be many others.
            var j = i + step
            while downloads.indices.contains(j), downloads[j].status != .queued || downloads[j].record.queue != downloads[i].record.queue { j += step }
            guard downloads.indices.contains(j), !ids.contains(downloads[j].id) else { continue }
            downloads.swapAt(i, j)
        }
        dirty = true
    }

    private func checkSchedules() {
        let now = clock()
        defer { lastScheduleCheck = now }
        for q in settings.queues { if let begins = isDue(q) { if begins { startQueue(q.id) } else { stop(q.id) } } }
    }

    /// Whether a queue should have begun since the last look, or stopped. Nil if neither.
    private func isDue(_ q: Queue) -> Bool? {
        // After a long sleep, both can have been missed. The later one counts. But a run isn't made up for days later, when nobody expects it any more.
        let now = clock(), start = q.schedule.start(after: max(lastScheduleCheck, now.addingTimeInterval(-24 * 3600)), until: now), stop = q.schedule.stop(after: lastScheduleCheck, until: now)
        if let stop, stop > start ?? .distantPast { return false }
        return start == nil ? nil : true
    }

    /// Whether a queue that has hours would be at work now.
    private func isOpen(_ q: Queue) -> Bool {
        let now = clock()
        return q.schedule.start(after: now.addingTimeInterval(-24 * 3600), until: now).map { q.schedule.stop(after: $0, until: now) == nil } ?? false
    }

    // MARK: - Housekeeping

    private func tick() {
        var sum = 0.0
        let shows = isWatched || ticks % 4 == 0
        for d in downloads {
            guard let job = d.job else { continue }
            let s = job.snapshot()
            if shows || s.phase != d.phase, s != d.live, s.phase != .idle { count(s, for: d); show(s, of: d) }
            if ticks % 4 == 0, d.live.speed > 0 { d.notePace() }
            if d.live.allowed != nil, let site = site(of: d) { counting.insert(site) }
            if s.phase == .downloading { d.recent.seconds += 0.25 }
            if !d.isProvisional { sum += s.speed }
            isMoving = true
            watch(d, s)
        }
        if ticks % 4 == 0 || (speed > 0) != (sum > 0), speed != sum { speed = sum }
        ticks += 1
        if ticks % 4 == 0, sum > 0 || history.contains(where: { $0 > 0 }) { history = Array((history + [sum]).suffix(90)) }
        checkDataLimit()
        lookAtCrowds()
        // Something may have been waiting for another try.
        if ticks % 4 == 0 { if dataLimitUntil == nil { letGo() }; lookForDisks(); runningQueues.forEach(advance); updateActivity() }
        if !batches.isEmpty { closeBatches() }
        sayGoodbyeIfIdle()
        // Also if the clock was wrong, and has been put back.
        if abs(clock().timeIntervalSince(lastScheduleCheck)) > 5 { checkSchedules() }
        // The engine keeps notes of its own about what has arrived. In the list, that can wait.
        let since = Date().timeIntervalSince(lastSave)
        if since > 2, dirty || downloads.contains(where: \.isUnsaved) || isMoving && since > 30 { save() }
    }

    /// Notices when nothing has happened to a download for hours. It goes on, but the Mac doesn't have to stay on for that.
    private func watch(_ d: Download, _ s: JobSnapshot) {
        // Not every service says how far it is. If it says how fast, that will do.
        if s.received != d.news.received || s.fraction != d.news.share || s.speedElsewhere != nil { d.news = (s.received, s.fraction, monotonicNow()) }
        let isStuck = monotonicNow() - d.news.at > patience
        guard isStuck != d.isStuck else { return }
        d.isStuck = isStuck
        // It is the same as if it couldn't be had: there is nothing left to do.
        if isStuck, !d.isProvisional { hasEnded = true }
    }

    /// Whether something is downloading, will try again in a moment, or is on its way to its folder.
    public var isBusy: Bool { dataLimitUntil == nil && !runningQueues.isEmpty || !destinations.isEmpty || downloads.contains(where: isUnderWay) }
    /// Not while the user is being asked which files of a torrent they want. If nobody is there to say so, that never ends.
    private func isUnderWay(_ d: Download) -> Bool { (d.job != nil || d.isRunning && turnedAway[d.id] != nil || unsaved[d.id] != nil) && !d.isStuck && !(d.isProvisional && d.live.isAsking) }

    /// Whether downloads are waiting for a queue that starts by itself in the next hours. A Mac that is asleep by then would miss it.
    public var isExpecting: Bool {
        let soon = clock().addingTimeInterval(12 * 3600)
        // What the data limit has stopped goes on by itself, too.
        if let until = dataLimitUntil, until < soon, !runningQueues.isEmpty || downloads.contains(where: { $0.record.waitsForData }) { return true }
        // Not after now: a run that has just become due begins with the next look at the schedules.
        return settings.queues.contains { q in q.schedule.isOn && (q.schedule.next(after: lastScheduleCheck) ?? .distantFuture) < soon && downloads.contains { $0.status == .queued && $0.record.queue == q.id } }
    }

    /// Keeps the Mac awake if there is a reason to, and the app from being slowed down while nobody looks at it.
    private func updateActivity() {
        // Without a moment in between: macOS begins to fall asleep in the very second in which nobody objects any more.
        let isLeaving = isLeaving || farewell != nil && !isBusy && runningQueues.isEmpty && !isAwaited, isBusy = isBusy || isLeaving
        var new = Wakefulness.asUsual
        if settings.staysAwake, isBusy || isExpecting {
            let power = power()
            // Waiting for hours isn't worth a battery.
            if isBusy || power.isPluggedIn { new = settings.wakefulness(on: power) }
        }
        // A Mac that falls asleep during the last minute would never shut down.
        if isLeaving, new == .asUsual { new = .untilDone }
        if wakefulness != new { wakefulness = new }
        let options: ProcessInfo.ActivityOptions? = new != .asUsual ? .userInitiated : isBusy ? .userInitiatedAllowingIdleSystemSleep : nil
        // macOS shows this to people who want to know why their Mac doesn't go to sleep.
        let reason = isBusy ? "Downloading" : "Waiting to download"
        guard options != activity?.options || options != nil && reason != activity?.reason else { return }
        let old = activity
        activity = options.map { ($0, reason, ProcessInfo.processInfo.beginActivity(options: $0, reason: reason)) }
        if let old { ProcessInfo.processInfo.endActivity(old.token) }
    }

    private func state(_ d: Download) -> URL { home.appendingPathComponent("State/\(d.id.uuidString).json") }

    public func save() {
        dirty = false
        isMoving = false
        downloads.forEach { $0.isUnsaved = false }
        lastSave = Date()
        if write(written, to: "downloads.json") {
            for id in noted { try? FileManager.default.removeItem(at: home.appendingPathComponent("State/\(id.uuidString).json")) }
            noted = []
        }
        write(QueueNotes(checked: lastScheduleCheck, running: runningQueues, paused: pausedQueues, parked: parked, taken: taken, spared: spared), to: "queues.json")
        if settings.quota.isOn { write(data, to: "data-use.json") }
    }

    /// The list as it is saved. Nobody has agreed yet to those that a window still asks about. But if the app ends without a word now, they would be
    /// nowhere: the browser has given up its own copy, and what has arrived would stay on the disk for ever. So the next start finds them as well, paused.
    private var written: [Record] {
        downloads.filter { !$0.isProvisional || isWorthKeeping($0) }.map { d in
            var r = d.upToDate
            if d.isProvisional, r.status == .running { r.status = .paused }
            if d.isProvisional { r.replaces = nil }
            return r
        }
    }

    /// Whether there is something that would be lost without an answer. A torrent whose files have still to be chosen is only at the link service.
    private func isWorthKeeping(_ d: Download) -> Bool {
        let isTorrent = if case .service(let order) = d.record.source { order.isTorrent } else { false }
        return d.status == .finished || d.received > 0 || d.job != nil && !isTorrent
    }

    @discardableResult private func write(_ value: some Encodable, to name: String) -> Bool {
        let url = home.appendingPathComponent(name)
        guard let data = try? JSONEncoder().encode(value), (try? data.write(to: url, options: .atomic)) != nil else { return false }
        // The list can contain cookies for unfinished downloads.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }

    private func settingsChanged(from old: Settings) {
        write(settings, to: "settings.json")
        ProxySettings.current = settings.proxy
        if settings.services != old.services || settings.proxy != old.proxy { useServices() }
        let limit = settings.limitOn ? settings.limit : 0
        if limiter.limit != limit {
            limiter.limit = limit
            downloads.forEach { $0.job?.limitChanged() }
        }
        if settings.connections != old.connections || settings.sites != old.sites {
            for d in downloads where d.record.connections == nil { d.job?.setConnections(settings.connections(for: d.record.request.url.host)) }
        }
        if settings.staysAwake != old.staysAwake || settings.staysAwakeClosed != old.staysAwakeClosed { updateActivity() }
        if settings.queues != old.queues {
            // What was in a deleted queue moves to the main one.
            let known = Set(settings.queues.map(\.id))
            for d in downloads where !known.contains(d.record.queue) { d.record.queue = Queue.main; dirty = true }
            runningQueues.formIntersection(known)
            runningQueues.forEach(advance)
            // What the queue wanted once it was through can still be waiting for something else.
            if let action = farewell { takeBack(action) }
        }
        if settings.quota != old.quota, dataLimitUntil != nil {
            if !settings.quota.isOn || data.used < settings.quota.bytes || data.ends(settings.quota) <= Date() { liftDataLimit(startingAgain: false) }
            else { dataLimitUntil = data.ends(settings.quota) }
        }
        onSettings?(settings)
    }

    /// Saves everything and stops cleanly. Calls back when it is safe to quit.
    /// - Parameter isAlone: the Mac shuts down by itself, so nobody is there to say where the downloads should go that a window still asks about.
    public func shutDown(isAlone: Bool = false, _ done: @escaping () -> Void) {
        // One that never started working has nothing to save, and must not write down that everything is paused.
        guard let timer else { return done() }
        timer.invalidate()
        let kept = downloads.filter { isAlone && $0.isProvisional && isWorthKeeping($0) }, unwanted = downloads.filter { d in d.isProvisional && !kept.contains { $0 === d } }
        // What is here goes where it would by itself. The others are in the list the next time.
        for d in kept where d.status == .finished {
            d.isProvisional = false
            d.record.replaces = nil
            d.record.note = d.record.note ?? "Saved here because this Mac shut down before you chose a folder."
            settle(d)
        }
        let group = DispatchGroup()
        for d in downloads {
            guard let job = d.job else { continue }
            if unwanted.contains(where: { $0 === d }) {
                d.record.status = .paused
                // Without an answer until now, it is a no.
                if let job = job as? ServiceDownload { group.enter(); job.takeBack { group.leave() } }
            }
            group.enter()
            job.stop { DispatchQueue.main.async { MainActor.assumeIsolated { self.absorb(job.snapshot(), into: d); group.leave() } } }
        }
        group.notify(queue: .main) { MainActor.assumeIsolated {
            for d in unwanted { for file in [d.record.part, self.state(d)] { try? FileManager.default.removeItem(at: file) } }
            self.downloads.removeAll { d in unwanted.contains { $0 === d } }
            self.save()
            // Files that are being copied to another disk get a while to arrive. The next launch would do it
            // again, from the beginning.
            self.whenMoved(by: Date().addingTimeInterval(30)) {
                // Still marked as running, so the next launch picks them up again. What is still on its way begins again then, also if it was removed from
                // the list.
                self.downloads += self.removed.values.filter { !$0.isUnwanted && $0.download.record.ready != nil }.map(\.download)
                for (id, target) in self.destinations { try? FileManager.default.removeItem(at: Self.onTheWay(to: target, id)) } // half a copy, which nobody sees
                self.save()
                done()
            }
        } }
    }

    private func whenMoved(by deadline: Date, _ done: @escaping () -> Void) {
        if destinations.isEmpty || Date() > deadline { return done() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { self.whenMoved(by: deadline, done) } }
    }
}

/// Marks files the way browsers do, so macOS checks downloaded apps before opening them and Finder can
/// show where a file came from.
enum Provenance {
    /// - Parameter onlyIfMissing: leaves what is marked as it is. Somebody may have agreed to open it by now.
    static func mark(_ file: URL, source: URL, page: URL?, onlyIfMissing: Bool = false) {
        func put(on file: URL, _ source: URL, _ page: URL?) {
            if onlyIfMissing, getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0 { return }
            Self.put(on: file, source, page)
        }
        put(on: file, source, page)
        guard (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return }
        let inside = FileManager.default.enumerator(at: file, includingPropertiesForKeys: [.isSymbolicLinkKey])
        // The folders as well, because an app is one, and that is where macOS looks. But nothing that a link leads to.
        while let next = inside?.nextObject() as? URL { if (try? next.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false { put(on: next, source, page) } }
    }

    private static func put(on file: URL, _ source: URL, _ page: URL?) {
        var url = file
        var values = URLResourceValues()
        var info: [String: Any] = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload, kLSQuarantineAgentNameKey as String: "Downpour",
                                   kLSQuarantineTimeStampKey as String: Date(), kLSQuarantineDataURLKey as String: source]
        if let page { info[kLSQuarantineOriginURLKey as String] = page }
        values.quarantineProperties = info
        try? url.setResourceValues(values)

        let origins = [source.absoluteString] + (page.map { [$0.absoluteString] } ?? [])
        if let data = try? PropertyListSerialization.data(fromPropertyList: origins, format: .binary, options: 0) {
            _ = data.withUnsafeBytes { setxattr(file.path, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, data.count, 0, 0) }
        }
    }
}

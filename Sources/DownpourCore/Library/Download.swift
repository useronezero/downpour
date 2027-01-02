import Foundation
import Observation

/// What is remembered about a download between launches.
public struct Record: Codable, Identifiable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case queued, running, paused, finished, failed }

    public var id = UUID()
    public var request: RequestSpec
    /// Set for streaming video, which isn't a single file on the server.
    public var source: MediaSource?
    public var page: URL?
    public var name: String
    /// The name comes from the page that a video was found on. The download gives it its own as soon as the engine says what
    /// that is, unless the user has decided about it.
    public var needsTitle = false
    public var folder: URL
    public var category: String
    public var status = Status.paused
    public var error: DownloadError?
    public var total: Int64?
    public var received: Int64 = 0
    public var resumable: Bool?
    public var added = Date()
    public var finished: Date?
    /// Seconds spent actually downloading, for the average speed.
    public var activeSeconds: Double = 0
    public var connections: Int?
    /// Bytes per second. Zero means no limit of its own.
    public var limit: Int64 = 0
    public var part: URL
    /// Waiting its turn, or started by the queue rather than by hand.
    public var inQueue = false
    /// Which queue that is.
    public var queue = Queue.main
    /// Somebody has paused it there or started it by hand, so it is on its own. Once it has arrived, it belongs to its queue again, which may keep it up to date.
    public var comesBack = false
    /// How often the queue has given it another chance, and when the next one may start.
    public var tries = 0
    public var notBefore: Date?
    /// Stopped because the data limit was reached. Continues by itself.
    public var waitsForData = false
    /// The file that the user agreed to replace. If this download ends up with another name, it replaces nothing.
    public var replaces: URL?
    /// Complete, but still in its temporary place, because it couldn't be moved yet.
    public var ready: URL?
    /// How the finished file looked when it was put in its place, to notice if someone has changed it since.
    public var savedAs: SavedFile?
    /// The user knows that the file is still the same, whatever date the server gives it.
    public var ignoresDates = false
    /// What to do when this one is done.
    public var after = WhenDone.nothing
    /// Tells whether the file on the server is still the one that was downloaded.
    public var version: FileVersion?
    /// What was used before the link was updated, until the new one has proved to be the same file.
    public var previousRequest: RequestSpec?
    public var previousSource: MediaSource?
    /// What the user should know about it, such as that it has another quality than they had chosen.
    public var note: String?
    /// The name that somebody has typed, as long as the server hasn't said what kind of file it is. That may take until after the next restart.
    public var typed: String?

    /// Said like this even where it is a folder. Otherwise the disk would be asked each time, and one in the network can take minutes to answer.
    public var file: URL { folder.appendingPathComponent(name, isDirectory: false) }

    init(id: UUID = UUID(), request: RequestSpec, source: MediaSource? = nil, page: URL? = nil, name: String, folder: URL, category: String, part: URL) {
        self.id = id; self.request = request; self.source = source; self.page = page
        self.name = name; self.folder = folder; self.category = category; self.part = part
    }

    /// Only what a download cannot do without has to be there, so that a list written by another version
    /// of the app still opens.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(UUID.self, forKey: .id), request: try c.decode(RequestSpec.self, forKey: .request),
                  source: try? c.decodeIfPresent(MediaSource.self, forKey: .source), page: try? c.decodeIfPresent(URL.self, forKey: .page),
                  name: try c.decode(String.self, forKey: .name), folder: try c.decode(URL.self, forKey: .folder),
                  category: (try? c.decode(String.self, forKey: .category)) ?? Category.other.id, part: try c.decode(URL.self, forKey: .part))
        c.read(.status, &status); c.read(.received, &received); c.read(.added, &added); c.read(.activeSeconds, &activeSeconds)
        c.read(.limit, &limit); c.read(.inQueue, &inQueue); c.read(.queue, &queue); c.read(.comesBack, &comesBack); c.read(.tries, &tries)
        c.read(.waitsForData, &waitsForData); c.read(.needsTitle, &needsTitle); c.read(.after, &after); c.read(.ignoresDates, &ignoresDates)
        error = try? c.decodeIfPresent(DownloadError.self, forKey: .error)
        total = try? c.decodeIfPresent(Int64.self, forKey: .total)
        resumable = try? c.decodeIfPresent(Bool.self, forKey: .resumable)
        finished = try? c.decodeIfPresent(Date.self, forKey: .finished)
        connections = try? c.decodeIfPresent(Int.self, forKey: .connections)
        notBefore = try? c.decodeIfPresent(Date.self, forKey: .notBefore)
        version = try? c.decodeIfPresent(FileVersion.self, forKey: .version)
        replaces = try? c.decodeIfPresent(URL.self, forKey: .replaces)
        ready = try? c.decodeIfPresent(URL.self, forKey: .ready)
        savedAs = try? c.decodeIfPresent(SavedFile.self, forKey: .savedAs)
        previousRequest = try? c.decodeIfPresent(RequestSpec.self, forKey: .previousRequest)
        previousSource = try? c.decodeIfPresent(MediaSource.self, forKey: .previousSource)
        note = try? c.decodeIfPresent(String.self, forKey: .note)
        typed = try? c.decodeIfPresent(String.self, forKey: .typed)
    }
}

/// Size and date of a file on this Mac.
public struct SavedFile: Codable, Equatable, Sendable {
    var size: Int64
    var modified: Date

    init?(_ file: URL) {
        guard let a = try? FileManager.default.attributesOfItem(atPath: file.path), let size = a[.size] as? Int64, let modified = a[.modificationDate] as? Date else { return nil }
        self.size = size
        self.modified = modified
    }
}

/// How a server tells one version of a file from the next.
public struct FileVersion: Codable, Equatable, Sendable {
    public var etag: String?
    public var lastModified: String?
    public var size: Int64?
    /// What the server calls it, unless that was in doubt. One that calls everything a page does so again the next time.
    public var type: String?

    /// False when there is nothing to compare, because fetching a file again for no reason is worse.
    func differs(from now: FileVersion) -> Bool {
        if let size, let other = now.size, size != other { return true }
        // Some servers always say "just now", and mirrors can disagree about the date or the ETag of the very same file.
        if let lastModified, let other = now.lastModified { return lastModified != other && (etag == nil || now.etag == nil || etag != now.etag) }
        if let etag, let other = now.etag { return etag != other }
        return false
    }
}

/// A download as the app shows it: its record plus what is happening right now.
@MainActor @Observable
public final class Download: Identifiable {
    public nonisolated let id: UUID
    /// What the app shows for its file. It is kept here so that it is gone when nobody has this download any more.
    @ObservationIgnored public var picture: AnyObject?
    /// Every view that shows a name or a status depends on this, down to the menus of the main window. So it only changes when
    /// there is something new in it, and not with every piece that arrives.
    public internal(set) var record: Record { didSet { isUnsaved = true } }
    /// What changes several times a second. Only for views that show nothing else.
    public internal(set) var live = JobSnapshot() {
        didSet {
            if phase != live.phase { phase = live.phase }
            if isElsewhere != live.isElsewhere { isElsewhere = live.isElsewhere }
            if contents != live.contents { contents = live.contents }
            if (live.speed > 0) != (pace.speed > 0) { notePace() }
        }
    }
    /// The same as in `live`, for everything else.
    public private(set) var phase = JobPhase.idle
    public private(set) var isElsewhere = false
    public private(set) var contents: [RemoteFile] = []
    /// Brought up to date once a second. Nobody can read numbers that change faster than that.
    private var pace: (speed: Double, eta: TimeInterval?) = (0, nil)
    func notePace() { pace = (live.speed, live.eta) }
    /// The name of the disk that it waits for, because nobody has connected it.
    public internal(set) var missingDisk: String?
    /// What the server says it is.
    public internal(set) var mime: String?
    /// A web page is coming where a file should be, and nobody has said that they want it. If it is none after all, everything is fine.
    @ObservationIgnored var isPageInstead = false
    /// It is being copied to another disk, where its folder is.
    public internal(set) var isMoving = false
    /// Started in the background while the user is still being asked about it.
    public internal(set) var isProvisional = false
    @ObservationIgnored var job: (any DownloadJob)?
    @ObservationIgnored let limiter = RateLimiter()
    @ObservationIgnored var isUnsaved = false
    /// The name that Downpour has come up with. As long as it still has that one, nobody has chosen another.
    @ObservationIgnored var suggested: String?
    /// What somebody has typed instead, as long as the server hasn't said what kind of file it is.
    var typed: String? { get { record.typed } set { if record.typed != newValue { record.typed = newValue } } }
    /// What has arrived since the job began, and for how many seconds something did. Becomes part of the record when the job ends.
    @ObservationIgnored var recent: (received: Int64?, seconds: Double) = (nil, 0)
    /// What had arrived and how far a service was when there was last something new, and when that was. The clock stands still while the
    /// Mac is asleep.
    @ObservationIgnored var news: (received: Int64, share: Double?, at: Double) = (0, nil, 0)
    /// When its job was started, by the same clock.
    @ObservationIgnored var begun = 0.0
    /// Whether its server has let it in since then.
    @ObservationIgnored var isLetIn = false
    /// Whether no other one has been there in the meantime.
    @ObservationIgnored var isAlone = true
    /// Nothing has happened to it for hours, although it is running: nobody has the torrent any more, or there is no network.
    @ObservationIgnored var isStuck = false
    /// The record as it would be if the job ended now.
    var upToDate: Record {
        var r = record
        if let received = recent.received { r.received = received }
        r.activeSeconds += recent.seconds
        return r
    }
    func writeDown() {
        record = upToDate
        recent = (nil, 0)
    }

    init(_ record: Record) {
        id = record.id
        self.record = record
        limiter.limit = record.limit
    }

    public var status: Record.Status { record.status }
    public var isRunning: Bool { record.status == .running }
    public var received: Int64 { isRunning && live.phase != .connecting ? max(live.received, 0) : recent.received ?? record.received }
    public var total: Int64? { record.status == .finished ? record.total : live.total ?? record.total }
    public var speed: Double { isRunning ? pace.speed : 0 }
    public var eta: TimeInterval? { isRunning ? pace.eta : nil }
    public var resumable: Bool? { record.resumable }
    /// The server only sends it from the beginning. So whatever stops it now, all that has arrived is lost.
    public var isAllOrNothing: Bool { isRunning && job != nil && record.resumable == false }
    /// How much room it still needs, if that was more than there is. Zero if nobody knows.
    public var lacksRoom: Int64? {
        guard status == .failed, case .diskFull(let needed)? = record.error else { return nil }
        // What failed can be a small piece somewhere on the way.
        let need = max(needed, (record.total ?? 0) - record.received)
        return need < 1_000_000 ? 0 : need
    }
    /// Whether it grows in the folder where it will be. Videos and a few others are put together on the startup disk before that, so another folder doesn't help them.
    public var growsInItsFolder: Bool { switch record.source { case nil, .service: true; default: false } }
    public var progress: Double? {
        if record.status == .finished { return 1 }
        if isRunning, let p = live.progress { return p }
        guard let total, total > 0 else { return nil }
        return min(1, Double(record.received) / Double(total))
    }

    public var averageSpeed: Double? {
        guard let total = record.total, record.activeSeconds > 0.2 else { return nil }
        return Double(total) / record.activeSeconds
    }
}

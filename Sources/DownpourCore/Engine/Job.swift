import Foundation

public enum JobPhase: Equatable, Sendable {
    case idle
    case connecting
    case downloading
    /// Every connection failed; trying again after a pause.
    case retrying
    case offline
    /// All bytes are here; joining or converting them.
    case processing(String)
    case stopped
    case finished
    case failed(DownloadError)
}

public struct ConnectionInfo: Identifiable, Equatable, Sendable {
    public enum Status: String, Sendable { case idle, connecting, receiving, waiting }
    public let id: Int
    public var received: Int64
    public var speed: Double
    public var status: Status
}

/// A stretch of the file, for drawing. All values are fractions of the whole.
public struct Stretch: Equatable, Sendable {
    public var start: Double
    public var filled: Double
    public var end: Double
    public var active: Bool

    public init(start: Double, filled: Double, end: Double, active: Bool) { self.start = start; self.filled = filled; self.end = end; self.active = active }
}

public struct JobSnapshot: Equatable, Sendable {
    public var phase: JobPhase = .idle
    public var received: Int64 = 0
    public var total: Int64?
    /// False when `total` is an estimate, as with streaming video.
    public var totalIsExact = true
    /// Set when progress is better measured in something other than bytes.
    public var fraction: Double?
    public var speed: Double = 0
    public var resumable: Bool?
    public var spans: [Stretch] = []
    public var connections: [ConnectionInfo] = []
    /// Set when the server has turned away some of the connections that the user wanted: how many it puts up with, as far as we know.
    public var allowed: Int?
    /// The server turns everybody away for now. It is asked again after longer and longer pauses.
    public var isBusy = false
    /// The server has said no, but that may only be because others of ours are there. It is asked again when they are done.
    public var isRefused = false
    /// What the user should know about the result, in a sentence.
    public var note: String?
    /// Where the unfinished file is by now, if people can move it.
    public var part: URL?
    /// A link service is still busy with it. The progress is that of the service, and nothing arrives here yet.
    public var isElsewhere = false
    /// How fast it gets it, if it says so.
    public var speedElsewhere: Double?
    /// The files that a link service has for it, to choose from.
    public var contents: [RemoteFile] = []
    /// The user has still to choose among them, and nothing happens before that.
    public var isAsking = false

    public init() {}

    public var progress: Double? {
        if let fraction { return fraction }
        guard let total, total > 0 else { return nil }
        return min(1, Double(received) / Double(total))
    }

    public var eta: TimeInterval? {
        guard speed > 0, let total, total >= received else { return nil }
        return Double(total - received) / speed
    }

    /// Several downloads that belong together, drawn next to each other.
    static func together(_ parts: [JobSnapshot]) -> JobSnapshot {
        if parts.count == 1 { return parts[0] }
        var s = JobSnapshot()
        s.received = parts.reduce(0) { $0.plus($1.received) }
        s.speed = parts.reduce(0) { $0 + $1.speed }
        s.connections = parts.flatMap(\.connections)
        s.resumable = parts.contains { $0.resumable == false } ? false : parts.contains { $0.resumable == true } ? true : nil
        guard !parts.isEmpty, parts.allSatisfy({ $0.total != nil }) else { return s }
        let total = parts.reduce(Int64(0)) { $0.plus($1.total ?? 0) }
        s.total = total
        s.totalIsExact = parts.allSatisfy(\.totalIsExact)
        var start = 0.0
        for p in parts where total > 0 {
            let share = Double(p.total ?? 0) / Double(total)
            for span in p.spans.isEmpty ? [Stretch(start: 0, filled: p.progress ?? 0, end: 1, active: false)] : p.spans {
                s.spans.append(Stretch(start: start + span.start * share, filled: start + span.filled * share, end: start + span.end * share, active: span.active))
            }
            start += share
        }
        return s
    }
}

public enum JobEvent: Sendable {
    /// The server answered and the download is under way.
    case ready(ResourceInfo)
    /// The complete file is at this location.
    case finished(URL)
    case failed(DownloadError)
}

/// One running download, whatever kind it is. Events arrive on a private queue.
public protocol DownloadJob: AnyObject {
    var onEvent: ((JobEvent) -> Void)? { get set }
    func start()
    /// Stops and keeps progress for later. `completion` runs once nothing is writing any more.
    func stop(completion: (() -> Void)?)
    func snapshot() -> JobSnapshot
    func setConnections(_ count: Int)
    func limitChanged()
    /// The Mac woke up or the network changed, so existing connections are probably dead.
    func reconnect()
}

extension DownloadJob where Self: Sendable {
    /// Runs it from beginning to end. Cancelling the task stops it, and it keeps what it has.
    /// - Parameter onReady: called when the download is under way. It is stopped if this throws.
    func run(onReady: @escaping (ResourceInfo) throws -> Void = { _ in }) async throws -> URL {
        let answer = Answer<URL>()
        onEvent = { [weak self] event in
            switch event {
            case .ready(let info): do { try onReady(info) } catch { self?.stop { answer.give(.failure(error)) } }
            case .finished(let file): answer.give(.success(file))
            case .failed(let error): answer.give(.failure(error))
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                answer.wait(c)
                start()
                // It may have been cancelled before there was anything to stop.
                if Task.isCancelled { stop(completion: nil) }
            }
        } onCancel: { stop { answer.give(.failure(CancellationError())) } }
    }
}

/// What fetches a part of a video: the regular engine for an ordinary file, `PieceDownload` for many small ones, or yt-dlp.
protocol PartJob: AnyObject, Sendable {
    func snapshot() -> JobSnapshot
    func setConnections(_ count: Int)
    func limitChanged()
    func reconnect()
}
extension SegmentedDownload: PartJob {}

public struct EngineOptions: Sendable {
    public var connections = 16
    public var minSplit: Int64 = 256 << 10
    /// On a disk that can't leave gaps in a file, the connections stay together, so that macOS doesn't fill it with zeros first. Up to this size, that is
    /// quicker than the additional requests it takes.
    public var mostFilled: Int64 = 256 << 20
    /// How many times to retry in a row without receiving a single byte.
    public var maxAttempts = 12
    /// For how long to go on after the last byte, in seconds, if nobody can be reached. That may only be the router, which is starting
    /// again. A server that says no isn't asked for that long.
    public var patience: Double = 180
    /// Seconds without data before a connection is replaced.
    public var stallTimeout: Double = 10
    /// The same where that would mean to begin again. Most servers give up by themselves after a minute, so after this, it is dead.
    public var longestPause: Double = 90
    /// Seconds to wait for the first answer. Some servers build the file on demand.
    public var firstAnswerTimeout: Double = 60
    public var proxy: ProxySettings?
    /// The link has led to the file before. So if nobody can be reached, it isn't because there is nobody.
    public var hasWorked = false
    /// Continue even if the server now gives the file another date.
    public var ignoresDates = false
    /// Continue even if it gives it another ETag as well, because the user has said that it is the same file.
    public var goesOnAnyway = false
    /// The most to ask for at a time. Some servers are slow for those who want more.
    public var largestRequest: Int64?
    /// The address has something in it that is worth more than the file. What is written down about an unfinished download leaves that out.
    public var isSecret = false
    /// It is a file of its own in the list, and people can see it while it arrives. So they can rename its folder, move it or throw it away. And what is
    /// noted down about it stays until the list has been saved, which knows better then.
    public var isListed = false
    /// The server is known to give out parts of a file. So if it turns down a request, that isn't what it doesn't understand.
    public var knowsRanges = false
    /// Whether the engine may make connections of its own, where it can.
    var usesWires = Wire.isOn

    public init() {}
}

public struct ProxySettings: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case http, socks }
    public var kind: Kind
    public var host: String
    public var port: Int

    public init(kind: Kind, host: String, port: Int) { self.kind = kind; self.host = host; self.port = port }

    /// What somebody has written where the name of the server goes. Often that is a whole address, such as "http://proxy.example:8080", and that also says the rest.
    public mutating func understand(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines), address = URLComponents(string: text.contains("://") ? text : "//" + text)
        guard let address, let name = address.encodedHost, !name.isEmpty else { host = text; return }
        let scheme = address.scheme?.lowercased() ?? "", isSocks = scheme.hasPrefix("socks")
        host = name
        if isSocks { kind = .socks } else if scheme.hasPrefix("http") { kind = .http }
        // 8080 is only what the field begins with, and these are usually somewhere else.
        if let given = address.port { port = given } else if isSocks, port == 8080 { port = 1080 }
    }

    /// The one in the settings, for requests that don't belong to a download.
    static var current: ProxySettings? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stored: ProxySettings?

    /// As command-line tools want it. "socks5h" leaves looking up names to the proxy, so they don't leak.
    var address: String { "\(kind == .http ? "http" : "socks5h")://\(host):\(port)" }

    var dictionary: [AnyHashable: Any] {
        switch kind {
        case .http:
            // A proxy on another computer would look for what is on this Mac on itself. For the other kind, macOS knows that by itself.
            return ["HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port, "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port, "ExceptionsList": ["127.0.0.1", "localhost", "::1"]]
        case .socks:
            return ["SOCKSEnable": 1, "SOCKSProxy": host, "SOCKSPort": port]
        }
    }
}

extension URLSessionConfiguration {
    /// Private to one download: nothing is cached, and cookies live only in the given jar.
    static func download(jar: HTTPCookieStorage?, proxy: ProxySettings?, perHost: Int) -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        if let jar { c.httpCookieStorage = jar }
        c.httpCookieAcceptPolicy = .always
        c.httpMaximumConnectionsPerHost = perHost
        // The engine watches for stalls itself, because it knows whether *other* connections are fine.
        c.timeoutIntervalForRequest = 3600
        c.timeoutIntervalForResource = 30 * 24 * 3600
        c.waitsForConnectivity = false
        if let proxy { c.connectionProxyDictionary = proxy.dictionary }
        return c
    }
}

extension DownloadError {
    public init(_ error: Error) {
        if let known = error as? DownloadError { self = known; return }
        let e = error as NSError
        if [NSCocoaErrorDomain: NSFileWriteOutOfSpaceError, NSPOSIXErrorDomain: Int(ENOSPC)][e.domain] == e.code { self = .diskFull(needed: 0); return }
        guard e.domain == NSURLErrorDomain else { self = .network(e.localizedDescription); return }
        switch e.code {
        case NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
             NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired:
            self = .insecure(e.localizedDescription)
        case NSURLErrorUnsupportedURL, NSURLErrorBadURL, NSURLErrorHTTPTooManyRedirects,
             NSURLErrorAppTransportSecurityRequiresSecureConnection:
            self = .unsupported(e.localizedDescription)
        default:
            self = .network(e.localizedDescription)
        }
    }

    /// Asking again will not help.
    var isPermanent: Bool {
        switch self {
        case .http(let code): return (400..<500).contains(code) && ![408, 425, 429].contains(code)
        case .network, .sizeMismatch: return false
        default: return true
        }
    }
}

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

public struct EngineOptions: Sendable {
    public var connections = 16
    public var minSplit: Int64 = 256 << 10
    /// How many times to retry in a row without receiving a single byte.
    public var maxAttempts = 12
    /// Seconds without data before a connection is replaced.
    public var stallTimeout: Double = 10
    /// Seconds to wait for the first answer. Some servers build the file on demand.
    public var firstAnswerTimeout: Double = 60
    public var proxy: ProxySettings?
    /// Continue even if the server now gives the file another date.
    public var ignoresDates = false

    public init() {}
}

public struct ProxySettings: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case http, socks }
    public var kind: Kind
    public var host: String
    public var port: Int

    public init(kind: Kind, host: String, port: Int) { self.kind = kind; self.host = host; self.port = port }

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
            return ["HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port, "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port]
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

import CFNetwork
import Darwin
import Foundation

/// What fetches something: a task of URLSession, or a request over a wire of our own.
protocol Errand: AnyObject {
    func resume()
    func cancel()
}
extension URLSessionDataTask: Errand {}

/// Who has sent out a fetch. All of this is called on the queue of the wire, one after the other, the way URLSession does it.
protocol WireUser: AnyObject {
    /// - Parameter goOn: has to be told whether the rest is welcome. That can be later, and from anywhere.
    func fetch(_ f: Wire.Fetch, answered http: HTTPURLResponse, goOn: @escaping (Bool) -> Void)
    /// - Parameter data: only good for as long as this takes. Whoever wants to keep some of it has to copy it.
    func fetch(_ f: Wire.Fetch, received data: Data)
    /// Once for every fetch, unless the wire is closed before.
    func fetch(_ f: Wire.Fetch, ended error: Error?)
}

/// A connection to a server that isn't left to URLSession, see `Pump` for the reason. It asks for one range of a file after the other.
///
/// It can do a single thing: ask for a range in HTTP/1.1, where URLSession has already been given one. As soon as anything about the answer is
/// out of the ordinary, it says `Odd` and hangs up, and URLSession asks the same again. That one knows about proxies, logins, redirects and
/// everything else.
final class Wire: PlugUser, @unchecked Sendable {
    /// Nothing for a wire. It has to be URLSession.
    struct Odd: Error, Equatable {
        let why: String
        init(_ why: String) { self.why = why }
    }

    /// One request. A wire takes the next when the one before is over.
    final class Fetch: Errand, @unchecked Sendable {
        /// - Note: without a range, it is for a whole file.
        fileprivate let request: Data, address: Address, range: Range<Int64>?
        private weak var wire: Wire?
        /// Whether the wire can be used again afterwards. Known when it has ended.
        fileprivate(set) var leavesOpen = false
        private let lock = NSLock()
        private var isUnwanted = false
        fileprivate var isCancelled: Bool { lock.withLock { isUnwanted } }

        fileprivate init(_ request: Data, _ address: Address, _ range: Range<Int64>?, _ wire: Wire) { self.request = request; self.address = address; self.range = range; self.wire = wire }
        /// Anything else isn't what was asked for.
        func isAnswered(by status: Int) -> Bool { status == (range == nil ? 200 : 206) }
        func resume() { if let wire { wire.queue.async { wire.begin(self) } } }
        func cancel() {
            lock.withLock { isUnwanted = true }
            if let wire { wire.queue.async { wire.stop(self) } }
        }
    }

    private enum Stage { case idle, dialling, waiting, asking, reading }

    private let pump: Pump
    var queue: DispatchQueue { pump.queue }
    private let cookies: Cookies?
    private weak var user: WireUser?

    // Confined to `queue`.
    private var stage = Stage.idle
    private var fetch: Fetch?
    private var plug: Plug?
    /// The connection has been there for a while, so the server may have hung up in the meantime.
    private var isUsed = false
    private var isClosed = false
    /// The server doesn't mind another request on this connection, and there is no better way to it by now, such as a cable.
    private var stays = false, isBest = true
    private var idleSince = 0.0, dialledAt = 0.0
    /// Nobody has asked for anything over it yet.
    private var isAhead = false
    private var reader = AnswerHead.Reader()
    /// What is still missing of this answer.
    private var left: Int64 = 0
    /// Since when there is no way to the server any more.
    private var lostAt: Double?

    init(for user: WireUser, cookies: Cookies?, pump: Pump = Pump()) { self.user = user; self.cookies = cookies; self.pump = pump }
    deinit { if let plug { pump.queue.async { plug.hangUp(politely: false) } } }

    /// - Parameter range: what the request asks for. Nil if it is a whole file.
    /// - Returns: nil if a wire can't do that.
    func fetch(_ request: URLRequest, _ range: Range<Int64>?) -> Fetch? {
        guard let address = Address(request), let text = address.text(request, cookies: cookies) else { return nil }
        return Fetch(text, address, range, self)
    }

    /// Dials already, because somebody will want something there in a moment. If nobody does, it hangs up again.
    func dialAhead(for request: URLRequest) {
        guard let address = Address(request) else { return }
        queue.async { [self] in
            guard !isClosed, fetch == nil, plug == nil else { return }
            dial(address.server)
            isAhead = true
            hangUpUnlessWanted()
        }
    }

    /// Hangs up for good. Nobody hears of what was under way.
    func close() {
        queue.async { [self] in
            isClosed = true
            fetch = nil
            hangUp()
        }
    }

    // MARK: - The connection

    private func begin(_ f: Fetch) {
        if isClosed { return }
        guard fetch == nil else { user?.fetch(f, ended: Odd("busy")); return }
        // While ranges are being shared out, somebody can change their mind before anything has happened.
        if f.isCancelled { user?.fetch(f, ended: URLError(.cancelled)); return }
        fetch = f
        guard plug != nil, plug?.server == f.address.server else { return dial(f.address.server) }
        // Somebody has just begun to dial there, and then changed their mind, or has dialled ahead. If it takes long, another try may do better.
        if stage == .dialling, monotonicNow() - dialledAt < max(1, (pump.trip ?? 0) * 6) { return }
        if stage == .idle { ask(f) } else { dial(f.address.server) }
    }

    private func dial(_ server: Plug.Server) {
        hangUp()
        let p = Plug(server, pump)
        p.user = self
        plug = p
        stage = .dialling
        dialledAt = monotonicNow()
        p.dial()
    }

    func plugIsOpen(_ p: Plug) {
        guard p === plug, stage == .dialling else { return }
        if let fetch { ask(fetch) } else { rest() }
    }

    func plug(_ p: Plug, broke error: Error) {
        guard p === plug else { return }
        plug = nil
        broke(error)
    }

    func plug(_ p: Plug, wayIsThere isThere: Bool, isBest: Bool) {
        guard p === plug else { return }
        if (lostAt == nil) != isThere { wayChanged(isThere: isThere) }
        if isThere, isBest != self.isBest { otherWayChanged(isBetter: !isBest) }
    }

    /// The network that the connection goes over is gone, perhaps only for a moment. On `queue`.
    func wayChanged(isThere: Bool) {
        if isThere || stage == .dialling { lostAt = nil; return }
        if stage == .idle { return hangUp() }
        let now = monotonicNow()
        lostAt = now
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in if let self, lostAt == now { broke(Self.lost) } }
    }

    /// There is a better way to the server now, such as a cable. What is under way may finish, but the next one takes that. On `queue`.
    func otherWayChanged(isBetter: Bool) {
        isBest = !isBetter
        if isBetter, stage == .idle { hangUp() }
    }

    private func hangUp() {
        let p = plug
        plug = nil
        // In the middle of an answer, the server should know at once that nobody is listening any more.
        p?.hangUp(politely: stage == .idle || stage == .reading && left == 0)
        stage = .idle
        (isUsed, stays, isBest, isAhead, lostAt) = (false, false, true, false, nil)
    }

    // MARK: - Asking

    private func ask(_ f: Fetch) {
        stage = .waiting
        isAhead = false
        reader = AnswerHead.Reader()
        plug?.say(f.request)
        plug?.listen()
    }

    func plug(_ p: Plug, heard data: Data, isOver: Bool) {
        guard p === plug else { return }
        switch stage {
        case .waiting where !data.isEmpty:
            do {
                if let (head, rest) = try reader.read(data) { return understood(head, rest, isOver: isOver) }
            } catch { return broke(error) }
            fallthrough
        case .waiting: if isOver { broke(Self.lost) } else { p.listen() }
        case .reading: take(data, isOver: isOver)
        // Nobody has asked for anything. The server has hung up, or it doesn't know what it is doing.
        case .idle, .dialling, .asking: broke(Self.lost)
        }
    }

    private func understood(_ head: AnswerHead, _ early: Data, isOver: Bool) {
        guard let f = fetch else { return hangUp() }
        do {
            // Whoever refuses may do so in any way, because nobody reads the reasons.
            left = !f.isAnswered(by: head.status) ? 0 : try f.range.map(head.length(of:)) ?? head.lengthOfAll()
            guard let http = head.response(from: f.address.url) else { throw Odd("no answer for URLSession") }
            stays = head.staysOpen
            stage = .asking
            user?.fetch(f, answered: http) { [weak self] isWanted in
                self?.queue.async { [weak self] in
                    guard let self, fetch === f, stage == .asking else { return }
                    // The cookies of an answer that is no use aren't kept either. URLSession gets its own.
                    guard isWanted, f.isAnswered(by: http.statusCode) else { return stop(f) }
                    cookies?.keep(head.cookies(from: f.address.url), from: f.address.url)
                    stage = .reading
                    take(early, isOver: isOver)
                }
            }
        } catch { broke(error) }
    }

    // MARK: - Reading

    private func take(_ data: Data, isOver: Bool) {
        guard let f = fetch else { return hangUp() }
        let n = min(data.count, Int(clamping: left))
        // It sends more than it has promised. Who knows what the next answer would begin with.
        if n < data.count { stays = false }
        left -= Int64(n)
        if n > 0 { user?.fetch(f, received: n == data.count ? data : Data(data.prefix(n))) }
        if left == 0 { return finish(f, stays: stays && isBest && !isOver) }
        if f.isCancelled { plug?.stopFlowing(); return } // `stop` is on its way
        if isOver { return broke(Self.lost) }
        plug?.flow(left)
    }

    private func finish(_ f: Fetch, stays: Bool) {
        fetch = nil
        f.leavesOpen = stays
        if stays { rest() } else { hangUp() }
        user?.fetch(f, ended: nil)
    }

    /// Nothing to do, but the connection stays for a while. After that, some box on the way may have forgotten it, and nobody would ever answer.
    private func rest() {
        stage = .idle
        isUsed = true
        let now = monotonicNow()
        idleSince = now
        plug?.stopFlowing()
        plug?.listen() // to notice when the server hangs up
        queue.asyncAfter(deadline: .now() + Self.longestRest) { [weak self] in if let self, stage == .idle, idleSince == now { hangUp() } }
    }
    static let longestRest = 20.0

    private func stop(_ f: Fetch) {
        guard fetch === f else { return }
        fetch = nil
        // As long as nothing has been asked, whoever comes next can have the connection. If somebody does.
        if stage != .dialling { hangUp() } else { hangUpUnlessWanted() }
        user?.fetch(f, ended: URLError(.cancelled))
    }

    private func hangUpUnlessWanted() {
        let since = dialledAt
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in if let self, fetch == nil, stage == .dialling || isAhead, dialledAt == since { hangUp() } }
    }

    private func broke(_ error: Error) {
        guard let f = fetch else { return hangUp() }
        // The server had hung up already, which only shows now. That says nothing about this request, so it goes out once more.
        if isUsed, stage == .waiting, !reader.hasBegun, !(error is Odd) { return dial(f.address.server) }
        // Once there is an answer, it isn't the way of speaking that is at fault.
        let why = stage == .asking || stage == .reading ? Self.lost : error
        fetch = nil
        hangUp()
        user?.fetch(f, ended: why)
    }

    /// What a socket says, in the words of URLSession.
    static func reason(_ code: Int32, hasStood: Bool) -> Error {
        switch code {
        case ETIMEDOUT: DownloadError.network("The request timed out.")
        case ENETDOWN, ENETUNREACH: DownloadError.network("The Internet connection appears to be offline.")
        default: hasStood ? lost : DownloadError.network("Could not connect to the server.")
        }
    }
    static let lost = DownloadError.network("The network connection was lost.")
}

// MARK: - Where to

extension Wire {
    /// A server and a file, if both are written in the plainest way.
    struct Address: Equatable {
        let url: URL, server: Plug.Server
        /// As it is written in a request.
        let host: String, target: String

        static func == (a: Address, b: Address) -> Bool { a.server == b.server }

        init?(_ request: URLRequest) {
            guard let url = request.url, let site = Site(url), ["http", "https"].contains(site.scheme), url.user == nil, url.password == nil, request.httpMethod ?? "GET" == "GET", request.httpBody == nil, request.httpBodyStream == nil,
                  let port = UInt16(exactly: site.port), port > 0 else { return nil }
            let text = url.absoluteString
            guard text.utf8.allSatisfy(Self.isPlain), let start = text.range(of: "://")?.upperBound else { return nil }
            let rest = text[start...], cut = rest.firstIndex { "/?#".contains($0) } ?? rest.endIndex, server = rest[..<cut].lowercased(), path = rest[cut...].prefix { $0 != "#" }
            guard !server.contains("%"), !server.contains("@"), !server.hasSuffix(":") else { return nil }
            let name = site.host.trimmingCharacters(in: ["[", "]"])
            // Certificates are for names. Those few that are for numbers have rules of their own.
            guard site.scheme == "http" || !name.hasSuffix(".") && !Self.isNumber(name) else { return nil }
            self.url = url
            self.server = Plug.Server(name: name, port: port, isSecure: site.scheme == "https")
            // The usual port is only there if it was written out. Some links are only valid for exactly this.
            host = server
            target = path.hasPrefix("/") ? String(path) : "/" + path
        }

        /// Whether a server is named by its number.
        private static func isNumber(_ name: String) -> Bool { var a = in6_addr(), b = in_addr(); return inet_pton(AF_INET6, name, &a) == 1 || inet_aton(name, &b) == 1 }

        /// What may be in an address without being written in another way.
        private static func isPlain(_ b: UInt8) -> Bool { b > 32 && b < 127 && !#""<>\^`{|}"#.utf8.contains(b) }

        /// The request as it goes to the server.
        func text(_ request: URLRequest, cookies: Cookies?) -> Data? {
            var fields = request.allHTTPHeaderFields ?? [:]
            var lines = ["GET \(target) HTTP/1.1", "Host: \(host)"]
            for (name, value) in Habits.current.added(to: fields) { fields[name] = value }
            func put(_ name: String) { for key in fields.keys where key.caseInsensitiveCompare(name) == .orderedSame { lines.append("\(name): \(fields.removeValue(forKey: key)!)") } }
            put("Cache-Control")
            if let line = cookies?.line(for: url) { lines.append("Cookie: \(line)") }
            lines.append("Connection: keep-alive")
            lines += fields.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
            // Whatever else is in there would be written differently by URLSession, or could be mistaken for the end of a line.
            guard lines.allSatisfy({ $0.utf8.allSatisfy { $0 >= 32 && $0 < 127 } }) else { return nil }
            return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        }
    }

    /// What macOS puts into a request by itself: which languages the user reads, and that nobody wants an old copy. It is taken from
    /// what URLSession has sent, so a server can't tell the difference.
    final class Habits: @unchecked Sendable {
        static let current = Habits()
        private static let names: Set<String> = ["accept-language", "cache-control", "pragma"]
        private let lock = NSLock()
        private var known = ["Cache-Control": "no-cache"]

        /// - Parameter request: what URLSession was given. The rest has been added.
        func learn(from sent: URLRequest?, of request: URLRequest?) {
            guard let new = sent?.allHTTPHeaderFields?.filter({ Self.names.contains($0.key.lowercased()) && request?.value(forHTTPHeaderField: $0.key) == nil }), !new.isEmpty else { return }
            lock.withLock { known.merge(new) { $1 } }
        }
        fileprivate func added(to fields: [String: String]) -> [String: String] {
            let there = Set(fields.keys.map { $0.lowercased() })
            return lock.withLock { known }.filter { !there.contains($0.key.lowercased()) }
        }
    }
}

// MARK: - Where not

extension Wire {
    /// The one place to turn all of this off, if it ever gets in somebody's way. Everything goes through URLSession then, as it used to:
    /// defaults write io.github.useronezero.downpour OwnConnections -bool NO
    static var isOn: Bool { UserDefaults.standard.object(forKey: "OwnConnections") == nil || UserDefaults.standard.bool(forKey: "OwnConnections") }

    /// Servers that don't get along with it. It isn't tried again there for an hour.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var avoided: [Site: Double] = [:], doubts: [Site: Int] = [:]
    static func avoid(_ site: Site) { lock.withLock { avoided[site] = monotonicNow() + 3600 } }
    /// URLSession has got what a wire has not. Once or twice, that can be a coincidence.
    static func doubt(_ site: Site) { if lock.withLock({ doubts[site, default: 0] += 1; return doubts[site]! >= 3 }) { avoid(site) } }
    static func trust(_ site: Site) { lock.withLock { doubts[site] = 0 } }
    /// Whether the last one has got something there.
    static func isTrusted(_ site: Site) -> Bool { lock.withLock { doubts[site] == 0 } }
    static func isAvoided(_ site: Site) -> Bool { lock.withLock { avoided[site] ?? 0 } > monotonicNow() }

    /// Where URLSession has got an answer without encryption. For many names, such as all that end in .dev, macOS knows that they are only to be
    /// spoken to with it, whatever a link says, and URLSession does that by itself. Nobody else gets to see that list. So it has to go first.
    nonisolated(unsafe) private static var plain: Set<Site> = []
    /// - Parameter http: what URLSession has got.
    static func learn(from http: HTTPURLResponse) {
        guard let site = Site(http.url), site.scheme == "http" else { return }
        lock.withLock {
            if plain.count > 300 { plain = [] }
            plain.insert(site)
        }
    }

    /// Whether a request can go over a wire at all, going by where it leads. It doesn't take long to answer.
    static func isFor(_ request: URLRequest) -> Bool {
        guard isOn, let url = request.url, let site = Site(url), !isAvoided(site), site.scheme == "https" || lock.withLock({ plain.contains(site) }), let server = Address(request)?.server else { return false }
        return !isBehindProxy(url) && Detour.shared.isStraight(server) == true
    }

    /// Whether requests for this address may go through a proxy. With a script that decides about it, nobody knows without asking the
    /// script, and with those that count for a part of the network only, nobody knows at all.
    static func isBehindProxy(_ url: URL, _ settings: [String: Any]? = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) -> Bool {
        guard let settings else { return false }
        func isOn(_ d: [String: Any]) -> Bool { ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"].contains { (d[$0] as? Int ?? 0) != 0 } }
        func isAnyOn(_ value: Any) -> Bool {
            if let list = value as? [Any] { return list.contains(where: isAnyOn) }
            guard let d = value as? [String: Any] else { return false }
            return isOn(d) || d.values.contains(where: isAnyOn)
        }
        if (settings["ProxyAutoDiscoveryEnable"] as? Int ?? 0) != 0 || settings.values.contains(where: isAnyOn) { return true }
        let list = CFNetworkCopyProxiesForURL(url as CFURL, settings as CFDictionary).takeRetainedValue() as? [[String: Any]] ?? []
        return list.contains { $0[kCFProxyTypeKey as String] as? String != kCFProxyTypeNone as String }
    }
}

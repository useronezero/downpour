import CryptoKit
import Darwin
import Foundation
import Security

/// Empties all connections of a download, one after the other, a few times a second.
///
/// That is what makes them cheap. URLSession is woken for whatever arrives, however little it is, and has several questions for macOS each
/// time. At 60 MB/s these are 90,000 a second, and nearly all of the processor time that a download took went into them. What has arrived
/// waits just as well until somebody comes for all of it.
final class Pump: @unchecked Sendable {
    /// Everything about its connections happens here, so one thread is woken for all of them. With a lower priority, nobody would come for
    /// seconds while other programs keep the processor busy, and it wouldn't save anything.
    let queue = DispatchQueue(label: "downpour.pump", qos: .userInitiated)

    /// Something that is handed over from one connection to the next, because each needs it only for a moment.
    final class Room {
        let bytes: UnsafeMutableRawBufferPointer
        init(_ size: Int) { bytes = .allocate(byteCount: size, alignment: Int(getpagesize())) }
        deinit { bytes.deallocate() }
    }
    /// What the network has brought, and what TLS makes of it.
    let raw = Room(256 << 10), plain = Room(1 << 20)

    // Confined to `queue`.
    private let kernel = kqueue()
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    /// Those that wait for something, by a number that is never used twice. That of a socket is, as soon as it is closed.
    private var waiting: [UInt: Plug] = [:]
    private var last: UInt = 0
    /// Those that are emptied in rounds.
    private var flowing: [Plug] = []
    /// The time between two rounds.
    private(set) var pause = Pump.shortest
    private var roundAt = 0.0, rate = 0.0
    /// Where servers were last reached, so that nobody has to try all of their addresses again.
    var known: [Plug.Server: SocketAddress] = [:]
    /// Questions that several connections have at the same time are only asked once.
    private var searches: [Plug.Server: [([SocketAddress]) -> Void]] = [:], trials: [Data: [(Bool) -> Void]] = [:]
    private var verdicts: [Data: Double] = [:]

    /// The shortest way there and back that there has been, in seconds.
    var trip: Double? { lock.withLock { shortestTrip } }
    func note(trip: Double) { lock.withLock { shortestTrip = min(shortestTrip ?? trip, trip) } }
    private let lock = NSLock()
    private var shortestTrip: Double?

    /// A download begins with short pauses, because the first bytes are the ones that somebody is waiting for.
    static let shortest = 0.004, longest = 0.05, longestIfSlow = 0.1

    /// All that there are, whatever they are doing.
    private let everyone = NSHashTable<Plug>.weakObjects()
    private var watcher: UUID?

    private let whereIs: (String, UInt16) -> [SocketAddress]

    /// - Parameter whereIs: asks macOS where a server is. Tests know better.
    init(whereIs: @escaping (String, UInt16) -> [SocketAddress] = SocketAddress.all) {
        self.whereIs = whereIs
        watcher = Reachability.shared.observeWays { [weak self] ways in self?.queue.async { [weak self] in self?.waysChanged(ways) } }
        let s = DispatchSource.makeReadSource(fileDescriptor: kernel, queue: queue)
        s.setEventHandler { [weak self] in self?.look() }
        s.setCancelHandler { [kernel] in close(kernel) }
        s.resume()
        source = s
    }
    deinit {
        if let watcher { Reachability.shared.remove(watcher) }
        source?.cancel()
        timer?.cancel()
    }

    // MARK: - What macOS knows better

    /// Looks up where a server is.
    func find(_ server: Plug.Server, _ then: @escaping ([SocketAddress]) -> Void) {
        searches[server, default: []].append(then)
        guard searches[server]!.count == 1 else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, whereIs] in
            let all = whereIs(server.name, server.port)
            self?.queue.async { [weak self] in self?.searches.removeValue(forKey: server)?.forEach { $0(all) } }
        }
    }

    /// Whether macOS trusts this certificate for this name. What it says is good for a few minutes, because all connections of a download come
    /// with the same question.
    func judge(_ trust: SecTrust, of name: String, _ then: @escaping (Bool) -> Void) {
        guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, name as CFString)) == errSecSuccess, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], !chain.isEmpty else { return then(false) }
        var h = SHA256()
        h.update(data: Data(name.utf8))
        for c in chain { h.update(data: Data(SHA256.hash(data: SecCertificateCopyData(c) as Data))) }
        let key = Data(h.finalize())
        if let until = verdicts[key], until > monotonicNow() { return then(true) }
        trials[key, default: []].append(then)
        guard trials[key]!.count == 1 else { return }
        func decided(_ isFine: Bool) {
            queue.async { [weak self] in
                guard let self else { return }
                if isFine { verdicts[key] = monotonicNow() + 600 }
                trials.removeValue(forKey: key)?.forEach { $0(isFine) }
            }
        }
        Self.court.async {
            if SecTrustEvaluateAsyncWithError(trust, Self.court, { _, isFine, _ in decided(isFine) }) != errSecSuccess { decided(false) }
        }
    }
    private static let court = DispatchQueue(label: "downpour.court", qos: .userInitiated)

    // MARK: - The networks of this Mac

    func meet(_ plug: Plug) { everyone.add(plug) }

    /// A connection whose network is gone isn't told so by anybody. It would only wait for ever.
    private func waysChanged(_ ways: [String]) {
        let addresses = SocketAddress.ofThisMac
        for plug in everyone.allObjects {
            guard let here = plug.here else { continue }
            let way = addresses.first { $0.address.isSamePlace(as: here) }?.way
            // Within this Mac, nothing changes.
            if way?.hasPrefix("lo") == true { continue }
            plug.user?.plug(plug, wayIsThere: way != nil, isBest: way == nil || ways.first == nil || way == ways.first)
        }
    }

    // MARK: - Waiting for something to happen

    /// Tells the connection once when there is something to read, or room to write.
    /// - Parameter least: how much has to be there. macOS counts that by itself, without waking anybody.
    /// - Returns: the number of this wish, to take it back with.
    func wait(_ plug: Plug, _ fd: Int32, _ what: Int32, least: Int = 1) -> UInt {
        last += 1
        waiting[last] = plug
        change(fd, what, UInt16(EV_ADD | EV_ONESHOT), least: least, last)
        return last
    }

    func forget(_ wish: inout UInt?, _ fd: Int32, _ what: Int32) {
        guard let w = wish else { return }
        wish = nil
        if waiting.removeValue(forKey: w) != nil { change(fd, what, UInt16(EV_DELETE), least: 1, w) }
    }

    private func change(_ fd: Int32, _ what: Int32, _ flags: UInt16, least: Int, _ wish: UInt) {
        var k = kevent(ident: UInt(fd), filter: Int16(what), flags: flags, fflags: least > 1 ? UInt32(NOTE_LOWAT) : 0, data: least > 1 ? least : 0, udata: UnsafeMutableRawPointer(bitPattern: wish))
        _ = kevent(kernel, &k, 1, nil, 0, nil)
    }

    private func look() {
        var none = timespec(), events = Array(repeating: kevent(), count: 64)
        let n = kevent(kernel, nil, 0, &events, Int32(events.count), &none)
        for e in events.prefix(max(0, Int(n))) {
            let wish = UInt(bitPattern: e.udata)
            waiting.removeValue(forKey: wish)?.isReady(wish)
        }
    }

    // MARK: - Rounds

    func add(_ plug: Plug) {
        guard !flowing.contains(where: { $0 === plug }) else { return }
        flowing.append(plug)
        guard timer == nil else { return }
        pause = Self.shortest
        roundAt = monotonicNow()
        rate = 0
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.setEventHandler { [weak self] in self?.round() }
        timer = t
        schedule()
        t.resume()
    }

    func remove(_ plug: Plug) { flowing.removeAll { $0 === plug } }

    private func schedule() {
        // If something else wakes the Mac a little earlier or later, both can be done at once.
        timer?.schedule(deadline: .now() + pause, repeating: pause, leeway: .microseconds(Int(pause * 100_000)))
    }

    private func round() {
        guard !flowing.isEmpty else {
            timer?.cancel()
            timer = nil
            return
        }
        let now = monotonicNow(), time = max(now - roundAt, 1e-4)
        roundAt = now
        var bytes = 0, fullest = 0.0
        for plug in flowing where plug.isFlowing {
            let n = plug.drain()
            bytes += n
            fullest = max(fullest, Double(n) / Double(plug.room))
        }
        rate += (1 - exp(-time / 0.5)) * (Double(bytes) / time - rate)
        let next = Self.next(pause, fullest: fullest, rate: rate)
        guard abs(next - pause) > pause * 0.08 else { return }
        pause = next
        schedule()
    }

    /// Nobody may ever have to stop sending because nobody comes. So there have to be rounds before a connection is half full, and longer
    /// pauses only come little by little.
    static func next(_ pause: Double, fullest: Double, rate: Double) -> Double {
        let most = rate > 1e6 ? longest : longestIfSlow
        return min(most, max(shortest, fullest > 0.3 ? pause * 0.25 / fullest : fullest * 1.15 < 0.3 ? pause * 1.15 : pause))
    }
}

/// Where a server can be reached.
struct SocketAddress: Equatable {
    /// A `sockaddr`, of whatever kind it is.
    let bytes: [UInt8]

    var family: Int32 { bytes.count > 1 ? Int32(bytes[1]) : AF_UNSPEC }
    func use<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T { bytes.withUnsafeBytes { body($0.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(bytes.count)) } }

    /// The same, whatever the port is.
    func isSamePlace(as other: SocketAddress) -> Bool { family == other.family && place == other.place }
    private var place: ArraySlice<UInt8> { family == AF_INET ? bytes.dropFirst(4).prefix(4) : family == AF_INET6 ? bytes.dropFirst(8).prefix(16) : bytes[...] }

    /// The addresses that this Mac has, and over which network it has each.
    static var ofThisMac: [(way: String, address: SocketAddress)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        return sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap { entry in
            guard let i = entry?.pointee, let a = i.ifa_addr, [AF_INET, AF_INET6].contains(Int32(a.pointee.sa_family)) else { return nil }
            return (String(cString: i.ifa_name), SocketAddress(bytes: Array(UnsafeRawBufferPointer(start: a, count: Int(a.pointee.sa_len)))))
        }
    }

    /// Asks macOS, which also knows about networks that only have IPv6. It takes as long as it takes, so not on a queue that others need.
    static func all(of name: String, _ port: UInt16) -> [SocketAddress] {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_DEFAULT | AI_NUMERICSERV
        guard getaddrinfo(name, String(port), &hints, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        var all: [SocketAddress] = []
        for entry in sequence(first: list, next: { $0?.pointee.ai_next }) {
            guard let a = entry?.pointee, let address = a.ai_addr else { continue }
            let next = SocketAddress(bytes: Array(UnsafeRawBufferPointer(start: address, count: Int(a.ai_addrlen))))
            if !all.contains(next) { all.append(next) }
        }
        // In the order that macOS prefers, but with both kinds taking turns. If one of them doesn't work here, the other soon has its turn.
        guard let first = all.first?.family else { return [] }
        let some = all.filter { $0.family == first }, others = all.filter { $0.family != first }
        return (0..<max(some.count, others.count)).flatMap { i in [some, others].compactMap { $0.indices.contains(i) ? $0[i] : nil } }
    }
}

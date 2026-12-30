import Darwin
import Foundation
import SealShim
import Security

/// Who has a connection. All of this is called on the queue of the pump.
protocol PlugUser: AnyObject {
    func plugIsOpen(_ p: Plug)
    /// - Parameters:
    ///   - data: only good for as long as this takes, if the connection flows. Whoever wants to keep some of it has to copy it.
    ///   - isOver: there won't be any more.
    func plug(_ p: Plug, heard data: Data, isOver: Bool)
    func plug(_ p: Plug, broke error: Error)
    /// The networks of this Mac have changed.
    /// - Parameters:
    ///   - isThere: whether it still has the one that this connection goes over.
    ///   - isBest: a new connection would take the same way.
    func plug(_ p: Plug, wayIsThere isThere: Bool, isBest: Bool)
}

/// A connection to a server, with or without TLS, that belongs to a pump. Everything about it happens on the queue of that.
///
/// It is as plain as a connection can be. What macOS knows about reaching a server, it is asked for: where it is, which way leads there,
/// and whether a certificate is to be trusted.
final class Plug {
    struct Server: Hashable { var name: String, port: UInt16, isSecure: Bool }

    weak var user: PlugUser?
    let server: Server
    private let pump: Pump
    private enum Stage { case dialling, shaking, open, gone }
    private var stage = Stage.dialling

    private var fd: Int32 = -1
    private var seal: OpaquePointer?
    /// What is still to be sent, unless there is TLS, which keeps that by itself.
    private var unsent = Data()
    private var reading: UInt?, writing: UInt?

    /// Attempts to reach it at one or the other of its addresses.
    private var tries: [(fd: Int32, wish: UInt?, address: SocketAddress, at: Double)] = []
    private var addresses: [SocketAddress] = [], hasLooked = false
    private var why: Error = Wire.lost

    /// Whether it is emptied in rounds.
    private(set) var isFlowing = false
    /// How much of this answer is still missing.
    private var left: Int64 = 0
    private var patience = 1
    /// How much macOS takes in without anybody coming for it. As much as it gives to URLSession at most, so that a single connection to a
    /// server on the other side of the world isn't any slower.
    let room = 4 << 20

    init(_ server: Server, _ pump: Pump) {
        self.server = server
        self.pump = pump
        pump.meet(self)
    }
    // Whoever has it hangs up before. This is for the case that they don't.
    deinit {
        if fd >= 0 { close(fd) }
        if let seal { seal_free(seal) }
    }

    // MARK: - Dialling

    func dial() {
        // Where it was a moment ago, it will be now. Only if it isn't, somebody has to look.
        if let known = pump.known[server] { addresses = [known] }
        if addresses.isEmpty { look() } else { attempt() }
    }

    private func look() {
        hasLooked = true
        pump.find(server) { [weak self] all in
            guard let self, stage == .dialling else { return }
            addresses = all.filter { a in !self.tries.contains { $0.address == a } }
            if all.isEmpty { why = DownloadError.network("A server with the specified hostname could not be found.") }
            attempt()
        }
    }

    private func attempt() {
        // A name can lead to hundreds of places where nobody answers, and each of them costs an open file for more than a minute.
        guard stage == .dialling, tries.count < 8 else { return }
        while !addresses.isEmpty {
            let address = addresses.removeFirst(), s = socket(address.family, SOCK_STREAM, IPPROTO_TCP)
            guard s >= 0 else { why = Wire.reason(errno, hasStood: false); continue }
            var on: Int32 = 1, most = Int32(room)
            _ = fcntl(s, F_SETFL, O_NONBLOCK)
            _ = fcntl(s, F_SETFD, FD_CLOEXEC)
            setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &on, 4)
            setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
            // macOS would give it as much as is needed for the way there and back, and doesn't count the pause between two rounds.
            setsockopt(s, SOL_SOCKET, SO_RCVBUF, &most, 4)
            socket_for(s, server.name)
            guard address.use({ connect(s, $0, $1) }) == 0 || errno == EINPROGRESS else {
                why = Wire.reason(errno, hasStood: false)
                close(s)
                continue
            }
            tries.append((s, pump.wait(self, s, EVFILT_WRITE), address, monotonicNow()))
            // One of the ways there may not work here, which nobody says. So another one has its turn before long.
            pump.queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in if let self, tries.contains(where: { $0.fd == s && $0.address == address }) { attempt() } }
            return
        }
        // It isn't where it was, or doesn't answer there.
        if !hasLooked { return look() }
        if tries.isEmpty { broke(why) }
    }

    private func answered(_ i: Int) {
        let t = tries.remove(at: i)
        var error: Int32 = 0, size = socklen_t(4)
        guard getsockopt(t.fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
            why = Wire.reason(error == 0 ? errno : error, hasStood: false)
            close(t.fd)
            return attempt()
        }
        pump.note(trip: monotonicNow() - t.at)
        giveUpTrying()
        addresses = []
        fd = t.fd
        pump.known[server] = t.address
        guard server.isSecure else { return open() }
        stage = .shaking
        seal = seal_new(server.name, "\(server.name):\(server.port)")
        if seal == nil { broke(Wire.Odd("no TLS")) } else { shake() }
    }

    private func giveUpTrying() {
        for var t in tries {
            pump.forget(&t.wish, t.fd, EVFILT_WRITE)
            close(t.fd)
        }
        tries = []
    }

    private func open() {
        stage = .open
        user?.plugIsOpen(self)
    }

    // MARK: - TLS

    private func shake() {
        guard stage == .shaking, let seal else { return }
        let step = Int(seal_shake(seal))
        guard step != Int(SEAL_FAILED) else {
            // Servers that have too many guests may hang up at any time.
            let e = seal_error(seal)
            return broke([errSSLClosedAbort, errSSLClosedGraceful, errSSLClosedNoNotify].contains(e) ? Wire.lost : Wire.Odd("TLS \(e)"))
        }
        guard send() else { return }
        switch step {
        case Int(SEAL_DONE): open()
        case Int(SEAL_JUDGE): judge(seal)
        default: listen()
        }
    }

    /// Whether the certificate is good is for macOS to say. It may ask others about that.
    private func judge(_ seal: OpaquePointer) {
        #if DEBUG
        // Lets the tests use a local https server with a home-made certificate.
        if server.name == "localhost", ProcessInfo.processInfo.environment["DOWNPOUR_TRUST_LOCALHOST"] == "1" { return shake() }
        #endif
        guard let trust = seal_trust(seal)?.takeRetainedValue() else { return broke(Wire.Odd("no certificate")) }
        pump.judge(trust, of: server.name) { [weak self] isFine in if let self { isFine ? shake() : broke(Wire.Odd("a certificate that macOS doesn’t trust")) } }
    }

    // MARK: - Speaking

    func say(_ words: Data) {
        guard stage == .open else { return }
        if let seal {
            guard words.withUnsafeBytes({ seal_say(seal, $0.baseAddress, $0.count) }) == SEAL_DONE else { return broke(Wire.lost) }
        } else { unsent.append(words) }
        _ = send()
    }

    /// - Returns: false if there is no connection any more.
    private func send() -> Bool {
        while true {
            var n = 0, sent = 0
            if let seal {
                guard let bytes = seal_outgoing(seal, &n), n > 0 else { return true }
                sent = Darwin.send(fd, bytes, n, 0)
            } else {
                if unsent.isEmpty { return true }
                sent = unsent.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            }
            if sent >= 0 {
                if let seal { seal_sent(seal, sent) } else { unsent = Data(unsent.dropFirst(sent)) }
                continue
            }
            if errno == EINTR { continue }
            if errno == EAGAIN {
                if writing == nil { writing = pump.wait(self, fd, EVFILT_WRITE) }
                return true
            }
            broke(Wire.reason(errno, hasStood: true))
            return false
        }
    }

    // MARK: - Listening

    /// Tells once what comes next, as soon as something does.
    func listen() { if reading == nil, stage == .shaking || stage == .open { reading = pump.wait(self, fd, EVFILT_READ) } }

    /// From now on, everything that arrives is handed over in rounds. - Parameter left: how much of it there will be.
    func flow(_ left: Int64) {
        self.left = left
        guard !isFlowing, stage == .open else { return }
        isFlowing = true
        mayWait(room / 2)
        pump.add(self)
    }

    func stopFlowing() {
        guard isFlowing else { return }
        isFlowing = false
        pump.remove(self)
        pump.forget(&reading, fd, EVFILT_READ)
        mayWait(1)
    }

    /// How much may wait here without anybody coming for it. With more than that, macOS holds back the receipts for what arrives, and the server
    /// would have to wait for the next round before it can go on.
    private func mayWait(_ count: Int) {
        guard count != patience else { return }
        patience = count
        var c = Int32(count)
        setsockopt(fd, SOL_SOCKET, SO_RCVLOWAT, &c, 4)
    }

    /// Something that somebody has been waiting for.
    func isReady(_ wish: UInt) {
        if let i = tries.firstIndex(where: { $0.wish == wish }) { return answered(i) }
        if wish == writing { writing = nil; _ = send(); return }
        guard wish == reading else { return }
        reading = nil
        if isFlowing { _ = drain() } else { hear() }
    }

    private func hear() {
        let raw = pump.raw.bytes, n = recv(fd, raw.baseAddress, min(raw.count, 64 << 10), MSG_DONTWAIT)
        if n < 0 {
            if errno == EAGAIN || errno == EINTR { return listen() }
            return broke(Wire.reason(errno, hasStood: true))
        }
        guard let seal else { return tell(Data(bytes: raw.baseAddress!, count: n), isOver: n == 0) }
        // Without a goodbye, nobody knows whether that was all. Whoever is asked will see it from how much there was.
        if n == 0 { return stage == .shaking ? broke(Wire.lost) : tell(Data(), isOver: true) }
        seal_feed(seal, raw.baseAddress, n)
        if stage == .shaking { return shake() }
        var heard = Data(), isOver = false
        reading: while true {
            var made = 0
            switch seal_open(seal, pump.plain.bytes.baseAddress, pump.plain.bytes.count, &made) {
            case Int32(SEAL_DONE): heard.append(pump.plain.bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), count: made)
            case Int32(SEAL_MORE): break reading
            case Int32(SEAL_OVER): isOver = true; break reading
            default: return broke(Wire.lost)
            }
        }
        if heard.isEmpty, !isOver { listen() } else { tell(heard, isOver: isOver) }
    }

    private func tell(_ data: Data, isOver: Bool) { user?.plug(self, heard: data, isOver: isOver) }

    /// Takes in everything that has arrived.
    /// - Returns: how much that was.
    func drain() -> Int {
        var all = 0, made = 0, isOver = false
        let raw = seal == nil ? pump.plain.bytes : pump.raw.bytes, plain = pump.plain.bytes
        /// Hands over what is there. - Returns: whether to go on.
        func hand() -> Bool {
            let n = made
            made = 0
            if n > 0 { tell(Data(bytesNoCopy: plain.baseAddress!, count: n, deallocator: .none), isOver: false) }
            return isFlowing
        }
        while isFlowing {
            let n = recv(fd, raw.baseAddress, raw.count, MSG_DONTWAIT)
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN { break }
            guard n >= 0 else {
                let error = Wire.reason(errno, hasStood: true)
                if hand() { broke(error) }
                return all
            }
            all += n
            isOver = n == 0
            if let seal, n > 0 {
                seal_feed(seal, raw.baseAddress, n)
                opening: while true {
                    var more = 0
                    switch seal_open(seal, plain.baseAddress! + made, plain.count - made, &more) {
                    case Int32(SEAL_DONE):
                        made += more
                        // The largest that TLS puts into one record.
                        guard plain.count - made < 16 << 10 else { continue }
                        // If the answer has ended with something left over, nobody knows what that is.
                        if !hand() { return spoilt(all) }
                    case Int32(SEAL_MORE): break opening
                    case Int32(SEAL_OVER): isOver = true; break opening
                    default:
                        if hand() { broke(Wire.lost) }
                        return all
                    }
                }
            } else {
                made = n
                if !hand() { return all }
            }
            // It would only say that there is nothing more.
            if isOver || n < raw.count { break }
        }
        guard hand() else { return all }
        if isOver { tell(Data(), isOver: true) } else { expect(all) }
        return all
    }

    private func spoilt(_ all: Int) -> Int {
        if stage == .open { broke(Wire.lost) }
        return all
    }

    /// If the rest is likely to come before the next round, nobody should have to wait for that.
    private func expect(_ lately: Int) {
        guard reading == nil, left <= Int64(max(lately * 2, 64 << 10)) else { return }
        mayWait(1) // that would be the least that anybody is woken for
        // TLS may have the beginning of a record already, so there can be less to come than is missing.
        reading = pump.wait(self, fd, EVFILT_READ, least: max(1, Int(left) - (seal == nil ? 0 : 17 << 10)))
    }

    // MARK: - The way there

    /// The address of this Mac that the connection goes out from.
    var here: SocketAddress? {
        guard fd >= 0 else { return nil }
        var s = sockaddr_storage(), size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let isKnown = withUnsafeMutablePointer(to: &s) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } } == 0
        return isKnown ? withUnsafeBytes(of: &s) { SocketAddress(bytes: Array($0.prefix(Int(size)))) } : nil
    }

    // MARK: - The end

    private func broke(_ error: Error) {
        guard stage != .gone else { return }
        let user = user
        hangUp(politely: false)
        user?.plug(self, broke: error)
    }

    /// - Parameter politely: there is nothing under way. Otherwise, the server should know at once that nobody is listening any more.
    func hangUp(politely: Bool) {
        guard stage != .gone else { return }
        stage = .gone
        isFlowing = false
        user = nil
        pump.remove(self)
        giveUpTrying()
        if fd >= 0 {
            pump.forget(&reading, fd, EVFILT_READ)
            pump.forget(&writing, fd, EVFILT_WRITE)
            if !politely {
                var at = linger(l_onoff: 1, l_linger: 0)
                setsockopt(fd, SOL_SOCKET, SO_LINGER, &at, socklen_t(MemoryLayout<linger>.size))
            }
            close(fd)
            fd = -1
        }
        if let seal { seal_free(seal) }
        seal = nil
    }
}

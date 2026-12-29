import Foundation

/// How browsers reach the app: one line of JSON per message over a socket file that only this user can
/// open. Nothing listens on the network, so no web page can talk to it.
public final class SocketServer: @unchecked Sendable {
    public final class Client: Hashable, @unchecked Sendable {
        fileprivate let fd: Int32
        fileprivate var source: DispatchSourceRead?
        fileprivate var buffer = Data()
        private let writer = DispatchQueue(label: "downpour.socket.write")
        private var isClosed = false // only on that queue

        fileprivate init(fd: Int32) { self.fd = fd }

        public func send(_ message: [String: Any]) {
            guard var line = try? JSONSerialization.data(withJSONObject: message) else { return }
            line.append(10)
            writer.async { [self] in
                // An answer can come after the browser has gone. By then, its number may be that of a file that is being downloaded.
                guard !isClosed else { return }
                line.withUnsafeBytes { raw in
                    var p = raw.baseAddress!, left = raw.count
                    while left > 0 {
                        let n = write(fd, p, left)
                        if n <= 0 { if errno == EINTR { continue }; return }
                        p += n; left -= n
                    }
                }
            }
        }
        /// Closes only after everything already sent has been written.
        fileprivate func close() { writer.async { [self] in isClosed = true; Darwin.close(fd) } }
        public static func == (a: Client, b: Client) -> Bool { a === b }
        public func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }
    }

    public static var defaultPath: String { DownloadCenter.defaultHome.appendingPathComponent("bridge.sock").path }

    private let queue = DispatchQueue(label: "downpour.socket")
    private let listener: Int32
    private let path: String
    private var source: DispatchSourceRead?
    private var clients = Set<Client>()
    private let onMessage: (Client, [String: Any]) -> Void
    private let onClose: (Client) -> Void
    private static let longest = 32 << 20

    /// Returns nil if another copy of the app is already listening.
    public init?(path: String = SocketServer.defaultPath, onMessage: @escaping (Client, [String: Any]) -> Void, onClose: @escaping (Client) -> Void) {
        self.path = path
        self.onMessage = onMessage
        self.onClose = onClose
        if let fd = Self.connect(to: path) { Darwin.close(fd); return nil }
        unlink(path)
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0, var address = Self.address(path) else { return nil }
        let old = umask(0o177) // create it readable and writable by this user only
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(old)
        guard bound == 0, listen(listener, 16) == 0 else { Darwin.close(listener); return nil }
        let s = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        s.setEventHandler { [weak self] in self?.accept() }
        s.resume()
        source = s
    }

    deinit {
        source?.cancel()
        clients.forEach { $0.source?.cancel() }
        Darwin.close(listener)
    }

    public func stop() { unlink(path) }

    public func broadcast(_ message: [String: Any]) { queue.async { self.clients.forEach { $0.send(message) } } }

    private func accept() {
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else { return }
        var uid = uid_t(), gid = gid_t()
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { Darwin.close(fd); return }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let client = Client(fd: fd)
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        s.setEventHandler { [weak self, unowned client] in self?.read(client) }
        client.source = s
        clients.insert(client)
        s.resume()
    }

    private func read(_ c: Client) {
        var chunk = [UInt8](repeating: 0, count: 65536)
        let n = Darwin.read(c.fd, &chunk, chunk.count)
        if n < 0, errno == EINTR || errno == EAGAIN { return }
        guard n > 0, c.buffer.count < Self.longest else { return drop(c) }
        // A long message comes in thousands of pieces, so only the new one is searched for its end.
        var rest = chunk[0..<n]
        while let i = rest.firstIndex(of: 10) {
            c.buffer.append(contentsOf: rest[..<i])
            if let message = try? JSONSerialization.jsonObject(with: c.buffer) as? [String: Any] { onMessage(c, message) }
            c.buffer = Data()
            rest = rest[(i + 1)...]
        }
        c.buffer.append(contentsOf: rest)
    }

    private func drop(_ c: Client) {
        c.source?.cancel()
        c.source = nil
        guard clients.remove(c) != nil else { return }
        c.close()
        onClose(c)
    }

    private static func address(_ path: String) -> sockaddr_un? {
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: bytes) }
        return a
    }

    /// Used to find out whether the app is already running.
    public static func connect(to path: String) -> Int32? {
        guard var a = address(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if ok == 0 { return fd }
        Darwin.close(fd)
        return nil
    }
}

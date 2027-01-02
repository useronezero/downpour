import Foundation

/// How browsers reach the app: one line of JSON per message over a socket file that only this user can
/// open. It isn't on the network, so no web page can talk to it.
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
    /// Not every home folder can have a socket: macOS only takes paths of up to 103 bytes for that, and some disks don't know such files. Then it is in a folder that
    /// macOS keeps for this user alone, under a name that is made from the home folder. The helper works it out in the same way. It isn't the folder for temporary
    /// files, where macOS clears away after three days what nobody has used.
    private static var places: [String] {
        var folder = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_CACHE_DIR, &folder, folder.count) > 0, let home = realpath(DownloadCenter.defaultHome.path, nil) else { return [defaultPath] }
        defer { free(home) }
        let name = String(cString: home).utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        return [defaultPath, String(cString: folder) + "downpour-\(String(name, radix: 16)).sock"]
    }

    private let queue = DispatchQueue(label: "downpour.socket")
    private let listener: Int32
    private let path: String
    private var source: DispatchSourceRead?
    private var clients = Set<Client>()
    private let onMessage: (Client, [String: Any]) -> Void
    private let onClose: (Client) -> Void
    private static let longest = 32 << 20

    /// Returns nil if another copy of the app is already listening. If there is no place for a socket at all, browsers can't reach this one, but everything else works.
    /// - Parameter path: for the tests. The app finds a place by itself.
    public init?(path: String? = nil, onMessage: @escaping (Client, [String: Any]) -> Void, onClose: @escaping (Client) -> Void) {
        self.onMessage = onMessage
        self.onClose = onClose
        let places = path.map { [$0] } ?? Self.places
        for place in places { if let fd = Self.connect(to: place) { Darwin.close(fd); return nil } }
        var found = (path: "", listener: Int32(-1))
        for place in places where found.listener < 0 { if let fd = Self.listen(at: place) { found = (place, fd) } }
        (self.path, listener) = found
        guard listener >= 0 else { return }
        // Helpers that wait for the app only watch its own folder. So something has to happen there.
        if self.path != places[0] { Darwin.close(open(places[0] + ".new", O_WRONLY | O_CREAT, 0o600)); unlink(places[0] + ".new") }
        let s = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        s.setEventHandler { [weak self] in self?.accept() }
        s.resume()
        source = s
    }

    private static func listen(at path: String) -> Int32? {
        unlink(path)
        guard var address = address(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0), old = umask(0o177) // create it readable and writable by this user only
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(old)
        if bound == 0, Darwin.listen(fd, 16) == 0 { return fd }
        Darwin.close(fd)
        return nil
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

    /// To the copy of the app that is running, wherever its socket is.
    public static func connect() -> Int32? {
        for place in places { if let fd = connect(to: place) { return fd } }
        return nil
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

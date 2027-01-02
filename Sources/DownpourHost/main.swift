import Foundation

// The helper that browsers start to reach Downpour. A browser speaks "native messaging" (a 4-byte
// length, then JSON) on standard input and output. The app speaks one JSON message per line on a
// private socket. This passes messages between the two, and opens the app when there is a download.

signal(SIGPIPE, SIG_IGN)

let home = ProcessInfo.processInfo.environment["DOWNPOUR_HOME"] ?? NSHomeDirectory() + "/Library/Application Support/Downpour"

// The app has a use for it as well.
switch CommandLine.arguments.dropFirst().first {
case Lid.ignore: Lid.hold()
case Lid.countScreens: Lid.answerWithScreens()
default: break
}

/// Where the app listens: in its own folder, or in one that macOS keeps for this user, if that one can't have a socket. `SocketServer` in the app says more about that,
/// and has to work out the same.
func places() -> [String] {
    let first = home + "/bridge.sock"
    var folder = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard confstr(_CS_DARWIN_USER_CACHE_DIR, &folder, folder.count) > 0, let real = realpath(home, nil) else { return [first] }
    defer { free(real) }
    let name = String(cString: real).utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
    return [first, String(cString: folder) + "downpour-\(String(name, radix: 16)).sock"]
}

func connectToApp() -> Int32? {
    for path in places() {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { continue }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let ok = withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if ok == 0 { return fd }
        close(fd)
    }
    return nil
}

/// Where the app is, for "open". It leaves a note about that. If it has been moved since, macOS knows where to. Nil if this Mac has none any more.
func findApp() -> [String]? {
    if let path = try? String(contentsOfFile: home + "/app-path", encoding: .utf8), FileManager.default.fileExists(atPath: path) { return [path] }
    // A test must not end up with another copy.
    guard ProcessInfo.processInfo.environment["DOWNPOUR_HOME"] == nil else { return nil }
    let id = "io.github.useronezero.downpour", all = LSCopyApplicationURLsForBundleIdentifier(id as CFString, nil)?.takeRetainedValue() as? [URL] ?? []
    return all.contains { !$0.path.contains("/.Trash/") } ? ["-b", id] : nil
}

/// Opens the app, without bringing it in front of the browser. Returns false if that isn't possible.
func openApp() -> Bool {
    guard let app = findApp() else { return false }
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    // Apps opened this way don't inherit the environment, so tests pass theirs along.
    let passed = ["DOWNPOUR_HOME", "DOWNPOUR_TRACE"].flatMap { name in ProcessInfo.processInfo.environment[name].map { ["--env", "\(name)=\($0)"] } ?? [] }
    open.arguments = ["-g"] + (passed.isEmpty ? [] : ["-n"] + passed) + app + ["--args", "--background"]
    open.standardError = FileHandle.nullDevice
    guard (try? open.run()) != nil else { return false }
    open.waitUntilExit()
    return open.terminationStatus == 0
}

func readExactly(_ n: Int) -> Data? {
    var data = Data(count: n)
    var got = 0
    while got < n {
        let r = data.withUnsafeMutableBytes { read(0, $0.baseAddress! + got, n - got) }
        if r < 0, errno == EINTR { continue }
        if r <= 0 { return nil }
        got += r
    }
    return data
}

func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        var p = raw.baseAddress!, left = raw.count
        while left > 0 {
            let n = write(fd, p, left)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return false }
            p += n; left -= n
        }
        return true
    }
}

let output = NSLock()
func toBrowser(_ json: Data) {
    guard json.count < 1 << 20 else { return } // browsers drop the connection above 1 MB
    var length = UInt32(json.count).littleEndian
    output.withLock { _ = writeAll(1, Data(bytes: &length, count: 4) + json) }
}
func toBrowser(_ message: [String: Any]) { if let d = try? JSONSerialization.data(withJSONObject: message) { toBrowser(d) } }
/// The app can't be reached. Whoever waits for the answer to a message gets to know that by its number.
func sayOffline(_ id: Any? = nil) { toBrowser(["type": "offline", "id": id ?? NSNull(), "isGone": findApp() == nil]) }

/// Arc, Vivaldi and others all claim to be Chrome, so look at which app started this helper.
let browserName: String? = {
    var buffer = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(getppid(), &buffer, UInt32(buffer.count)) > 0 else { return nil }
    let path = String(cString: buffer)
    guard let app = path.split(separator: "/").first(where: { $0.hasSuffix(".app") })?.dropLast(4) else { return nil }
    return ["Google Chrome": "Chrome", "Brave Browser": "Brave", "Microsoft Edge": "Edge"][String(app)] ?? String(app)
}()

let state = NSLock()
var app: Int32?
/// What the browser says about itself. The app may have been restarted since, so it hears that anew on every connection.
let introduction = ["hello", "folder"]
var said: [String: Data] = [:]

/// Passes everything the app says on to the browser until the app goes away.
func listen(_ fd: Int32) {
    Thread.detachNewThread {
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            while let i = buffer.firstIndex(of: 10) {
                toBrowser(Data(buffer[buffer.startIndex..<i]))
                buffer = Data(buffer[buffer.index(after: i)...])
            }
        }
        state.withLock { if app == fd { app = nil } }
        close(fd)
        sayOffline()
        waitForApp()
    }
}

let reaching = NSLock() // the browser can have something to say at the moment in which the app comes back
func reachApp(openIfNeeded: Bool) -> Int32? {
    reaching.withLock {
        if let fd = state.withLock({ app }) { return fd }
        var fd = connectToApp()
        if fd == nil, openIfNeeded, openApp() {
            for _ in 0..<100 where fd == nil { usleep(100_000); fd = connectToApp() }
        }
        guard let fd else { return nil }
        let lines = state.withLock { app = fd; return introduction.compactMap { said[$0] } }
        listen(fd)
        for line in lines { _ = writeAll(fd, line) }
        return fd
    }
}

/// When the app has been opened again, it should know at once which browser is there, and not only when the next download comes. It doesn't
/// call the helper, but it puts its socket into this folder. So the folder is watched, which costs nothing, even if it takes days.
let watching = DispatchQueue(label: "downpour.host.watch")
var folder: DispatchSourceFileSystemObject? // only on that queue
func waitForApp() {
    watching.async {
        guard folder == nil else { return }
        let fd = open(home, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: watching)
        source.setEventHandler(handler: lookForApp)
        source.setCancelHandler { close(fd) }
        source.activate()
        folder = source
        lookForApp() // it can have come back in the meantime
    }
}
func lookForApp() {
    // The socket is there a moment before the app listens to it.
    for _ in 0..<5 {
        if reachApp(openIfNeeded: false) != nil { folder?.cancel(); folder = nil; return }
        usleep(50_000)
    }
}

/// Passes the next message from the browser on to the app. Returns false once there are no more.
func passOn() -> Bool {
    guard let header = readExactly(4) else { return false }
    let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
    guard length > 0, length < 64 << 20, let body = readExactly(length) else { return false }
    guard var message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
        // The browser would wait for an answer in vain. The number that it waits for is the last thing in the message.
        let end = String(decoding: body.suffix(60), as: UTF8.self)
        if let id = end.firstMatch(of: #/"id":"([\d-]{1,40})"\}$/#)?.1 { toBrowser(["type": "answer", "id": String(id), "taken": false]) }
        return true
    }
    if message["type"] as? String == "hello", let browserName { message["browser"] = browserName }
    // Re-encoding guarantees there are no line breaks in it.
    guard var line = try? JSONSerialization.data(withJSONObject: message) else { return true }
    line.append(10)
    let type = message["type"] as? String ?? "", isIntroduction = introduction.contains(type)
    let alreadyConnected = state.withLock { if isIntroduction { said[type] = line }; return app != nil }
    guard let fd = reachApp(openIfNeeded: message["open"] as? Bool ?? false) else {
        sayOffline(message["id"])
        waitForApp()
        return true
    }
    if isIntroduction, !alreadyConnected { return true } // already said on connecting
    if !writeAll(fd, line) { sayOffline(message["id"]) }
    return true
}

// The browser keeps this open for as long as it is open itself, often for weeks. What a message has taken of the memory is only given back after its turn.
while autoreleasepool(invoking: passOn) {}

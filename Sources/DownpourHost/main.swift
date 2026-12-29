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

let socketPath = home + "/bridge.sock"

func connectToApp() -> Int32? {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(socketPath.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    let ok = withUnsafePointer(to: &address) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if ok == 0 { return fd }
    close(fd)
    return nil
}

/// Opens the app, without bringing it in front of the browser. The app leaves a note saying where it is.
/// Returns false if there is no app any more.
func openApp() -> Bool {
    let note = try? String(contentsOfFile: home + "/app-path", encoding: .utf8)
    let isTest = ProcessInfo.processInfo.environment["DOWNPOUR_HOME"] != nil
    // If it has been moved since, macOS knows where to. A test must not end up with another copy, though.
    guard let app = note.flatMap({ FileManager.default.fileExists(atPath: $0) ? [$0] : nil }) ?? (isTest ? nil : ["-b", "io.github.useronezero.downpour"]) else { return false }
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
var greeting: Data?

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
        toBrowser(["type": "offline"])
    }
}

func reachApp(openIfNeeded: Bool) -> Int32? {
    if let fd = state.withLock({ app }) { return fd }
    var fd = connectToApp()
    if fd == nil, openIfNeeded, openApp() {
        for _ in 0..<100 where fd == nil { usleep(100_000); fd = connectToApp() }
    }
    guard let fd else { return nil }
    state.withLock { app = fd }
    listen(fd)
    // The app may have been restarted, so introduce the browser again.
    if let greeting { _ = writeAll(fd, greeting) }
    return fd
}

while let header = readExactly(4) {
    let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
    guard length > 0, length < 64 << 20, let body = readExactly(length) else { break }
    guard var message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
        // The browser would wait for an answer in vain. The number that it waits for is the last thing in the message.
        let end = String(decoding: body.suffix(60), as: UTF8.self)
        if let id = end.firstMatch(of: #/"id":"([\d-]{1,40})"\}$/#)?.1 { toBrowser(["type": "answer", "id": String(id), "taken": false]) }
        continue
    }
    if message["type"] as? String == "hello", let browserName { message["browser"] = browserName }
    // Re-encoding guarantees there are no line breaks in it.
    guard var line = try? JSONSerialization.data(withJSONObject: message) else { continue }
    line.append(10)
    let type = message["type"] as? String ?? ""
    if type == "hello" { greeting = line }
    let alreadyConnected = state.withLock { app != nil }
    guard let fd = reachApp(openIfNeeded: message["open"] as? Bool ?? false) else {
        toBrowser(["type": "offline", "id": message["id"] ?? NSNull()])
        continue
    }
    if type == "hello", !alreadyConnected { continue } // already introduced on connecting
    if !writeAll(fd, line) { toBrowser(["type": "offline", "id": message["id"] ?? NSNull()]) }
}

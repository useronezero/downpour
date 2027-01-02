import Foundation

/// Runs other programs: the video engine, and ffmpeg if the user has it.
public enum Tool {
    /// Where Downpour puts its own.
    static var folder: URL { DownloadCenter.defaultHome.appendingPathComponent("Tools", isDirectory: true) }
    static var managedTool: URL { folder.appendingPathComponent("yt-dlp/yt-dlp_macos") }

    /// Apps don't see the shell's PATH, so look where package managers put things.
    public static func find(_ name: String) -> URL? {
        if ProcessInfo.processInfo.environment["DOWNPOUR_NO_TOOLS"] != nil { return nil } // for testing the built-in paths
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folders = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "\(home)/.local/bin", "\(home)/bin", "/run/current-system/sw/bin"]
        return folders.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    struct Result { var status: Int32; var output: Data; var errors: String }

    /// Gives a finished file to the program the user chose for that, such as a virus scanner.
    static func handOver(_ file: URL, to program: String) {
        own.add((program as NSString).pathExtension == "app" ? ["/usr/bin/open", "-g", "-a", program, file.path] : [program, file.path])
    }
    /// Whether that program still has something to do.
    static var isHandingOver: Bool { own.isBusy }
    private static let own = OwnProgram()

    /// The user's own program doesn't end with Downpour, and nobody here reads what it says. It gets two files at a time: as many copies of a virus scanner
    /// as there are small files would be too much for any Mac.
    final class OwnProgram: @unchecked Sendable {
        private let lock = NSLock()
        /// The program, and what it is given. The file is last.
        private var waiting: [[String]] = []
        private var atWork = Set<Process>()
        /// When there was last something new: a file, or one that is done.
        private var news = 0.0
        /// For how long everybody waits for one that doesn't end.
        var patience = 600.0

        var isBusy: Bool { lock.withLock { !(waiting.isEmpty && atWork.isEmpty) && monotonicNow() - news < patience } }

        func add(_ command: [String]) {
            lock.withLock { waiting.append(command); news = monotonicNow() }
            goOn()
        }

        private func goOn() {
            DispatchQueue.global().async { [self] in
                let process = Process()
                let next: [String]? = lock.withLock {
                    guard atWork.count < 2, !waiting.isEmpty else { return nil }
                    atWork.insert(process)
                    return waiting.removeFirst()
                }
                guard let next else { return }
                process.terminationHandler = { self.done($0) }
                do { try start(process, next, for: next[0]) } catch { return done(process) }
                // It goes on, but now it is the next one's turn.
                DispatchQueue.global().asyncAfter(deadline: .now() + patience) { [weak process] in if let process { self.leave(process) } }
            }
        }
        private func done(_ process: Process) {
            lock.withLock { news = monotonicNow() }
            leave(process)
        }
        private func leave(_ process: Process) { if lock.withLock({ atWork.remove(process) }) != nil { goOn() } }

        /// For when the app quits. Whatever is at work goes on. What is still waiting is left to a program that comes with macOS, and that goes through it one by one.
        func handOn() {
            let rest = lock.withLock { defer { waiting = [] }; return waiting }
            for (program, commands) in Dictionary(grouping: rest, by: { Array($0.dropLast()) }) {
                // There can be too many for a command line, so it reads them from a file, which nobody needs any more once it is open.
                let list = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: list) }
                guard (try? Data(commands.map { $0.last! }.joined(separator: "\0").utf8).write(to: list)) != nil, let files = try? FileHandle(forReadingFrom: list) else { continue }
                // Whatever the user's program says about one file, the others get their turn as well.
                try? start(Process(), ["/usr/bin/xargs", "-0", "-n", "1", "/bin/sh", "-c", "\"$@\"; exit 0", "sh"] + program, for: program[0], reading: files)
            }
        }

        private func start(_ process: Process, _ command: [String], for program: String, reading input: FileHandle = .nullDevice) throws {
            process.executableURL = URL(fileURLWithPath: command[0])
            process.arguments = Array(command.dropFirst())
            process.environment = Tool.environment(for: URL(fileURLWithPath: program))
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        }
    }

    /// Everything that has been started here and hasn't ended yet.
    private static let running = Running()
    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var list = Set<Process>()
        private var isClosed = false
        func add(_ p: Process) -> Bool { lock.withLock { guard !isClosed else { return false }; list.insert(p); return true } }
        func remove(_ p: Process) { _ = lock.withLock { list.remove(p) } }
        func close() -> Set<Process> { lock.withLock { isClosed = true; return list } }
    }

    /// For when the app quits: nothing goes on without it, except for the user's own program.
    static func stopAll() {
        running.close().forEach { if $0.isRunning { kill($0.processIdentifier, SIGKILL) } }
        own.handOn()
    }

    private static func environment(for tool: URL) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = tool.deletingLastPathComponent().path + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONIOENCODING"] = "utf-8"
        return environment
    }

    /// Cancelling the surrounding task interrupts the process and waits for it to exit.
    /// - Parameters:
    ///   - input: what to give it to read.
    ///   - deadline: seconds after which it is stopped.
    ///   - onLine: gets every line as it comes. Then only the last ones are kept.
    static func run(_ tool: URL, _ arguments: [String], in directory: URL? = nil, input: Data? = nil, environment extra: [String: String] = [:], deadline: Double? = nil,
                    onLine: (@Sendable (String) -> Void)? = nil) async throws -> Result {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let reading = input.map { _ in Pipe() }
        process.standardInput = reading ?? FileHandle.nullDevice
        process.environment = environment(for: tool).merging(extra) { $1 }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err

        let end = End()
        @Sendable func stop(_ why: DownloadError) { end.why = why; if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        // Half a gigabyte about one web page isn't an answer.
        let output = Collector(most: onLine == nil ? 64 << 20 : 64 << 10, onLine: onLine) { stop(.unsupported("There is too much on this page.")) }
        let errors = Collector(most: 1 << 20, onLine: nil) {}
        out.fileHandleForReading.readabilityHandler = { output.take($0) }
        err.fileHandleForReading.readabilityHandler = { errors.take($0) }
        let timer = deadline.map { seconds in Task { try await Task.sleep(for: .seconds(seconds)); stop(.network("The site took too long to answer.")) } }
        defer { timer?.cancel(); running.remove(process) }

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard running.add(process) else { throw CancellationError() }
            let status: Int32 = try await withCheckedThrowingContinuation { c in
                process.terminationHandler = { c.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch {
                    process.terminationHandler = nil
                    c.resume(throwing: error)
                    return
                }
                if let input, let reading {
                    // A program that ends without reading it must not take this one with it.
                    _ = fcntl(reading.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                    try? reading.fileHandleForWriting.write(contentsOf: input)
                    try? reading.fileHandleForWriting.close()
                }
            }
            await output.finish(); await errors.finish()
            try Task.checkCancellation()
            if let why = end.why { throw why }
            return Result(status: status, output: output.data, errors: String(decoding: errors.data, as: UTF8.self))
        } onCancel: {
            if process.isRunning { process.interrupt() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if process.isRunning { process.terminate() } }
        }
    }

    /// Why a program was stopped before it was done.
    private final class End: @unchecked Sendable {
        private let lock = NSLock()
        private var reason: DownloadError?
        var why: DownloadError? { get { lock.withLock { reason } } set { lock.withLock { reason = reason ?? newValue } } }
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        private var line = Data()
        private var ended = false
        private let most: Int
        private let onLine: (@Sendable (String) -> Void)?
        private let onTooMuch: @Sendable () -> Void

        init(most: Int, onLine: (@Sendable (String) -> Void)?, onTooMuch: @escaping @Sendable () -> Void) { self.most = most; self.onLine = onLine; self.onTooMuch = onTooMuch }
        var data: Data { lock.withLock { bytes } }

        func take(_ handle: FileHandle) {
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                lock.withLock { ended = true }
                return
            }
            var lines: [String] = [], isTooMuch = false
            lock.withLock {
                bytes.append(chunk)
                if bytes.count > most {
                    // The end says more than the beginning, except where all of it is needed.
                    isTooMuch = onLine == nil
                    bytes = Data(bytes.suffix(most / 2))
                }
                guard onLine != nil else { return }
                line.append(chunk)
                while let i = line.firstIndex(of: 10) {
                    lines.append(String(decoding: line[line.startIndex..<i], as: UTF8.self))
                    line.removeSubrange(line.startIndex...i)
                }
                if line.count > 1 << 20 { line = Data() }
            }
            if isTooMuch { onTooMuch() }
            if let onLine { lines.forEach(onLine) }
        }

        /// The process has exited, but its last words may still be in the pipe.
        func finish() async {
            for _ in 0..<100 where !lock.withLock({ ended }) { try? await Task.sleep(for: .milliseconds(10)) }
        }
    }
}

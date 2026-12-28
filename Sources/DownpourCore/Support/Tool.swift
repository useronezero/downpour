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
    static func handOver(_ file: URL, to program: String) async {
        let program = URL(fileURLWithPath: program)
        if program.pathExtension == "app" {
            _ = try? await run(URL(fileURLWithPath: "/usr/bin/open"), ["-g", "-a", program.path, file.path])
        } else { _ = try? await run(program, [file.path]) }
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

    /// For when the app quits: nothing goes on without it.
    static func stopAll() { running.close().forEach { if $0.isRunning { kill($0.processIdentifier, SIGKILL) } } }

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
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = tool.deletingLastPathComponent().path + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONIOENCODING"] = "utf-8"
        process.environment = environment.merging(extra) { $1 }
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

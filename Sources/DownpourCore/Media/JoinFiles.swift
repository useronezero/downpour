import Foundation

/// A video to take apart, read a piece at a time. It isn't mapped into memory, because then a disk that goes away
/// would end the whole app.
final class JoinInput {
    let count: Int
    private let fd: Int32
    /// The part of the file that is in memory, and where that begins.
    private let window: UnsafeMutableRawBufferPointer
    private var start = 0, filled = 0

    init(_ url: URL) throws {
        fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw DownloadError.unsupported("Couldn’t read what was downloaded: \(String(cString: strerror(errno))).") }
        var info = stat()
        fstat(fd, &info)
        count = Int(info.st_size)
        window = .allocate(byteCount: min(1 << 20, max(16, count)), alignment: 16)
    }

    deinit {
        close(fd)
        window.deallocate()
    }

    /// Makes sure that these bytes are in memory. Returns where.
    private func load(_ at: Int, _ n: Int) throws -> Int {
        if at >= start, at + n <= start + filled { return at - start }
        guard at >= 0, n <= window.count, at <= count - n else { throw DownloadError.damaged }
        start = at
        filled = 0
        while filled < n {
            let got = pread(fd, window.baseAddress! + filled, window.count - filled, off_t(at + filled))
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { throw got < 0 ? DownloadError.unsupported("Couldn’t read what was downloaded: \(String(cString: strerror(errno))).") : .damaged }
            filled += got
        }
        return 0
    }

    func byte(_ at: Int) throws -> UInt8 { window[try load(at, 1)] }

    /// A stretch of at most a megabyte, right where it was read. The next call to any of these functions can replace it.
    func view(_ at: Int, _ n: Int) throws -> UnsafeRawBufferPointer {
        let i = try load(at, n)
        return UnsafeRawBufferPointer(rebasing: window[i..<i + n])
    }

    /// A number of up to eight bytes, the largest digit first.
    func number(_ at: Int, _ size: Int) throws -> UInt64 {
        let i = try load(at, size)
        return window[i..<i + size].reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// Hands out a stretch of the file in pieces.
    func read(_ range: Range<Int>, _ use: (UnsafeRawBufferPointer) throws -> Void) throws {
        var at = range.lowerBound
        while at < range.upperBound {
            let i = try load(at, 1), n = min(range.upperBound - at, start + filled - at)
            try use(UnsafeRawBufferPointer(rebasing: window[i..<i + n]))
            at += n
        }
    }

    func data(_ range: Range<Int>) throws -> Data {
        var d = Data(capacity: range.count)
        try read(range) { d.append(contentsOf: $0) }
        return d
    }

    /// What to say when a few pieces had to be left out.
    static let damage = "Some pieces of this video are damaged, so there are short gaps."

    /// Where these bytes are the next time. `isRight` can have a look at what comes there.
    func find(_ bytes: [UInt8], from start: Int, _ isRight: (Int) throws -> Bool) throws -> Int? {
        var at = max(0, start)
        while count - at >= bytes.count {
            let some = try view(at, min(count - at, window.count)), n = some.count
            guard let found = bytes.withUnsafeBytes({ memmem(some.baseAddress!, n, $0.baseAddress!, $0.count) }) else {
                if at + n == count { return nil }
                at += n - bytes.count + 1
                continue
            }
            at += some.baseAddress!.distance(to: UnsafeRawPointer(found))
            if try isRight(at) { return at }
            at += 1
        }
        return nil
    }

    /// Finds the picture and the sound: both in the same file, or each in one of two, whichever comes first.
    /// - Parameter open: gives nil when a file doesn't have what is looked for.
    static func pick<T>(_ inputs: [URL], _ open: (URL, _ isPicture: Bool) throws -> T?) throws -> [T] {
        var found: [T] = [], left = inputs
        for isPicture in [true, false] {
            for i in left.indices {
                guard let track = try open(left[i], isPicture) else { continue }
                found.append(track)
                if inputs.count > 1 { left.remove(at: i) }
                break
            }
        }
        guard !found.isEmpty, found.count >= inputs.count else { throw DownloadError.unsupported("The sound and picture of this video don’t fit together. Try another quality.") }
        return found
    }
}

/// The joined video. It is written from front to back in large pieces, and earlier parts can be filled in later.
final class JoinOutput {
    private let file: PartFile
    private var isFinished = false
    /// What isn't in the file yet.
    private var waiting: [UInt8] = [], written = 0

    /// - Parameter size: about how large it will be. The space is reserved, so that a full disk shows at the start.
    init(_ url: URL, size: Int) throws { file = try PartFile(url: url, size: Int64(size), startOver: true) }

    /// Half a video would only take up room.
    deinit { if !isFinished { unlink(file.url.path) } }

    var count: Int { written + waiting.count }

    func write(_ d: some Sequence<UInt8>) throws {
        waiting.append(contentsOf: d)
        if waiting.count >= 4 << 20 { try flush() }
    }

    func copy(_ range: Range<Int>, of input: JoinInput) throws {
        try input.read(range) { waiting.append(contentsOf: $0); if waiting.count >= 4 << 20 { try flush() } }
    }

    func fill(_ d: Data, at place: Int) throws {
        try flush()
        try file.write(d, count: d.count, at: Int64(place))
    }

    func finish() throws {
        try flush()
        file.truncate(to: Int64(written))
        isFinished = true
    }

    private func flush() throws {
        try waiting.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            // Without a pool of its own, everything would stay in memory until the end.
            try autoreleasepool { try file.write(Data(bytesNoCopy: .init(mutating: start), count: bytes.count, deallocator: .none), count: bytes.count, at: Int64(written)) }
        }
        written += waiting.count
        waiting.removeAll(keepingCapacity: true)
    }
}

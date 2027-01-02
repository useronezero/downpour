import Foundation

/// The contents of a ZIP file, read from its last few kilobytes. That is enough to list what is inside,
/// and to fetch single files out of it, without downloading the whole thing.
public struct ZipIndex: Equatable, Sendable {
    public struct Entry: Codable, Equatable, Hashable, Identifiable, Sendable {
        /// With folders, separated by "/".
        public var path: String
        public var size: Int64
        public var packedSize: Int64
        /// Where its header starts in the archive. Unique, so it serves as the identity too.
        public var offset: Int64
        /// Where the next file, or the index, begins.
        public var end: Int64
        var method: UInt16
        var crc: UInt32
        var isEncrypted: Bool
        public var modified: Date?
        /// What kind of file it is, and who may do what with it, as Unix and the Mac say it. Nil if it was packed elsewhere.
        var mode: UInt16?

        public var id: Int64 { offset }
        public var name: String { path.split(separator: "/").last.map(String.init) ?? path }
        public var folder: String { path.split(separator: "/").dropLast().joined(separator: "/") }
        public var isFolder: Bool { path.hasSuffix("/") }
        /// There is nothing in a link but the path that it leads to.
        var isLink: Bool { (mode ?? 0) & S_IFMT == S_IFLNK }
        /// Whether it can be fetched on its own: not encrypted, and packed in the usual way.
        public var canBePicked: Bool { !isEncrypted && (method == 0 || method == 8) }
    }

    /// Files only. Folders follow from their paths.
    public var entries: [Entry]

    /// Looks inside an archive on a server.
    public static func read(_ spec: RequestSpec, proxy: ProxySettings? = nil) async throws -> ZipIndex {
        let info = try await patiently { try await Probe.look(spec, proxy: proxy) }
        guard let total = info.total else { throw DownloadError.unsupported("This server doesn’t say how large the file is, so Downpour can’t look inside.") }
        let fetcher = Fetcher(spec, proxy: proxy)
        return try await read(total: total) { range in
            let (data, http) = try await patiently { try await fetcher.piece(of: info.finalURL, range) }
            guard http.statusCode == 206, data.count == range.count else { throw DownloadError.unsupported("This server only sends whole files, so Downpour can’t look inside.") }
            return data
        }
    }

    /// The server is usually busy with the download itself at the same time. So if it says no, or a connection breaks off, it is asked again. But not if it took
    /// long to say so, because somebody is waiting for this.
    private static func patiently<T>(_ ask: () async throws -> T) async throws -> T {
        let began = monotonicNow()
        for pause in [0.5, 1.5] {
            do { return try await ask() } catch where !DownloadError(error).isPermanent && monotonicNow() - began < 8 { try await Task.sleep(for: .seconds(pause)) }
        }
        return try await ask()
    }

    public static func read(_ file: URL) async throws -> ZipIndex {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try await read(total: Int64(try handle.seekToEnd())) { range in
            try handle.seek(toOffset: UInt64(range.lowerBound))
            return try handle.read(upToCount: range.count) ?? Data()
        }
    }

    static func read(total: Int64, fetch: (Range<Int64>) async throws -> Data) async throws -> ZipIndex {
        let notZip = DownloadError.unsupported("This isn’t a ZIP file, or it is damaged.")
        guard total >= 22 else { throw notZip }
        // The index ends with a fixed record, followed by a comment of up to 64 KB.
        let tailStart = max(0, total - 66_000)
        let tail = Reader(try await fetch(tailStart..<total))
        guard let end = tail.lastEnd() else { throw notZip }

        var count = Int64(tail.u16(end + 10)), size = Int64(tail.u32(end + 12)), offset = Int64(tail.u32(end + 16))
        var indexEnd = tailStart + Int64(end)
        if count == 0xFFFF || size == 0xFFFF_FFFF || offset == 0xFFFF_FFFF, end >= 20, tail.u32(end - 20) == 0x0706_4B50 {
            // Over 4 GB or 65,535 files: the real numbers are in a larger record elsewhere.
            let at = Int64(bitPattern: tail.u64(end - 12))
            guard at >= 0, at <= total - 56 else { throw notZip }
            let record = Reader(try await fetch(at..<at + 56))
            guard record.u32(0) == 0x0606_4B50 else { throw notZip }
            count = Int64(bitPattern: record.u64(32)); size = Int64(bitPattern: record.u64(40)); offset = Int64(bitPattern: record.u64(48))
            indexEnd = at
        }
        guard count >= 0, size >= 0, offset >= 0, size <= 256 << 20, size <= indexEnd else { throw notZip }
        // Self-extracting archives have a program in front, which shifts every position.
        let start = indexEnd - size, shift = start - offset
        guard shift >= 0 else { throw notZip }

        let index = Reader(start >= tailStart ? tail.data(from: Int(start - tailStart), count: Int(size)) : size == 0 ? Data() : try await fetch(start..<start + size))
        var entries: [Entry] = [], at = 0
        while at + 46 <= index.count, index.u32(at) == 0x0201_4B50 {
            let nameLength = Int(index.u16(at + 28)), extraLength = Int(index.u16(at + 30)), commentLength = Int(index.u16(at + 32))
            guard at + 46 + nameLength + extraLength + commentLength <= index.count else { throw notZip }
            let flags = index.u16(at + 8)
            var packed = Int64(index.u32(at + 20)), real = Int64(index.u32(at + 24)), position = Int64(index.u32(at + 42))
            var name = Self.text(index.data(from: at + 46, count: nameLength), isUTF8: flags & 0x800 != 0)

            var extra = at + 46 + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let kind = index.u16(extra), length = Int(index.u16(extra + 2)), body = extra + 4
                guard body + length <= extraEnd else { break }
                if kind == 1 { // sizes that didn't fit above, in this order, each only if needed
                    var p = body
                    func next(_ value: inout Int64) { if value == 0xFFFF_FFFF, p + 8 <= body + length { value = Int64(bitPattern: index.u64(p)); p += 8 } }
                    next(&real); next(&packed); next(&position)
                } else if kind == 0x7075, length > 5 { name = Self.text(index.data(from: body + 5, count: length - 5), isUTF8: true) }
                extra = body + length
            }
            // Larger than any disk, or than the archive it is in: then it isn't a size.
            guard position >= 0, position < start - shift, packed >= 0, packed <= total, real >= 0, real <= 1 << 50 else { throw notZip }
            position += shift
            // Others have something else there.
            let mode = [3, 19].contains(index.u8(at + 5)) ? index.u16(at + 40) : nil
            entries.append(Entry(path: name.replacingOccurrences(of: "\\", with: "/"), size: real, packedSize: packed, offset: position, end: start,
                                 method: index.u16(at + 10), crc: index.u32(at + 16), isEncrypted: flags & 1 != 0, modified: Self.date(index.u16(at + 14), index.u16(at + 12)), mode: mode))
            at += 46 + nameLength + extraLength + commentLength
        }
        guard Int64(entries.count) == count || count == 0xFFFF else { throw notZip }

        entries.sort { $0.offset < $1.offset }
        for i in entries.indices.dropLast() { entries[i].end = entries[i + 1].offset }
        return ZipIndex(entries: entries.filter { !$0.isFolder }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending })
    }

    /// Before Unicode, ZIP files used the character set of the first IBM PC.
    private static func text(_ data: Data, isUTF8: Bool) -> String {
        if let s = String(data: data, encoding: .utf8) { return s }
        if isUTF8 { return String(decoding: data, as: UTF8.self) }
        let dos = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)))
        return String(data: data, encoding: dos) ?? String(decoding: data, as: UTF8.self)
    }

    private static func date(_ day: UInt16, _ time: UInt16) -> Date? {
        guard day != 0 else { return nil }
        // Always this calendar, whichever one the Mac goes by. But its time zone, because the archive doesn't say which one was meant.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 1980 + Int(day >> 9), month: Int(day >> 5 & 15), day: Int(day & 31), hour: Int(time >> 11), minute: Int(time >> 5 & 63), second: Int(time & 31) * 2))
    }
}

/// Little-endian numbers out of a block of bytes. Reading past the end gives zero instead of a crash.
struct Reader {
    private let bytes: [UInt8]
    init(_ data: Data) { bytes = [UInt8](data) }

    var count: Int { bytes.count }
    func u8(_ i: Int) -> UInt8 { bytes.indices.contains(i) ? bytes[i] : 0 }
    func u16(_ i: Int) -> UInt16 { UInt16(u8(i)) | UInt16(u8(i + 1)) << 8 }
    func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) | UInt32(u16(i + 2)) << 16 }
    func u64(_ i: Int) -> UInt64 { UInt64(u32(i)) | UInt64(u32(i + 4)) << 32 }
    func data(from start: Int, count n: Int) -> Data {
        guard start >= 0, n >= 0, start <= count else { return Data() }
        return Data(bytes[start..<min(count, start + n)])
    }

    /// Where a ZIP file's final record starts. Its comment has to reach exactly to the end, because the
    /// same four bytes can also turn up inside a comment.
    func lastEnd() -> Int? {
        guard count >= 22 else { return nil }
        var fallback: Int?
        for i in stride(from: count - 22, through: 0, by: -1) where u32(i) == 0x0605_4B50 {
            if i + 22 + Int(u16(i + 20)) == count { return i }
            fallback = fallback ?? i
        }
        return fallback
    }
}

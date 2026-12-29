import Foundation

/// The file being downloaded into. Connections write straight to their final offsets, so there is
/// no slow "assembling" step at the end.
///
/// Every writer holds a reference. If a download starts over it gets a *new* file, so a late write
/// from an old connection lands in the old, already unlinked one and can never corrupt the new one.
final class PartFile {
    let url: URL
    private let fd: Int32

    init(url: URL, size: Int64?, startOver: Bool) throws {
        self.url = url
        if startOver { unlink(url.path) }
        fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw DownloadError.cannotWrite(String(cString: strerror(errno))) }

        guard let size else { return }
        var info = stat()
        fstat(fd, &info)
        if info.st_size != size {
            // Reserve the space now, so a full disk is reported at the start and not at 98%.
            var store = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                                 fst_offset: 0, fst_length: max(0, size - info.st_size), fst_bytesalloc: 0)
            // Whenever this fails, `deinit` closes the file. Closing it here as well could hit another one that has got its number.
            if fcntl(fd, F_PREALLOCATE, &store) != 0, errno == ENOSPC {
                unlink(url.path)
                throw DownloadError.diskFull(needed: size)
            }
            guard ftruncate(fd, size) == 0 else {
                let reason = String(cString: strerror(errno))
                throw DownloadError.cannotWrite(reason)
            }
        }
    }

    deinit { close(fd) }

    static func size(of files: [URL]) -> Int64 {
        files.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int64) ?? 0) }
    }

    /// Throws if there isn't that much room.
    static func makeSure(of needed: Int64, in folder: URL) throws {
        // A URL remembers the answer, so this takes a new one.
        let space = try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        // The second counts what macOS would clear away, but not every disk knows it.
        let free = max(Int64(space?.volumeAvailableCapacity ?? .max), space?.volumeAvailableCapacityForImportantUsage ?? 0)
        if free < needed { throw DownloadError.diskFull(needed: needed) }
    }

    /// - Parameter skip: how many bytes at the front of `data` to leave out.
    func write(_ data: Data, skip: Int = 0, count: Int, at offset: Int64) throws {
        var skip = skip
        var left = count
        var position = offset
        var failure: DownloadError?
        // Network data arrives in scattered pieces; writing them one by one avoids a copy.
        (data as NSData).enumerateBytes { bytes, range, stop in
            let unwanted = min(skip, range.length)
            skip -= unwanted
            var pointer = bytes + unwanted
            var n = min(range.length - unwanted, left)
            while n > 0 {
                let written = pwrite(self.fd, pointer, n, position)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = errno == ENOSPC ? .diskFull(needed: Int64(n)) : .cannotWrite(String(cString: strerror(errno)))
                    stop.pointee = true
                    return
                }
                n -= written
                left -= written
                position += Int64(written)
                pointer += written
            }
            if left == 0 { stop.pointee = true }
        }
        if let failure { throw failure }
    }

    /// Whether the file has exactly these bytes at this position.
    func matches(_ bytes: Data, at offset: Int64) -> Bool {
        guard !bytes.isEmpty else { return true }
        var stored = [UInt8](repeating: 0, count: bytes.count)
        guard pread(fd, &stored, stored.count, offset) == stored.count else { return false }
        return bytes.elementsEqual(stored)
    }

    /// What is there, to be changed and put back.
    func read(_ range: Range<Int>) throws -> [UInt8] {
        let bytes = [UInt8](unsafeUninitializedCapacity: range.count) { $1 = max(0, pread(fd, $0.baseAddress, range.count, off_t(range.lowerBound))) }
        guard bytes.count == range.count else { throw DownloadError.damaged }
        return bytes
    }

    func replace(at offset: Int, with bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { b in
            guard let start = b.baseAddress else { return }
            // Without a pool of its own, what is written would stay in memory for a while.
            try autoreleasepool { try write(Data(bytesNoCopy: .init(mutating: start), count: b.count, deallocator: .none), count: b.count, at: Int64(offset)) }
        }
    }

    func truncate(to size: Int64) { ftruncate(fd, size) }

    /// Orders everything written so far ahead of anything written later, so saved progress never
    /// claims bytes that a power cut could lose.
    func barrier() {
        if fcntl(fd, F_BARRIERFSYNC) != 0 { fsync(fd) }
    }
}

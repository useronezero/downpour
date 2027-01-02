import Foundation
import os

/// The file being downloaded into. Connections write straight to their final offsets, so there is
/// no slow "assembling" step at the end.
///
/// Every writer holds a reference. If a download starts over it gets a *new* file, so a late write
/// from an old connection lands in the old, already unlinked one and can never corrupt the new one.
final class PartFile {
    let url: URL
    private let fd: Int32
    private var disk: dev_t = 0, size: Int64 = 0, reservation: Reservation?
    /// Whether this disk says how many names a file has. A few odd ones always say none.
    private let countsNames: Bool
    /// Whether it can have parts that nobody has written yet, without anything having to be there instead.
    let hasGaps: Bool

    init(url: URL, size: Int64?, startOver: Bool) throws {
        self.url = url
        let folder = url.deletingLastPathComponent(), kind = Self.kind(of: folder)
        hasGaps = Self.hasGaps(folder)
        if startOver { unlink(url.path) }
        // A disk that is full to the last byte has no room for the name either. macOS may be clearing something away, see `waitsForRoom`, but nobody waits for that as long here.
        let start = monotonicNow()
        var opened = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644), why = errno
        while opened < 0, why == ENOSPC, monotonicNow() - start < 5, !Task.isCancelled, Self.mostRoom(folder) >= 50_000_000 {
            usleep(250_000)
            opened = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
            why = errno
        }
        fd = opened
        guard fd >= 0 else { throw why == ENOSPC ? DownloadError.diskFull(needed: size ?? 0) : .cannotWrite(String(cString: strerror(why))) }

        var info = stat()
        fstat(fd, &info)
        countsNames = info.st_nlink > 0
        guard let size else { return }
        disk = info.st_dev
        self.size = size
        // These disks can't have it, however much room there is. That would only show after 4 GB, because the file doesn't get its length now.
        if kind == "msdos", size > UInt32.max {
            if startOver { unlink(url.path) }
            throw DownloadError.cannotWrite("no file on this disk can be larger than 4 GB")
        }
        // One after the other. If two begin at the same moment, both would hear that there is room for them.
        let turn = Self.turn(on: disk)
        turn.lock(); defer { turn.unlock() }
        // A disk that is too small should be noticed now, and not at 98%. Whenever this fails, `deinit` closes the file. Closing it here as well
        // could hit another one that has got its number.
        let missing = left
        if missing > 0 {
            do { try Self.makeSure(of: missing, in: folder) } catch {
                if missing == size { unlink(url.path) }
                throw error
            }
            // Only of what is free already. What macOS could clear away comes when it is needed, and the disk must never be full because of this.
            if hasGaps, missing >= Reservation.least, Self.free(in: folder) - Self.promised(on: disk) > missing.plus(2_000_000_000) { reservation = Reservation(of: missing + Reservation.spare, in: folder) }
            // Here, the file can have the room itself, as long as it doesn't get its length before there is something in it.
            if kind == "hfs" { _ = Reservation.keep(missing, for: fd) }
        }
        // As long as it will be. These two would fill all of it with zeros for that. exFAT only does so up to the farthest byte, and has the room for the
        // rest then.
        guard info.st_size == size || info.st_size < size && ["hfs", "msdos"].contains(kind) || ftruncate(fd, size) == 0 else {
            let why = errno
            if missing == size { unlink(url.path) }
            throw why == ENOSPC ? DownloadError.diskFull(needed: missing) : .cannotWrite(String(cString: strerror(why)))
        }
        Self.all.withLock { $0.add(self) }
    }

    deinit { close(fd) }

    enum Place: Equatable { case at(URL), inTrash, deleted }
    /// Where it is by now. Somebody can rename its folder while it is being written, move it or throw it away. Whoever is writing doesn't notice any of
    /// that.
    /// - Parameter last: where it was before.
    func place(after last: URL) -> Place {
        var mine = stat(), disk = statfs()
        func isMine(_ path: String) -> Bool { var there = stat(); return stat(path, &there) == 0 && there.st_ino == mine.st_ino && there.st_dev == mine.st_dev }
        func name() -> String? {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            return fcntl(fd, F_GETPATH, &path) == 0 ? path.withUnsafeBytes { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } : nil
        }
        // A disk that has gone knows nothing any more.
        guard fstat(fd, &mine) == 0 else { return .at(last) }
        if countsNames, mine.st_nlink == 0 { return .deleted }
        guard !isMine(last.path), let now = name() else { return .at(last) }
        // Nobody may look in there, not even for a file of their own.
        if now.contains("/.Trash/") || now.contains("/.Trashes/") { return .inTrash }
        if isMine(now) { return .at(URL(fileURLWithPath: now, isDirectory: false)) }
        // exFAT and FAT, as on most of the disks that people plug in, always say one. There it is gone if its last name leads nowhere, and is still its last
        // name. On a shared disk, somebody else may have given it another one.
        let isGone = access(now, F_OK) != 0 && errno == ENOENT && name() == now && fstatfs(fd, &disk) == 0 && disk.f_flags & UInt32(MNT_LOCAL) != 0
        return isGone ? .deleted : .at(last)
    }

    /// Each disk has its own, so that one that doesn't answer any more only keeps those waiting that need it.
    private static let turns = OSAllocatedUnfairLock(uncheckedState: [dev_t: NSLock]())
    private static func turn(on disk: dev_t) -> NSLock { turns.withLock { all in all[disk] ?? { all[disk] = $0; return $0 }(NSLock()) } }

    /// Those that are being filled.
    private static let all = OSAllocatedUnfairLock(uncheckedState: NSHashTable<PartFile>.weakObjects())

    /// How much room is still needed, besides what is kept for it already.
    private var left: Int64 {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return 0 }
        return max(0, size - Int64(info.st_blocks) * 512 - (reservation?.size ?? 0))
    }

    /// Whether that is so for the files in there. Macs have such a disk inside. Many of those that people plug in are of another kind.
    static func hasGaps(_ folder: URL) -> Bool { kind(of: folder) == "apfs" }

    /// "apfs", "hfs", "exfat", "msdos", "smbfs" and so on.
    private static func kind(of folder: URL) -> String {
        var disk = statfs()
        guard statfs(folder.path, &disk) == 0 else { return "" }
        return withUnsafeBytes(of: &disk.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static func size(of files: [URL]) -> Int64 {
        files.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int64) ?? 0) }
    }

    /// What the files that are being filled there will still take. Nobody has reserved all of that.
    static func promised(in folder: URL) -> Int64 { var info = stat(); return stat(folder.path, &info) == 0 ? promised(on: info.st_dev) : 0 }
    private static func promised(on disk: dev_t) -> Int64 {
        // Without a pool of its own, asking them would keep files open that nobody needs any more.
        autoreleasepool { all.withLock { $0.allObjects }.reduce(0) { $1.disk == disk ? $0.plus($1.left) : $0 } }
    }

    private static func free(in folder: URL) -> Int64 {
        (try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init) ?? .max
    }

    /// Throws if there isn't that much room, besides what others still need.
    static func makeSure(of needed: Int64, in folder: URL) throws {
        guard needed > 0 else { return }
        let all = needed.plus(promised(in: folder))
        guard free(in: folder) < all else { return }
        // This also counts what macOS would clear away. It takes longer.
        if mostRoom(folder) < all { throw DownloadError.diskFull(needed: needed) }
    }

    /// How many are waiting for macOS to take what they have, and since when nobody has got anywhere.
    private let waiting = OSAllocatedUnfairLock(initialState: (count: 0, since: 0.0))
    /// The disk can't keep up, or has to fill what lies in front of a new place first.
    var isBusy: Bool { waiting.withLock { $0.count > 0 && monotonicNow() - $0.since > 1.5 } }
    func waits<T>(_ work: () throws -> T) rethrows -> T {
        waiting.withLock { $0.count += 1; if $0.count == 1 { $0.since = monotonicNow() } }
        defer { waiting.withLock { $0 = ($0.count - 1, monotonicNow()) } }
        return try work()
    }

    /// - Parameter skip: how many bytes at the front of `data` to leave out.
    func write(_ data: Data, skip: Int = 0, count: Int, at offset: Int64) throws {
        try waits { try put(data, skip: skip, count: count, at: offset) }
        // What can't go on later is never noted down, and neither is a video that is being joined. So this doesn't wait for a `barrier`.
        if reservation != nil, fresh.withLock({ $0 += count; defer { if $0 >= 16 << 20 { $0 = 0 } }; return $0 >= 16 << 20 }) { giveBack() }
    }
    /// How much has been written since somebody last looked whether all of the room that is kept is still needed.
    private let fresh = OSAllocatedUnfairLock(initialState: 0)

    /// What has arrived has got its room.
    private func giveBack() {
        var info = stat()
        if let reservation, fstat(fd, &info) == 0 { reservation.shrink(to: size - Int64(info.st_blocks) * 512 + Reservation.spare) }
    }

    /// Since when the disk has been full, without anybody getting anything into it.
    private let fullSince = OSAllocatedUnfairLock<Double?>(initialState: nil)
    /// macOS keeps things that it can do without, such as earlier states of the disk, and clears them away once the room is needed. That takes a moment,
    /// and others may be quicker than it is.
    /// - Returns: whether there is still a point in waiting, after a while.
    private func waitsForRoom() -> Bool {
        let now = monotonicNow(), since = fullSince.withLock { since in since ?? { since = now; return now }() }
        // Nobody who pauses has to wait for that.
        guard now - since < Self.patience, !Task.isCancelled, Self.mostRoom(url.deletingLastPathComponent()) >= max(left, 50_000_000) else { return false }
        usleep(250_000)
        return true
    }
    private static let patience = 30.0
    /// How much there would be then, or nothing if the disk doesn't know. Tests know better.
    nonisolated(unsafe) static var mostRoom: (URL) -> Int64 = { folder in
        // A URL remembers the answer, so this takes a new one.
        (try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
    }

    /// How much is written or read at once. macOS refuses 2 GB and more.
    private static let most = 16 << 20

    private func put(_ data: Data, skip: Int, count: Int, at offset: Int64) throws {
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
                let round = self.reservation?.rounds ?? 0, written = pwrite(self.fd, pointer, min(n, Self.most), position)
                if written < 0 {
                    let why = errno
                    if why == EINTR || why == ENOSPC && (self.reservation?.makeRoom(for: self.fd, since: round) == true || self.waitsForRoom()) { continue }
                    failure = why == ENOSPC ? .diskFull(needed: Int64(n)) : .cannotWrite(String(cString: strerror(why)))
                    stop.pointee = true
                    return
                }
                if self.fullSince.withLock({ $0 }) != nil { self.fullSince.withLock { $0 = nil } }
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
        var stored = [UInt8](repeating: 0, count: min(bytes.count, Self.most)), done = 0
        while done < bytes.count {
            let n = min(stored.count, bytes.count - done)
            guard pread(fd, &stored, n, offset + Int64(done)) == n, bytes.dropFirst(done).prefix(n).withUnsafeBytes({ memcmp($0.baseAddress!, stored, n) }) == 0 else { return false }
            done += n
        }
        return true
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
    /// - Returns: false if the disk has gone, as far as macOS says so.
    @discardableResult func barrier() -> Bool {
        // Not every disk knows the first. After an error, the second would say that everything is fine.
        let isThere = fcntl(fd, F_BARRIERFSYNC) == 0 || ![EIO, ENXIO, EBADF].contains(errno) && (fsync(fd) == 0 || errno != EIO)
        giveBack()
        return isThere
    }

    /// Where nobody has ever written anything. Not every disk can say that.
    static func gaps(in url: URL) -> [Range<Int64>] {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var info = stat(), gaps: [Range<Int64>] = [], at: Int64 = 0
        guard fstat(fd, &info) == 0 else { return [] }
        while at < info.st_size, case let from = lseek(fd, at, SEEK_HOLE), from >= at, from < info.st_size {
            let to = lseek(fd, from, SEEK_DATA)
            at = to > from ? to : info.st_size
            gaps.append(from..<at)
        }
        return gaps
    }
}

/// Keeps room on a disk for what is still to come of a large file, so that nothing else takes it in the meantime.
///
/// It is given to a few files that have neither a name nor a length, which macOS only makes a note of. If the file itself had it, macOS would fill
/// all of it with zeros before saving anything there. Everything would be written twice, and with 200 GB, nothing would seem to happen for minutes.
final class Reservation: @unchecked Sendable {
    /// Smaller files are there before anything else can get in their way.
    static let least: Int64 = 500_000_000
    /// APFS needs some for itself, and doesn't give out the very last of it.
    static let spare: Int64 = 64_000_000
    private static let count = 32
    /// Parts that are larger than two of these come back bit by bit, see `split`.
    static let step: Int64 = 64_000_000

    private typealias Part = (file: Int32, size: Int64)
    private let lock = NSLock(), turn = NSLock(), folder: URL
    /// The smallest are at the end, and go first.
    private var parts: [Part] = [], made = 0

    /// Nil if there isn't that much room, or the disk can't do that.
    init?(of size: Int64, in folder: URL) {
        self.folder = folder
        guard let all = Self.parts(Self.count, of: size / Int64(Self.count) + 1, in: folder) else { return nil }
        parts = all
    }

    private static func parts(_ count: Int, of size: Int64, in folder: URL) -> [Part]? {
        var all: [Part] = []
        while all.count < count {
            var name = Array((folder.path + "/.downpour-XXXXXX").utf8CString)
            let fd = mkostemp(&name, O_CLOEXEC)
            if fd >= 0 { all.append((fd, size)) }
            guard fd >= 0, unlink(name) == 0, keep(size, for: fd) else { all.forEach { close($0.file) }; return nil }
        }
        return all
    }

    /// Gives a file room behind its end.
    static func keep(_ size: Int64, for file: Int32) -> Bool {
        var store = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: size, fst_bytesalloc: 0)
        return fcntl(file, F_PREALLOCATE, &store) != -1
    }

    deinit { parts.forEach { close($0.file) } }

    var size: Int64 { lock.withLock { parts.reduce(0) { $0 + $1.size } } }

    /// Keeps no more than that. - Parameter left: how much is still to come.
    func shrink(to left: Int64) {
        // Whoever is making room lets go of something as well, and that may take a while. There is always a next time.
        guard turn.try() else { return }
        defer { turn.unlock() }
        while case let tooMuch = size - max(0, left), tooMuch > 0 { if !split(for: tooMuch), !letGo() { return } }
    }

    /// Changes the last part into smaller ones, if less than all of it is too much. A part of a large file has gigabytes. If they came back at once, the
    /// free space of the disk would go down with everything that arrives, then jump up, and so on, and people would wonder what is filling their disk.
    /// - Returns: false if there is nothing to be gained, or the disk is too full for having both for a moment.
    private func split(for tooMuch: Int64) -> Bool {
        guard let last = lock.withLock({ parts.last }), last.size > 2 * Self.step, last.size > tooMuch, Self.free(last.file) > last.size.plus(2_000_000_000) else { return false }
        let count = min(Int64(Self.count), last.size / Self.step)
        guard let small = Self.parts(Int(count), of: last.size / count + 1, in: folder) else { return false }
        lock.withLock { parts.removeLast(); parts += small }
        close(last.file)
        return true
    }

    private static func free(_ file: Int32) -> Int64 { var disk = statfs(); return fstatfs(file, &disk) == 0 ? Int64(disk.f_bavail) * Int64(disk.f_bsize) : 0 }

    /// How often it has made room for somebody who found the disk full.
    var rounds: Int { lock.withLock { made } }

    /// Gives a part of it back, and waits for that. macOS takes a moment until others can have it, and whoever is quicker would give back everything, and
    /// then find the disk still full. If several ask at once, one part has to do for all of them.
    /// - Parameter seen: `rounds`, from before they have tried.
    /// - Returns: whether it is worth another try.
    func makeRoom(for file: Int32, since seen: Int) -> Bool {
        turn.lock(); defer { turn.unlock() }
        guard rounds == seen else { return true }
        let before = Self.free(file), until = monotonicNow() + 2, had = size
        guard letGo() else { return false }
        while Self.free(file) < before + (had - size) / 2, monotonicNow() < until { usleep(2000) }
        lock.withLock { made += 1 }
        return true
    }

    /// Gives a part of it back. - Returns: whether there was any.
    @discardableResult func letGo() -> Bool {
        guard let part = lock.withLock({ parts.popLast() }) else { return false }
        close(part.file)
        return true
    }
}

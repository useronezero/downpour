import Compression
import Foundation

/// Takes files out of a stretch of a ZIP archive.
enum Unzip {
    /// What is there isn't what the archive says, at least from this file on.
    struct Damaged: Error { let entry: ZipIndex.Entry }

    /// - Parameters:
    ///   - stretch: a piece of the archive that starts at position `base` in it.
    ///   - folder: the files go below here, in their own folders.
    ///   - taken: names that are in use. Mac disks don't tell "a.txt" from "A.txt", but ZIP files do.
    /// - Returns: where each file ended up.
    @discardableResult
    static func unpack(_ entries: [ZipIndex.Entry], from stretch: URL, base: Int64, into folder: URL, taken: inout Set<String>) throws -> [URL] {
        var result: [URL] = []
        let data = try Data(contentsOf: stretch, options: .mappedIfSafe)
        for e in entries {
            try Task.checkCancellation()
            let damaged = Damaged(entry: e)
            let at = Int(e.offset - base)
            guard at >= 0, at + 30 <= data.count else { throw damaged }
            let header = Reader(data.subdata(in: at..<at + 30))
            guard header.u32(0) == 0x0403_4B50 else { throw damaged }
            let start = at + 30 + Int(header.u16(26)) + Int(header.u16(28))
            guard start <= data.count, Int64(data.count - start) >= e.packedSize else { throw damaged }

            let place = safePath(e.path, below: folder)
            let target = FileNaming.unique(place.lastPathComponent, in: place.deletingLastPathComponent()) { taken.contains($0.path.lowercased()) }
            taken.insert(target.path.lowercased())
            result.append(target)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw DownloadError.cannotWrite("the folder isn’t writable") }
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            var crc = CRC32(), size: Int64 = 0
            func write(_ chunk: Data) throws {
                crc.add(chunk)
                size += Int64(chunk.count)
                // More than promised is either damage or an attempt to fill the disk.
                guard size <= e.size else { throw damaged }
                do { try output.write(contentsOf: chunk) } catch { throw DownloadError.diskFull(needed: e.size) }
            }
            let packed = data[(data.startIndex + start)..<(data.startIndex + start + Int(e.packedSize))]
            if e.method == 0 {
                for i in stride(from: packed.startIndex, to: packed.endIndex, by: 1 << 20) { try write(packed[i..<min(packed.endIndex, i + 1 << 20)]) }
            } else { try inflate(packed, damaged, write) }
            guard size == e.size, crc.value == e.crc else { throw damaged }
            // Without this, nobody could start a program. Whatever else the archive says about who may do what isn't for it to decide.
            var now = stat()
            if !e.isLink, let mode = e.mode, fstat(output.fileDescriptor, &now) == 0 { fchmod(output.fileDescriptor, now.st_mode | mode & 0o111 & now.st_mode >> 2) }
            if let date = e.modified { try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path) }
        }
        return result
    }

    /// Until everything is there, a link is a small file with the path in it that it leads to. Otherwise, what comes after it could be written through it, to
    /// anywhere on this Mac. This makes links of them, except for those that lead out of the folder.
    /// - Parameter files: where each entry ended up.
    /// - Returns: what had to be left out.
    static func makeLinks(_ entries: [ZipIndex.Entry], at files: [URL], below folder: URL) -> [ZipIndex.Entry] {
        zip(entries, files).compactMap { e, file in
            guard e.isLink else { return nil }
            let goal = goal(of: file)
            unlink(file.path)
            return goal.map { stays($0, from: file, below: folder) && symlink($0, file.path) == 0 } == true ? nil : e
        }
    }

    /// Where such a file leads to. No path can be longer, whatever the archive says.
    static func goal(of link: URL) -> String? { (try? Data(contentsOf: link, options: .mappedIfSafe)).flatMap { String(data: $0.prefix(Int(PATH_MAX)), encoding: .utf8) } }

    /// A link may lead up at first, as far as the folder, and then only down. Later on, it may have come through another link, and nobody knows where up is then.
    private static func stays(_ goal: String, from link: URL, below folder: URL) -> Bool {
        let steps = goal.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }.filter { $0 != "." }, up = steps.prefix { $0 == ".." }.count
        return !goal.isEmpty && goal.utf8.first != UInt8(ascii: "/") && !goal.utf8.contains(0) && up < link.pathComponents.count - folder.pathComponents.count && !steps.dropFirst(up).contains("..")
    }

    /// What a Mac knows about a file besides its contents can be in a second one next to it, “._name”. This puts it where it belongs, as Finder does. Otherwise
    /// it would be one file too many in an app, and macOS calls that damaged.
    static func joinTwins(_ files: [URL]) {
        for twin in files where twin.lastPathComponent.hasPrefix("._") {
            let name = String(twin.lastPathComponent.dropFirst(2)), owner = twin.deletingLastPathComponent().appendingPathComponent(name).path
            var info = stat()
            // Not for “..”, which would be the folder that it is in.
            guard name.contains(where: { $0 != "." }), lstat(owner, &info) == 0, (try? Data(contentsOf: twin, options: .mappedIfSafe))?.starts(with: [0, 5, 0x16, 7]) == true else { continue }
            copyfile(twin.path, owner, nil, copyfile_flags_t(COPYFILE_UNPACK | COPYFILE_NOFOLLOW))
            // Here as well, who may do what isn't for the archive to decide.
            if let nobody = acl_init(0) { acl_set_link_np(owner, ACL_TYPE_EXTENDED, nobody); acl_free(UnsafeMutableRawPointer(nobody)) }
            unlink(twin.path)
        }
    }

    private static func inflate(_ packed: Data, _ damaged: Damaged, _ write: (Data) throws -> Void) throws {
        if packed.isEmpty { return }
        var left = packed[...], failure: Error?
        do {
            let filter = try InputFilter(.decompress, using: .zlib) { (count: Int) -> Data? in
                let chunk = left.prefix(count)
                left = left.dropFirst(count)
                return chunk.isEmpty ? nil : Data(chunk)
            }
            while let chunk = try filter.readData(ofLength: 1 << 20), !chunk.isEmpty {
                do { try write(chunk) } catch { failure = error; throw error }
            }
        } catch { throw failure ?? damaged }
    }

    /// Archives can name files "../../something" to write outside the folder they were unpacked in.
    static func safePath(_ path: String, below folder: URL) -> URL {
        let parts = path.split(separator: "/").map(String.init).filter { $0 != "." && $0 != ".." }.map { part in
            // Inside a folder of its own, a file like ".gitignore" can keep its name.
            (part.hasPrefix(".") ? "." : "") + FileNaming.sanitize(part)
        }
        return parts.reduce(folder) { $0.appendingPathComponent($1) }
    }
}

/// The checksum that ZIP files carry for every file.
struct CRC32 {
    private var state: UInt32 = 0xFFFF_FFFF
    var value: UInt32 { ~state }

    private static let table: [UInt32] = (0..<256).map { n in (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 } }

    mutating func add(_ data: Data) {
        var c = state
        data.withUnsafeBytes { bytes in Self.table.withUnsafeBufferPointer { table in for b in bytes { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) } } }
        state = c
    }
}

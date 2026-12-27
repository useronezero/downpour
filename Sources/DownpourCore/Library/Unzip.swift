import Compression
import Foundation

/// Takes files out of a stretch of a ZIP archive.
enum Unzip {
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
            let damaged = DownloadError.unsupported("“\(e.name)” is damaged in this ZIP file.")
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
            if let date = e.modified { try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path) }
        }
        return result
    }

    private static func inflate(_ packed: Data, _ damaged: DownloadError, _ write: (Data) throws -> Void) throws {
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

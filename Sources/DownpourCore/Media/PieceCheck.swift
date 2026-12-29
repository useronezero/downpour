import Foundation

/// What a piece of a video tells about its way here. A file that is fetched in parts is checked where they meet, but a piece
/// comes all at once. And some networks send the beginning of an answer twice, while others cut off its end.
enum PieceCheck {
    /// Signs of damage. They are no proof, because some sites make all of their pieces like that. The last one says that a piece has
    /// been opened, and nobody can make anything of it. If that isn't damage, the key is wrong.
    enum Flaw { case repeated, uneven, unpadded, strange }

    /// Whether it is a page or a message. Some sites send one when they have had enough, and call it a success.
    static func isMessage(_ d: Data) -> Bool {
        let type = ContentFinder.contents(d)
        return type == "text/html" || type == "text/plain" && d.count < 1 << 20 && String(data: d, encoding: .utf8) != nil
    }

    /// Whether the answer begins once more in the middle of it, header included.
    static func isRepeated(_ d: Data) -> Bool { d.prefix(1 << 16).range(of: Data("HTTP/1.1 20".utf8)) != nil }

    /// Whether it ends in the middle of something. A transport stream has packets of 188 bytes, and MP4 has boxes that say how
    /// long they are.
    static func isUneven(_ d: Data) -> Bool {
        d.withUnsafeBytes { b in
            let n = b.count
            if n > 376, b[0] == 0x47, b[188] == 0x47, b[376] == 0x47 { return n % 188 != 0 || stride(from: 0, to: n, by: 188).contains { b[$0] != 0x47 } }
            guard n >= 8, ["ftyp", "styp", "moof", "sidx", "emsg", "prft"].contains(String(decoding: b[4..<8], as: UTF8.self)) else { return false }
            var at = 0
            while n - at >= 8 {
                var size = UInt64(b.loadUnaligned(fromByteOffset: at, as: UInt32.self).bigEndian)
                if size == 0 { return false } // up to the end
                if size == 1, n - at >= 16 { size = b.loadUnaligned(fromByteOffset: at + 8, as: UInt64.self).bigEndian }
                guard size >= 8, size <= UInt64(n - at) else { return true }
                at += Int(size)
            }
            return at != n
        }
    }
}

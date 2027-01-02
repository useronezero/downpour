import CryptoKit
import Foundation

/// Fingerprints that websites publish next to a download, to prove that it arrived unchanged.
public enum Checksum: String, CaseIterable, Sendable {
    case md5 = "MD5", sha1 = "SHA-1", sha256 = "SHA-256", sha512 = "SHA-512"

    var length: Int { switch self { case .md5: 32; case .sha1: 40; case .sha256: 64; case .sha512: 128 } }

    /// What a file should have, going by whatever the user pasted: a fingerprint, a line from a "SHA256SUMS" file, or all of that file.
    /// - Returns: several values if nothing says which of them is meant.
    public static func find(in text: String, for name: String) -> (kind: Checksum, values: Set<String>)? {
        // A part of an address or of a name is none, however long it is.
        func all(in text: Substring) -> [(kind: Checksum, value: String)] {
            text.lowercased().split { !$0.isASCII || !$0.isLetter && !$0.isNumber && !"-_/.%+~@".contains($0) }.compactMap { part in
                let word = part.hasSuffix(".") ? part.dropLast() : part
                return word.allSatisfy(\.isHexDigit) ? allCases.first { $0.length == word.count }.map { ($0, String(word)) } : nil
            }
        }
        // "./rain.iso" and "(rain.iso)", but neither "big-rain.iso" nor "rain.iso.zsync".
        let own = try? NSRegularExpression(pattern: #"(?<![\w.+~-])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![\w+~-]|\.\w)"#, options: .caseInsensitive)
        let lines = text.split(whereSeparator: \.isNewline).map { (found: all(in: $0), line: String($0)) }.filter { !$0.found.isEmpty }
        let about = lines.filter { own?.firstMatch(in: $0.line, range: NSRange($0.line.startIndex..., in: $0.line)) != nil }, found = (about.isEmpty ? lines : about).flatMap(\.found)
        // Of several kinds, the one that proves the most.
        guard let kind = allCases.last(where: { kind in found.contains { $0.kind == kind } }) else { return nil }
        return (kind, Set(found.filter { $0.kind == kind }.map(\.value)))
    }

    /// - Parameter progress: called now and then with the share that has been read.
    public func compute(_ file: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws -> String {
        let work = Task.detached(priority: .userInitiated) { [self] in
            switch self {
            case .md5: try Self.hash(file, Insecure.MD5(), progress)
            case .sha1: try Self.hash(file, Insecure.SHA1(), progress)
            case .sha256: try Self.hash(file, SHA256(), progress)
            case .sha512: try Self.hash(file, SHA512(), progress)
            }
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private static func hash<H: HashFunction>(_ file: URL, _ start: H, _ progress: (@Sendable (Double) -> Void)?) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let total = Double((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        var hash = start, done = 0.0
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 4 << 20) }), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
            done += Double(chunk.count)
            if total > 0 { progress?(done / total) }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

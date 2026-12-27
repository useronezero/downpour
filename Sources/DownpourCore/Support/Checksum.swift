import CryptoKit
import Foundation

/// Fingerprints that websites publish next to a download, to prove that it arrived unchanged.
public enum Checksum: String, CaseIterable, Sendable {
    case md5 = "MD5", sha1 = "SHA-1", sha256 = "SHA-256", sha512 = "SHA-512"

    var length: Int { switch self { case .md5: 32; case .sha1: 40; case .sha256: 64; case .sha512: 128 } }

    /// Finds a fingerprint in whatever the user pasted, such as a line from a "SHA256SUMS" file.
    public static func find(in text: String) -> (kind: Checksum, value: String)? {
        for word in text.lowercased().split(whereSeparator: { !$0.isHexDigit }) {
            if let kind = allCases.first(where: { $0.length == word.count }) { return (kind, String(word)) }
        }
        return nil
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

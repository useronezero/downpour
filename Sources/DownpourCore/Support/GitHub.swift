import Foundation

/// The newest release of a project on GitHub, and a safe way to fetch its files.
public struct GitHubRelease: Decodable, Sendable {
    public struct Asset: Decodable, Sendable {
        public var name: String
        public var size: Int64
        public var url: URL
        /// "sha256:…", as GitHub worked it out when the file was uploaded.
        public var digest: String?
        private enum CodingKeys: String, CodingKey { case name, size, digest, url = "browser_download_url" }
    }

    public var tag: String
    public var notes: String?
    public var page: URL
    public var assets: [Asset]
    private enum CodingKeys: String, CodingKey { case assets, tag = "tag_name", notes = "body", page = "html_url" }

    public var version: String { tag.hasPrefix("v") ? String(tag.dropFirst()) : tag }

    static var server: URL {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["DOWNPOUR_GITHUB"].flatMap(URL.init(string:)) { return test }
        #endif
        return URL(string: "https://api.github.com")!
    }

    /// - Parameter repository: "owner/name"
    public static func latest(_ repository: String) async throws -> GitHubRelease {
        var request = URLRequest(url: server.appendingPathComponent("repos/\(repository)/releases/latest"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Downpour", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw DownloadError.http(status) }
        return try JSONDecoder().decode(GitHubRelease.self, from: data)
    }

    public static func isNewer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }
}

extension GitHubRelease.Asset {
    /// Downloads it to `file`, and only leaves it there if it is exactly what GitHub says it should be.
    public func fetch(to file: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        guard let digest, digest.hasPrefix("sha256:") else { throw DownloadError.unsupported("GitHub gives no checksum for \(name), so it can’t be verified.") }
        let part = file.appendingPathExtension("part"), state = file.appendingPathExtension("state")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let job = SegmentedDownload(spec: RequestSpec(url: url), part: part, state: state)
        let ticker = Task { while !Task.isCancelled { progress(job.snapshot().received); try? await Task.sleep(for: .milliseconds(200)) } }
        defer { ticker.cancel() }
        let result: URL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                job.onEvent = { event in
                    switch event {
                    case .ready: break
                    case .finished(let url): c.resume(returning: url)
                    case .failed(let error): c.resume(throwing: error)
                    }
                }
                job.start()
            }
        } onCancel: { job.stop() }
        progress(size)
        guard try await Checksum.sha256.compute(result) == digest.dropFirst(7).lowercased() else {
            try? FileManager.default.removeItem(at: result)
            throw DownloadError.damaged
        }
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: result, to: file)
    }
}

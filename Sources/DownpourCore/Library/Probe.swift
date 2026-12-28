import Foundation

/// Asks a server about a file without downloading it.
enum Probe {
    /// Requests a single byte, since plenty of servers answer HEAD wrongly or not at all.
    static func look(_ spec: RequestSpec, proxy: ProxySettings? = nil, timeout: TimeInterval = 20) async throws -> ResourceInfo {
        let jar = URLSessionConfiguration.ephemeral.httpCookieStorage
        spec.fill(jar)
        let session = URLSession(configuration: .download(jar: jar, proxy: proxy, perHost: 1), delegate: SessionGuard(spec), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await look(spec.urlRequest(range: "bytes=0-0"), session, timeout)
    }

    static func look(_ request: URLRequest, _ session: URLSession, _ timeout: TimeInterval) async throws -> ResourceInfo {
        var request = request
        request.timeoutInterval = timeout
        let (body, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw DownloadError.network("Unexpected answer.") }
        return try await read(body, http)
    }

    /// What the answer to a request for the first byte says about the file.
    static func read(_ body: URLSession.AsyncBytes, _ http: HTTPURLResponse) async throws -> ResourceInfo {
        if http.statusCode == 206, http.value(forHTTPHeaderField: "Content-Length") == "1" {
            // Taking the byte leaves the connection free for the next question.
            for try await _ in body { break }
        } else { body.task.cancel() } // some servers send the whole file anyway
        var info = ResourceInfo(http)
        let range = ContentRange(http.value(forHTTPHeaderField: "Content-Range"))
        switch http.statusCode {
        case 206: info.total = range?.total
        case 416: info.total = range?.total // an empty file
        case 200..<300: info.total = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        case 401: throw DownloadError.authRequired(Site(http.url)?.text)
        default: throw DownloadError.http(http.statusCode)
        }
        return info
    }
}

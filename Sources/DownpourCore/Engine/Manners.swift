import Foundation

/// How many connections servers put up with. It is only known until the app quits, or the Mac goes to another network: it would say where
/// somebody has been, and what a server allows is for each address.
final class Manners: @unchecked Sendable {
    static let shared = Manners()
    private let lock = NSLock()
    private var servers: [Site: (most: Int, isLimit: Bool, at: Double)] = [:]
    /// A server that is only busy for a moment says the same as one that has a limit. So a refusal isn't held against it for long.
    static let longest = 24.0 * 3600, longestIfLimit = 600.0
    private static let room = 300

    init() {}

    /// - Returns: the most it has taken at once, whether it has turned away more than that, and when that was.
    func known(_ server: Site?, now: Double = monotonicNow()) -> (most: Int, isLimit: Bool, at: Double)? {
        guard let server, let s = lock.withLock({ servers[server] }), now - s.at < (s.isLimit ? Self.longestIfLimit : Self.longest) else { return nil }
        return s
    }

    /// That it takes no more than the limit is no news, so the limit gets no younger by it.
    func note(_ server: Site?, takes count: Int, now: Double = monotonicNow()) { note(server) { old in old.map { $0.isLimit && count <= $0.most && now - $0.at < Self.longestIfLimit ? $0 : (max($0.most, count), false, now) } ?? (count, false, now) } }
    func note(_ server: Site?, refusesMoreThan count: Int, now: Double = monotonicNow()) { note(server) { _ in (max(1, count), true, now) } }

    private func note(_ server: Site?, _ change: ((most: Int, isLimit: Bool, at: Double)?) -> (most: Int, isLimit: Bool, at: Double)) {
        guard let server else { return }
        lock.withLock {
            servers[server] = change(servers[server])
            if servers.count > Self.room, let oldest = servers.min(by: { $0.value.at < $1.value.at })?.key { servers[oldest] = nil }
        }
    }

    func forget(_ server: Site?) { if let server { lock.withLock { servers[server] = nil } } }
    func forgetAll() { lock.withLock { servers = [:] } }
}

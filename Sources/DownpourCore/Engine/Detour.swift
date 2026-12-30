import Foundation
import Network

/// Whether macOS takes requests that aren't encrypted on a detour, as iCloud Private Relay does. Sockets of our own would go straight to the
/// server, and show it who is asking. So somebody looks first, without saying a word to the server.
final class Detour: @unchecked Sendable {
    static let shared = Detour()
    private let look: (Plug.Server, @escaping (Bool) -> Void) -> Void
    private let lock = NSLock()
    private var known: [Plug.Server: (isStraight: Bool, until: Double)] = [:]
    private var looking: Set<Plug.Server> = []
    private var round = 0

    init(look: @escaping (Plug.Server, @escaping (Bool) -> Void) -> Void = Detour.dial) { self.look = look }

    /// Encrypted requests of an app always go straight there, and in the user's own network there is nobody to hide from.
    /// - Returns: nil if nobody knows yet. It will be known in a moment.
    func isStraight(_ server: Plug.Server) -> Bool? {
        if server.isSecure || ContentFinder.isLocal(server.name) { return true }
        let (answer, turn): (Bool?, Int?) = lock.withLock {
            if let k = known[server], k.until > monotonicNow() { return (k.isStraight, nil) }
            return (nil, looking.insert(server).inserted ? round : nil)
        }
        if let turn {
            look(server) { [weak self] isStraight in
                guard let self else { return }
                lock.withLock {
                    // What was true for the last network says nothing about this one.
                    guard turn == self.round else { return }
                    self.looking.remove(server)
                    if self.known.count > 300 { self.known = [:] }
                    self.known[server] = (isStraight, monotonicNow() + (isStraight ? 600 : 60))
                }
            }
        }
        return answer
    }

    func forgetAll() { lock.withLock { known = [:]; looking = []; round += 1 } }

    /// Network.framework goes the way that macOS wants, and says afterwards which one it was.
    private static func dial(_ server: Plug.Server, _ then: @escaping (Bool) -> Void) {
        guard let port = NWEndpoint.Port(rawValue: server.port) else { return then(false) }
        let queue = DispatchQueue(label: "downpour.detour"), c = NWConnection(host: .init(server.name), port: port, using: .tcp)
        nonisolated(unsafe) var isDone = false
        func done(_ isStraight: Bool) {
            if isDone { return }
            isDone = true
            c.stateUpdateHandler = nil
            c.cancel()
            then(isStraight)
        }
        c.stateUpdateHandler = { state in
            switch state {
            case .ready: c.requestEstablishmentReport(queue: queue) { done($0?.usedProxy == false) }
            case .waiting, .failed, .cancelled: done(false)
            default: break
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { done(false) }
    }
}

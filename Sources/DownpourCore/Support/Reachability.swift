import Foundation
import Network

/// Tells downloads when the Mac goes offline and comes back.
public final class Reachability: @unchecked Sendable {
    public static let shared = Reachability()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var online = true
    private var observers: [UUID: (Bool) -> Void] = [:]

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // "requiresConnection" covers on-demand VPNs: worth trying.
            let now = path.status != .unsatisfied
            let (changed, listeners): (Bool, [(Bool) -> Void]) = self.lock.withLock {
                let changed = self.online != now
                self.online = now
                return (changed, Array(self.observers.values))
            }
            if changed { listeners.forEach { $0(now) } }
        }
        monitor.start(queue: DispatchQueue(label: "downpour.reachability"))
    }

    public var isOnline: Bool { lock.withLock { online } }

    func observe(_ body: @escaping (Bool) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = body }
        return id
    }

    func remove(_ id: UUID) { lock.withLock { observers[id] = nil } }
}

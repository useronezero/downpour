import Foundation
import Network

/// Tells downloads when the Mac goes offline and comes back.
public final class Reachability: @unchecked Sendable {
    public static let shared = Reachability()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var online = true
    private var observers: [UUID: (Bool) -> Void] = [:]
    private var scouts: [UUID: ([String]) -> Void] = [:]
    private var ways: [String]?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // "requiresConnection" covers on-demand VPNs: worth trying.
            self.become(path.status != .unsatisfied)
            let ways = path.availableInterfaces.map(\.name)
            if self.lock.withLock({ defer { self.ways = ways }; return self.ways != nil && self.ways != ways }) { Manners.shared.forgetAll(); Detour.shared.forgetAll() }
            self.lock.withLock { Array(self.scouts.values) }.forEach { $0(ways) }
        }
        monitor.start(queue: DispatchQueue(label: "downpour.reachability"))
    }

    /// The tests call this as well, because they can't unplug anything.
    func become(_ now: Bool) {
        let (changed, listeners): (Bool, [(Bool) -> Void]) = lock.withLock {
            let changed = online != now
            online = now
            return (changed, Array(observers.values))
        }
        if changed { listeners.forEach { $0(now) } }
    }

    public var isOnline: Bool { lock.withLock { online } }

    func observe(_ body: @escaping (Bool) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = body }
        return id
    }

    /// Hears of every change: the networks that there are now, the one that macOS prefers first.
    func observeWays(_ body: @escaping ([String]) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { scouts[id] = body }
        return id
    }

    func remove(_ id: UUID) { lock.withLock { observers[id] = nil; scouts[id] = nil } }
}

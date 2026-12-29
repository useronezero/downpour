import Foundation
import IOKit.ps

/// How far the Mac is being kept from falling asleep.
public enum Wakefulness: Sendable {
    /// It goes to sleep whenever it likes.
    case asUsual
    /// It doesn't fall asleep by itself. Closing the lid still puts it to sleep.
    case untilDone
    /// Not even a closed lid does.
    case evenClosed
}

extension Settings {
    /// While there is something left to download.
    func wakefulness(on power: PowerSource) -> Wakefulness {
        // An empty battery would end the download as well, and leave its owner with a Mac that doesn't start.
        guard staysAwake, power.isPluggedIn || power.charge ?? 100 > PowerSource.reserve else { return .asUsual }
        // A Mac that has been unplugged with its lid closed is probably in a bag, where it would get hot.
        return staysAwakeClosed && power.isPluggedIn && !power.isHot ? .evenClosed : .untilDone
    }
}

/// Where the Mac gets its power from.
public struct PowerSource: Equatable, Sendable {
    /// How much of the battery is left for the user, in percent.
    static let reserve = 10
    public var isPluggedIn: Bool
    /// In percent. Nil without a battery.
    public var charge: Int?
    /// So much that macOS slows everything down to cool it.
    public var isHot: Bool
    public init(isPluggedIn: Bool, charge: Int? = nil, isHot: Bool = false) { self.isPluggedIn = isPluggedIn; self.charge = charge; self.isHot = isHot }

    public static var current: PowerSource {
        #if DEBUG
        if let answer = ProcessInfo.processInfo.environment["DOWNPOUR_PLUGGED_IN"] { return PowerSource(isPluggedIn: answer == "yes", charge: 80) }
        #endif
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return PowerSource(isPluggedIn: true) }
        let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as [CFTypeRef]? ?? []
        // Its own battery, or the one of a UPS.
        let charge = sources.lazy.compactMap { source -> Int? in
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any], let now = d[kIOPSCurrentCapacityKey] as? Int, let full = d[kIOPSMaxCapacityKey] as? Int, full > 0 else { return nil }
            return now * 100 / full
        }.first
        return PowerSource(isPluggedIn: charge == nil || IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPSACPowerValue, charge: charge, isHot: ProcessInfo.processInfo.thermalState == .critical)
    }
}

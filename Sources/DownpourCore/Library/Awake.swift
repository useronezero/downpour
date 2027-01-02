import Foundation
import IOKit.ps
import IOKit.pwr_mgt

/// How far the Mac is being kept from falling asleep.
public enum Wakefulness: Sendable {
    /// It goes to sleep whenever it likes.
    case asUsual
    /// It doesn't fall asleep by itself. Closing the lid still puts it to sleep.
    case untilDone
    /// Not even a closed lid does.
    case evenClosed

    /// Whether anybody wants the Mac to stay awake.
    /// - Parameters:
    ///   - apps: what each process has told macOS about that.
    ///   - me: the one that doesn't count.
    public static func isWanted(by apps: [Int: [[String: Any]]], but me: Int) -> Bool {
        let kinds: Set = [kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertNetworkClientActive, kIOPMAssertionTypePreventSystemSleep, kIOPMAssertionTypeNoIdleSleep, kIOPMAssertionTypeNoDisplaySleep]
        return apps.contains { pid, wishes in
            pid != me && wishes.contains { wish in
                // bluetoothd is a part of macOS, and wants it for as long as a mouse is connected. Whoever listens to something has coreaudiod on their side.
                wish["Process Name"] as? String != "bluetoothd" &&
                // One is always there while the screen is on, and says nothing about anybody using it.
                kinds.contains(wish[kIOPMAssertionTypeKey] as? String ?? "") && wish[kIOPMAssertionLevelKey] as? Int != kIOPMAssertionLevelOff && (wish[kIOPMAssertionNameKey] as? String)?.contains("while display is on") != true
            }
        }
    }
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

import CoreGraphics
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import os

/// Keeps a MacBook awake although its lid is closed, until standard input ends or the power cable is pulled out.
///
/// macOS has a switch for that, but doesn't notice when the app that has turned it on is gone. The Mac would then never go
/// to sleep again, and get hot in a bag. So this is left to a process that does nothing else, and that outlives the app
/// just long enough to turn it off.
enum Lid {
    /// What the helper is started with, to do one of these two things.
    static let ignore = "--ignore-lid", countScreens = "--count-other-screens"

    private static let system = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    /// For the tests: notes what would have happened, so that nobody's Mac is kept awake for them.
    private static let trace = ProcessInfo.processInfo.environment["DOWNPOUR_TRACE"]
    /// They also run on Macs with another screen. This is how many of those there are for them.
    private static let madeUp = trace == nil ? nil : ProcessInfo.processInfo.environment["DOWNPOUR_OTHER_SCREENS"].flatMap(Int32.init)
    nonisolated(unsafe) private static var isOver: sig_atomic_t = 0
    nonisolated(unsafe) private static var isIgnored: Bool?
    /// For finding out afterwards why a Mac has gone to sleep, or hasn't: log show --predicate 'process == "downpour-host"'
    private static let log = Logger(subsystem: "io.github.useronezero.downpour", category: "lid")

    /// Looked up at the start: after an update of the app, macOS can't tell any more. The new version is in the same place.
    private static let me: URL? = {
        var path = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(getpid(), &path, UInt32(path.count)) > 0 ? URL(fileURLWithPath: String(cString: path)) : nil
    }()

    static func hold() -> Never {
        // When an app ends, macOS also ends the processes in its group.
        setsid()
        for s in [SIGTERM, SIGINT, SIGHUP] { signal(s) { _ in Lid.isOver = 1 } }
        _ = me
        _ = fcntl(0, F_SETFL, O_NONBLOCK)
        // Everyone who is at this holds on to the file. Only the last one may turn the switch off.
        let company = open(home + "/lid.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        flock(company, LOCK_SH)
        var wasClosed = isClosed, failed = false, isShuttingDown = false
        /// For how many seconds more, once the app is gone.
        var left: Int?
        while isOver == 0, isPluggedIn, left ?? 1 > 0 {
            switch news {
            case .none: break
            case .shutdown: isShuttingDown = true
            // On the way to shutting down, other apps may need a while to save their things.
            case .end: if left == nil { left = isShuttingDown ? 120 : 0; continue }
            }
            // Now and then macOS turns it off, such as a few seconds after the lid has been opened.
            guard keepAwake(true) else { failed = true; break }
            let isClosed = isClosed
            if isClosed != wasClosed { log.notice("The lid is \(isClosed ? "closed" : "open", privacy: .public)") }
            // Then the Mac is locked as well, as it would be if it went to sleep.
            if isClosed, !wasClosed { turnScreenOff() }
            wasClosed = isClosed
            left = left.map { $0 - 1 }
            sleep(1)
        }
        // The Mac is off in a moment. Going to sleep now would only delay that until somebody opens the lid.
        if isOver != 0, isShuttingDown, isClosed { exit(0) }
        // On a Mac with another screen, macOS itself uses the switch, so that people can work on that one with the lid closed. It
        // turns it off when the screen or the cable is gone, and would not notice that it is off already. A screen that is
        // just waking up may be missing for a moment, so one look isn't enough.
        var looks = 0
        while trace == nil || madeUp != nil, isPluggedIn, looks < 3 {
            if otherScreens == 0 { looks += 1 } else { looks = 0 }
            if looks == 0, isOver != 0 { exit(0) }
            sleep(looks == 0 ? 5 : 1)
        }
        if company >= 0, flock(company, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK { exit(0) }
        // If the lid is still closed, the Mac goes to sleep right away.
        _ = keepAwake(false)
        log.notice("Over. Asked to end: \(isOver != 0), shutting down: \(isShuttingDown), power: \(isPluggedIn), lid closed: \(isClosed)")
        exit(failed ? 1 : 0)
    }

    private enum News { case none, shutdown, end }
    /// Whatever the app says means that the Mac is about to shut down.
    private static var news: News {
        // Not with poll, which doesn't notice the end of every kind of pipe.
        var byte: UInt8 = 0
        switch read(0, &byte, 1) {
        case 1: return .shutdown
        case -1 where errno == EAGAIN || errno == EINTR: return .none
        default: return .end
        }
    }

    private static var isClosed: Bool {
        if trace != nil { return ProcessInfo.processInfo.environment["DOWNPOUR_LID"] == "closed" }
        return IORegistryEntryCreateCFProperty(system, kAppleClamshellStateKey as CFString, nil, 0)?.takeRetainedValue() as? Bool ?? false
    }

    /// Unplugged with its lid closed, a Mac is probably in a bag. The app sees to that as well, unless it hangs.
    private static var isPluggedIn: Bool {
        if trace != nil { return true }
        guard let power = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return true }
        return IOPSGetProvidingPowerSourceType(power)?.takeUnretainedValue() as String? != kIOPSBatteryPowerValue
    }

    private static func keepAwake(_ on: Bool) -> Bool {
        defer { isIgnored = on }
        if on != isIgnored { log.notice("The lid \(on ? "is ignored" : "works as usual", privacy: .public)") }
        if let trace {
            guard on != isIgnored else { return true }
            guard let file = fopen(trace, "a") else { return false }
            fputs(on ? "lid ignored\n" : "lid as usual\n", file)
            return fclose(file) == 0
        }
        var connection = io_connect_t(MACH_PORT_NULL), value: UInt64 = on ? 1 : 0
        guard IOServiceOpen(system, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return false }
        defer { IOServiceClose(connection) }
        return IOConnectCallScalarMethod(connection, UInt32(kPMSetClamshellSleepState), &value, 1, nil, nil) == KERN_SUCCESS
    }

    private static func turnScreenOff() {
        // With another screen, the lid is closed to work on that one.
        if trace == nil, otherScreens == 0 { _ = run(URL(fileURLWithPath: "/usr/bin/pmset"), "displaysleepnow") }
    }

    /// Asks a new process every time. One without windows only knows the screens that there were when it first looked. If the app is
    /// somewhere else by now, there is nothing to start, and this one takes its first look.
    private static var otherScreens: Int32 { me.flatMap { run($0, countScreens) } ?? countedScreens }

    static func answerWithScreens() -> Never { exit(countedScreens) }

    private static var countedScreens: Int32 {
        if let madeUp { return madeUp }
        var screens = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetOnlineDisplayList(16, &screens, &count)
        // Without any screen, macOS makes one up, by an unknown maker.
        let others = screens.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 && CGDisplayVendorNumber($0) != kDisplayVendorIDUnknown }
        log.notice("Screens: \(screens.prefix(Int(count)).map { "\($0) by \(CGDisplayVendorNumber($0))\(CGDisplayIsBuiltin($0) != 0 ? ", built in" : "")" }.formatted(), privacy: .public)")
        return Int32(others.count)
    }

    private static func run(_ program: URL, _ argument: String) -> Int32? {
        let process = Process()
        process.executableURL = program
        process.arguments = [argument]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        return process.terminationReason == .exit ? process.terminationStatus : nil
    }
}

import AppKit
import IOKit.pwr_mgt

enum Power {
    /// Quitting waits for downloads to be put away, which can't happen while a task on the main queue is what
    /// asked for it. Going through the run loop gets out of the way first.
    @MainActor static func quit() { NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0) }

    static func sleep() {
        if Trace.isOn { return Trace.note("sleep") }
        let port = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
        IOPMSleepSystem(port)
        IOServiceClose(port)
    }

    /// Goes through the login window, as the Apple menu does, so other apps can save their work or object.
    static func shutDown() {
        if Trace.isOn { return Trace.note("shut down") }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEShutDown), targetDescriptor: loginWindow,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        _ = try? event.sendEvent(options: [.noReply, .canInteract], timeout: 30)
    }

    /// macOS asks once whether an app may do this, and once more after each update, because each version is another app to it. Better to have that question
    /// now than in the middle of the night, when nobody is there to answer it.
    static func askToShutDown(_ answer: @escaping @MainActor (Bool) -> Void = { _ in }) {
        Trace.note("ask whether the Mac may be shut down")
        DispatchQueue.global().async {
            let isAllowed = mayShutDown(asking: true)
            DispatchQueue.main.async { MainActor.assumeIsolated { answer(isAllowed) } }
        }
    }

    // MARK: Is anybody there?
    /// - Parameter asking: whether macOS may ask somebody if it doesn't know. That can take as long as they like.
    static func mayShutDown(asking: Bool = false) -> Bool {
        if UserDefaults.isTest { return ProcessInfo.processInfo.environment["DOWNPOUR_MAY_SHUT_DOWN"] != "no" }
        return AEDeterminePermissionToAutomateTarget(loginWindow.aeDesc, AEEventClass(kCoreEventClass), AEEventID(kAEShutDown), asking) == noErr
    }


    /// Whether nobody has touched this Mac for five minutes, and no other app wants it to stay awake.
    static var isUnused: Bool {
        #if DEBUG
        if let answer = ProcessInfo.processInfo.environment["DOWNPOUR_UNUSED"] { return answer == "yes" }
        #endif
        // If somebody else is logged in and in front of the screen, this says nothing about them.
        guard (CGSessionCopyCurrentDictionary() as? [String: Any])?[kCGSessionOnConsoleKey as String] as? Bool == true else { return false }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) >= 5 * 60 && !isNeeded
    }

    /// Whether another app wants this Mac to stay awake: for a film, a call, a long calculation, or somebody who uses it from afar.
    private static var isNeeded: Bool {
        var list: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&list) == kIOReturnSuccess, let apps = list?.takeRetainedValue() as? [Int: [[String: Any]]] else { return false }
        let kinds: Set = [kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertNetworkClientActive, kIOPMAssertionTypePreventSystemSleep, kIOPMAssertionTypeNoIdleSleep, kIOPMAssertionTypeNoDisplaySleep]
        return apps.contains { pid, wishes in
            pid != ProcessInfo.processInfo.processIdentifier && wishes.contains { wish in
                // One is always there while the screen is on, and says nothing about anybody using it.
                kinds.contains(wish[kIOPMAssertionTypeKey] as? String ?? "") && wish[kIOPMAssertionLevelKey] as? Int != kIOPMAssertionLevelOff && (wish[kIOPMAssertionNameKey] as? String)?.contains("while display is on") != true
            }
        }
    }

    private static var loginWindow: NSAppleEventDescriptor { NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow") }
}

/// Keeps a MacBook awake with its lid closed. That takes a process of its own, which goes back to normal should the app crash.
@MainActor @Observable
final class LidHelper {
    /// Other Macs have no use for this.
    static let hasLid = IORegistryEntryCreateCFProperty(IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain")), kAppleClamshellStateKey as CFString, nil, 0) != nil
    /// This version of macOS doesn't let us.
    private(set) var isRefused = false
    /// The helper goes on for as long as this is open.
    @ObservationIgnored private var line: Pipe?

    /// To be called regularly: a helper that is gone for whatever reason is replaced.
    func ignoreLid(_ on: Bool) {
        guard on, !isRefused else {
            try? line?.fileHandleForWriting.close()
            line = nil
            return
        }
        // With another screen, macOS leaves the Mac on by itself, and must not be disturbed in that. The tests also run on Macs that have only such a one.
        if line == nil, Trace.isOn || !NSScreen.screens.contains(where: \.isExternal) { line = start() }
    }

    /// That quits the app, but the lid must not put the Mac to sleep in the middle of it.
    func prepareToShutDown() { try? line?.fileHandleForWriting.write(contentsOf: Data([1])) }

    private func start() -> Pipe? {
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: "downpour-host") else { return nil }
        let process = Process(), line = Pipe()
        process.executableURL = helper
        process.arguments = ["--ignore-lid"]
        process.standardInput = line
        process.terminationHandler = { [weak self] p in
            let wasKilled = p.terminationReason == .uncaughtSignal, isRefused = !wasKilled && p.terminationStatus != 0
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(line, wasKilled: wasKilled, isRefused: isRefused) } }
        }
        // No other process that the app starts may hold on to it. And if the helper is gone, that must not end the app.
        _ = fcntl(line.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(line.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        return (try? process.run()) == nil ? nil : line
    }

    private func ended(_ old: Pipe, wasKilled: Bool, isRefused: Bool) {
        if isRefused { self.isRefused = true }
        // If it is still wanted, another one is started within a second.
        if line === old { line = nil }
        // Otherwise, somebody has to put things back in order. One that has nothing to wait for does just that.
        else if wasKilled { try? start()?.fileHandleForWriting.close() }
    }
}

private extension NSScreen {
    var isExternal: Bool {
        guard let id = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
        // Without any screen, macOS makes one up, by an unknown maker.
        return CGDisplayIsBuiltin(id) == 0 && CGDisplayVendorNumber(id) != kDisplayVendorIDUnknown
    }
}

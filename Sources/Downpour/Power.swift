import AppKit
import IOKit.pwr_mgt

enum Power {
    /// Quitting waits for downloads to be put away, which can't happen while a task on the main queue is what
    /// asked for it. Going through the run loop gets out of the way first.
    @MainActor static func quit() { NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0) }

    static func sleep() {
        let port = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
        IOPMSleepSystem(port)
        IOServiceClose(port)
    }

    /// Goes through the login window, as the Apple menu does, so other apps can save their work or object.
    static func shutDown() {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEShutDown), targetDescriptor: loginWindow,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        _ = try? event.sendEvent(options: [.noReply, .canInteract], timeout: 30)
    }

    /// macOS asks once whether an app may do this. Better to have that question now than in the middle of
    /// the night, when nobody is there to answer it.
    static func askToShutDown(_ answer: @escaping @MainActor (Bool) -> Void) {
        DispatchQueue.global().async {
            let status = AEDeterminePermissionToAutomateTarget(loginWindow.aeDesc, AEEventClass(kCoreEventClass), AEEventID(kAEShutDown), true)
            DispatchQueue.main.async { MainActor.assumeIsolated { answer(status == noErr) } }
        }
    }

    private static var loginWindow: NSAppleEventDescriptor { NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow") }
}

import AppKit

@main
struct Main {
    /// Asks a new version whether it can run on this Mac at all, before it takes the place of the old one.
    static let trial = "--can-you-run-here"
    @MainActor static let delegate = AppDelegate()

    @MainActor static func main() {
        if CommandLine.arguments.contains(trial) { exit(0) }
        // Downpour opens its windows itself. After a crash, macOS would first ask whether to open them again, and until somebody
        // answers, nothing would be downloaded.
        // It would also let Downpour nap as soon as no window is open. On a busy Mac, a click in the browser then got its answer only after the browser had given
        // up. This doesn't keep the Mac awake.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true, "NSAppSleepDisabled": true])
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(Snapshots.isRunning ? .accessory : .regular)
        app.run()
    }
}

extension UserDefaults {
    /// Where Downpour keeps small things, such as the order of the list. A test has a home of its own, and leaves those of the user alone.
    static let own = isTest ? UserDefaults(suiteName: ProcessInfo.processInfo.environment["DOWNPOUR_HOME"]! + "/preferences") ?? .standard : .standard
    static let isTest = ProcessInfo.processInfo.environment["DOWNPOUR_HOME"]?.hasPrefix("/") == true
}

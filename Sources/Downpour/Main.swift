import AppKit

@main
struct Main {
    /// Asks a new version whether it can run on this Mac at all, before it takes the place of the old one.
    static let trial = "--can-you-run-here"
    @MainActor static let delegate = AppDelegate()

    @MainActor static func main() {
        if CommandLine.arguments.contains(trial) { exit(0) }
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(Snapshots.isRunning ? .accessory : .regular)
        app.run()
    }
}

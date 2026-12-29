import AppKit
import DownpourCore
import SwiftUI
@preconcurrency import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let center = DownloadCenter(startsWorking: false, desk: ServiceDesk(home: DownloadCenter.defaultHome, base: AppDelegate.services))
    /// The tests have a server that plays all link services.
    private static func services(_ id: ServiceID) -> URL? {
        #if DEBUG
        ProcessInfo.processInfo.environment["DOWNPOUR_SERVICES"].flatMap { URL(string: "\($0)/\(id.rawValue)") }
        #else
        nil
        #endif
    }
    let engine = VideoEngine()
    let updater = Updater()
    lazy var windows = WindowManager(center: center, engine: engine, updater: updater)
    lazy var browser = BrowserLink(center: center, windows: windows)
    private var statusItem: StatusItem?
    private var clipboard: Clipboard?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Installer.offerToMove() { return }
        guard browser.start() else {
            // Already running somewhere: bring that one forward instead.
            if let fd = SocketServer.connect(to: SocketServer.defaultPath) { _ = "{\"type\":\"show\"}\n".withCString { write(fd, $0, strlen($0)) }; close(fd) }
            exit(0)
        }
        windows.browser = browser
        NSApp.mainMenu = MainMenu.make(target: self)
        NSApp.servicesProvider = self
        center.credentials = Logins.find
        center.serviceKey = { ServiceKeys.find($0) }
        center.desk.onChange = { [weak browser] in DispatchQueue.main.async { MainActor.assumeIsolated { browser?.sendSettings() } } }
        center.onReady = { [unowned self] d, info in browser.ready(d, info) }
        center.onFailed = { [unowned self] d, _ in if !browser.failed(d) { windows.failed(d) } }
        center.onFinished = { [unowned self] d in celebrate(d) }
        let goodbye = Goodbye(center: center, windows: windows)
        center.onOpen = { NSWorkspace.shared.open($0) }
        center.onSettings = { [unowned self] _ in applySettings() }
        applySettings()
        engine.mayUpdate = { [unowned self] in center.settings.updatesEngine }
        engine.prepare()
        // Only now: what was under way when the app was closed needs the saved logins, and an engine that has been cleared up.
        center.startWorking()

        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            // Give the network a moment to come back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { self?.center.reconnectAll() } }
        }
        // Also while a menu or a dialog is open.
        RunLoop.main.add(Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateDock(); goodbye.look() } }, forMode: .common)

        updater.start(center)
        browser.problems = Browsers.register()
        let quiet = CommandLine.arguments.contains("--background") || launchedAtLogin
        if !quiet {
            windows.showMain()
            if !browser.everConnected { windows.showBrowserSetup() }
        }
        if let folder = ProcessInfo.processInfo.environment["DOWNPOUR_SNAPSHOTS"] { Snapshots.start(self, folder: URL(fileURLWithPath: folder)) }
    }

    private var launchedAtLogin: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == kAEOpenApplication && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    private func applySettings() {
        let s = center.settings
        if s.showMenuBarIcon, statusItem == nil { statusItem = StatusItem(center: center, windows: windows) }
        if !s.showMenuBarIcon { statusItem?.remove(); statusItem = nil }
        if s.watchClipboard, clipboard == nil { clipboard = Clipboard(center) { [unowned self] links in windows.showCopied(links) } }
        if !s.watchClipboard { clipboard = nil }
        windows.setDropTarget(s.showDropTarget)
        browser.sendSettings()
    }

    private func updateDock() {
        let known = center.active.compactMap { d in d.total.map { (Double(d.received), Double($0)) } }
        let total = known.reduce(0) { $0 + $1.1 }
        DockProgress.update(center.active.isEmpty || total == 0 ? nil : known.reduce(0) { $0 + $1.0 } / total)
    }

    private func celebrate(_ d: Download) {
        // The sound of a batch finishing should be one sound, not fifty.
        if center.settings.playSound, !d.record.inQueue { NSSound(named: "Glass")?.play() }
        // Nobody is there to see it if the Mac is about to go to sleep.
        if center.settings.showCompleteWindow, !d.record.inQueue, d.record.after == .nothing, !windows.isInFinder(d) { return windows.showComplete(d) }
        windows.closeCard(d)
        guard !NSApp.isActive, Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = d.record.name
        content.body = "Finished downloading"
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { ok, _ in
            if ok { UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: d.id.uuidString, content: content, trigger: nil)) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { windows.showMain(); return false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        browser.stop()
        center.shutDown { VideoEngine.stop(); NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    /// "downpour://add?url=…" links, web links dropped on the Dock icon, and partial files.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.isFileURL { windows.showMain(); continue }
            var target = url
            if url.scheme == "downpour" {
                guard let inner = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value.flatMap(URL.init(string:)) else { continue }
                target = inner
            }
            guard Links.schemes.contains(target.scheme?.lowercased() ?? "") else { continue }
            // Any web page can open such a link. So always ask, whatever the settings say, and do nothing before
            // there is an answer.
            windows.showNew(for: .init(request: RequestSpec(url: target)), startNow: false)
        }
    }

    /// The "Download with Downpour" service, for links selected in any app.
    @objc func downloadSelection(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let text = [pasteboard.string(forType: .URL), pasteboard.string(forType: .string)].compactMap { $0 }.joined(separator: "\n")
        windows.add(Links.find(in: text))
    }

    // MARK: Menu actions

    @objc func showMainWindow() { windows.showMain() }
    @objc func addLink() { windows.showAdd() }
    @objc func showSettings() { windows.showSettings() }
    @objc func connectBrowser() { windows.showBrowserSetup() }
    @objc func checkForUpdates() { windows.showUpdate(); updater.check() }
    @objc func findContent() { windows.showFinder() }
    @objc func grabSite() { windows.showGrab() }
    @objc func importList() { windows.importList() }
    @objc func exportList() { windows.export(center.visible.map(\.record)) }
    @objc func toggleDropTarget() { center.settings.showDropTarget.toggle() }
    @objc func pauseAll() { center.pauseAll() }
    @objc func resumeAll() { center.resumeAll() }
    @objc func toggleQueue() {
        if center.runningQueues.isEmpty { center.settings.queues.map(\.id).filter { !center.waiting(in: $0).isEmpty }.forEach { center.startQueue($0) } }
        else { center.runningQueues.forEach { center.stopQueue($0) } }
    }
    @objc func toggleLimit() { center.settings.limitOn.toggle() }
    @objc func toggleAwake() { center.settings.staysAwake.toggle() }
    @objc func toggleSleep() { center.settings.sleepsWhenDone.toggle() }
    @objc func showAcknowledgements() { if let file = Bundle.main.url(forResource: "Acknowledgements", withExtension: "txt") { NSWorkspace.shared.open(file) } }
    @objc func showAbout() {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: NSAttributedString(string: "Downloads files over many connections at once.", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])])
    }
}

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleQueue):
            item.title = center.runningQueues.isEmpty ? "Start queue" : "Stop queue"
            return !center.runningQueues.isEmpty || center.downloads.contains { $0.status == .queued }
        case #selector(toggleLimit):
            item.title = "Limit speed to \(Words.speed(Double(center.settings.limit)))"
            item.state = center.settings.limitOn ? .on : .off
            return true
        case #selector(toggleAwake):
            item.state = center.settings.staysAwake ? .on : .off
            return true
        case #selector(toggleSleep):
            item.state = center.settings.sleepsWhenDone ? .on : .off
            return true
        case #selector(toggleDropTarget):
            item.state = center.settings.showDropTarget ? .on : .off
            return true
        case #selector(pauseAll): return !center.active.isEmpty
        case #selector(resumeAll): return center.visible.contains { $0.status == .paused || $0.status == .failed }
        case #selector(exportList): return !center.visible.isEmpty
        default: return true
        }
    }
}

@MainActor
enum MainMenu {
    static func make(target: AppDelegate) -> NSMenu {
        let bar = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let top = NSMenuItem(), m = NSMenu(title: title)
            items.forEach(m.addItem)
            top.submenu = m
            bar.addItem(top)
            return m
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ flags: NSEvent.ModifierFlags = .command, mine: Bool = true) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = flags
            if mine { i.target = target }
            return i
        }
        let services = item("Services", nil)
        services.submenu = NSMenu()
        NSApp.servicesMenu = services.submenu
        _ = menu("Downpour", [
            item("About Downpour", #selector(AppDelegate.showAbout)), item("Acknowledgements", #selector(AppDelegate.showAcknowledgements)), item("Check for updates…", #selector(AppDelegate.checkForUpdates)), .separator(),
            item("Settings…", #selector(AppDelegate.showSettings), ","), item("Connect a browser…", #selector(AppDelegate.connectBrowser)), .separator(),
            services, .separator(),
            item("Hide Downpour", #selector(NSApplication.hide(_:)), "h", mine: false),
            item("Hide others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], mine: false),
            item("Show all", #selector(NSApplication.unhideAllApplications(_:)), mine: false), .separator(),
            item("Quit Downpour", #selector(NSApplication.terminate(_:)), "q", mine: false),
        ])
        _ = menu("File", [
            item("Add links…", #selector(AppDelegate.addLink), "n"), item("Find downloadable content…", #selector(AppDelegate.findContent), "f", [.command, .shift]), item("Grab a website…", #selector(AppDelegate.grabSite), "n", [.command, .shift]), .separator(),
            item("Import a list…", #selector(AppDelegate.importList), "o"), item("Export links…", #selector(AppDelegate.exportList), "e", [.command, .shift]), .separator(),
            item("Close window", #selector(NSWindow.performClose(_:)), "w", mine: false),
        ])
        _ = menu("Edit", [
            item("Undo", Selector(("undo:")), "z", mine: false), item("Redo", Selector(("redo:")), "z", [.command, .shift], mine: false), .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x", mine: false), item("Copy", #selector(NSText.copy(_:)), "c", mine: false),
            item("Paste", #selector(NSText.paste(_:)), "v", mine: false), item("Select all", #selector(NSText.selectAll(_:)), "a", mine: false),
        ])
        _ = menu("Downloads", [
            item("Pause all", #selector(AppDelegate.pauseAll), ".", [.command, .shift]), item("Resume all", #selector(AppDelegate.resumeAll), "r", [.command, .shift]), .separator(),
            item("Start queue", #selector(AppDelegate.toggleQueue), "k"), item("Limit speed", #selector(AppDelegate.toggleLimit), "l"), .separator(),
            item("Keep this Mac awake until everything is done", #selector(AppDelegate.toggleAwake)), item("Then put it to sleep", #selector(AppDelegate.toggleSleep)),
        ])
        let window = menu("Window", [
            item("Downloads", #selector(AppDelegate.showMainWindow), "0"), item("Drop target", #selector(AppDelegate.toggleDropTarget), "d", [.command, .shift]), .separator(),
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", mine: false), item("Zoom", #selector(NSWindow.performZoom(_:)), mine: false),
        ])
        NSApp.windowsMenu = window
        return bar
    }
}

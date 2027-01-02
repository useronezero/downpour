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
    private var goodbye: Goodbye?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Installer.offerToMove() { return }
        guard browser.start() else {
            // Already running somewhere: bring that one forward instead.
            if let fd = SocketServer.connect() { _ = "{\"type\":\"show\"}\n".withCString { write(fd, $0, strlen($0)) }; close(fd) }
            exit(0)
        }
        windows.browser = browser
        NSApp.mainMenu = MainMenu.make(target: self)
        NSApp.servicesProvider = self
        center.credentials = Logins.find
        Logins.learn()
        center.serviceKey = { try ServiceKeys.find($0) }
        center.desk.onChange = { [weak browser] in DispatchQueue.main.async { MainActor.assumeIsolated { browser?.sendSettings() } } }
        center.onReady = { [unowned self] d, info in browser.ready(d, info) }
        center.onAdded = { Clipboard.took($0) }
        center.onFailed = { [unowned self] d, _ in if !browser.failed(d), !center.isInBatch(d), !windows.failed(d) { regret(d) } }
        center.onFinished = { [unowned self] d in
            if !center.isInBatch(d) { return celebrate(d) }
            // Whoever has opened the window of one of them sees it there.
            if !center.settings.showCompleteWindow { windows.closeCard(d) }
        }
        center.onBatchDone = { [unowned self] arrived, failed, queue in sumUp(arrived, failed, queue) }
        // Downloads go on behind an alert, but only if it opens by way of the run loop.
        center.onUnmoved = { [unowned self] list in RunLoop.main.perform { MainActor.assumeIsolated { self.regret(list) } } }
        // Before the app is up: a click on a message can be what has opened it.
        if speaks { UNUserNotificationCenter.current().delegate = self }
        goodbye = Goodbye(center: center, windows: windows)
        center.onOpen = { WindowManager.launch($0) }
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
        RunLoop.main.add(Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateDock(); self?.goodbye?.look() } }, forMode: .common)

        updater.start(center)
        browser.problems = Browsers.register()
        let quiet = CommandLine.arguments.contains("--background") || launchedAtLogin
        if !quiet {
            windows.showMain()
            if center.settings.queues.contains(where: { $0.after == .shutDown }) || center.downloads.contains(where: { $0.status != .finished && $0.record.after == .shutDown }) { Power.askToShutDown() }
            // Whoever hasn't done it after three times doesn't want to, or can't. The main window still says how.
            let times = UserDefaults.own.integer(forKey: "browserReminders")
            if !browser.everConnected, times < 3 {
                UserDefaults.own.set(times + 1, forKey: "browserReminders")
                windows.showBrowserSetup()
            }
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
        if windows.wasSaved(d) { return }
        // Nobody is there to see it if the Mac is about to go to sleep.
        if center.settings.showCompleteWindow, !d.record.inQueue, d.record.after == .nothing, !windows.isInFinder(d) { return windows.showComplete(d) }
        windows.closeCard(d)
        say(d.record.name, "Finished downloading", about: d)
    }

    /// Without a window that says it, nobody would know.
    private func regret(_ d: Download) {
        guard !d.isProvisional, !windows.isInFinder(d), !windows.isInView(d) else { return }
        say("\(d.record.name) \(d.progress.flatMap { $0 >= 0.01 ? Words.percent($0) : nil }.map { "stopped at \($0)" } ?? "couldn’t be downloaded")", Words.problem(d) ?? "", about: d)
    }

    /// Files that the user wanted in another folder are still where they were, or haven't been there for a while.
    private func regret(_ unmoved: [(download: Download, why: String?)]) {
        let stuck = unmoved.filter { $0.why != nil }, list = (stuck.isEmpty ? unmoved : stuck).map(\.download), isOne = list.count == 1
        if let why = stuck.first?.why { if windows.asks(Words.stillThere(list), why, yes: "Show in Finder", no: "OK") { windows.showInFinder(list) } }
        else if windows.asks(isOne ? "“\(list[0].record.name)” isn’t in \(Words.folder(list[0].record.folder)) any more." : "\(list.count) files aren’t where they were saved.", isOne ? "It was moved or deleted." : "They were moved or deleted.",
                             yes: "Download again", no: "OK") { center.startOver(list) }
    }

    /// What was started together ends with one sound and one message.
    private func sumUp(_ arrived: [Download], _ failed: [Download], _ queue: Queue?) {
        if center.settings.playSound, !arrived.isEmpty { NSSound(named: "Glass")?.play() }
        // There was only one after all.
        if arrived.count + failed.count == 1 { if let d = arrived.first { return say(d.record.name, "Finished downloading", about: d) } else { return regret(failed[0]) } }
        if arrived.isEmpty { return say("\(failed.count) downloads need your help", "Nothing has arrived.") }
        let files = "\(arrived.count == 1 ? "1 file" : "\(arrived.count) files"), \(Words.size(arrived.reduce(0) { $0 + ($1.total ?? 0) }))."
        let help = failed.isEmpty ? "" : failed.count == 1 ? " 1 needs your help." : " \(failed.count) need your help."
        say(queue.flatMap { center.settings.queues.count > 1 ? "“\($0.name)” is done" : nil } ?? "Downloads finished", files + help)
    }

    // MARK: Messages

    /// Tests and pictures don't show any.
    private let speaks = !Trace.isOn && !Snapshots.isRunning && Bundle.main.bundleIdentifier != nil

    /// Tells somebody who is busy with another app. A click opens the file or the download that it is about, or else the list.
    private func say(_ title: String, _ text: String, about d: Download? = nil) {
        guard !NSApp.isActive else { return }
        Trace.note("message \(title) | \(text)")
        guard speaks else { return }
        let content = UNMutableNotificationContent()
        (content.title, content.body) = (title, text)
        if let d { content.userInfo = ["download": d.id.uuidString] }
        let request = UNNotificationRequest(identifier: d?.id.uuidString ?? UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { ok, _ in if ok { UNUserNotificationCenter.current().add(request) } }
    }

    /// - Parameter id: what the message was about. By now it can have been removed from the list.
    func answer(_ id: UUID?) { if let d = id.flatMap({ center[$0] }) { open(d) } else { windows.showMain() } }

    /// The file, if it has arrived and is still there. Otherwise the window or the list, which say more.
    func open(_ d: Download) {
        guard d.status == .finished else { return windows.showProgress(d) }
        guard FileManager.default.fileExists(atPath: d.record.file.path) else { return windows.showMain() }
        if Trace.isOn || Snapshots.isRunning { Trace.note("file \(d.record.name)") } else { NSWorkspace.shared.open(d.record.file) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu(), item = NSMenuItem(title: "Add link…", action: #selector(addLink), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { windows.showMain(); return false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Before anything is stopped. An update has asked already, and nobody is there to answer when the Mac shuts down by itself.
        let isAlone = goodbye?.isShuttingDown == true
        guard Installer.isRestarting || isAlone || windows.mayQuit() else { return .terminateCancel }
        browser.stop()
        // Nor is there anybody to hear or see that something has been saved.
        if isAlone { center.onFinished = nil }
        center.shutDown(isAlone: isAlone) { VideoEngine.stop(); NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    /// "downpour://add?url=…" links, web links dropped on the Dock icon, and partial files.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.isFileURL { windows.showMain(); continue }
            var target = url
            if url.scheme == "downpour" {
                guard let inner = Links.handedOver(url) else { continue }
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

    // MARK: What is chosen in the main window

    /// Only while that window is the one in use. Otherwise something would happen that nobody can see.
    private var main: MainState? { windows.open["main"]?.isKeyWindow == true ? windows.main : nil }
    private var front: NSWindow? { main == nil ? NSApp.keyWindow : windows.open["main"] }
    @objc func openChosen() { main.map { $0.open($0.chosen) } }
    @objc func showChosenInFinder() { main.map { $0.showInFinder($0.chosen) } }
    @objc func pauseOrResumeChosen() { main?.pauseOrResume() }
    @objc func removeChosen() { main.map { $0.delete($0.chosen) } }
    @objc func removeAll() { main?.deleteAll() }

    /// "Copy" and "Paste" in the Edit menu end up here if no field wants them.
    @objc func copy(_ sender: Any?) { main.map { $0.copyLinks(of: $0.chosen) } }
    @objc func paste(_ sender: Any?) {
        let links = Clipboard.pasted(center)
        if links.isEmpty { NSSound.beep() } else { windows.add(links) }
    }

    /// The search field of the window in front: that of the main window is among its tools, and the one for what a page has is above the list.
    private var searchField: (field: NSSearchField, item: NSSearchToolbarItem?)? {
        func find(in view: NSView?) -> NSSearchField? { view as? NSSearchField ?? view?.subviews.lazy.compactMap { find(in: $0) }.first }
        guard let window = front else { return nil }
        if let item = window.toolbar?.items.lazy.compactMap({ $0 as? NSSearchToolbarItem }).first { return (item.searchField, item) }
        return find(in: window.contentView).map { ($0, nil) }
    }
    @objc func find() {
        guard let (field, item) = searchField else { return }
        // In a narrow window there is only a magnifier, which this makes a field of. After a search that ended with Escape, it does nothing.
        item?.beginSearchInteraction()
        if field.currentEditor() == nil { field.window?.makeFirstResponder(field) }
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let id = (response.notification.request.content.userInfo["download"] as? String).flatMap(UUID.init(uuidString:))
        DispatchQueue.main.async { MainActor.assumeIsolated { self.answer(id) } }
        done()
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
        case #selector(pauseAll): return center.active.contains(where: \.canPause)
        case #selector(resumeAll): return center.canResumeAll
        case #selector(exportList): return !center.visible.isEmpty
        case #selector(openChosen):
            let chosen = main?.chosen ?? []
            item.title = chosen.isEmpty || chosen.contains { $0.status == .finished } ? "Open" : "Show progress"
            return !chosen.isEmpty
        case #selector(showChosenInFinder): return main?.chosen.contains { $0.status == .finished } ?? false
        case #selector(pauseOrResumeChosen):
            item.title = main.map { $0.isPausing ? "Pause" : $0.resumeTitle(for: $0.chosen) } ?? "Pause"
            return main?.canPauseOrResume ?? false
        // While somebody types, these keys take away what is in front of the cursor.
        case #selector(removeChosen):
            item.title = center.settings.deletesFiles == nil ? "Delete…" : "Delete"
            return !(main?.chosen.isEmpty ?? true) && !(front?.firstResponder is NSText)
        case #selector(removeAll): return !(main?.inView.isEmpty ?? true) && !(front?.firstResponder is NSText)
        case #selector(copy(_:)): return !(main?.chosen.isEmpty ?? true)
        case #selector(paste(_:)): return main != nil && Clipboard.hasText
        case #selector(find): return searchField != nil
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
            item("Add link…", #selector(AppDelegate.addLink), "n"), item("Find downloadable content…", #selector(AppDelegate.findContent), "f", [.command, .shift]), item("Grab a website…", #selector(AppDelegate.grabSite), "n", [.command, .shift]), .separator(),
            item("Import a list…", #selector(AppDelegate.importList), "o"), item("Export links…", #selector(AppDelegate.exportList), "e", [.command, .shift]), .separator(),
            item("Close window", #selector(NSWindow.performClose(_:)), "w", mine: false),
        ])
        _ = menu("Edit", [
            item("Undo", Selector(("undo:")), "z", mine: false), item("Redo", Selector(("redo:")), "z", [.command, .shift], mine: false), .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x", mine: false), item("Copy", #selector(NSText.copy(_:)), "c", mine: false),
            item("Paste", #selector(NSText.paste(_:)), "v", mine: false), item("Select all", #selector(NSText.selectAll(_:)), "a", mine: false), .separator(),
            item("Find", #selector(AppDelegate.find), "f"),
        ])
        _ = menu("Downloads", [
            item("Open", #selector(AppDelegate.openChosen)), item("Show in Finder", #selector(AppDelegate.showChosenInFinder)),
            item("Pause", #selector(AppDelegate.pauseOrResumeChosen)), item("Delete…", #selector(AppDelegate.removeChosen), "\u{8}"), item("Delete all…", #selector(AppDelegate.removeAll), "\u{8}", [.command, .shift]), .separator(),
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

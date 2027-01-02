import AppKit
import DownpourCore
import SwiftUI
import UniformTypeIdentifiers

/// Dialogs that appear over the browser and take the keyboard without switching apps.
private final class FloatingPanel: NSPanel {
    /// The keyboard is on its way back to the app that is in use, and none of these should catch it.
    static var standBack = false
    /// It asks something that can be answered with Return.
    var isQuestion = false
    private var hasKeyboardSince = 0.0

    override var canBecomeKey: Bool { !Self.standBack }
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
    override func close() { super.close(); Self.standBack = false }
    override func becomeKey() { super.becomeKey(); hasKeyboardSince = CACurrentMediaTime() }

    /// Whoever presses Return twice, or holds it down, means the question before this one. So for a moment, this one doesn't hear it.
    func isTooSoon(_ e: NSEvent) -> Bool {
        isQuestion && [36, 76, 53].contains(e.keyCode) && (e.isARepeat || CACurrentMediaTime() - hasKeyboardSince < 0.5) // Return, Enter, Escape
    }
}

/// Whether a window can be seen, for what moves in it. macOS leaves out only the very last step of drawing when a window is
/// covered, minimised or hidden.
@MainActor @Observable
final class Sight { fileprivate(set) var isSeen = true }

private struct Watched<Content: View>: View {
    let sight: Sight
    let content: Content
    var body: some View { content.environment(\.isSeen, sight.isSeen) }
}

extension EnvironmentValues { @Entry var isSeen = true }

/// Opens, reuses and closes every window.
@MainActor
final class WindowManager: NSObject, NSWindowDelegate {
    let center: DownloadCenter
    weak var browser: BrowserLink?
    let lid = LidHelper()
    private(set) var open: [String: NSWindow] = [:]
    private var onClose: [String: () -> Void] = [:]
    private var cards: [UUID: CardState] = [:]
    private(set) var countdown: Countdown?
    private var finders: [String: FinderModel] = [:]
    /// What is in the window for adding links, while it is open.
    private(set) var adding: AddModel?
    private(set) var setup: SetupModel?
    private(set) lazy var services = ServicesModel(center: center)
    /// What the main window shows. Each time it opens, it starts with everything.
    private(set) lazy var main = MainState(center: center, windows: self)
    private var sights: [String: Sight] = [:]
    /// Those that came while the window was asking. Whoever has said where to keep them knows all there is to know.
    private var saved = Set<UUID>()
    /// The one below the icon in the menu bar.
    var isPanelOpen = false { didSet { lookAround() } }

    let engine: VideoEngine
    let updater: Updater

    init(center: DownloadCenter, engine: VideoEngine, updater: Updater) {
        self.center = center; self.engine = engine; self.updater = updater
        super.init()
        lookAround()
        // The windows themselves would hear of it too late: macOS presses the button that a key belongs to before that.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in (e.window as? FloatingPanel)?.isTooSoon(e) == true ? nil : e }
        // While a window asks something, macOS turns down everybody who wants to quit the app, and tells nobody. An update would wait for the answer for ever, and a
        // Mac that is to be shut down at night would stay on. With such a question, nothing is lost but the question.
        NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: nil) { _ in MainActor.assumeIsolated { NSApp.windows.forEach { $0.preventsApplicationTerminationWhenModal = false } } }
    }

    // MARK: Full windows

    func showMain() {
        if open["main"] == nil { main = MainState(center: center, windows: self) }
        window("main", title: "Downpour", size: NSSize(width: 900, height: 620)) { MainView(center: self.center, windows: self, state: self.main) }
    }

    func showSettings(_ tab: SettingsPane.Tab = .general) {
        if open["settings"] == nil {
            let tabs = NSTabViewController()
            tabs.tabStyle = .toolbar
            for t in SettingsPane.Tab.allCases {
                let host = NSHostingController(rootView: SettingsPane(center: center, windows: self, tab: t))
                host.sizingOptions = [.preferredContentSize]
                host.title = t.title
                let item = NSTabViewItem(viewController: host)
                item.image = NSImage(systemSymbolName: t.symbol, accessibilityDescription: nil)
                tabs.addTabViewItem(item)
            }
            let w = NSWindow(contentViewController: tabs)
            w.styleMask = [.titled, .closable]
            w.toolbarStyle = .preference
            adopt(w, "settings", "Settings")
            w.center()
        }
        (open["settings"]?.contentViewController as? NSTabViewController)?.selectedTabViewItemIndex = SettingsPane.Tab.allCases.firstIndex(of: tab) ?? 0
        // A window that asks something floats above all others, also above this one, which it may have led to.
        // The steps for a browser stay where they are: they are in a corner, and needed in front of the browser.
        for case let p as FloatingPanel in open.values where p.isFloatingPanel && p !== open["browser"] { p.isFloatingPanel = false; p.level = .normal }
        if Trace.isOn { return Trace.note("window Settings") }
        if !Snapshots.isRunning { NSApp.activate() }
        open["settings"]?.makeKeyAndOrderFront(nil)
    }

    func showBrowserSetup() {
        guard let browser else { return }
        browser.problems = Browsers.register() // there may be a new browser since the app was opened
        let model = setup ?? SetupModel(link: browser, center: center)
        model.look()
        setup = model
        // It says so for the first time while its window is still being made.
        panel("browser", title: "Connect a browser", inCorner: true) { BrowserSetupView(model: model, keepInView: { on in DispatchQueue.main.async { self.keepSetupInView(on) } }, openSettings: { self.showSettings(.browser) }) { self.close("browser") } }
        onClose["browser"] = { [unowned self] in setup?.end(); setup = nil }
    }

    /// The steps are done in the browser, with this window next to it. So until that is connected, it stays above everything, wherever
    /// the browser is, also in full screen. Then it is a window like any other.
    private func keepSetupInView(_ on: Bool) {
        guard let p = open["browser"] as? NSPanel else { return }
        p.isFloatingPanel = on
        p.level = on ? .floating : .normal
        p.collectionBehavior = [on ? .canJoinAllSpaces : .moveToActiveSpace, .fullScreenAuxiliary, .participatesInCycle]
        // A click on a button here leaves the keyboard to the browser, where something may have to be pasted next. Older versions
        // of macOS only take that click if the window is in use.
        if #available(macOS 15, *) { p.becomesKeyOnlyIfNeeded = on }
        if !on { p.styleMask.insert(.miniaturizable) }
    }

    func showUpdate() {
        window("update", title: "Software update", resizable: false) { UpdateView(updater: self.updater) { self.close("update") } }
    }

    // MARK: Dialogs

    func showAdd() {
        // It asks about the same.
        close("copied")
        let model = adding ?? AddModel(center)
        adding = model
        model.look()
        panel("add", title: "Add link") { AddLinksView(model: model, center: center, windows: self) { [unowned self] in close("add") } }
        onClose["add"] = { [unowned self] in adding = nil }
    }

    /// Links that were just copied, found in a piece of a page, or entered. One is asked about like any other download. Several are chosen
    /// from a list.
    func add(_ links: [Links.Copied], title: String? = "Copied links") {
        if links.count > 1 { return showLinks(links.map { LinkItem(offer: $0.offer, text: $0.text) }, title: title) }
        guard let link = links.first else { return }
        if link.isVideo { return showVideo(on: link.url) }
        // An address that could also lead to a page is always asked about, because then they may want something that is on it.
        if center.settings.askBeforeDownload || !Links.isDownload(link.url, settings: center.settings, desk: center.desk) { return showNew(for: link.offer) }
        let d = center.add(link.offer)
        center.begin(d)
        if center.settings.showProgressWindow { showProgress(d) } else { showMain() }
    }

    /// Asks in a corner of the screen, without getting in the way of whatever the user is doing.
    func showCopied(_ links: [Links.Copied]) {
        // If the window for links is open, and nothing has been written there, that is where they go.
        if let adding { adding.look(); if adding.isFromClipboard { return } }
        close("copied")
        let host = NSHostingController(rootView: CopiedCard(links: links, center: center, windows: self) { [unowned self] in close("copied") })
        host.sizingOptions = [.preferredContentSize]
        let p = NSPanel(contentViewController: host)
        p.styleMask = [.borderless, .nonactivatingPanel]
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        adopt(p, "copied", "Copied links")
        if Trace.isOn { return Trace.note("card \(links.map(\.url.absoluteString).joined(separator: " "))") }
        p.layoutIfNeeded()
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let area = screen?.visibleFrame { p.setFrameOrigin(NSPoint(x: area.maxX - p.frame.width - 14, y: area.maxY - p.frame.height - 14)) }
        p.orderFrontRegardless()
    }

    func add(_ urls: [URL]) { add(urls.map { Links.Copied(url: $0) }, title: nil) }

    /// Starts fetching at once and asks where to put it, so the time spent reading the question isn't wasted.
    func showNew(for offer: DownloadCenter.Offer, startNow: Bool = true) {
        if offer.source == nil, offer.name == nil, MediaInspector.isVideoPage(offer.request.url), open["video-\(offer.request.url)"] == nil { return showVideo(on: offer.request.url, startNow: startNow) }
        let d = center.add(offer, provisional: true)
        if startNow { center.begin(d) }
        ask(about: d)
    }

    func showVideo(on page: URL, startNow: Bool = true) {
        let key = "video-\(page)"
        panel(key, title: "Video") { VideoPageView(page: page, startsAtOnce: startNow, center: self.center, windows: self) { self.close(key) } }
    }

    func ask(about d: Download) { showCard(d, floating: true) }
    /// - Parameter takesKeyboard: false if nobody has asked for it here, because they may be typing in another app.
    func showProgress(_ d: Download, takesKeyboard: Bool = true) { showCard(d, floating: false, takesKeyboard: takesKeyboard) }

    func updateLink(_ d: Download) {
        showProgress(d)
        cards[d.id]?.isUpdatingLink = true
    }
    /// It goes on with another link, so its window doesn't have to ask for one any more. If that is no good either, the download itself says so.
    func showRenewed(_ d: Download) {
        cards[d.id]?.isUpdatingLink = false
        showProgress(d, takesKeyboard: false)
    }

    private func showCard(_ d: Download, floating: Bool, takesKeyboard: Bool = true) {
        let key = "card-\(d.id)", state = cards[d.id] ?? CardState(d)
        cards[d.id] = state
        panel(key, title: d.isProvisional ? "New download" : d.record.name, floating: floating, takesKeyboard: takesKeyboard) { DownloadCard(d: d, center: self.center, windows: self, state: state) }
        (open[key] as? FloatingPanel)?.isQuestion = d.isProvisional
        onClose[key] = { [unowned self] in
            cards[d.id] = nil
            // Closing the question means no. Closing anything later only hides it.
            if d.isProvisional { center.remove([d], deleteFiles: false) }
        }
    }

    /// The question has been answered: the same window now shows progress. If everything has come already, that was all.
    /// - Parameter picking: only these files out of a ZIP.
    func accept(_ d: Download, name: String, folder: URL, later: Bool, queue: String = Queue.main, picking: [ZipIndex.Entry]? = nil, files: [String]? = nil) {
        let isHere = d.status == .finished && picking == nil
        if isHere { saved.insert(d.id) }
        if let picking { center.confirm(d, picking: picking, name: name, folder: folder, later: later, queue: queue) }
        else { center.confirm(d, name: name, folder: folder, later: later, queue: queue, files: files) }
        guard !later, !isHere, center.settings.showProgressWindow, let w = open["card-\(d.id)"] as? FloatingPanel else { return closeCard(d) }
        w.title = d.record.name
        w.isQuestion = false
        w.isFloatingPanel = false
        w.level = .normal
        w.styleMask.insert(.miniaturizable)
        passKeyboardOn(from: w)
    }
    /// Whether the user has said where to keep it when it was here already. To be asked once.
    func wasSaved(_ d: Download) -> Bool { saved.remove(d.id) != nil }

    func closeCard(_ d: Download) { close("card-\(d.id)") }
    #if DEBUG
    /// For the pictures.
    func card(_ d: Download) -> CardState? { cards[d.id] }

    /// For the tests: does what the buttons in the window of a download do, and says what came of it.
    func tryCard(_ name: String, _ action: String?, as other: String?, in folder: URL?) -> [String: Any] {
        let d = center.downloads.last { $0.record.name == name }
        if let d {
            switch action {
            case "accept": accept(d, name: other ?? name, folder: folder ?? d.record.folder, later: false)
            case "choose": if let folder { center.begin(d, in: folder) }
            case "close": closeCard(d)
            case "open": openFiles([d])
            case "show": showInFinder([d])
            case "open page": openPage(of: d)
            case "pause all": center.pauseAll()
            default: break
            }
        }
        return ["status": d.map { "\($0.status)" } ?? "none", "asks": d?.isProvisional ?? false, "isOpen": d.map { open["card-\($0.id)"] != nil } ?? false, "count": center.downloads.count, "lacks": d?.lacksRoom ?? -1,
                "keyboard": center.downloads.first { "card-\($0.id)" == keyboard }?.record.name ?? keyboard ?? ""]
    }
    #endif

    /// Comes to the front, but never takes the keyboard from whatever the user is typing in.
    func showComplete(_ d: Download) {
        let key = "card-\(d.id)"
        if let w = open[key] {
            w.title = "Download finished"
            if Trace.isOn { return Trace.note("panel Download finished") }
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.orderFrontRegardless()
        } else { showCard(d, floating: false, takesKeyboard: false); open[key]?.title = "Download finished" }
    }

    func showLinks(_ links: [LinkItem], title: String?) {
        let key = "links-\(UUID())"
        window(key, title: title ?? "Choose downloads", size: NSSize(width: 720, height: 480)) {
            LinksView(links: links, center: self.center) { chosen, startNow in
                self.close(key)
                let added = self.center.add(chosen.map(\.offer))
                if startNow { self.center.download(added) } else { self.center.enqueue(added) }
                self.showMain()
            } cancel: { self.close(key) }
        }
    }

    /// Whether somebody can see the window of this download. It may be in the Dock, or behind the browser.
    func isInView(_ d: Download) -> Bool {
        guard let w = open["card-\(d.id)"] else { return false }
        // In the tests, nobody can see any.
        if Trace.isOn { return ProcessInfo.processInfo.environment["DOWNPOUR_COVERED"] == nil }
        return !w.isMiniaturized && w.occlusionState.contains(.visible)
    }

    /// Returns true if it has opened a window for that.
    func failed(_ d: Download) -> Bool {
        // Whoever has just clicked on “Save” thinks that it is saved.
        let mustKnow = wasSaved(d)
        // An open card already shows what went wrong. Otherwise open one, unless it is one of a batch.
        guard open["card-\(d.id)"] == nil, !d.record.inQueue, !d.isProvisional, !isInFinder(d), center.settings.showProgressWindow || mustKnow else { return false }
        showProgress(d, takesKeyboard: false)
        return true
    }

    // MARK: Who has the keyboard

    /// The tests have no windows on the screen. This is the one that would have the keyboard.
    private(set) var keyboard: String?
    private func hasKeyboard(_ w: NSWindow) -> Bool { Trace.isOn ? keyboard == w.identifier?.rawValue : w.isKeyWindow }

    /// The question that has been waiting for the longest time.
    private func nextQuestion(after w: NSWindow) -> NSWindow? { center.downloads.lazy.filter(\.isProvisional).compactMap { self.open["card-\($0.id)"] }.first { $0 !== w } }

    /// Somebody has clicked on several links in a row, and answers one question after the other. After the last one, they go on in their browser.
    private func passKeyboardOn(from w: NSWindow, isClosing: Bool = false) {
        guard hasKeyboard(w), !Snapshots.isRunning else { return }
        if let next = nextQuestion(after: w) {
            keyboard = next.identifier?.rawValue
            if !Trace.isOn { next.makeKeyAndOrderFront(nil); next.orderFrontRegardless() }
            return
        }
        keyboard = nil
        // If Downpour is the app in use, macOS knows best.
        guard !Trace.isOn, !NSApp.isActive else { return }
        FloatingPanel.standBack = true
        guard !isClosing else { return } // it takes back its word itself
        // macOS only gives the keyboard back when the window that has it goes away. So it does, and is back before anybody can see that.
        NSAnimationContext.runAnimationGroup { $0.duration = 0; w.orderOut(nil); w.orderFrontRegardless() }
        FloatingPanel.standBack = false
    }

    // MARK: Files and pages

    static func launch(_ url: URL, in app: URL? = nil) {
        if Trace.isOn { return Trace.note("open \(url.isFileURL ? url.lastPathComponent : url.absoluteString)" + (app.map { " in \($0.deletingPathExtension().lastPathComponent)" } ?? "")) }
        if let app { NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) } else { NSWorkspace.shared.open(url) }
    }
    func launch(_ url: URL) { Self.launch(url) }

    /// Opens finished files. Returns false if there is nothing to open.
    @discardableResult func openFiles(_ list: [Download]) -> Bool {
        let files = files(of: list)
        files.forEach { Self.launch($0) }
        return !files.isEmpty
    }

    @discardableResult func showInFinder(_ list: [Download]) -> Bool {
        let files = files(of: list)
        if !files.isEmpty { if Trace.isOn || Snapshots.isRunning { Trace.note("show \(files.map(\.lastPathComponent).joined(separator: ", "))") } else { NSWorkspace.shared.activateFileViewerSelecting(files) } }
        return !files.isEmpty
    }

    /// Whatever opens or shows a finished file comes through here, because by then it may be somewhere else, and macOS says nothing about that.
    private func files(of list: [Download]) -> [URL] {
        // Some may still be on their way to another disk.
        let done = list.filter { $0.status == .finished && $0.record.ready == nil }, files = done.map(\.record.file).filter { FileManager.default.fileExists(atPath: $0.path) }
        if let d = done.first, files.isEmpty {
            let isOne = done.count == 1
            if asks(isOne ? "“\(d.record.name)” isn’t in \(Words.folder(d.record.folder)) any more." : "None of these \(done.count) files is where it was saved.", isOne ? "It was moved or deleted." : "They were moved or deleted.", yes: "Download again", no: "OK") { center.startOver(done) }
        }
        return files
    }

    /// Opens the page that a download came from, or the link itself if there is none. The next click on it there continues this one.
    func openPage(of d: Download) {
        // A video is recognised by itself when it is picked again.
        if d.record.source == nil { center.awaitLink(for: d) }
        Self.launch(d.record.page ?? d.record.request.url, in: browser?.listener.flatMap { $0.isUsual ? nil : $0.browser.app })
    }

    // MARK: Before something is lost

    /// A question where Return and Escape mean the harmless answer.
    func asks(_ title: String, _ text: String, yes: String, no: String = "Cancel", isLoss: Bool = false) -> Bool {
        if Trace.isOn { Trace.note("asks \(title)"); return ProcessInfo.processInfo.environment["DOWNPOUR_ANSWER"] == "yes" }
        // Each button has only one key.
        let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard e.keyCode == 53 else { return e }
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
            return nil
        }
        defer { escape.map(NSEvent.removeMonitor) }
        let alert = Self.alert(title, text, yes: yes, no: no, isLoss: isLoss)
        // Some open by themselves, when nobody is there. That must not keep the Mac from shutting down.
        alert.window.preventsApplicationTerminationWhenModal = false
        if Snapshots.isRunning { Snapshots.hide(alert.window) } else { NSApp.activate() }
        return alert.runModal() == .alertSecondButtonReturn
    }

    static func alert(_ title: String, _ text: String, yes: String, no: String, isLoss: Bool) -> NSAlert {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: no).keyEquivalent = "\r"
        a.addButton(withTitle: yes).hasDestructiveAction = isLoss
        return a
    }

    /// Fetches them again from the beginning, unless that is a pity.
    func startOver(_ list: [Download]) {
        let lost = list.filter { $0.status != .finished }.reduce(Int64(0)) { $0 + $1.received }
        if lost > 1_000_000, !asks(Words.startingOver, Words.startingOverCosts(lost), yes: "Start over", isLoss: true) { return }
        center.startOver(list)
    }

    /// Nobody has said yet where these should go, and what isn't saved is gone.
    private var unsaved: [Download] { center.downloads.filter { $0.isProvisional && $0.received > 1_000_000 } }
    /// All that `mayQuit` asks about.
    var atStake: Set<UUID> { Set((unsaved + center.atStake).map(\.id)) }

    /// What can go on later is no reason to ask. But some servers only send a file from the beginning, and then everything that has come is lost.
    /// - Parameters:
    ///   - agreed: those that somebody has given up already.
    ///   - why: what this is about, if the question comes as a surprise.
    func mayQuit(losing agreed: Set<UUID> = [], because why: String? = nil) -> Bool {
        let unsaved = unsaved.filter { !agreed.contains($0.id) }, more = why.map { " " + $0 } ?? ""
        if let d = unsaved.first {
            let size = Words.size(unsaved.reduce(0) { $0 + $1.received }), isOne = unsaved.count == 1
            guard asks("Quit and lose the \(size) of \(isOne ? "“\(d.record.name)”" : "\(unsaved.count) downloads")?", (isOne ? "Its window still asks where to save it." : "Their windows still ask where to save them.") + more, yes: "Quit", no: "Don’t quit", isLoss: true) else {
                ask(about: d)
                return false
            }
        }
        let lost = center.atStake.filter { !agreed.contains($0.id) }
        guard let d = lost.first else { return true }
        let size = Words.size(lost.reduce(0) { $0 + $1.received })
        return asks("Quit and lose the \(size) of \(lost.count == 1 ? "“\(d.record.name)”" : "\(lost.count) downloads")?", (lost.count == 1 ? "This server only sends the file from the beginning, so it would have to start over." : "Their servers only send them from the beginning, so they would have to start over.") + more,
                    yes: "Quit", no: "Keep downloading", isLoss: true)
    }

    /// Says what is about to happen, so there is time to object.
    /// - Parameter answered: whether to do it, once the time is over or somebody has clicked something.
    func countDown(to action: WhenDone, answered: @escaping (Bool) -> Void) {
        stopCountdown()
        let new = Countdown { [unowned self] go in
            countdown = nil
            close("power")
            answered(go)
        }
        countdown = new
        // Somebody may be typing in another app. With VoiceOver, they would not hear of it otherwise.
        panel("power", title: "Downloads finished", takesKeyboard: NSWorkspace.shared.isVoiceOverEnabled) { CountdownView(action: action, countdown: new) }
        // An alert doesn't stop this, so it must not be in the way of saying no.
        (open["power"] as? NSPanel)?.worksWhenModal = true
        open["power"]?.level = .modalPanel
        // Closing the window means no.
        onClose["power"] = { new.answer(false) }
    }

    /// Nobody has objected, but the time for it is gone.
    func stopCountdown() {
        countdown?.stop()
        countdown = nil
        close("power")
    }

    // MARK: Websites and lists

    /// Shows everything on a page that can be downloaded, as it is found. Looking at the same page again happens in
    /// the same window.
    /// - Parameters:
    ///   - leads: what the browser has come across on the page. Nil if it doesn't have it open.
    ///   - visitor: who to be: the browser's cookies, for pages that need a login.
    ///   - isAll: false if the browser is still going through the page, and more will come.
    @discardableResult
    func showFinder(on page: URL, title: String? = nil, leads: [ContentFinder.Lead]? = nil, visitor: RequestSpec? = nil, isAll: Bool = true, leavesOutYouTube: Bool = false) -> FinderModel {
        let old = finders.first { $0.value.page == page }, model = old?.value ?? newFinder()
        model.look(at: page, title: title, leads: leads, visitor: visitor, isAll: isAll, leavesOutYouTube: leavesOutYouTube)
        show(model, old?.key ?? "find-\(UUID())")
        return model
    }

    /// The same for a page that the user still has to name. If they have just copied an address, it is probably that.
    func showFinder() { show(newFinder(), "find-\(UUID())", address: Clipboard.address(center) ?? "") }

    private func newFinder() -> FinderModel { FinderModel(center: center, engine: engine) { [unowned self] in showProgress($0) } }
    func isOpen(_ model: FinderModel) -> Bool { finders.values.contains { $0 === model } }
    /// What came from one of these windows is followed there, so no other needs to open for it.
    func isInFinder(_ d: Download) -> Bool { finders.values.contains { $0.isShowing(d) } }

    private func show(_ model: FinderModel, _ key: String, address: String = "") {
        finders[key] = model
        window(key, title: "Downloadable content", size: NSSize(width: 760, height: 560)) { FinderView(model: model, center: self.center, windows: self, address: address) }
        onClose[key] = { [unowned self] in finders.removeValue(forKey: key)?.stop() }
    }

    #if DEBUG
    /// For the tests: where a window is, how far from the lower right corner, and whether it stays above others.
    func describe(_ key: String) -> [String: Any] {
        guard let w = open[key] else { return ["isOpen": false] }
        let area = NSScreen.screens.first { $0.frame.contains(NSPoint(x: w.frame.midX, y: w.frame.midY)) }?.visibleFrame ?? .zero
        return ["isOpen": true, "isAbove": w.level == .floating, "isEverywhere": w.collectionBehavior.contains(.canJoinAllSpaces), "left": w.frame.minX - area.minX, "right": area.maxX - w.frame.maxX, "bottom": w.frame.minY - area.minY, "width": w.frame.width, "height": w.frame.height]
    }

    /// For the tests: does something in the window for connecting a browser, and says what it shows.
    func trySetup(_ action: String?, _ name: String?) -> [String: Any] {
        if action == "open" { showBrowserSetup() }
        guard let setup else { return ["isOpen": false] }
        switch action {
        case "choose": if let b = setup.installed.first(where: { $0.name == name }) { setup.choose(b) }
        case "page": setup.openPage()
        case "drop": setup.dropped(isTaken: true)
        case "try": setup.tryIt()
        case "switch on": setup.switchOn()
        case "finish": setup.finish()
        case "close": close("browser")
        default: break
        }
        return ["isOpen": true, "browser": setup.browser?.name ?? "", "stage": "\(setup.stage)", "address": setup.address?.absoluteString ?? "", "isLost": setup.isLost, "isTried": setup.isTried,
                "next": setup.next?.name ?? "", "done": setup.installed.filter(setup.hasCheck).map(\.name), "all": setup.installed.map(\.name)]
    }

    /// For the tests: does something in the window for adding links, and says what it shows.
    func tryAdd(_ action: String?, _ text: String?) -> [String: Any] {
        switch action {
        case "open": showAdd()
        case "write": adding?.text = text ?? ""; adding?.isDoneTyping = true
        case "paste": let (text, html) = Clipboard.paste(); adding?.paste(text, html)
        case "return": if let adding, !adding.links.isEmpty { let links = adding.links; close("add"); add(links) }
        case "all": if let adding { let links = adding.links; close("add"); center.download(center.add(links.map(\.offer))) }
        case "close": close("add")
        default: adding?.look()
        }
        guard let m = adding else { return ["isOpen": false, "looks": Clipboard.looks] }
        return ["isOpen": true, "looks": Clipboard.looks, "text": m.text, "links": m.links.map(\.url.absoluteString), "isCopied": m.isFromClipboard, "isWaiting": m.isLinkWaiting, "button": m.button, "trouble": m.trouble ?? "",
                "title": m.links.isEmpty ? "" : m.title, "detail": m.links.isEmpty ? "" : m.detail]
    }

    /// For the tests: does something in the window about a page, and says what it shows.
    func tryFinder(on page: String?, _ action: String?) -> [String: Any] {
        guard let (key, model) = finders.first(where: { $0.value.page?.absoluteString == page }) else { return ["windows": finders.count] }
        switch action {
        case "select all": model.tickAll()
        case "download": model.download(model.picked, .inTurn)
        case "stop": model.stop()
        case "look again": model.lookAgain()
        case "tick last": if let id = model.shown.last { model.setTicked(id, true) }
        case "click the first, and the last with Shift": if let a = model.shown.first, let b = model.shown.last { model.click(a, count: 1, shift: false); model.click(b, count: 1, shift: true) }
        // By the second click, there is a line in the place of its arrow.
        case "click the last arrow twice": if let id = model.shown.last { model.download([id], .atOnce); model.click(id, count: 2, shift: false) }
        case "close": close(key)
        default: break
        }
        return ["windows": finders.count, "title": model.title ?? "", "isLooking": model.isLooking, "doing": model.doing, "names": model.shown.compactMap { model.list[$0]?.name }, "ticked": model.list.ticked.count, "taken": model.shown.filter { model.download(of: $0) != nil }.count]
    }
    #endif

    func showGrab(start: String = "", spec: RequestSpec? = nil) {
        let key = "grab-\(UUID())"
        window(key, title: "Grab a website", size: NSSize(width: 760, height: 560)) { GrabView(center: self.center, windows: self, start: start, spec: spec) { self.close(key) } }
    }

    func importList() {
        let p = NSOpenPanel()
        p.message = "Choose a text file with links, a saved web page, or an .ef2 file exported from Internet Download Manager."
        p.prompt = "Import"
        NSApp.activate()
        guard p.runModal() == .OK, let file = p.url, let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return }
        let offers = Links.offers(in: data)
        if offers.isEmpty {
            let a = NSAlert()
            a.messageText = "No links found"
            a.informativeText = "“\(file.lastPathComponent)” doesn’t contain any web addresses."
            a.runModal()
        } else { showLinks(offers.map { LinkItem(offer: $0) }, title: file.lastPathComponent) }
    }

    func export(_ list: [Record]) {
        let p = NSSavePanel()
        let idm = UTType(filenameExtension: "ef2") ?? .data
        p.allowedContentTypes = [.plainText, idm]
        p.isExtensionHidden = false
        if #available(macOS 15, *) { p.showsContentTypes = true }
        p.nameFieldStringValue = list.count == 1 ? (list[0].name as NSString).deletingPathExtension : "Links"
        p.message = "Saves the web address of \(list.count == 1 ? "this download" : "these \(list.count) downloads"). Choose .ef2 to open the list in Internet Download Manager."
        NSApp.activate()
        guard p.runModal() == .OK, let file = p.url else { return }
        do { try Links.export(list, forIDM: file.pathExtension.lowercased() == "ef2").write(to: file) } catch { NSAlert(error: error).runModal() }
    }

    func chooseFolder(for list: [Download]) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Move here"
        p.directoryURL = list.first?.record.folder
        NSApp.activate()
        if p.runModal() == .OK, let folder = p.url { list.forEach { center.move($0, to: folder) } }
    }

    func check(_ d: Download) {
        panel("check-\(d.id)", title: "Check file", floating: false) { CheckFileView(name: d.record.name, file: d.record.file) }
    }

    /// The small window that links can be dropped on, from any browser.
    func setDropTarget(_ on: Bool) {
        guard on != (open["drop"] != nil) else { return }
        guard on else { return close("drop") }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 76, height: 76), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.contentViewController = NSHostingController(rootView: DropTarget(center: center, windows: self))
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        adopt(p, "drop", "Drop target")
        if !p.setFrameUsingName("drop target"), let area = NSScreen.main?.visibleFrame { p.setFrameOrigin(NSPoint(x: area.maxX - 100, y: area.midY)) }
        if !UserDefaults.isTest { p.setFrameAutosaveName("drop target") }
        if !Trace.isOn { p.orderFrontRegardless() }
    }

    // MARK: Plumbing

    private func window<V: View>(_ key: String, title: String, size: NSSize? = nil, resizable: Bool = true, @ViewBuilder _ content: () -> V) {
        if open[key] == nil {
            let host = NSHostingController(rootView: watched(key, content()))
            host.sceneBridgingOptions = [.toolbars]
            if size == nil { host.sizingOptions = [.preferredContentSize] }
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable, .miniaturizable]
            if resizable { w.styleMask.insert(.resizable) }
            if let size { w.setContentSize(size) }
            if key == "main" {
                w.styleMask.insert(.fullSizeContentView)
                w.toolbarStyle = .unified
                w.minSize = NSSize(width: 640, height: 400)
                w.center()
                if !UserDefaults.isTest { w.setFrameAutosaveName("main") }
            } else { w.center() }
            adopt(w, key, title)
        }
        if Trace.isOn { return Trace.note("window \(title)") }
        if !Snapshots.isRunning { NSApp.activate() }
        open[key]?.makeKeyAndOrderFront(nil)
    }

    private func panel<V: View>(_ key: String, title: String, floating: Bool = true, takesKeyboard: Bool = true, inCorner: Bool = false, @ViewBuilder _ content: () -> V) {
        if open[key] == nil {
            let host = NSHostingController(rootView: watched(key, content()))
            host.sizingOptions = [.preferredContentSize]
            let p = FloatingPanel(contentViewController: host)
            p.styleMask = [.titled, .closable, .nonactivatingPanel]
            if key.hasPrefix("card-") {
                // The card shows the name itself. The title is still there for the Window menu and VoiceOver.
                p.styleMask.insert(.fullSizeContentView)
                p.titlebarAppearsTransparent = true
                p.titleVisibility = .hidden
                p.isMovableByWindowBackground = true
            }
            if !floating { p.styleMask.insert(.miniaturizable) }
            p.isFloatingPanel = floating
            p.level = floating ? .floating : .normal
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            adopt(p, key, title)
            // By itself, it only gets its size once it is shown, and its place depends on that.
            p.setContentSize(host.sizeThatFits(in: NSSize(width: 1000, height: 1000)))
            place(p, inCorner: inCorner)
        }
        if Trace.isOn { if takesKeyboard { keyboard = key }; return Trace.note("panel \(title)") }
        if open[key]?.isMiniaturized == true { open[key]?.deminiaturize(nil) }
        // While pictures are taken, somebody may be typing in another app.
        if takesKeyboard, !Snapshots.isRunning { open[key]?.makeKeyAndOrderFront(nil) }
        open[key]?.orderFrontRegardless()
    }

    private func adopt(_ w: NSWindow, _ key: String, _ title: String) {
        w.title = title
        w.identifier = NSUserInterfaceItemIdentifier(key)
        w.isReleasedWhenClosed = false
        w.delegate = self
        if Snapshots.isRunning { Snapshots.hide(w) }
        open[key] = w
    }

    /// Centred on the screen being used, stepping down and right when there are several. Or in its lower right corner, where it is
    /// least in the way.
    private func place(_ w: NSWindow, inCorner: Bool = false) {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return w.center() }
        w.layoutIfNeeded()
        if inCorner { foot = (area.minY + 20, w.frame.height); return w.setFrameOrigin(NSPoint(x: area.maxX - w.frame.width - 20, y: area.minY + 20)) }
        let others = open.values.filter { $0 is FloatingPanel && $0 !== w && $0 !== open["browser"] && $0.isVisible }.count
        let step = CGFloat(others % 8) * 24
        w.setFrameOrigin(NSPoint(x: area.midX - w.frame.width / 2 + step, y: area.midY - w.frame.height / 2 + area.height * 0.08 - step))
    }

    private func watched<V: View>(_ key: String, _ content: V) -> Watched<V> {
        let sight = Sight()
        sights[key] = sight
        return Watched(sight: sight, content: content)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { lookAround() }

    /// By themselves, windows keep their upper edge when they become larger or smaller. The one with the steps is in a lower corner and keeps the
    /// other, so there is room for it, and the next button is where the last one was.
    private var foot: (bottom: CGFloat, height: CGFloat)?, isPlacing = false
    func windowDidResize(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === open["browser"], let area = w.screen?.visibleFrame, let bottom = foot?.bottom else { return }
        foot?.height = w.frame.height
        isPlacing = true
        // If it gets too high for its place, it only leaves that for as long.
        w.setFrameOrigin(NSPoint(x: w.frame.minX, y: max(area.minY, min(bottom, area.maxY - w.frame.height))))
        isPlacing = false
    }
    /// Somebody has moved it. When it changes its size, this is called as well.
    func windowDidMove(_ notification: Notification) {
        if let w = notification.object as? NSWindow, w === open["browser"], !isPlacing, w.frame.height == foot?.height { foot?.bottom = w.frame.minY }
    }

    /// Whoever has gone back to copy a link finds it there.
    func windowDidBecomeKey(_ notification: Notification) { if (notification.object as? NSWindow)?.identifier?.rawValue == "add" { adding?.look() } }

    /// Finds out what of all this can be seen.
    private func lookAround() {
        for (key, w) in open {
            let isSeen = w.occlusionState.contains(.visible)
            if let sight = sights[key], sight.isSeen != isSeen { sight.isSeen = isSeen }
        }
        center.isWatched = isPanelOpen || Snapshots.isRunning || open.values.contains { $0.occlusionState.contains(.visible) }
    }

    func close(_ key: String) { open[key]?.close() }

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, let key = w.identifier?.rawValue, open[key] === w else { return }
        if w is FloatingPanel { passKeyboardOn(from: w, isClosing: true) }
        open[key] = nil
        sights[key] = nil
        lookAround()
        onClose.removeValue(forKey: key)?()
        // Let the click that closed it finish before taking its view apart.
        DispatchQueue.main.async { w.contentViewController = nil }
    }
}

/// For the browser tests: notes which windows would have opened, instead of putting them on screen.
enum Trace {
    static let file = ProcessInfo.processInfo.environment["DOWNPOUR_TRACE"].map { URL(fileURLWithPath: $0) }
    static var isOn: Bool { file != nil }
    static func note(_ line: String) {
        guard let file else { return }
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: file) else { return }
        h.seekToEndOfFile()
        h.write(Data((line + "\n").utf8))
    }
}

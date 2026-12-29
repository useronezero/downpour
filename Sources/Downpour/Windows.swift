import AppKit
import DownpourCore
import SwiftUI
import UniformTypeIdentifiers

/// Dialogs that appear over the browser and take the keyboard without switching apps.
private final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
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
    private(set) lazy var services = ServicesModel(center: center)
    private var sights: [String: Sight] = [:]
    /// The one below the icon in the menu bar.
    var isPanelOpen = false { didSet { lookAround() } }

    let engine: VideoEngine
    let updater: Updater

    init(center: DownloadCenter, engine: VideoEngine, updater: Updater) {
        self.center = center; self.engine = engine; self.updater = updater
        super.init()
        lookAround()
    }

    // MARK: Full windows

    func showMain() {
        window("main", title: "Downpour", size: NSSize(width: 900, height: 620)) { MainView(center: self.center, windows: self) }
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
        for case let p as FloatingPanel in open.values where p.isFloatingPanel { p.isFloatingPanel = false; p.level = .normal }
        if Trace.isOn { return Trace.note("window Settings") }
        if !Snapshots.isRunning { NSApp.activate() }
        open["settings"]?.makeKeyAndOrderFront(nil)
    }

    func showBrowserSetup() {
        guard let browser else { return }
        browser.problems = Browsers.register() // there may be a new browser since the app was opened
        window("browser", title: "Connect a browser", resizable: false) { BrowserSetupView(link: browser) { self.close("browser") } }
    }

    func showUpdate() {
        window("update", title: "Software update", resizable: false) { UpdateView(updater: self.updater) { self.close("update") } }
    }

    // MARK: Dialogs

    func showAdd() {
        panel("add", title: "Add links") { AddLinksView { urls in self.close("add"); self.add(urls) } }
    }

    /// Links that were just copied, or found in a piece of a page.
    func add(_ links: [Links.Copied]) {
        if links.count == 1 { showNew(for: .init(request: RequestSpec(url: links[0].url))) }
        else if links.count > 1 { showLinks(links.map { LinkItem(offer: $0.offer, text: $0.text) }, title: "Copied links") }
    }

    /// Asks in a corner of the screen, without getting in the way of whatever the user is doing.
    func showCopied(_ links: [Links.Copied]) {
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

    /// One link is asked about like any other download. Several are chosen from a list.
    func add(_ urls: [URL]) {
        if urls.count == 1 { showNew(for: .init(request: RequestSpec(url: urls[0]))) }
        else if urls.count > 1 { showLinks(urls.map { LinkItem(offer: .init(request: RequestSpec(url: $0)), text: nil) }, title: nil) }
    }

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
    func showProgress(_ d: Download) { showCard(d, floating: false) }

    func updateLink(_ d: Download) {
        showProgress(d)
        cards[d.id]?.isUpdatingLink = true
    }

    private func showCard(_ d: Download, floating: Bool, takesKeyboard: Bool = true) {
        let key = "card-\(d.id)", state = cards[d.id] ?? CardState()
        cards[d.id] = state
        panel(key, title: d.isProvisional ? "New download" : d.record.name, floating: floating, takesKeyboard: takesKeyboard) { DownloadCard(d: d, center: self.center, windows: self, state: state) }
        onClose[key] = { [unowned self] in
            cards[d.id] = nil
            // Closing the question means no. Closing anything later only hides it.
            if d.isProvisional { center.remove([d], deleteFiles: false) }
        }
    }

    /// The question has been answered: the same window now shows progress.
    /// - Parameter picking: only these files out of a ZIP.
    func accept(_ d: Download, name: String, folder: URL, later: Bool, queue: String = Queue.main, picking: [ZipIndex.Entry]? = nil, files: [String]? = nil) {
        if let picking { center.confirm(d, picking: picking, folder: folder, later: later, queue: queue) }
        else { center.confirm(d, name: name, folder: folder, later: later, queue: queue, files: files) }
        guard !later, center.settings.showProgressWindow || d.status == .finished, let w = open["card-\(d.id)"] as? NSPanel else { return closeCard(d) }
        w.title = d.record.name
        w.isFloatingPanel = false
        w.level = .normal
        w.styleMask.insert(.miniaturizable)
    }

    func closeCard(_ d: Download) { close("card-\(d.id)") }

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

    func failed(_ d: Download) {
        // An open card already shows what went wrong. Otherwise open one, unless it is one of a batch.
        if open["card-\(d.id)"] == nil, !d.record.inQueue, !d.isProvisional, !isInFinder(d), center.settings.showProgressWindow { showProgress(d) }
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
        let what = switch action { case .sleep: "put this Mac to sleep"; case .shutDown: "shut this Mac down"; default: "quit" }
        panel("power", title: "Downloads finished") { CountdownView(message: "Nothing is downloading any more. Downpour will \(what) in", countdown: new) }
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
    /// For the tests: does something in the window about a page, and says what it shows.
    func tryFinder(on page: String?, _ action: String?) -> [String: Any] {
        guard let (key, model) = finders.first(where: { $0.value.page?.absoluteString == page }) else { return ["windows": finders.count] }
        switch action {
        case "select all": model.tickAll()
        case "download": model.download(model.picked, .inTurn)
        case "stop": model.stop()
        case "look again": model.lookAgain()
        case "tick last": if let id = model.shown.last { model.setTicked(id, true) }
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

    private func panel<V: View>(_ key: String, title: String, floating: Bool = true, takesKeyboard: Bool = true, @ViewBuilder _ content: () -> V) {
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
            place(p)
        }
        if Trace.isOn { return Trace.note("panel \(title)") }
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

    /// Centred on the screen being used, stepping down and right when there are several.
    private func place(_ w: NSWindow) {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return w.center() }
        w.layoutIfNeeded()
        let others = open.values.filter { $0 is FloatingPanel && $0 !== w && $0.isVisible }.count
        let step = CGFloat(others % 8) * 24
        w.setFrameOrigin(NSPoint(x: area.midX - w.frame.width / 2 + step, y: area.midY - w.frame.height / 2 + area.height * 0.08 - step))
    }

    private func watched<V: View>(_ key: String, _ content: V) -> Watched<V> {
        let sight = Sight()
        sights[key] = sight
        return Watched(sight: sight, content: content)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { lookAround() }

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

import Accessibility
import AppKit
import DownpourCore
import Observation

/// Leads somebody from a browser that knows nothing of Downpour to one in which a click on a download has just come here.
@MainActor @Observable
final class SetupModel {
    enum Stage: Equatable {
        /// What this is about, and the way to the right page.
        case start
        /// What there is to do on that page.
        case steps
        /// Downpour hears from the browser.
        case connected
        /// A page with a file on it is open, for trying it out.
        case trying
        /// The browser has saved that file by itself.
        case kept
        /// Nothing more to do.
        case finished
    }

    let link: BrowserLink
    @ObservationIgnored private let center: DownloadCenter
    private(set) var installed: [Browsers.Browser] = []
    /// The browser that this is about at the moment.
    private(set) var id: String?
    private var stages: [String: Stage] = [:]
    /// Those that have been connected since the window was opened. If they are closed after that, nobody has to be told.
    private var done = Set<String>()
    /// Of these, the ones that weren't when it was opened.
    private var fresh = Set<String>()
    /// Those that are open at the moment.
    private var running = Set<String>()
    /// Where the folder was let go over the page, but nothing has come of it.
    private var lost = Set<String>()
    /// Whether a click on a download has come here, in any of them.
    private(set) var isTried = false

    /// The page is being made, which can take a second.
    private(set) var isPreparing = false
    private(set) var hasNoPage = false
    /// One for each browser.
    @ObservationIgnored private var tests: [String: (page: TryOut, address: URL)] = [:]
    @ObservationIgnored private var isOver = false
    /// Tests have a browser of their own, or none. That of whoever is at this Mac is none of their business.
    private static var isTest: Bool { Trace.isOn || Snapshots.isRunning }
    /// How many pages there would have been.
    @ObservationIgnored private(set) var opened = 0
    /// What Downpour had heard of before the window was opened.
    @ObservationIgnored private let old: Set<String>

    init(link: BrowserLink, center: DownloadCenter) {
        (self.link, self.center, old) = (link, center, link.known)
        look()
        let wrong = installed.first { needsNewAddOn($0) || isStray($0) }, new = installed.filter { !hasCheck($0) }, usual = installed.first { $0.id == Browsers.usual?.id }
        id = (wrong ?? (usual.map(new.contains) == true ? usual : nil) ?? new.first ?? usual ?? installed.first)?.id
        done = Set(installed.filter(isConnected).map(\.id))
    }

    // MARK: - How things are

    var browser: Browsers.Browser? { installed.first { $0.id == id } }
    func isConnected(_ b: Browsers.Browser) -> Bool { link.hears(b, among: link.names) && !needsNewAddOn(b) && !isStray(b) }
    func needsNewAddOn(_ b: Browsers.Browser) -> Bool { link.hears(b, among: link.needNewAddOn) }
    func isStray(_ b: Browsers.Browser) -> Bool { link.hears(b, among: link.strayNames) }
    /// It has been connected on some day, and is closed. It will say so once it is open.
    func isAsleep(_ b: Browsers.Browser) -> Bool { isKnown(b) && !running.contains(b.id) }
    /// It has been connected on some day, and says nothing although it is open. So somebody has taken the extension out, or switched it off.
    func isSilent(_ b: Browsers.Browser) -> Bool { isKnown(b) && running.contains(b.id) }
    /// It has been connected on some day, and isn't now.
    func isKnown(_ b: Browsers.Browser) -> Bool { link.hears(b, among: link.known) && !link.hears(b, among: link.names) && !done.contains(b.id) }
    private func isThere(_ b: Browsers.Browser) -> Bool { !needsNewAddOn(b) && !isStray(b) && (isConnected(b) || done.contains(b.id)) }
    func hasCheck(_ b: Browsers.Browser) -> Bool { isThere(b) || isAsleep(b) }

    var stage: Stage {
        guard let b = browser else { return .start }
        // An add-on that everybody may have doesn't need any page to be open.
        let at = stages[b.id] ?? (b.family == .firefox && (Browsers.hasSignedAddOn || needsNewAddOn(b)) ? .steps : .start)
        guard isThere(b) else { return at == .start ? .start : .steps }
        return at == .start || at == .steps ? .connected : at
    }
    /// As long as there is something to do in the browser, the window has to stay in view, above that.
    var isBusy: Bool {
        guard let b = browser else { return false }
        switch stage {
        case .start: return !isAsleep(b)
        case .connected: return fresh.contains(b.id)
        case .steps, .trying, .kept: return true
        case .finished: return false
        }
    }
    var isLost: Bool { stage == .steps && id.map(lost.contains) == true }
    /// Another one that could be connected as well.
    var next: Browsers.Browser? { installed.first { $0.id != id && !hasCheck($0) } }
    /// Why a browser may have kept the file for trying out.
    enum Reason { case isSwitchedOff, isLeftOut, unknown }
    var reason: Reason {
        let s = center.settings, isLeftOut = s.captureMinimum > id.flatMap { tests[$0]?.page.size } ?? 0 || s.skipExtensions.contains((TryOut.name as NSString).pathExtension) || s.skipHosts.contains("127.0.0.1")
        return !s.captureOn ? .isSwitchedOff : isLeftOut ? .isLeftOut : .unknown
    }

    // MARK: - What somebody does

    func choose(_ b: Browsers.Browser) { id = b.id; hasNoPage = false }

    /// Opens the page about extensions, or for Firefox the settings that nobody finds by themselves. Browsers don't always let others open these, so the
    /// address is ready to be pasted.
    func openPage() {
        guard let b = browser else { return }
        let page = b.family == .chromium ? "chrome://extensions" : "about:config"
        Clipboard.put(b.family == .chromium ? page : "xpinstall.signatures.required")
        show(page)
        stages[b.id] = .steps
        lost.remove(b.id)
    }
    func openBrowser() { if let b = browser, !Self.isTest { NSWorkspace.shared.openApplication(at: b.app, configuration: NSWorkspace.OpenConfiguration()) } }
    private func show(_ page: String, in id: String? = nil) {
        opened += 1
        guard let url = URL(string: page), let b = installed.first(where: { $0.id == id ?? self.id }), !Self.isTest else { return }
        NSWorkspace.shared.open([url], withApplicationAt: b.app, configuration: NSWorkspace.OpenConfiguration())
    }

    /// The folder was let go somewhere. - Parameter isTaken: whether there was anybody who wanted it.
    func dropped(isTaken: Bool) {
        guard isTaken, let id else { return }
        lost.remove(id)
        Task {
            // It takes the browser about a second to load the extension, and that a moment to say hello.
            try? await Task.sleep(for: .seconds(Trace.isOn ? 1 : 6))
            if let b = installed.first(where: { $0.id == id }), !isThere(b) { lost.insert(id) }
        }
    }

    // MARK: - What happens meanwhile

    /// Downpour hears from other browsers than a moment ago, or knows more about one.
    func heard() {
        let new = installed.filter { isConnected($0) && !done.contains($0.id) }
        done.formUnion(new.map(\.id)); fresh.formUnion(new.map(\.id))
        // They say hello first, and only then where they come from. Such a one has to be taken out of the browser, which doesn't make it connected.
        for b in installed where needsNewAddOn(b) || isStray(b) { done.remove(b.id); fresh.remove(b.id) }
        // Whoever can't see it change is in the browser, too.
        for b in new where done.contains(b.id) { AccessibilityNotification.Announcement("\(b.name) is connected to Downpour").post() }
        // They have opened the page in another browser than the one that was chosen here. One that was only opened is no reason to go there.
        if let b = browser, !isThere(b), let other = new.first(where: { !link.hears($0, among: old) }) { id = other.id }
    }

    /// Finds out which browsers there are, and which are open.
    func look() {
        installed = Browsers.installed
        if browser == nil { id = installed.first?.id }
        running = Self.isTest ? [] : Set(installed.map(\.id).filter { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty })
    }
    /// One has just been opened. If it has the extension, that says so in a moment. And if there was none, it may be the first.
    func lookLater() {
        Task {
            try? await Task.sleep(for: .seconds(8))
            if installed.isEmpty { link.problems = Browsers.register() }
            look()
        }
    }

    // MARK: - Trying it out

    func tryIt() {
        guard let b = browser, !isPreparing else { return }
        if let test = tests[b.id] { stages[b.id] = .trying; return show(test.address.absoluteString) }
        (isPreparing, hasNoPage) = (true, false)
        Task {
            let made = await TryOut.open { [weak self] in Task { @MainActor in self?.fetched(in: b.id) } } onEnd: { [weak self] in Task { @MainActor in self?.tests[b.id] = nil } }
            isPreparing = false
            guard let (page, address) = made else { hasNoPage = true; return }
            // Somebody has closed the window meanwhile.
            guard !isOver else { return page.close() }
            tests[b.id] = (page, address)
            stages[b.id] = .trying
            show(address.absoluteString, in: b.id)
        }
    }
    /// For the tests, which open it themselves.
    var address: URL? { id.flatMap { tests[$0]?.address } }

    /// Downpour has taken a download over from a browser, which may be the one from that page.
    func took(_ url: URL) {
        guard let id = tests.first(where: { url.absoluteString.hasPrefix($0.value.address.absoluteString) })?.key else { return }
        isTried = true
        if stages[id] == .trying || stages[id] == .kept { stages[id] = .finished }
    }

    /// Somebody fetches the file. If it is the browser, and the extension doesn't ask in a moment, it has kept it for itself.
    private func fetched(in id: String) {
        Task {
            try? await Task.sleep(for: .seconds(Trace.isOn ? 1.5 : 4))
            if stages[id] == .trying { stages[id] = .kept }
        }
    }

    func switchOn() { center.settings.captureOn = true }
    func finish() { if let id { stages[id] = .finished } }
    /// The window is gone.
    func end() { isOver = true; tests.values.forEach { $0.page.close() }; tests = [:] }

    /// For pictures of what there is to see on the way.
    func pretend(_ stage: Stage, in b: Browsers.Browser? = nil, isLost: Bool = false, isDone: Bool = false) {
        if let b { id = b.id }
        guard let id else { return }
        stages[id] = stage
        if isLost { lost.insert(id) } else { lost.remove(id) }
        if isDone { done.insert(id) } else { done.remove(id) }
    }
}

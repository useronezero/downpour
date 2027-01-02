import AppKit
import DownpourCore
import Observation

enum Browsers {
    /// Who the helper may talk to. The first is fixed by the "key" in the extension's manifest. A copy that is
    /// installed from a web store gets a number of its own, which has to be added here.
    static let extensionIDs = ["fnheghheckheihongclbiippiplcicoc"]
    static let firefoxID = "downpour@useronezero.github.io"
    static let hostName = "io.github.useronezero.downpour"

    enum Family { case chromium, firefox }

    struct Browser: Identifiable, Hashable {
        var name: String
        var id: String // bundle identifier
        var family: Family
        /// Folders inside Application Support that it may look in for helpers.
        var data: [String]
        var app: URL
    }

    private static let chromium: [(name: String, id: String, data: String)] = [
        ("Chrome", "com.google.Chrome", "Google/Chrome"), ("Brave", "com.brave.Browser", "BraveSoftware/Brave-Browser"), ("Edge", "com.microsoft.edgemac", "Microsoft Edge"),
        ("Arc", "company.thebrowser.Browser", "Arc/User Data"), ("Dia", "company.thebrowser.dia", "Dia/User Data"), ("Comet", "ai.perplexity.comet", "Comet"),
        ("ChatGPT Atlas", "com.openai.atlas", "com.openai.atlas/browser-data/host"), ("Vivaldi", "com.vivaldi.Vivaldi", "Vivaldi"), ("Opera", "com.operasoftware.Opera", "com.operasoftware.Opera"),
        ("Opera GX", "com.operasoftware.OperaGX", "com.operasoftware.OperaGX"), ("Helium", "net.imput.helium", "net.imput.helium"), ("Yandex", "ru.yandex.desktop.yandex-browser", "Yandex/YandexBrowser"),
        ("Chrome Beta", "com.google.Chrome.beta", "Google/Chrome Beta"), ("Chrome Dev", "com.google.Chrome.dev", "Google/Chrome Dev"), ("Chrome Canary", "com.google.Chrome.canary", "Google/Chrome Canary"),
        ("Chromium", "org.chromium.Chromium", "Chromium"),
    ]

    /// Every browser on this Mac that Downpour can work with, the well-known ones first.
    @MainActor private(set) static var installed = find()

    /// The one that this Mac opens links in, whether Downpour can work with it or not.
    @MainActor static var usual = findUsual()
    @MainActor private static func findUsual() -> (id: String, name: String)? {
        var app = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["DOWNPOUR_USUAL"] { app = URL(fileURLWithPath: test) }
        #endif
        guard let app, let id = Bundle(url: app)?.bundleIdentifier else { return nil }
        return (id, app.deletingPathExtension().lastPathComponent)
    }
    /// Its name, if it can't be connected. Safari lets no extension near its downloads, and regular Firefox only takes those that Mozilla has signed.
    @MainActor static var outsider: String? {
        guard let usual, ["com.apple.Safari", "com.apple.SafariTechnologyPreview", "org.mozilla.firefox"].contains(usual.id), !installed.contains(where: { $0.id == usual.id }) else { return nil }
        return usual.name
    }

    @MainActor private static func find() -> [Browser] {
        let workspace = NSWorkspace.shared
        var list = chromium.compactMap { b in workspace.urlForApplication(withBundleIdentifier: b.id).map { Browser(name: b.name, id: b.id, family: .chromium, data: [b.data], app: $0) } }
        // New ones appear all the time, and most of them are Chrome underneath.
        for app in workspace.urlsForApplications(toOpen: URL(string: "https://example.com")!) {
            // One of Chrome's is only for programs that test websites.
            guard let bundle = Bundle(url: app), let id = bundle.bundleIdentifier, id != "com.google.chrome.for.testing", !list.contains(where: { $0.id == id }) else { continue }
            let name = app.deletingPathExtension().lastPathComponent
            if isFirefox(app) {
                // Regular Firefox only accepts extensions that Mozilla has signed.
                if hasSignedAddOn || !["org.mozilla.firefox"].contains(id) { list.append(Browser(name: name, id: id, family: .firefox, data: ["Mozilla", name], app: app)) }
            } else if isChromium(app) {
                let product = bundle.object(forInfoDictionaryKey: "CrProductDirName") as? String
                list.append(Browser(name: name, id: id, family: .chromium, data: [product, name, id].compactMap { $0 }, app: app))
            }
        }
        #if DEBUG
        // Other Macs have fewer, and tests have to know what happens there.
        if let few = ProcessInfo.processInfo.environment["DOWNPOUR_BROWSERS"]?.components(separatedBy: ",") { list.removeAll { !few.contains($0.name) } }
        #endif
        return list
    }

    private static func isFirefox(_ app: URL) -> Bool { FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Resources/browser/omni.ja").path) }
    private static func isChromium(_ app: URL) -> Bool {
        let frameworks = app.appendingPathComponent("Contents/Frameworks")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: frameworks.path)) ?? []
        // Apps made with Electron contain the same files, but have no extensions.
        return names.contains { $0.hasSuffix("Framework.framework") && !$0.hasPrefix("Electron") && FileManager.default.fileExists(atPath: frameworks.appendingPathComponent($0 + "/Resources/chrome_100_percent.pak").path) }
    }

    /// Where the extension lives once unpacked. Browsers load it from here on every start.
    static var extensionFolder: URL { DownloadCenter.defaultHome.appendingPathComponent("Downpour extension", isDirectory: true) }
    static var addOn: URL { DownloadCenter.defaultHome.appendingPathComponent("Downpour for Firefox.xpi") }
    /// True if this copy of the app comes with an add-on that every Firefox accepts.
    static var hasSignedAddOn: Bool { Bundle.main.object(forInfoDictionaryKey: "DownpourSignedAddOn") as? Bool == true }

    /// Tells each installed browser where to find the helper, and unpacks the extension. Runs at every
    /// launch, because the app may have been moved or updated. Returns the browsers where that didn't work.
    @MainActor @discardableResult
    static func register() -> Set<String> {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return [] }
        unpackExtension()
        placeHelper()
        // Tests run with their own home folder and must not touch the user's browsers.
        guard ProcessInfo.processInfo.environment["DOWNPOUR_HOME"] == nil else { return [] }
        installed = find()
        usual = findUsual()
        return register(in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0], installed)
    }

    @MainActor static func register(in support: URL, _ browsers: [Browser]) -> Set<String> {
        var problems = Set<String>()
        for b in browsers {
            var worked = false
            for (n, folder) in b.data.enumerated() {
                let place = support.appendingPathComponent(folder)
                // Only the first is certain. The others count if the browser has made them.
                guard n == 0 || FileManager.default.fileExists(atPath: place.path) else { continue }
                do { try writeManifest(to: place.appendingPathComponent("NativeMessagingHosts"), for: b.family); worked = true } catch {}
            }
            if !worked { problems.insert(b.id) }
        }
        // Brave, Helium and others built on Chrome only look in Chrome's own folder.
        if browsers.contains(where: { $0.family == .chromium }) { try? writeManifest(to: support.appendingPathComponent("Google/Chrome/NativeMessagingHosts"), for: .chromium) }
        return problems
    }

    static func writeManifest(to folder: URL, for family: Family) throws {
        var manifest: [String: Any] = [
            "name": hostName, "description": "Passes downloads to Downpour", "type": "stdio",
            "path": helper.path,
        ]
        switch family {
        case .chromium: manifest["allowed_origins"] = extensionIDs.map { "chrome-extension://\($0)/" }
        case .firefox: manifest["allowed_extensions"] = [firefoxID]
        }
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let file = folder.appendingPathComponent(hostName + ".json")
        if (try? Data(contentsOf: file)) == data { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }

    /// The helper that browsers start. This copy stays in place when the app is moved or replaced. Being
    /// written anew, it also lacks the mark of a downloaded file, about which macOS would ask once more, at a
    /// moment when nobody expects it.
    static var helper: URL { DownloadCenter.defaultHome.appendingPathComponent("downpour-host") }

    private static func placeHelper() {
        let app = Bundle.main.bundleURL
        try? app.path.write(to: DownloadCenter.defaultHome.appendingPathComponent("app-path"), atomically: true, encoding: .utf8)
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/MacOS/downpour-host")) else { return }
        if (try? Data(contentsOf: helper)) != data { try? data.write(to: helper, options: .atomic) }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
    }

    /// The one that browsers load, which this app has put into their folder. What is inside the app can be a newer one already, if somebody has replaced
    /// it while it is open. Browsers only get that once it has been opened again.
    static var bundledVersion: String? { version(of: extensionFolder) ?? Bundle.main.url(forResource: "Extension", withExtension: nil).flatMap(version) }

    private static func version(of folder: URL) -> String? { said("version", in: folder) }
    /// What an extension says about itself.
    private static func said(_ name: String, in folder: URL, file: String = "manifest.json") -> String? {
        (try? Data(contentsOf: folder.appendingPathComponent(file))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?[name] as? String
    }

    /// Only folders that are kept up to date have this in them. The extension tells us what it has found, so that a copy from elsewhere is noticed.
    static var mark: String? { said("id", in: extensionFolder, file: "folder.json") }
    private static func leaveMark(_ id: String) { try? JSONEncoder().encode(["id": id]).write(to: extensionFolder.appendingPathComponent("folder.json"), options: .atomic) }

    private static func unpackExtension() {
        let fm = FileManager.default
        if let bundled = Bundle.main.url(forResource: "Downpour", withExtension: "xpi"), !fm.contentsEqual(atPath: bundled.path, andPath: addOn.path) {
            try? fm.removeItem(at: addOn)
            try? fm.copyItem(at: bundled, to: addOn)
        }
        guard let bundled = Bundle.main.url(forResource: "Extension", withExtension: nil) else { return }
        if version(of: bundled) != version(of: extensionFolder) { try? renew(extensionFolder, from: bundled) }
        if mark?.isEmpty ?? true { leaveMark(UUID().uuidString) }
        for copy in copies(of: bundled) where version(of: copy) != version(of: bundled) || said("id", in: copy, file: "folder.json") != mark { try? renew(copy, from: bundled) }
    }

    /// Up to 1.2.1, whoever dragged the folder onto a browser gave it a copy, which macOS had made among the caches. The browser goes on with that one, and nobody
    /// can tell it to take the real one. So these are kept up to date as well.
    private static func copies(of bundled: URL) -> [URL] {
        let fm = FileManager.default
        // Not what a link leads to, which could be anywhere.
        func inside(_ folder: URL) -> [URL] { ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { (try? fm.destinationOfSymbolicLink(atPath: $0.path)) == nil } }
        guard let key = said("key", in: bundled) else { return [] }
        // Tests have caches of their own. Those of the user are none of their business.
        let isTest = ProcessInfo.processInfo.environment["DOWNPOUR_HOME"] != nil
        let caches = isTest ? [DownloadCenter.defaultHome.appendingPathComponent("Caches")] : fm.urls(for: .cachesDirectory, in: .userDomainMask) + [fm.temporaryDirectory]
        return caches.flatMap(inside).filter { $0.lastPathComponent.hasPrefix("com.apple.SwiftUI.") }.flatMap(inside).filter { said("key", in: $0) == key }
    }

    /// Replaces the contents and keeps the folder, since browsers remember the folder. The manifest comes last. If this is cut short, it still says the
    /// old version, and the next start does it again.
    private static func renew(_ folder: URL, from new: URL) throws {
        let fm = FileManager.default, known = mark
        func isFile(_ path: String) -> Bool { var isFolder: ObjCBool = false; return fm.fileExists(atPath: new.appendingPathComponent(path).path, isDirectory: &isFolder) && !isFolder.boolValue }
        let files = try fm.subpathsOfDirectory(atPath: new.path).filter(isFile), last = "manifest.json"
        for path in files.filter({ $0 != last }) + [last] {
            let target = folder.appendingPathComponent(path), data = try known.flatMap { path == "folder.json" ? try JSONEncoder().encode(["id": $0]) : nil } ?? Data(contentsOf: new.appendingPathComponent(path))
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
        }
        for old in try fm.subpathsOfDirectory(atPath: folder.path) where !files.contains(where: { $0 == old || $0.hasPrefix(old + "/") }) { try? fm.removeItem(at: folder.appendingPathComponent(old)) }
    }
}

/// Talks to the browser extension.
@MainActor @Observable
final class BrowserLink {
    private(set) var clients: [SocketServer.Client: String] = [:]
    var names: [String] { Set(clients.values).sorted() }
    /// Whether there has been any, on whatever day. That none is there now only means that it is closed.
    private(set) var everConnected: Bool
    /// All that Downpour has heard from on any day, and that had the right extension then.
    private(set) var known = Set(UserDefaults.own.stringArray(forKey: "knownBrowsers") ?? [])
    private func know(_ name: String, _ isRight: Bool) {
        guard known.contains(name) != isRight else { return }
        if isRight { known.insert(name) } else { known.remove(name) }
        UserDefaults.own.set(known.sorted(), forKey: "knownBrowsers")
    }
    /// Whether one of these names is that of the browser. The helper takes the name of the app, and the extension what the browser calls itself.
    func hears(_ b: Browsers.Browser, among names: some Collection<String>) -> Bool { names.contains(b.name) || names.contains(b.app.deletingPathExtension().lastPathComponent) }
    /// Browsers that macOS keeps Downpour away from.
    var problems = Set<String>()
    /// Firefox keeps a copy of its own of the add-on, which only the user can replace. In these it is from another version of the app.
    private(set) var needNewAddOn = Set<String>()
    /// Those that have loaded the extension from another folder than the one that is kept up to date, and in which browser they are.
    private var strays: [SocketServer.Client: String] = [:]
    var strayNames: [String] { Set(strays.values).sorted() }

    @ObservationIgnored private let center: DownloadCenter
    @ObservationIgnored private let windows: WindowManager
    @ObservationIgnored private var server: SocketServer?
    @ObservationIgnored private let marker = DownloadCenter.defaultHome.appendingPathComponent("browser-connected")

    /// The browser keeps its own copy of a download going until we confirm that ours works.
    private struct Question { let key = UUID(); var client: SocketServer.Client; var id: Any; var url: URL; var mime: String?; var size: Int64?; var isFreshLink = false, isFirst = false }
    @ObservationIgnored private var questions: [UUID: Question] = [:]
    /// Links that turned out not to be for the download that waits for a new one.
    @ObservationIgnored private var strangers: Set<URL> = []
    /// What to do with a link that was tried for an old download, if it doesn't lead to the same file.
    @ObservationIgnored private var otherwise: [UUID: () -> Void] = [:]
    /// The browser sends what it comes across on a page in several messages, which have a key in common. These are the
    /// windows they are for. One that has been closed isn't opened again.
    private struct Search { weak var model: FinderModel? }
    @ObservationIgnored private var searches: [String: Search] = [:]
    /// Extensions of another version than the one in this app, and when they have last said something.
    @ObservationIgnored private var outdated: [SocketServer.Client: Date] = [:]

    init(center: DownloadCenter, windows: WindowManager) {
        self.center = center; self.windows = windows
        everConnected = FileManager.default.fileExists(atPath: marker.path)
    }

    /// What somebody has to do so that downloads come here, and why. Nil if there is nothing.
    var toDo: (what: String, why: String)? {
        if !everConnected { return ("Connect a browser", "Add the extension, so downloads come here by themselves") }
        if !needNewAddOn.isEmpty { return ("New add-on for Firefox", "\(needNewAddOn.sorted().formatted()) still has the one from another version of Downpour") }
        return strayNames.first.map { ("New extension for \($0)", "\(strayNames.formatted()) uses a copy of the extension that gets no updates") }
    }

    /// The browser in which a click on a download comes here: the usual one if Downpour hears from it, otherwise another. Nil if it hears from none.
    var listener: (browser: Browsers.Browser, isUsual: Bool)? {
        let names = names, heard = Browsers.installed.filter { names.contains($0.name) || names.contains($0.app.deletingPathExtension().lastPathComponent) }
        let usual = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!).flatMap { Bundle(url: $0)?.bundleIdentifier }
        return heard.first { $0.id == usual }.map { ($0, true) } ?? heard.first.map { ($0, false) }
    }

    /// False if another copy of the app is already running.
    func start() -> Bool {
        server = SocketServer { [weak self] client, message in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(message, from: client) } }
        } onClose: { [weak self] client in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.forget(client) } }
        }
        return server != nil
    }

    private func forget(_ client: SocketServer.Client) { clients[client] = nil; outdated[client] = nil; strays[client] = nil }

    func stop() { server?.stop() }
    func sendSettings() { server?.broadcast(settingsMessage("settings")) }

    private func settingsMessage(_ type: String, saysVersion: Bool = true) -> [String: Any] {
        let s = center.settings
        return ["type": type, "captureOn": s.captureOn, "captureVideo": s.captureVideo, "captureMinimum": s.captureMinimum, "skipHosts": s.skipHosts,
                "skipExtensions": s.skipExtensions, "extensionVersion": saysVersion ? Browsers.bundledVersion ?? "" : "",
                // Links that a service can do something with. Ordinary pages at those sites are left alone.
                "serviceHosts": s.catchesHosts ? center.desk.domains : [], "takesTorrents": center.desk.isOpen]
    }

    /// After an update of the app, the browser goes on with the extension that it has, until that hears of the new version. Then it
    /// loads the files anew at once, and forgets what it was about to do. The click that has brought it here would go to the browser,
    /// and come back as a second download of the same file. So it only hears of it after it has said nothing for longer than it ever
    /// waits for an answer.
    private func renewOnceQuiet(_ client: SocketServer.Client) {
        guard outdated[client] != nil else { return }
        let now = Date()
        outdated[client] = now
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.quietTime) { [weak self] in MainActor.assumeIsolated {
            guard let self, self.outdated[client] == now else { return }
            self.outdated[client] = nil
            client.send(self.settingsMessage("welcome"))
            // One from the right folder begins anew at once, and has another connection then. One from elsewhere has tried that in vain.
            DispatchQueue.main.asyncAfter(deadline: .now() + min(10, Self.quietTime)) { [weak self] in MainActor.assumeIsolated {
                if let self, let name = self.clients[client], !self.needNewAddOn.contains(name) { self.strays[client] = name; self.know(name, false) }
            } }
        } }
    }
    private static let quietTime: TimeInterval = {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["DOWNPOUR_QUIET"].flatMap(TimeInterval.init) { return test }
        #endif
        return 60
    }()

    // MARK: - Messages

    private func received(_ m: [String: Any], from client: SocketServer.Client) {
        defer { renewOnceQuiet(client) }
        switch m["type"] as? String {
        case "hello":
            clients[client] = m["browser"] as? String ?? "browser"
            everConnected = true
            FileManager.default.createFile(atPath: marker.path, contents: nil)
            let isOther = m["version"] as? String != Browsers.bundledVersion, name = clients[client]!
            outdated[client] = isOther ? Date() : nil
            if isOther, Browsers.installed.contains(where: { $0.family == .firefox && $0.name == name }) { needNewAddOn.insert(name) } else { needNewAddOn.remove(name) }
            know(name, !needNewAddOn.contains(name))
            client.send(settingsMessage("welcome", saysVersion: !isOther))
        case "folder": if let mark = Browsers.mark, let name = clients[client] { let isRight = m["mark"] as? String == mark; strays[client] = isRight ? nil : name; know(name, isRight) }
        case "show": windows.showMain()
        case "download": return takeOver(m, client)
        case "add":
            // Chosen from the right-click menu, so problems are shown rather than handed back.
            if let request = request(m), MediaInspector.isVideoPage(request.url) { windows.showVideo(on: request.url) }
            else if let request = request(m) {
                let offer = DownloadCenter.Offer(request: request, name: m["name"] as? String, page: page(m))
                take(offer, continuing: center.claimFreshLink(offer))
            }
        case "magnet":
            guard let text = m["url"] as? String, text.utf8.count < 32_768, let url = Links.url(text), url.isMagnet, center.desk.isOpen else { return client.send(["type": "answer", "id": m["id"] ?? NSNull(), "taken": false]) }
            take(DownloadCenter.Offer(request: RequestSpec(url: url), page: page(m)), continuing: nil)
        case "inspect": return inspect(m, client)
        #if DEBUG
        // Lets the tests press these buttons.
        case "test-update":
            let updater = windows.updater
            updater.check()
            Task { while updater.state == .looking { try? await Task.sleep(for: .milliseconds(50)) }; updater.install(); while case .fetching = updater.state { try? await Task.sleep(for: .milliseconds(50)) }; Trace.note("update \(updater.state)") }
        case "test-look": windows.updater.check(quietly: true)
        case "test-show-update": Main.delegate.checkForUpdates()
        case "test-voices":
            Task { client.send(["type": "answer", "id": m["id"] ?? NSNull(), "says": await Snapshots.voices(in: windows.open[m["window"] as? String ?? ""]?.contentView, pressing: m["press"] as? String, within: 0.1), "state": "\(windows.updater.state)", "offered": windows.updater.offered ?? NSNull()]) }
            return
        case "test-quit": Power.quit()
        case "test-card": return client.send(["type": "answer", "id": m["id"] ?? NSNull()].merging(windows.tryCard(m["name"] as? String ?? "", m["do"] as? String, as: m["as"] as? String, in: (m["in"] as? String).map { URL(fileURLWithPath: $0) })) { $1 })
        case "test-finder": return client.send(["type": "answer", "id": m["id"] ?? NSNull()].merging(windows.tryFinder(on: m["page"] as? String, m["do"] as? String)) { $1 })
        case "test-browsers": return client.send(["type": "answer", "id": m["id"] ?? NSNull(), "names": names, "strays": strayNames, "mark": Browsers.mark ?? "", "toDo": toDo?.what ?? NSNull()])
        case "test-window": return client.send(["type": "answer", "id": m["id"] ?? NSNull()].merging(windows.describe(m["window"] as? String ?? "")) { $1 })
        case "test-setup": return client.send(["type": "answer", "id": m["id"] ?? NSNull()].merging(windows.trySetup(m["do"] as? String, m["name"] as? String)) { $1 })
        case "test-copied":
            center.settings.watchClipboard = m["watches"] as? Bool ?? false
            return client.send(["type": "answer", "id": m["id"] ?? NSNull(), "address": Clipboard.address(center) ?? NSNull()])
        case "test-add": return client.send(["type": "answer", "id": m["id"] ?? NSNull()].merging(windows.tryAdd(m["do"] as? String, m["text"] as? String)) { $1 })
        case "test-list": windows.main.test(m["do"] as? String, m["names"] as? [String] ?? [], in: (m["in"] as? String).map { URL(fileURLWithPath: $0) })
        case "test-message": Main.delegate.answer(center.visible.first { $0.record.name == m["name"] as? String }?.id)
        case "test-await": center.downloads.filter { $0.record.error?.needsFreshLink == true }.forEach(center.awaitLink)
        case "test-engine":
            let engine = windows.engine
            Task { let new = await engine.update(); Trace.note("engine \(engine.version ?? "-") \(new)") }
        #endif
        case "find": if !find(m) { return client.send(["type": "answer", "id": m["id"] ?? NSNull(), "taken": false]) }
        case "site": if let request = request(m) { windows.showGrab(start: request.url.absoluteString, spec: request) }
        case "grab": grab(m)
        case "links": chooseLinks(m)
        case "settings":
            var s = center.settings
            if let on = m["captureOn"] as? Bool { s.captureOn = on }
            if let on = m["captureVideo"] as? Bool { s.captureVideo = on }
            if let host = m["skipHost"] as? String, !s.skipHosts.contains(host) { s.skipHosts.append(host) }
            if let host = m["unskipHost"] as? String { s.skipHosts.removeAll { $0 == host } }
            center.settings = s
        default: break
        }
        // Tells the browser that the message has arrived. Without this, it does things itself.
        if let id = m["id"] { client.send(["type": "answer", "id": id, "taken": true]) }
    }

    private func request(_ m: [String: Any], url: String? = nil) -> RequestSpec? {
        guard let text = url ?? m["url"] as? String, let url = Links.url(text), Links.schemes.contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        let cookies = (m["cookies"] as? [[String: Any]] ?? []).compactMap { c -> BrowserCookie? in
            guard let name = c["name"] as? String, let value = c["value"] as? String, let domain = c["domain"] as? String else { return nil }
            return BrowserCookie(name: name, value: value, domain: domain, path: c["path"] as? String ?? "/", secure: c["secure"] as? Bool ?? false, hostOnly: c["hostOnly"] as? Bool ?? true)
        }
        // What the browser has sent itself is right as it is. The page something was chosen from is not meant for
        // every server in full.
        let from = m["referrer"] as? String, referrer = m["exact"] as? Bool == true ? from : from.flatMap { Links.url($0) }.flatMap { RequestSpec.referrer(from: $0, to: url) }
        var r = RequestSpec(url: url, referrer: referrer, userAgent: m["userAgent"] as? String, headers: m["headers"] as? [String: String] ?? [:], cookies: cookies)
        r.others = (m["keys"] as? [[String: Any]] ?? []).prefix(20).compactMap { k in web(k["url"]).map { .init(url: $0, headers: k["headers"] as? [String: String] ?? [:]) } }
        return r
    }

    private func page(_ m: [String: Any]) -> URL? { web(m["page"]) }
    private func web(_ v: Any?) -> URL? {
        guard let text = v as? String, text.utf8.count <= 16_384, let url = Links.url(text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }
    private func number(_ v: Any?) -> Int64? { (v as? NSNumber).map(\.int64Value).flatMap { $0 > 0 ? $0 : nil } }

    // MARK: Taking over a download

    private func takeOver(_ m: [String: Any], _ client: SocketServer.Client) {
        // Nobody has clicked on this many files without answering any of the questions. That's a page having its way, and
        // the browser knows how to deal with those.
        guard let id = m["id"], let request = request(m), center.downloads.filter(\.isProvisional).count < 15 else { return client.send(["type": "answer", "id": m["id"] ?? NSNull(), "taken": false]) }
        var offer = DownloadCenter.Offer(request: request, name: m["name"] as? String, size: number(m["size"]), page: page(m))
        let isFirst = m["isFirst"] as? Bool == true
        // What the browser is about to save already is there for the taking.
        offer.mayUseService = isFirst
        if m["isHosted"] as? Bool == true, center.desk.services(for: request.url).isEmpty { return client.send(["type": "answer", "id": id, "taken": false, "kind": "page"]) }
        let fresh = strangers.contains(request.url) ? nil : center.claimFreshLink(offer), d = fresh ?? center.add(offer, provisional: true)
        if fresh == nil, case .service = d.record.source {
            // A service has it, perhaps after a while. The browser would only show a page about it.
            client.send(["type": "answer", "id": id, "taken": true])
            center.begin(d)
            return present(d)
        }
        let question = Question(client: client, id: id, url: request.url, mime: m["mime"] as? String, size: offer.size, isFreshLink: fresh != nil, isFirst: isFirst)
        questions[d.id] = question
        if fresh != nil { windows.showRenewed(d) } else { center.begin(d) }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.patience(isFirst)) { [weak self] in MainActor.assumeIsolated {
            // By then, the same download can have been offered another link, which has as much time.
            if let self, self.questions[d.id]?.key == question.key { self.decline(d, "The server didn’t answer in time.", .late) }
        } }
    }

    /// The browser won't wait for ever before asking its own questions. If it hasn't started yet, there is more time.
    private static func patience(_ isFirst: Bool) -> TimeInterval {
        #if DEBUG
        if isFirst, let test = ProcessInfo.processInfo.environment["DOWNPOUR_PATIENCE"].flatMap(TimeInterval.init) { return test }
        #endif
        return isFirst ? 15 : 11
    }

    /// The engine reached the server. Is it really the file the browser was about to save?
    func ready(_ d: Download, _ info: ResourceInfo) {
        otherwise[d.id] = nil
        guard let q = questions[d.id] else { return }
        // When in doubt, the browser keeps what it has: if ours turned out to be wrong, there would be nothing left.
        let got = Self.vagueness(of: info.mime), isShort = info.total ?? 0 < 100_000
        if let expected = q.size, expected != info.total {
            let isMessage = got > Self.vagueness(of: q.mime)
            return decline(d, "The server sent something else.", isMessage ? .refused : .other, isStranger: !isMessage && info.total != nil)
        }
        if q.isFirst {
            // Nobody has seen the answer yet. A page is something for the browser, and so are a few words in place of a file.
            if got == 2 || got == 1 && isShort && !Self.texts.contains(d.record.request.url.pathExtension.lowercased()) { return decline(d, "The server sent a page instead of a file.", .page) }
        } else if got > Self.vagueness(of: q.mime) || got > 0 && q.size == nil && isShort {
            // Links that work once, or only with a login we don't have, usually lead to a web page or a message. Next to a
            // text of unknown size, only its length gives a message away.
            return decline(d, "The server sent a message instead of the file.", .refused)
        }
        questions[d.id] = nil
        q.client.send(["type": "answer", "id": q.id, "taken": true])
        windows.setup?.took(q.url)
        if !q.isFreshLink { present(d) }
    }

    private static let texts: Set = ["txt", "md", "csv", "tsv", "json", "xml", "log", "srt", "vtt"]
    /// 0 for a file, 1 for what could be a message as well, and 2 for a web page.
    private static func vagueness(of mime: String?) -> Int {
        switch mime?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "text/html", "application/xhtml+xml": return 2
        case "application/json", "application/problem+json", "application/xml", "text/xml", "text/plain": return 1
        default: return 0
        }
    }

    /// Returns true if the browser is still looking after this download, so nobody needs to be told.
    func failed(_ d: Download) -> Bool {
        if let fetch = otherwise.removeValue(forKey: d.id), d.record.error == .differentFile { fetch() }
        guard let q = questions[d.id] else { return false }
        if !q.isFreshLink, case .diskFull(let needed)? = d.record.error, needed > 1_000_000, q.size == nil || q.size == needed {
            // The browser would only notice when the disk is full to the brim. Somebody has to say where else it could go.
            questions[d.id] = nil
            q.client.send(["type": "answer", "id": q.id, "taken": true])
            windows.ask(about: d)
            return true
        }
        let isRefused = if case .http(let code)? = d.record.error { (400..<500).contains(code) } else { d.record.error?.needsFreshLink == true }
        decline(d, d.record.error?.message ?? "", d.record.error == .sentPage ? .page : isRefused ? .refused : .other, isStranger: d.record.error == .differentFile)
        return !q.isFreshLink
    }

    /// What the browser needs to know about it, to find its own way. `refused` is for what the server has given to the browser, but not to us.
    private enum Refusal: String { case page, late, refused, other }
    /// - Parameter isStranger: whether the link has turned out to lead to another file than the one that it was tried for.
    private func decline(_ d: Download, _ why: String, _ kind: Refusal = .other, isStranger: Bool = false) {
        guard let q = questions.removeValue(forKey: d.id) else { return }
        q.client.send(["type": "answer", "id": q.id, "taken": false, "why": why, "kind": kind.rawValue])
        // One that was waiting for a new link keeps what it has.
        if !q.isFreshLink { return center.remove([d], deleteFiles: false) }
        // The right link can still come. It can even be this one, once somebody has signed in, or when the browser asks for it itself. But if it leads to another
        // file, that is a download of its own if it is offered again.
        center.awaitLink(for: d)
        if isStranger { strangers.insert(q.url) }
    }

    private func present(_ d: Download) {
        if center.settings.askBeforeDownload { return windows.ask(about: d) }
        center.confirm(d, name: d.record.name, folder: d.record.folder, later: false)
        if d.status == .running, center.settings.showProgressWindow { windows.showProgress(d, takesKeyboard: false) }
    }

    // MARK: Video and links

    private func inspect(_ m: [String: Any], _ client: SocketServer.Client) {
        guard let id = m["id"], let request = request(m) else { return }
        let kind = m["kind"] as? String, proxy = center.settings.proxy, engine = windows.engine, noYouTube = m["noYouTube"] as? Bool == true
        // Pages can name anything as a playlist, so this has to know which one did.
        let page = page(m) ?? request.referrer.flatMap(URL.init(string:))
        Task {
            let offer = switch kind {
            case "page": await MediaInspector.inspectPage(request.url, as: request, leavesOutYouTube: noYouTube, proxy: proxy) { await engine.renew() }
            case "file": await MediaInspector.inspectFile(request, on: page, proxy: proxy, leavesOutYouTube: noYouTube)
            default: await MediaInspector.inspect(request, on: page, proxy: proxy, leavesOutYouTube: noYouTube)
            }
            let choices = (try? JSONEncoder().encode(offer.choices)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? []
            client.send(["type": "offer", "id": id, "title": offer.title ?? NSNull(), "choices": choices, "problem": offer.problem ?? NSNull(), "note": offer.note ?? NSNull(), "addresses": offer.addresses ?? NSNull(), "lasts": offer.seconds ?? NSNull()])
        }
    }

    private func grab(_ m: [String: Any]) {
        guard let json = m["choice"], let data = try? JSONSerialization.data(withJSONObject: json), let choice = try? JSONDecoder().decode(MediaChoice.self, from: data),
              // As the browser has written it. In the other one, a "[" has made "%2520" of "%20".
              let request = request(m, url: (json as? [String: Any])?["url"] as? String) else { return }
        let title = (m["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Video"
        // Slashes in a title are punctuation, not folders.
        let name = title.replacingOccurrences(of: "/", with: "-") + "." + choice.ext
        let offer = DownloadCenter.Offer(request: request, name: name, size: choice.size, source: choice.source, page: page(m))
        // An ordinary file can be what a download with a dead link is waiting for. Only that has nothing but its address to pass on.
        take(offer, continuing: center.claimStream(offer) ?? (choice.source == nil ? center.claimFreshLink(offer) : nil))
    }

    /// - Parameter old: one in the list that goes on with this.
    private func take(_ offer: DownloadCenter.Offer, continuing old: Download?) {
        let fetch = { [self] in
            let d = center.add(offer, provisional: true)
            center.begin(d)
            present(d)
        }
        guard let old else { return fetch() }
        // If it turns out to be something else, that something is what the user wanted.
        otherwise[old.id] = fetch
        windows.showRenewed(old)
    }

    /// Everything on a page. Returns false if there is no window for it, so the browser needn't go on.
    private func find(_ m: [String: Any]) -> Bool {
        guard let key = m["key"] as? String, !key.isEmpty, key.count <= 100, let request = request(m), web(m["url"]) != nil else { return false }
        let leads = (m["leads"] as? [Any] ?? []).prefix(5000).compactMap { ($0 as? [String: Any]).flatMap(lead) }, isAll = m["done"] as? Bool ?? true
        if let known = searches[key] {
            guard let model = known.model, windows.isOpen(model) else { return false }
            model.add(leads, cookies: request.cookies, isAll: isAll)
            return true
        }
        searches[key] = Search(model: windows.showFinder(on: request.url, title: (m["title"] as? String).map { String($0.prefix(300)) }, leads: leads, visitor: request, isAll: isAll, leavesOutYouTube: m["noYouTube"] as? Bool == true))
        return true
    }

    private func lead(_ l: [String: Any]) -> ContentFinder.Lead? {
        guard let url = web(l["url"]), let way = (l["way"] as? String).flatMap(ContentFinder.Lead.Way.init) else { return nil }
        let headers = (l["headers"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }.filter { $0.key.utf8.count + $0.value.utf8.count <= 8192 }.prefix(50)
        return .init(url: url, way: way, text: (l["text"] as? String).map { String($0.prefix(300)) }, headers: Dictionary(uniqueKeysWithValues: headers.map { ($0.key, $0.value) }), page: web(l["page"]), picture: web(l["picture"]))
    }

    private func chooseLinks(_ m: [String: Any]) {
        guard let list = m["links"] as? [[String: Any]] else { return }
        let items = list.compactMap { l -> LinkItem? in
            guard let url = l["url"] as? String, var r = request(m, url: url) else { return nil } // with the right referrer for each
            // Only keep the cookies this link could need.
            let host = "." + (r.url.host ?? "").lowercased()
            r.cookies = r.cookies.filter { host.hasSuffix("." + $0.domain.lowercased().trimmingPrefix(".")) }
            return LinkItem(offer: .init(request: r, page: page(m)), text: l["text"] as? String)
        }
        if !items.isEmpty { windows.showLinks(items, title: (m["title"] as? String).map { "Downloads on “\($0)”" }) }
    }
}

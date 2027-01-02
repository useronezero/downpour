import DownpourCore
import ServiceManagement
import SwiftUI

struct SettingsPane: View {
    enum Tab: CaseIterable, Hashable {
        case general, speed, folders, links, browser, queues, network
        var title: String { switch self { case .general: "General"; case .speed: "Speed"; case .folders: "Folders"; case .links: "Links"; case .browser: "Browser"; case .queues: "Queues"; case .network: "Network" } }
        var symbol: String { switch self { case .general: "gearshape"; case .speed: "speedometer"; case .folders: "folder"; case .links: "link"; case .browser: "globe"; case .queues: "list.bullet.rectangle"; case .network: "network" } }
        /// This window can't be made smaller by hand, so it may never be taller than the screen. What doesn't fit can be scrolled to.
        @MainActor func height(on screen: CGFloat = NSScreen.main?.visibleFrame.height ?? .infinity) -> CGFloat {
            let wish: CGFloat = switch self { case .general: 600; case .speed: 480; case .folders: 560; case .links: 600; case .browser: 590; case .queues: 540; case .network: 330 }
            return min(wish, screen - 100) // above it are the title and the tabs
        }
    }
    @Bindable var center: DownloadCenter
    let windows: WindowManager
    let tab: Tab

    var body: some View {
        Group {
            switch tab { case .general: general; case .speed: speed; case .folders: folders; case .links: LinksSettings(center: center, windows: windows); case .browser: browser; case .queues: QueueSettings(center: center); case .network: network }
        }
        .formStyle(.grouped)
        .tint(Palette.water)
        .frame(width: 560, height: tab.height())
    }

    private var general: some View {
        Form {
            Section("When a download starts") {
                Toggle("Ask where to save it", isOn: $center.settings.askBeforeDownload)
                Toggle("Show its progress window", isOn: $center.settings.showProgressWindow)
            }
            Section("Sleep") {
                Toggle(isOn: $center.settings.staysAwake) {
                    Text("Keep this Mac awake until everything is done")
                    Text("The screen can still turn off. On battery, this ends when 10% is left. Downloads that have been stuck for 4 hours don’t count.")
                }
                if LidHelper.hasLid {
                    Toggle(isOn: $center.settings.staysAwakeClosed) {
                        Text("Even with the lid closed")
                        Text(windows.lid.isRefused ? "This version of macOS doesn’t allow it." : "Only while it is plugged in.")
                    }
                    .disabled(!center.settings.staysAwake || windows.lid.isRefused)
                }
                Toggle(isOn: $center.settings.sleepsWhenDone) {
                    Text("Then put it to sleep")
                    Text("Once nobody has used it for 5 minutes, and no other app needs it.")
                }
            }
            Section("When a download finishes") {
                Toggle("Show it, ready to open", isOn: $center.settings.showCompleteWindow)
                Toggle("Play a sound", isOn: $center.settings.playSound)
                LabeledContent {
                    if center.settings.script != nil { Button("Remove") { center.settings.script = nil } }
                    Button("Choose…", action: chooseScript)
                } label: {
                    Text("Hand it to a program")
                    Text(center.settings.script.map { ($0 as NSString).lastPathComponent } ?? "Such as a virus scanner or your own script")
                }
            }
            Section {
                Picker(selection: $center.settings.deletesFiles) {
                    Text("Ask every time").tag(Bool?.none)
                    Text("Always").tag(Bool?.some(true))
                    Text("Never").tag(Bool?.some(false))
                } label: {
                    Text("When I delete a download, delete its file too")
                    Text("It goes to the Trash.")
                }
                Toggle("Continue unfinished downloads when Downpour opens", isOn: $center.settings.resumeAtLaunch)
                Toggle("Show in menu bar", isOn: $center.settings.showMenuBarIcon)
                Toggle("Open at login", isOn: Binding { SMAppService.mainApp.status == .enabled } set: { on in
                    if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
                })
                Toggle("Show a small window to drop links on", isOn: $center.settings.showDropTarget)
                Toggle("Tell me about new versions of Downpour", isOn: $center.settings.checkForUpdates)
            }
        }
    }

    private func chooseScript() {
        let p = NSOpenPanel()
        p.message = "Choose an app or a script. It gets every finished file."
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        guard p.runModal() == .OK, let u = p.url else { return }
        guard u.pathExtension == "app" || FileManager.default.isExecutableFile(atPath: u.path) else {
            let a = NSAlert()
            a.messageText = "“\(u.lastPathComponent)” isn’t a program"
            a.informativeText = "To use a script, make it executable first: chmod +x \(u.lastPathComponent)"
            a.runModal()
            return
        }
        center.settings.script = u.path
    }

    private var speed: some View {
        Form {
            Section {
                Picker("Connections for each download", selection: $center.settings.connections) { ForEach([1, 2, 4, 8, 12, 16, 24, 32], id: \.self) { Text("\($0)").tag($0) } }
            } footer: {
                Text("More connections are usually faster. If a server allows fewer, Downpour notices and uses what it can.").modifier(Footnote())
            }
            Section {
                ForEach($center.settings.sites) { $site in
                    HStack {
                        // By the time that somebody is done with it, it may have been removed.
                        PatientField(title: "Website", current: site.host, prompt: "example.com", others: center.settings) { [id = site.id] text in
                            if let i = center.settings.sites.firstIndex(where: { $0.id == id }) { center.settings.sites[i].host = Settings.websites(in: text).first ?? "" }
                        }
                        .labelsHidden()
                        Picker("Connections", selection: $site.connections) { ForEach([1, 2, 4, 8, 12, 16, 24, 32], id: \.self) { Text("\($0)").tag($0) } }.labelsHidden().fixedSize()
                        Button { center.settings.sites.removeAll { $0.id == site.id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Remove")
                    }
                }
                Button("Add website") { center.settings.sites.append(SiteRule(host: "", connections: 1)) }
            } header: { Text("A different number for some websites") }
            Section {
                Toggle("Limit total speed", isOn: $center.settings.limitOn)
                LabeledContent("Limit") {
                    HStack {
                        number("Limit in megabytes per second", Double(center.settings.limit) / 1_000_000, digits: 2, in: 0.01...1_000_000) { center.settings.limit = Int64($0 * 1_000_000) }
                            .labelsHidden().frame(width: 70).multilineTextAlignment(.trailing)
                        Text("MB/s")
                    }
                }
                .disabled(!center.settings.limitOn)
            }
            Section {
                Toggle("Limit how much is downloaded", isOn: $center.settings.quota.isOn)
                LabeledContent("At most") {
                    HStack {
                        number("Data limit in gigabytes", Double(center.settings.quota.bytes) / 1_000_000_000, digits: 3, in: 0.001...1_000_000) { center.settings.quota.bytes = Int64($0 * 1_000_000_000) }
                            .labelsHidden().frame(width: 60).multilineTextAlignment(.trailing)
                        Text("GB every")
                        number("Hours", Double(center.settings.quota.hours), digits: 0, in: 1...8760) { center.settings.quota.hours = Int($0) }.labelsHidden().frame(width: 40).multilineTextAlignment(.trailing)
                        Text("hours")
                    }
                }
                .disabled(!center.settings.quota.isOn)
            } footer: {
                Text(center.settings.quota.isOn ? "\(Words.size(center.dataUsed)) used so far. Downloads stop at the limit and go on by themselves later." : "For internet plans that slow down after a certain amount of data.").modifier(Footnote())
            }
        }
    }

    private var folders: some View {
        Form {
            Section {
                FolderRow(title: "Download folder", path: $center.settings.folder)
                Toggle("Sort downloads into a folder for each type", isOn: $center.settings.sortByCategory)
            }
            ForEach($center.settings.categories) { $c in
                if c.id != Category.other.id {
                    Section {
                        if !Category.defaults.contains(where: { $0.id == c.id }) {
                            LabeledContent("Name") {
                                HStack { TextField("Name of the type", text: $c.name).labelsHidden(); Button("Remove") { center.settings.categories.removeAll { $0.id == c.id } } }
                            }
                        }
                        FolderRow(title: "Folder", path: Binding { c.folder ?? center.settings.folder(for: c).path } set: { c.folder = $0 }, reset: c.folder == nil ? nil : { c.folder = nil })
                        LabeledContent("File types") {
                            TextField("File types", text: Binding { c.extensions.joined(separator: " ") } set: { c.extensions = $0.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }, axis: .vertical).labelsHidden()
                        }
                    } header: { Text(c.name) }
                }
            }
            Section {
                Button("Add type") { center.settings.categories.insert(Category(id: UUID().uuidString, name: "New type", symbol: "folder", extensions: []), at: 0) }
            } footer: { Text("Downloads go into the first type that knows their extension.").modifier(Footnote()) }
        }
    }

    private var browser: some View {
        Form {
            Section {
                LabeledContent(windows.browser?.names.isEmpty == false ? "Connected to \(windows.browser!.names.formatted())" : windows.browser?.everConnected == true ? "Connects by itself when your browser is open" : "No browser connected") { Button("Connect a browser…") { windows.showBrowserSetup() } }
                Toggle("Take over downloads from the browser", isOn: $center.settings.captureOn)
                Toggle("Show a download button on videos", isOn: $center.settings.captureVideo)
            } footer: {
                Text("Hold Option while clicking a link to let the browser download it instead.").modifier(Footnote())
            }
            Section("Leave to the browser") {
                LabeledContent("Files smaller than") {
                    HStack {
                        number("Smallest size in kilobytes", Double(center.settings.captureMinimum / 1000), digits: 0, in: 0...1_000_000_000) { center.settings.captureMinimum = Int64($0) * 1000 }.labelsHidden().frame(width: 70).multilineTextAlignment(.trailing)
                        Text("kB")
                    }
                }
                PatientField(title: "File types", current: center.settings.skipExtensions.joined(separator: " "), prompt: "None", others: center.settings) { center.settings.skipExtensions = Settings.types(in: $0) }
                PatientField(title: "Websites", current: center.settings.skipHosts.joined(separator: " "), prompt: "None", others: center.settings) { center.settings.skipHosts = Settings.websites(in: $0) }
            }
            Section {
                Toggle(isOn: $center.settings.updatesEngine) {
                    Text("Keep the video engine up to date")
                    Text("Sites like YouTube change often, and an old one soon stops working.")
                }
                LabeledContent(windows.engine.isUpdating ? "Looking for a newer version" : "yt-dlp\(windows.engine.version.map { " " + $0 } ?? "")") {
                    Button("Check now") { Task { await windows.engine.update() } }.disabled(windows.engine.isUpdating)
                }
            } header: { Text("Videos from YouTube and similar sites") }
        }
    }

    private func number(_ title: String, _ current: Double, digits: Int, in range: ClosedRange<Double>, save: @escaping (Double) -> Void) -> PatientField {
        PatientField(title: title, current: current.formatted(.number.precision(.fractionLength(0...digits))), others: center.settings) { text in
            if let number = try? Double(text, format: .number), !number.isNaN { save(min(max(number, range.lowerBound), range.upperBound)) }
        }
    }

    private var network: some View {
        Form {
            Section("Proxy") {
                Picker("Connect through", selection: Binding { center.settings.proxy?.kind } set: { kind in
                    center.settings.proxy = kind.map { ProxySettings(kind: $0, host: center.settings.proxy?.host ?? "", port: center.settings.proxy?.port ?? 8080) }
                }) {
                    Text("This Mac’s settings").tag(ProxySettings.Kind?.none)
                    Text("HTTP proxy").tag(ProxySettings.Kind?.some(.http))
                    Text("SOCKS proxy").tag(ProxySettings.Kind?.some(.socks))
                }
                if center.settings.proxy != nil {
                    PatientField(title: "Server", current: center.settings.proxy?.host ?? "", others: center.settings) { center.settings.proxy?.understand($0) }
                    TextField("Port", value: Binding { center.settings.proxy?.port ?? 0 } set: { center.settings.proxy?.port = $0 }, format: .number.grouping(.never))
                }
            }
            LoginsSection()
        }
    }
}

/// A field that counts once somebody is done with it: after Return, or when they go on with something else. On the way from 10 to 100 there is a 1, and at a
/// limit of that, downloads would be stopped that can only begin again.
private struct PatientField: View {
    let title: String
    /// What is in the settings, the way it is written here.
    let current: String
    var prompt: String?
    let others: DownpourCore.Settings
    let save: (String) -> Void
    @State private var draft: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(title, text: Binding { draft ?? current } set: { draft = $0 }, prompt: prompt.map { Text($0) })
            .focused($isFocused)
            .onSubmit(finish)
            .onChange(of: isFocused) { if !isFocused { finish() } }
            .onDisappear(perform: finish)
            // A click on a switch or a menu leaves the keyboard here. But whoever changes something else is done with this.
            .onChange(of: others) { finish() }
            // Another window is in use now, or the app is about to quit. Nobody would think of coming back for a Return.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in finish() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in finish() }
    }

    private func finish() {
        guard let new = draft else { return }
        draft = nil
        if new != current { save(new) }
    }
}

private struct FolderRow: View {
    let title: String
    @Binding var path: String
    var reset: (() -> Void)?

    var body: some View {
        LabeledContent(title) {
            HStack {
                let folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                Text(Words.folder(folder)).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(Words.path(folder)).accessibilityLabel(Words.spoken(folder: folder))
                if let reset { Button("Reset", action: reset) }
                Button("Choose…") {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true
                    p.canChooseFiles = false
                    p.canCreateDirectories = true
                    p.directoryURL = URL(fileURLWithPath: path)
                    if p.runModal() == .OK, let url = p.url { path = url.path }
                }
            }
        }
    }
}

private struct LoginsSection: View {
    @State private var logins = Logins.all()

    var body: some View {
        Section {
            if logins.isEmpty { Text("None saved").foregroundStyle(.secondary) }
            ForEach(logins, id: \.site) { l in
                LabeledContent(l.site.name) {
                    HStack { Text(l.user).foregroundStyle(.secondary); Button("Remove") { Logins.remove(l.site); logins = Logins.all() } }
                }
            }
        } header: { Text("Saved logins") } footer: { Text("Downpour asks for a password when a site needs one, and keeps it in your keychain if you like.").modifier(Footnote()) }
    }
}

/// Site passwords, kept in the user's keychain. Each is for one server: the same name on another port, or without
/// encryption, is a different one.
enum Logins {
    private static let label = "Downpour site login"
    private static func query(_ site: Site) -> [CFString: Any] {
        let kinds: [String: CFString] = ["https": kSecAttrProtocolHTTPS, "http": kSecAttrProtocolHTTP, "ftp": kSecAttrProtocolFTP, "ftps": kSecAttrProtocolFTPS]
        return [kSecClass: kSecClassInternetPassword, kSecAttrLabel: label, kSecAttrServer: site.host, kSecAttrPort: site.port, kSecAttrProtocol: kinds[site.scheme] ?? kSecAttrProtocolHTTPS]
    }

    /// The servers that there is one for. Hardly any download is from one of those, but everything waits while the keychain is asked, and when the Mac is busy, that
    /// can take so long that the browser gives up. Nil as long as the keychain hasn't said. Those that were saved since then are in the second one.
    private nonisolated(unsafe) static var known: Set<Site>?, saved = Set<Site>()
    private static let lock = NSLock()
    /// Is over once the keychain has said so. Right after Downpour has been opened, whoever needs to know waits for that, but not for long.
    private static let learning = DispatchGroup()
    private nonisolated(unsafe) static var until = DispatchTime.now()
    static func learn() {
        until = .now() + 3
        DispatchQueue.global(qos: .userInitiated).async(group: learning) {
            guard let list = list() else { return }
            lock.withLock { known = Set(list.map(\.site)) }
        }
    }

    static func save(_ site: Site, user: String, password: String) {
        remove(site)
        lock.withLock { _ = saved.insert(site) }
        var q = query(site)
        q[kSecAttrAccount] = user
        q[kSecValueData] = Data(password.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }

    static func find(_ site: Site) -> (user: String, password: String)? {
        let hasAnswered = learning.wait(timeout: until) == .success
        guard lock.withLock({ known?.union(saved).contains(site) ?? hasAnswered }) else { return nil }
        var q = query(site)
        q[kSecReturnAttributes] = true
        q[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let r = result as? [CFString: Any],
              let user = r[kSecAttrAccount] as? String, let data = r[kSecValueData] as? Data else { return nil }
        return (user, String(decoding: data, as: UTF8.self))
    }

    static func all() -> [(site: Site, user: String)] { list() ?? [] }
    /// Nil if the keychain can't be asked at the moment.
    private static func list() -> [(site: Site, user: String)]? {
        let q: [CFString: Any] = [kSecClass: kSecClassInternetPassword, kSecAttrLabel: label, kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess, let list = result as? [[CFString: Any]] else { return status == errSecItemNotFound ? [] : nil }
        let kinds = [kSecAttrProtocolHTTPS as String: "https", kSecAttrProtocolHTTP as String: "http", kSecAttrProtocolFTP as String: "ftp", kSecAttrProtocolFTPS as String: "ftps"]
        return list.compactMap { r in
            guard let host = r[kSecAttrServer] as? String, let kind = (r[kSecAttrProtocol] as? String).flatMap({ kinds[$0] }) else { return nil }
            let port = r[kSecAttrPort] as? Int ?? 0
            return Site(URL(string: "\(kind)://\(host.contains(":") ? "[\(host)]" : host)" + (port > 0 ? ":\(port)" : ""))).map { ($0, r[kSecAttrAccount] as? String ?? "") }
        }.sorted { $0.site.name < $1.site.name }
    }

    static func remove(_ site: Site) { SecItemDelete(query(site) as CFDictionary) }
}

struct Footnote: ViewModifier {
    func body(content: Content) -> some View {
        content.foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
    }
}

import AppKit
import DownpourCore
import SwiftUI

/// The keys of the user's link services, in their keychain.
enum ServiceKeys {
    private static func query(_ id: ServiceID) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: "io.github.useronezero.downpour.services", kSecAttrAccount: id.rawValue] }

    /// The tests have a home folder of their own, and must not touch the user's keychain.
    private static let testFile = ProcessInfo.processInfo.environment["DOWNPOUR_HOME"].map { URL(fileURLWithPath: $0).appendingPathComponent("service-keys.json") }
    private static var testKeys: [String: String] {
        get { testFile.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:] }
        set { if let testFile { try? JSONEncoder().encode(newValue).write(to: testFile, options: .atomic) } }
    }

    /// - Returns: whether the keychain has taken it. One that takes nothing keeps the key from before.
    static func save(_ key: String, for id: ServiceID) -> Bool {
        if testFile != nil { testKeys[id.rawValue] = key; return true }
        var q = query(id)
        q[kSecAttrLabel] = "Downpour: \(id.name)"
        q[kSecValueData] = Data(key.utf8)
        var status = SecItemAdd(q as CFDictionary, nil)
        // A new one belongs to this version of the app, which can read it without a question. One that is only changed still belongs to the version that has saved it.
        if status == errSecDuplicateItem, SecItemDelete(query(id) as CFDictionary) == errSecSuccess { status = SecItemAdd(q as CFDictionary, nil) }
        return status == errSecSuccess
    }

    /// Nil if there is none.
    /// - Throws: if macOS doesn't give it out, because the user has said no or the keychain is locked.
    static func find(_ id: ServiceID) throws -> String? {
        if testFile != nil { return testKeys[id.rawValue] }
        var q = query(id), result: CFTypeRef?
        q[kSecReturnData] = true
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return String(decoding: data, as: UTF8.self)
    }

    static func remove(_ id: ServiceID) {
        if testFile != nil { testKeys[id.rawValue] = nil; return }
        SecItemDelete(query(id) as CFDictionary)
    }
}

/// What the settings show about each service.
@MainActor @Observable
final class ServicesModel {
    enum State: Equatable { case unknown, checking, good(ServiceAccount), bad(String) }
    private(set) var states: [ServiceID: State] = [:]
    @ObservationIgnored private let center: DownloadCenter
    /// The questions that nobody has answered yet.
    @ObservationIgnored private var asking: [ServiceID: Task<Void, Never>] = [:]
    /// When the last answer came.
    @ObservationIgnored private var answered: [ServiceID: Date] = [:]
    init(center: DownloadCenter) { self.center = center }

    #if DEBUG
    func pretend(_ states: [ServiceID: State]) { self.states = states }
    #endif

    /// Asks each service in use how the account is doing, whenever somebody wants to see that. Until there is an answer, the last one stays.
    func look() {
        for id in center.settings.services.filter(\.isOn).map(\.id) where asking[id] == nil {
            // What was fine a few minutes ago still is. Anything else can have changed in the meantime.
            if case .good = states[id], let last = answered[id], (0..<300).contains(Date().timeIntervalSince(last)) { continue }
            states[id] = states[id] ?? .checking
            asking[id] = Task {
                let result = await center.desk.check(id)
                // By now it can have been removed, or have another key.
                if !Task.isCancelled { learn(Self.state(result), of: id) }
            }
        }
    }

    private func learn(_ state: State?, of id: ServiceID) {
        asking.removeValue(forKey: id)?.cancel()
        (states[id], answered[id]) = (state, Date())
    }

    private static func state(_ r: Result<ServiceAccount, ServiceRefusal>) -> State {
        switch r { case .success(let a): .good(a); case .failure(let e): .bad(e.message) }
    }

    /// Tries a key, and keeps it if it works. Returns what is wrong otherwise. If this is cancelled, everything stays as it is.
    func setUp(_ id: ServiceID, key: String) async -> String? {
        let result = await center.desk.check(id, key: key, proxy: center.settings.proxy)
        if Task.isCancelled { return nil }
        if case .failure(let e) = result { return e.message }
        guard ServiceKeys.save(key, for: id) else { return "This key works, but macOS didn’t save it in your keychain. Try again, and allow it if macOS asks." }
        learn(Self.state(result), of: id)
        let wasOn = center.settings.services.contains { $0.id == id && $0.isOn }
        if wasOn { center.servicesChanged() } else {
            // A new one is asked after those that are there already.
            var list = center.settings.services.filter { $0.id != id }
            list.insert(ServiceChoice(id, isOn: true), at: (list.lastIndex(where: \.isOn) ?? -1) + 1)
            center.settings.services = list
        }
        return nil
    }

    func remove(_ id: ServiceID) {
        ServiceKeys.remove(id)
        learn(nil, of: id)
        center.settings.services = center.settings.services.filter { $0.id != id } + [ServiceChoice(id)]
    }

    func words(for s: ServiceChoice) -> (text: String, color: Color) {
        guard s.isOn else { return ("Not set up", .secondary) }
        switch states[s.id] ?? .unknown {
        case .unknown, .checking: return ("Checking the account", .secondary)
        case .bad(let why): return (why, Palette.clay)
        case .good(let a):
            guard a.isPremium else { return ("This account isn’t premium, or not any more", Palette.lightningText) }
            let until = a.until.map { " until \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""
            return ((a.name.map { "\($0), premium" } ?? "Premium") + until, Palette.waterText)
        }
    }
}

/// Settings about where links come from, and who gets the files behind them.
struct LinksSettings: View {
    @Bindable var center: DownloadCenter
    let windows: WindowManager
    @State private var editing: ServiceID?

    private var inUse: Int { center.settings.services.count(where: \.isOn) }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $center.settings.watchClipboard) {
                    Text("Offer to download links that I copy")
                    Text("\(inUse > 0 ? "Files, videos and torrents" : "Files and videos"), also when they are hidden in a piece of a web page. A small card asks as soon as you copy them.")
                }
                if !Clipboard.isOpen {
                    LabeledContent { Button("Allow…") { Clipboard.askForPermission() } } label: {
                        Text("macOS keeps the clipboard from Downpour")
                        Text("Choose “Allow” for Downpour in System Settings, or paste your links yourself.")
                    }
                }
            } header: { Text("Copied links") } footer: {
                if Clipboard.isOpen { Text("When you add a link, the one that you have copied last is there already, whether this is on or not. No website hears of it before you download something.").modifier(Footnote()) }
            }
            Section {
                ForEach(Array(center.settings.services.enumerated()), id: \.element.id) { n, s in
                    ServiceRow(service: s, place: s.isOn && inUse > 1 ? n + 1 : nil, words: windows.services.words(for: s),
                               up: s.isOn && n > 0 ? { move(n, by: -1) } : nil, down: s.isOn && n + 1 < inUse ? { move(n, by: 1) } : nil, showsArrows: inUse > 1) { editing = s.id }
                }
            } header: { Text("Link services") } footer: {
                Text(inUse > 1 ? "A link goes to the first service that knows its site, and to the next one if that can’t deliver." : "If you have a premium account at one of these, Downpour gets files from file hosts at full speed, and torrents too.").modifier(Footnote())
            }
            if inUse > 0 {
                Section {
                    Toggle(isOn: $center.settings.catchesHosts) {
                        Text("Catch clicks on links to file hosts")
                        Text("In the browser. Hold Command while clicking to open the page instead.")
                    }
                    Toggle(isOn: $center.settings.sendsTorrents) {
                        Text("Send .torrent files to the link service")
                        Text("Downpour then downloads what the torrent holds, instead of the .torrent file.")
                    }
                }
            }
        }
        .onAppear { windows.services.look() }
        .sheet(item: $editing) { id in KeySheet(id: id, model: windows.services, isNew: !center.settings.services.contains { $0.id == id && $0.isOn }) { editing = nil } }
    }

    private func move(_ n: Int, by step: Int) { withAnimation(.smooth(duration: 0.25)) { center.settings.services.swapAt(n, n + step) } }
}

private struct ServiceRow: View {
    let service: ServiceChoice
    /// When it is asked, if there is an order.
    let place: Int?
    let words: (text: String, color: Color)
    let up: (() -> Void)?, down: (() -> Void)?
    let showsArrows: Bool
    let edit: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(service.isOn ? Palette.water.opacity(0.16) : Color.secondary.opacity(0.1))
                if let place { Text("\(place)").font(.numerals(15)).foregroundStyle(Palette.waterText) }
                else { Image(systemName: service.isOn ? "checkmark" : "plus").font(.system(size: 11, weight: .semibold)).foregroundStyle(service.isOn ? AnyShapeStyle(Palette.water) : AnyShapeStyle(.secondary)).accessibilityHidden(true) }
            }
            .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(service.id.name)
                Text(words.text).font(.callout).foregroundStyle(words.color).lineLimit(2).help(words.text)
            }
            Spacer(minLength: 8)
            if showsArrows, service.isOn {
                HStack(spacing: 0) {
                    IconButton(symbol: "chevron.up", title: "Ask \(service.id.name) earlier") { up?() }.disabled(up == nil).opacity(up == nil ? 0.3 : 1)
                    IconButton(symbol: "chevron.down", title: "Ask \(service.id.name) later") { down?() }.disabled(down == nil).opacity(down == nil ? 0.3 : 1)
                }
            }
            Button(service.isOn ? "Change…" : "Set up…", action: edit).accessibilityLabel(service.isOn ? "Change \(service.id.name)" : "Set up \(service.id.name)")
        }
        .padding(.vertical, 2)
    }
}

/// Asks for the key of a service, and tries it before it is kept.
private struct KeySheet: View {
    let id: ServiceID
    let model: ServicesModel
    let isNew: Bool
    let done: () -> Void
    @State private var key = ""
    @State private var problem: String?
    /// While the key is being tried. Whoever leaves in the meantime doesn't want it any more.
    @State private var check: Task<Void, Never>?

    private var clean: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "Set up \(id.name)" : id.name).font(.title3.weight(.semibold))
            Text("Copy the API key from your account page at \(id.name), and paste it here. It stays in your keychain, and Downpour shows it to nobody else.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Open the page with my key") { NSWorkspace.shared.open(id.keyPage) }
            HStack {
                SecureField("API key", text: $key, prompt: Text(isNew ? "API key" : "New API key")).textFieldStyle(.roundedBorder).labelsHidden().onSubmit(save)
                PasteButton(payloadType: String.self) { key = $0.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }.labelStyle(.iconOnly)
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Palette.clay).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if !isNew { Button("Remove", role: .destructive) { leave(); model.remove(id) } }
                Spacer()
                if check != nil { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel, action: leave).keyboardShortcut(.cancelAction)
                Button("Save", action: save).primary().disabled(clean.isEmpty || check != nil)
            }
        }
        .padding(20)
        .frame(width: 420)
        .tint(Palette.water)
        .onChange(of: problem) { if let problem { AccessibilityNotification.Announcement(problem).post() } }
        .onDisappear { check?.cancel() }
    }

    private func leave() {
        check?.cancel()
        done()
    }

    private func save() {
        guard !clean.isEmpty, check == nil else { return }
        problem = nil
        check = Task {
            let why = await model.setUp(id, key: clean)
            // The sheet of another service can be open by now.
            guard !Task.isCancelled else { return }
            (check, problem) = (nil, why)
            if why == nil { done() }
        }
    }
}

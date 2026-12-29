import DownpourCore
import SwiftUI

@MainActor @Observable
final class CardState {
    var isUpdatingLink = false
}

/// One window for the whole life of a download. It asks where to save, turns into the progress view,
/// and then into the finished view, with the gauge staying in place throughout.
struct DownloadCard: View {
    let d: Download
    let center: DownloadCenter
    let windows: WindowManager
    let state: CardState

    private enum Stage { case asking, running, done }
    private var stage: Stage { d.isProvisional ? .asking : d.status == .finished ? .done : .running }

    @State private var name = ""
    @State private var category = Category.other.id
    @State private var folder = URL(fileURLWithPath: "/")
    /// Stop following the server's suggestions once the user has made their own choice.
    @State private var nameIsMine = false
    @State private var folderIsMine = false
    @State private var showsConnections = false

    private enum Inside { case closed, looking, open(ZipIndex), failed(String) }
    @State private var inside = Inside.closed
    /// Which files of the ZIP to take.
    @State private var picked = Set<Int64>()
    /// Which files of a torrent to take. All of them, until the user takes some away.
    @State private var wanted = Set<String>()
    @State private var password = ""

    private var isTorrent: Bool { if case .service(let order) = d.record.source { order.isTorrent } else { false } }
    private var torrentFiles: [RemoteFile] { isTorrent && d.contents.count > 1 ? d.contents : [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if stage == .running { Figures(d: d) }
            VStack(spacing: 8) {
                // While the user chooses among the files of a torrent, there is nothing to see yet.
                if stage != .asking || torrentFiles.isEmpty { Level(d: d, isDone: stage == .done).frame(height: stage == .running ? 120 : stage == .asking ? 44 : 10) }
                if stage != .done { caption }
            }
            trouble
            switch stage {
            case .asking:
                if case .open(let index) = inside { ZipContents(index: index, picked: $picked) }
                if !torrentFiles.isEmpty { TorrentContents(files: torrentFiles, picked: $wanted) }
                destination
            case .running: if showsConnections { ConnectionList(d: d) }
            case .done: EmptyView()
            }
            actions
        }
        .padding(.horizontal, 24).padding(.bottom, 22).padding(.top, 6)
        .frame(width: 540)
        .tint(Palette.water)
        .animation(.smooth(duration: 0.3), value: stage)
        .onAppear { name = d.record.name; follow(); if Snapshots.isRunning, isZip { look() } }
        .onChange(of: d.record.name) { if !nameIsMine { name = d.record.name; follow() } }
        .onChange(of: d.contents, initial: true) { wanted = Set(d.contents.map(\.path)) }
    }

    // MARK: Top

    private var header: some View {
        HStack(spacing: 14) {
            Image(nsImage: stage == .asking && !isTorrent ? IconCache.icon(for: name) : d.icon).resizable().frame(width: 48, height: 48)
                .onDrag { stage == .done ? NSItemProvider(contentsOf: d.record.file) ?? NSItemProvider() : NSItemProvider() }
                .help(stage == .done ? "Drag this to wherever you need the file" : "")
            VStack(alignment: .leading, spacing: 5) {
                if stage == .asking {
                    TextField("Name", text: Binding { name } set: { name = $0; nameIsMine = true; follow() })
                        .textFieldStyle(.roundedBorder).font(.title3).labelsHidden()
                } else {
                    Text(d.record.name).font(.title3.weight(.semibold)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                HStack {
                    Text(stage == .done ? summary : d.host).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if stage == .asking, d.isElsewhere { if let size = torrentSize { Text(Words.size(size)).monospacedDigit() } }
                    else if stage == .asking { Text(d.record.total != nil ? Words.size(d.record.total) : d.phase == .connecting ? "Checking size" : "Size unknown").monospacedDigit() }
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    private var summary: String {
        let size = Words.size(d.record.total)
        guard let average = d.averageSpeed, let time = Words.time(d.record.activeSeconds) else { return size }
        return "\(size) in \(time), \(Words.speed(average)) on average"
    }

    // MARK: What moves
    // These change several times a second. As views of their own, so that the rest of the window isn't made again with them.

    private struct Figures: View {
        let d: Download
        var body: some View {
            HStack(alignment: .lastTextBaseline, spacing: 30) {
                // Not `.numericText()`: with a number that changes several times a second, it costs more than everything else in this
                // window together, and macOS 27.2 keeps about 100 MB for it, even after the window has been closed.
                let fades = d.progress != nil && !Snapshots.isRunning
                // Each character by itself, so that only those fade that change, and quickly enough to be done before the next one.
                HStack(spacing: 0) { ForEach(Array(share.enumerated()), id: \.offset) { Text(String($0.element)).contentTransition(fades ? .opacity : .identity) } }
                    .font(.numerals(54)).foregroundStyle(d.tint).animation(fades ? .easeOut(duration: 0.2) : nil, value: share)
                    .accessibilityElement(children: .ignore).accessibilityLabel(share)
                Spacer()
                if d.isRunning, let speed = d.live.speedElsewhere { figure(Words.speed(speed), "At your link service") }
                // Dashes would only draw attention to there being nothing to say.
                if d.speed > 0 { figure(Words.speed(d.speed), "Speed") }
                if d.speed > 0, let left = Words.time(d.eta) { figure(left, "Time left") }
            }
            .padding(.vertical, -6)
        }

        private var share: String { Words.percent(d.progress) ?? (d.isRunning && !d.isElsewhere ? Words.size(d.received) : "0%") }

        private func figure(_ value: String, _ label: String) -> some View {
            VStack(alignment: .trailing, spacing: 0) {
                Text(value).font(.numerals(24, .medium))
                Text(label).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private struct Level: View {
        let d: Download
        let isDone: Bool
        var body: some View { Gauge(spans: spans, speed: d.speed, isActive: d.isRunning && [.downloading, .connecting].contains(d.phase), tint: d.tint) }

        private var spans: [Stretch] {
            if isDone { return [Stretch(start: 0, filled: 1, end: 1, active: false)] }
            if !d.live.spans.isEmpty { return d.live.spans }
            return d.isRunning && d.total == nil ? [] : [Stretch(start: 0, filled: d.progress ?? 0, end: 1, active: false)]
        }
    }

    private struct Amount: View {
        let d: Download
        let isAsking: Bool
        var body: some View { Text(text).monospacedDigit() }

        private var text: String {
            if isAsking, d.status == .paused { return "Nothing has been fetched yet" }
            if isAsking { return d.status == .finished ? "Already downloaded while you decide" : d.isElsewhere ? Words.status(d) : d.received > 0 ? "Already fetching, \(Words.size(d.received)) so far" : Words.status(d) }
            if d.isElsewhere, d.isRunning { return d.total.map { "About \(Words.size($0))" } ?? " " }
            guard let total = d.total else { return Words.size(d.received) }
            return "\(Words.size(d.received)) of \(d.live.totalIsExact ? "" : "about ")\(Words.size(total))"
        }
    }

    /// How many connections there are, and a button that shows them.
    private struct Connections: View {
        let d: Download
        @Binding var isOpen: Bool
        var body: some View {
            if let text {
                Button { withAnimation(.smooth(duration: 0.25)) { isOpen.toggle() } } label: {
                    HStack(spacing: 4) { Text(text); Image(systemName: "chevron.down").imageScale(.small).rotationEffect(.degrees(isOpen ? 180 : 0)) }
                }
                .buttonStyle(.plain).help(d.live.allowed == nil ? "Show what each connection is doing" : "The server turns away all others. Downpour asks again now and then")
            } else if d.status == .paused { Text("Paused") } else { StatusText(d: d) }
        }

        private var text: String? {
            guard d.isRunning, d.phase == .downloading else { return nil }
            let n = d.live.connections.count { $0.status == .receiving || $0.status == .waiting }
            guard n > 0 else { return nil }
            return (n == 1 ? "1 connection" : "\(n) connections") + (d.live.allowed.map { n >= $0 } == true ? ", the server’s limit" : "")
        }
    }

    private struct ConnectionList: View {
        let d: Download
        var body: some View {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 26), count: 2), spacing: 6) {
                    ForEach(Array(d.live.connections.enumerated()), id: \.element.id) { n, c in
                        HStack {
                            Text("\(n + 1)").foregroundStyle(.tertiary).frame(width: 18, alignment: .trailing)
                            Text(c.status == .receiving ? Words.speed(c.speed) : c.status == .connecting ? "Connecting" : c.status == .waiting ? "Holding back" : "Idle")
                                .foregroundStyle(c.status == .receiving ? .primary : .secondary)
                            Spacer()
                            Text(Words.size(c.received)).foregroundStyle(.secondary)
                        }
                        .font(.callout).monospacedDigit()
                    }
                }
            }
            .frame(height: 164)
        }
    }

    // MARK: Below the gauge

    private var caption: some View {
        HStack {
            Amount(d: d, isAsking: stage == .asking)
            Spacer()
            if stage == .asking, isZip {
                switch inside {
                case .closed: Button("Look inside", action: look).buttonStyle(.plain).foregroundStyle(Palette.water).fontWeight(.medium).help("Shows the files in this ZIP, so you can take only the ones you need")
                case .looking: Text("Looking inside")
                case .failed(let why): Text(why).lineLimit(1).help(why)
                case .open: Button("Take the whole file") { inside = .closed }.buttonStyle(.plain).foregroundStyle(Palette.water).fontWeight(.medium)
                }
            }
            if stage == .running {
                Connections(d: d, isOpen: $showsConnections)
                Spacer()
                Text(!d.isRunning || d.resumable == nil ? " " : d.isElsewhere ? "Then it comes here" : d.resumable! ? "Can be paused" : "Can’t be paused")
            }
        }
        .font(.callout).foregroundStyle(.secondary)
    }

    private var isZip: Bool { d.record.source == nil && (name as NSString).pathExtension.lowercased() == "zip" && d.status != .failed && d.resumable != false }

    private func look() {
        inside = .looking
        let request = d.record.request, proxy = center.settings.proxy
        Task {
            do {
                let index = try await ZipIndex.read(request, proxy: proxy)
                picked = Set(index.entries.filter(\.canBePicked).prefix(Snapshots.isRunning ? 3 : .max).map(\.id))
                inside = index.entries.isEmpty ? .failed("This ZIP is empty") : .open(index)
            } catch { inside = .failed((error as? DownloadError)?.message ?? "Downpour can’t look inside this file.") }
        }
    }

    /// The chosen files, or nil for the archive as it is.
    private var torrentSize: Int64? { let sizes = d.contents.compactMap(\.size); return sizes.isEmpty ? nil : sizes.reduce(0) { $0.plus($1) } }
    private var someFiles: [String]? { torrentFiles.isEmpty || wanted.count == torrentFiles.count ? nil : torrentFiles.map(\.path).filter(wanted.contains) }
    private var picking: [ZipIndex.Entry]? {
        guard case .open(let index) = inside, picked.count < index.entries.count else { return nil }
        return index.entries.filter { picked.contains($0.id) }
    }

    // MARK: Problems and their fixes

    @ViewBuilder private var trouble: some View {
        if stage == .asking, d.record.source == nil, d.mime?.lowercased().hasPrefix("text/html") == true { webPage }
        else if stage == .asking, let twin = center.twin(of: d) { known(twin) }
        if case .authRequired(let text)? = d.record.error {
            // After a redirect, that isn't necessarily the server in the link.
            let site = text.flatMap { Site(URL(string: $0)) } ?? Site(d.record.request.url)
            Panel { SignInFields(site: site) { center.signIn(d, user: $0, password: $1, at: site) } }
        } else if d.record.error == .fileChanged {
            Panel {
                Label(DownloadError.fileChanged.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(d.tint).fixedSize(horizontal: false, vertical: true)
                if d.record.source == nil {
                    HStack(spacing: 6) {
                        Text("If only its date is new, you can go on.").foregroundStyle(.secondary)
                        Button("Continue anyway") { center.continueAnyway(d) }.buttonStyle(.plain).foregroundStyle(Palette.water).fontWeight(.medium)
                    }
                }
            }
        } else if stage == .running, d.record.source?.needsBrowser == true, state.isUpdatingLink || d.record.error?.needsFreshLink == true {
            // The addresses of its pieces came from a player, and only a player can get new ones.
            Panel {
                Label(d.record.error == .differentFile ? "That was another video, or another quality" : "This video’s address has expired", systemImage: "link").fontWeight(.medium).foregroundStyle(d.tint).fixedSize(horizontal: false, vertical: true)
                Text("Play the video in your browser and click Download there, in the same quality as before. It carries on from here.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let page = d.record.page { Button("Open web page") { NSWorkspace.shared.open(page) } }
            }
        } else if stage == .running, state.isUpdatingLink || d.record.error?.needsFreshLink == true {
            Panel {
                if let error = d.record.error, !center.isAwaitingLink(d) {
                    Label(error == .differentFile ? error.message : "This link has expired", systemImage: "link").fontWeight(.medium).foregroundStyle(d.tint).fixedSize(horizontal: false, vertical: true)
                }
                UpdateLinkFields(d: d, center: center) { state.isUpdatingLink = false }
            }
        } else if d.record.error == .passwordRequired {
            Panel {
                Text("This file has a password. The page that the link is from usually says which.").fixedSize(horizontal: false, vertical: true)
                HStack {
                    SecureField("Password", text: $password).textFieldStyle(.roundedBorder).labelsHidden().onSubmit { if !password.isEmpty { center.unlock(d, password: password) } }
                    Button("Continue") { center.unlock(d, password: password) }.disabled(password.isEmpty)
                }
            }
        } else if case .service(let problem)? = d.record.error, case .service(let order)? = d.record.source {
            Panel {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(d.tint).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Link services…") { windows.showSettings(.links) }
                    if let url = order.isTorrent ? d.record.page : d.record.request.url { Button("Open web page") { NSWorkspace.shared.open(url) } }
                }
            }
        } else if let problem = Words.problem(d) {
            Panel { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(d.tint).fixedSize(horizontal: false, vertical: true) }
        } else if let note = d.record.note { Text(note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    }

    /// The address of a page, where the user probably wants something that is on it.
    private var webPage: some View {
        Panel {
            Text("This address leads to a web page. Are you looking for something on it?").fixedSize(horizontal: false, vertical: true)
            Button("Find downloadable content") {
                let page = d.record.request
                windows.closeCard(d)
                windows.showFinder(on: page.url, visitor: page)
            }
        }
    }

    /// This address is in the list already.
    @ViewBuilder private func known(_ twin: Download) -> some View {
        if twin.status != .finished {
            Panel {
                HStack {
                    Label(Words.percent(twin.progress).map { "This is already in your list, \($0) done." } ?? "This is already in your list.", systemImage: "arrow.down.circle")
                    Spacer()
                    Button("Continue that one") {
                        windows.closeCard(d)
                        if twin.canResume { center.startNow(twin) }
                        windows.showProgress(twin)
                    }
                }
            }
        } else if FileManager.default.fileExists(atPath: twin.record.file.path) {
            Panel {
                HStack {
                    Label("You downloaded this \((twin.record.finished ?? twin.record.added).formatted(.relative(presentation: .named))).", systemImage: "checkmark.circle")
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([twin.record.file]); windows.closeCard(d) }
                }
            }
        }
    }

    // MARK: Where to save

    private var destination: some View {
        VStack(alignment: .leading, spacing: 10) {
            place
            if picking == nil, FileManager.default.fileExists(atPath: folder.appendingPathComponent(FileNaming.sanitize(name)).path) {
                HStack(spacing: 6) {
                    Text("There is already a file with this name.").foregroundStyle(.secondary)
                    let file = folder.appendingPathComponent(FileNaming.sanitize(name))
                    Picker("If it exists", selection: Binding { d.record.replaces == file } set: { center.setReplaces($0 ? file : nil, for: d) }) {
                        Text("Keep both").tag(false)
                        Text("Replace it").tag(true)
                    }
                    .labelsHidden().fixedSize()
                }
            }
        }
    }

    private var place: some View {
        HStack(spacing: 10) {
            Text("Save to")
            Picker("Type", selection: Binding { category } set: { category = $0; folderIsMine = false; folder = center.settings.folder(for: center.settings.category(id: $0)) }) {
                ForEach(center.settings.categories) { Label($0.name, systemImage: $0.symbol).tag($0.id) }
            }
            .labelsHidden().fixedSize()
            Text((folder.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).help(folder.path)
            Button("Choose…", action: choose)
        }
    }

    private func follow() {
        guard !folderIsMine else { return }
        let c = center.settings.category(for: name)
        category = c.id
        folder = center.settings.folder(for: c)
    }

    private func choose() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Save here"
        p.directoryURL = folder
        p.level = .modalPanel
        if p.runModal() == .OK, let url = p.url { folder = url; folderIsMine = true }
    }

    // MARK: Buttons

    @ViewBuilder private var actions: some View {
        HStack(spacing: 10) {
            switch stage {
            case .asking:
                Button("Cancel", role: .cancel) { windows.closeCard(d) }.keyboardShortcut(.cancelAction)
                Spacer()
                if d.status == .failed { Button("Try again") { center.begin(d) } }
                later.disabled(d.status == .finished && picking == nil || picking?.isEmpty == true || someFiles?.isEmpty == true)
                primary((picking?.count ?? someFiles?.count).map { $0 == 1 ? "Download 1 file" : "Download \($0) files" } ?? "Download") { accept(later: false) }
                    .disabled(d.status == .failed || picking?.isEmpty == true || someFiles?.isEmpty == true)
            case .running:
                options
                Spacer()
                Button("Hide") { windows.closeCard(d) }.keyboardShortcut(.cancelAction)
                if d.status == .failed, d.record.error?.needsRestart == true { primary("Start over") { center.startOver(d) } }
                else if d.canPause { primary("Pause") { center.pause(d) } }
                else { primary(d.status == .failed ? "Try again" : "Resume") { center.begin(d) } }
            case .done:
                Toggle("Don’t show this again", isOn: Binding { !center.settings.showCompleteWindow } set: { center.settings.showCompleteWindow = !$0 }).foregroundStyle(.secondary)
                Spacer()
                Button("Close") { windows.closeCard(d) }.keyboardShortcut(.cancelAction)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([d.record.file]); windows.closeCard(d) }
                primary("Open") { NSWorkspace.shared.open(d.record.file); windows.closeCard(d) }
            }
        }
    }

    private func accept(later: Bool, queue: String = Queue.main) {
        windows.accept(d, name: name, folder: folder, later: later, queue: queue, picking: picking, files: someFiles)
    }

    @ViewBuilder private var later: some View {
        if center.settings.queues.count == 1 { Button("Download later") { accept(later: true) } }
        else {
            Menu("Download later") { ForEach(center.settings.queues) { q in Button(q.name) { accept(later: true, queue: q.id) } } } primaryAction: { accept(later: true) }.fixedSize()
        }
    }

    private func primary(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).primary()
    }

    private var options: some View {
        Menu("Options") {
            Picker("Limit speed", selection: Binding { d.record.limit } set: { center.setLimit($0, for: d) }) {
                Text("No limit").tag(Int64(0))
                ForEach([100_000, 250_000, 500_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000] as [Int64], id: \.self) { Text(Words.speed(Double($0))).tag($0) }
            }
            Picker("Connections", selection: Binding { d.record.connections ?? center.settings.connections(for: d.record.request.url.host) } set: { center.setConnections($0, for: d) }) {
                ForEach([1, 2, 4, 8, 12, 16, 24, 32], id: \.self) { Text("\($0)").tag($0) }
            }
            WhenDonePicker(title: "When finished", selection: Binding { d.record.after } set: { center.setAfter($0, for: d) }, opens: "Open it")
            Divider()
            if d.hasLink { Button("Update link…") { withAnimation { state.isUpdatingLink = true } } }
            Button("Start over") { center.startOver(d) }
            if let page = d.record.page { Button("Open web page") { NSWorkspace.shared.open(page) } }
        }
        .fixedSize()
    }
}

/// A quiet area for something that needs the user's attention.
struct Panel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.sky.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct UpdateLinkFields: View {
    let d: Download
    let center: DownloadCenter
    let done: () -> Void
    @State private var text = ""
    private var link: URL? { Links.find(in: text).first }

    var body: some View {
        if center.isAwaitingLink(d) {
            Label("Now click the download again in your browser. It carries on from here.", systemImage: "globe").fixedSize(horizontal: false, vertical: true)
        }
        VStack(alignment: .leading, spacing: 8) {
            Text(d.received > 0 ? "Paste a new link to the same file. The \(Words.size(d.received)) you have is kept." : "Paste a new link to the same file.").foregroundStyle(.secondary)
            HStack {
                TextField("New link", text: $text, prompt: Text(verbatim: "https://")).textFieldStyle(.roundedBorder).labelsHidden().onSubmit(go)
                PasteButton(payloadType: String.self) { text = $0.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }.labelStyle(.iconOnly)
                Button("Continue", action: go).disabled(link == nil)
            }
            if let page = d.record.page, !center.isAwaitingLink(d) {
                HStack(spacing: 6) {
                    Text("Or get it from the web page it came from.").foregroundStyle(.secondary)
                    Button("Open page") { center.awaitLink(for: d); NSWorkspace.shared.open(page) }.buttonStyle(.plain).foregroundStyle(Palette.water).fontWeight(.medium)
                }
            }
        }
    }

    private func go() {
        guard let link else { return }
        done()
        center.updateLink(d, to: link)
    }
}

struct SignInFields: View {
    let site: Site?
    let submit: (String, String) -> Void
    @State private var user = ""
    @State private var password = ""
    @State private var remember = true

    var body: some View {
        Text("\(site?.name ?? "The server") needs a user name and password." + (site?.scheme == "http" || site?.scheme == "ftp" ? " They are sent without encryption." : "")).fixedSize(horizontal: false, vertical: true)
        HStack {
            TextField("User name", text: $user)
            SecureField("Password", text: $password)
            Button("Sign in") {
                if remember, let site { Logins.save(site, user: user, password: password) }
                submit(user, password)
            }
            .disabled(user.isEmpty)
        }
        .textFieldStyle(.roundedBorder)
        .onAppear { if let site, let saved = Logins.find(site) { user = saved.user; password = saved.password } }
        Toggle("Remember in my keychain", isOn: $remember)
    }
}

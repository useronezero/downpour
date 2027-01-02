import DownpourCore
import SwiftUI

@MainActor @Observable
final class CardState {
    var isUpdatingLink = false
    /// Something would be lost, so it takes another word.
    var question: Question?
    enum Question { case remove, startOver }
    /// How high the gauge is while the window asks. That is decided once, when it opens, because nothing should move under the pointer.
    /// If nothing is being fetched, there is none, and a thin one will do for what is here in a moment.
    let gauge: CGFloat

    init(_ d: Download) { gauge = [.paused, .failed].contains(d.status) ? 0 : d.status == .finished || d.total ?? .max < 5_000_000 ? 10 : 44 }
}

/// One window for the whole life of a download. It asks where to save, turns into the progress view,
/// and then into the finished view, with the gauge staying in place throughout.
struct DownloadCard: View {
    let d: Download
    let center: DownloadCenter
    let windows: WindowManager
    let state: CardState

    private enum Stage { case asking, running, done }
    /// It is only done when it is where it should be, and the way to another disk can take a while.
    private var stage: Stage { d.isProvisional ? .asking : d.status == .finished && d.record.ready == nil ? .done : .running }

    @State private var name = ""
    @FocusState private var isNaming: Bool
    @State private var category = Category.other.id
    @State private var folder = URL(fileURLWithPath: "/")
    /// Stop following the server's suggestions once the user has made their own choice.
    @State private var nameIsMine = false
    @State private var folderIsMine = false
    @State private var showsConnections = false

    private enum Inside { case closed, looking, open(ZipIndex), failed(String, isFinal: Bool) }
    @State private var inside = Inside.closed
    /// Which files of the ZIP to take.
    @State private var picked = Set<Int64>()
    /// Which files of a torrent to take. All of them, until the user takes some away.
    @State private var wanted = Set<String>()
    @State private var password = ""
    /// For a file that didn't fit: how much room there is where it is meant to be.
    @State private var room: Room?

    /// The name as it will be, with the ending that says what it is. Everything goes by this one, so nothing jumps while somebody types.
    private var fullName: String { center.name(of: d, typed: name) }
    /// All of it came while the window was asking. So the only question left is where to keep it.
    private var isHere: Bool { d.status == .finished && picking == nil }

    /// Where there has to be room for it, if there wasn't enough. Other things than files are put together on the startup disk first. And once there is something of a
    /// file, the rest has to go to the same place, also if somebody has chosen another folder since.
    private var tightPlace: URL? { d.lacksRoom == nil ? nil : !d.growsInItsFolder ? DownloadCenter.defaultHome : stage == .asking ? folder : d.received == 0 ? d.record.folder : d.record.part.deletingLastPathComponent() }
    /// Whether it is worth another try. Before anybody has looked, it isn't.
    private var isWorthATry: Bool {
        // Nothing can be saved there, but perhaps in the folder that has been chosen since.
        if case .cannotWrite? = d.record.error { return stage == .asking && folder != d.record.folder }
        return if let need = d.lacksRoom, let room, room.folder == tightPlace { room.mayTake(need) } else { false }
    }

    private var isTorrent: Bool { if case .service(let order) = d.record.source { order.isTorrent } else { false } }
    private var torrentFiles: [RemoteFile] { isTorrent && d.contents.count > 1 ? d.contents : [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if stage == .running { Figures(d: d) }
            if stage != .asking || state.gauge > 0 || isZip {
                VStack(spacing: 8) {
                    // While the user chooses among the files of a torrent, there is nothing to see yet.
                    if stage != .asking || state.gauge > 0 && torrentFiles.isEmpty { Level(d: d, isDone: stage == .done, rains: stage == .running || state.gauge > 10).frame(height: stage == .running ? 120 : stage == .asking ? state.gauge : 10) }
                    if stage != .done { caption }
                }
            }
            if stage == .running, let question = state.question { ask(question) } else { trouble }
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
        .onChange(of: d.record.name) { if !nameIsMine { name = d.record.name; markName(always: true) }; follow() }
        .onChange(of: isNaming) { if isNaming { markName() } }
        .onChange(of: stage) { state.question = nil }
        // Somebody may be emptying the Trash at this moment, so it looks again and again.
        .task(id: tightPlace) { while let place = tightPlace, !Task.isCancelled { room = await Room.look(in: place); try? await Task.sleep(for: .seconds(2)) } }
        .onChange(of: d.contents, initial: true) {
            wanted = Set(d.contents.map(\.path))
            // Only now it is known what kind of file has that name.
            if nameIsMine { follow() }
        }
    }

    // MARK: Top

    private var header: some View {
        HStack(spacing: 14) {
            Image(nsImage: stage == .asking && !isTorrent ? IconCache.icon(for: fullName) : d.icon).resizable().frame(width: 48, height: 48)
                .onDrag { stage == .done ? NSItemProvider(contentsOf: d.record.file) ?? NSItemProvider() : NSItemProvider() }
                .help(stage == .done ? "Drag this to wherever you need the file" : "")
            VStack(alignment: .leading, spacing: 5) {
                if stage == .asking {
                    TextField("Name", text: Binding { name } set: { if $0 != name { name = $0; nameIsMine = true; follow() } })
                        .textFieldStyle(.roundedBorder).font(.title3).labelsHidden().focused($isNaming)
                } else {
                    Text(d.record.name).font(.title3.weight(.semibold)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                HStack {
                    if stage == .done { summary } else { Text(d.host).lineLimit(1).truncationMode(.middle) }
                    Spacer()
                    if stage == .asking, d.isElsewhere { if let size = torrentSize { Text(Words.size(size)).monospacedDigit() } }
                    else if stage == .asking { Text(d.record.total != nil ? Words.size(d.record.total) : d.phase == .connecting ? "Checking size" : "Size unknown").monospacedDigit() }
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    /// What people want to know in the end: that it is saved, and where. How long it took is only in the tooltip.
    private var summary: some View {
        HStack(spacing: 0) {
            Text("\(Words.size(d.record.total)), saved in ").fixedSize()
                .help(d.averageSpeed.flatMap { average in Words.time(d.record.activeSeconds).map { "In \($0), \(Words.speed(average)) on average" } } ?? "")
            Button(action: show) { Text(Words.folder(d.record.folder)).lineLimit(1).truncationMode(.middle) }
                .buttonStyle(.plain).foregroundStyle(Palette.waterText).help("Show it in Finder, in \(Words.path(d.record.folder))")
                .accessibilityLabel("Show in Finder, in \(Words.spoken(folder: d.record.folder))")
        }
    }
    private func show() { if windows.showInFinder([d]) { windows.closeCard(d) } }

    /// As in Finder, only the part before the ending is marked, so that a new name leaves the type alone.
    /// - Parameter always: false if somebody may have put the insertion point where they want it.
    private func markName(always: Bool = false) {
        // The field marks everything by itself, and only after it has said that it has the keyboard.
        DispatchQueue.main.async {
            guard let text = windows.open["card-\(d.id)"]?.firstResponder as? NSTextView, text.isFieldEditor, text.string == name, always || text.selectedRange().length == text.string.utf16.count else { return }
            text.setSelectedRange(NSRange(location: 0, length: FileNaming.stem(of: name).utf16.count))
        }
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
                    .accessibilityElement(children: .ignore).accessibilityLabel(share).accessibilityAddTraits(.isStaticText)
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
            // Otherwise VoiceOver says both numbers first, and then what they are.
            .accessibilityElement(children: .ignore).accessibilityLabel("\(label), \(value)").accessibilityAddTraits(.isStaticText)
        }
    }

    private struct Level: View {
        let d: Download
        let isDone: Bool, rains: Bool
        // The words around it say how far it is.
        var body: some View { Gauge(spans: spans, speed: d.speed, isActive: rains && d.isRunning && [.downloading, .connecting].contains(d.phase), tint: d.tint).accessibilityHidden(true) }

        private var spans: [Stretch] {
            if isDone { return [Stretch(start: 0, filled: 1, end: 1, active: false)] }
            if !d.live.spans.isEmpty { return d.live.spans }
            return d.isRunning && d.total == nil ? [] : [Stretch(start: 0, filled: d.progress ?? 0, end: 1, active: false)]
        }
    }

    private struct Amount: View {
        let d: Download
        let isAsking: Bool
        var body: some View {
            Text(text).monospacedDigit().help(d.isAllOrNothing && !isAsking ? "This server only sends the file from the beginning. If it is stopped, it has to start over" : "")
        }

        private var text: String {
            if isAsking { return d.status == .finished ? "Already here. Choose where to keep it." : d.status == .paused ? "" : d.status == .failed ? d.received == 0 ? "Nothing has arrived yet" : "\(Words.size(d.received)) so far" : d.isElsewhere || d.received == 0 ? Words.status(d) : "Already on its way, \(Words.size(d.received)) so far" }
            if d.isElsewhere, d.isRunning { return d.total.map { "About \(Words.size($0)). Then it comes here" } ?? "Then it comes here" }
            let end = d.isAllOrNothing ? ", can’t be paused" : ""
            guard let total = d.total else { return Words.size(d.received) + end }
            return "\(Words.size(d.received)) of \(d.live.totalIsExact ? "" : "about ")\(Words.size(total))\(end)"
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
            }
            // What went wrong is explained below.
            else if d.status == .paused, !d.record.waitsForData { Text("Paused") } else if d.status != .failed { StatusText(d: d) }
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
                case .closed: Button("Look inside", action: look).buttonStyle(.plain).foregroundStyle(Palette.waterText).fontWeight(.medium).help("Shows the files in this ZIP, so you can take only the ones you need")
                case .looking: Text("Looking inside")
                case .failed(let why, let isFinal):
                    Text(isFinal ? why : "Couldn’t look inside").lineLimit(1).help(why)
                    if !isFinal { Button("Try again", action: look).buttonStyle(.plain).foregroundStyle(Palette.waterText).fontWeight(.medium).fixedSize() }
                case .open: Button("Take the whole file") { inside = .closed }.buttonStyle(.plain).foregroundStyle(Palette.waterText).fontWeight(.medium)
                }
            }
            if stage == .running { Connections(d: d, isOpen: $showsConnections) }
        }
        .font(.callout).foregroundStyle(.secondary)
    }

    private var isZip: Bool { d.record.source == nil && (fullName as NSString).pathExtension.lowercased() == "zip" && d.status != .failed && d.resumable != false && d.record.request.url.scheme?.lowercased().hasPrefix("http") == true }

    private func look() {
        inside = .looking
        Task {
            do {
                let index = try await center.lookInside(d)
                picked = Set(index.entries.filter(\.canBePicked).prefix(Snapshots.isRunning ? 3 : .max).map(\.id))
                inside = index.entries.isEmpty ? .failed("This ZIP is empty", isFinal: true) : .open(index)
            } catch {
                // A server that is busy has time later. But one that only sends whole files goes on doing that, and what isn't a ZIP never will be one.
                let why = DownloadError(error), isFinal = if case .unsupported = why { true } else { false }
                inside = .failed(why.message, isFinal: isFinal)
            }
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

    /// Until when the data limit holds it back. Before that, resuming it does nothing.
    private var heldUntil: Date? { stage == .running && d.record.waitsForData ? center.dataLimitUntil : nil }

    @ViewBuilder private var trouble: some View {
        if let heldUntil { DataLimitNote(center: center, until: heldUntil) }
        if stage == .asking, d.record.source == nil, d.mime?.lowercased().hasPrefix("text/html") == true { webPage }
        else if stage == .asking, let twin = center.twin(of: d) { known(twin) }
        if case .authRequired(let text)? = d.record.error {
            // After a redirect, that isn't necessarily the server in the link.
            let site = text.flatMap { Site(URL(string: $0)) } ?? Site(d.record.request.url)
            Panel { SignInFields(site: site) { center.signIn(d, user: $0, password: $1, at: site) } }
        } else if d.record.error == .fileChanged {
            Panel {
                Label(DownloadError.fileChanged.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(d.ink).fixedSize(horizontal: false, vertical: true)
                if d.record.source == nil {
                    HStack {
                        Text("If only its date is new, you can go on.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Continue anyway") { center.continueAnyway(d) }
                    }
                }
            }
        } else if stage == .running, d.record.source?.needsBrowser == true, state.isUpdatingLink || d.record.error?.needsFreshLink == true {
            // The addresses of its pieces came from a player, and only a player can get new ones.
            Panel {
                Label(d.record.error == .differentFile ? "That was another video, or another quality" : "This video’s address has expired", systemImage: "link").fontWeight(.medium).foregroundStyle(d.ink).fixedSize(horizontal: false, vertical: true)
                Text("Play the video in your browser and click Download there, in the same quality as before. It carries on from here.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if d.record.page != nil { OpenPageButton(d: d, windows: windows) }
            }
        } else if stage != .done, d.hasLink, stage == .running && state.isUpdatingLink || d.record.error?.needsFreshLink == true && (stage == .running || d.record.source == nil) || d.isRefused {
            Panel {
                if let error = d.record.error {
                    Label(d.isRefused ? "The site doesn’t give this file to Downpour" : error.needsFreshLink && error != .differentFile ? "This link has expired" : error.message, systemImage: "link").fontWeight(.medium).foregroundStyle(d.ink).fixedSize(horizontal: false, vertical: true)
                }
                UpdateLinkFields(d: d, center: center, windows: windows) { state.isUpdatingLink = false }
            }
        } else if let need = d.lacksRoom {
            // As soon as there is enough, there is nothing to say about it any more.
            let isSolved = room.map { $0.folder == tightPlace && $0.takes(need) } ?? false
            if stage != .asking || !isSolved { noRoom(need) }
        } else if stage == .running, case .cannotWrite? = d.record.error, d.record.source == nil || d.record.ready != nil {
            locked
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
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(d.ink).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Link services…") { windows.showSettings(.links) }
                    if let url = order.isTorrent ? d.record.page : d.record.request.url { Button("Open web page") { windows.launch(url) } }
                }
            }
        } else if let problem = Words.problem(d) {
            Panel {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(d.ink).fixedSize(horizontal: false, vertical: true)
                if case .site? = d.record.source, case .network? = d.record.error, d.received > 0 {
                    HStack {
                        Text("If that’s enough, you can have these pages now.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Take these pages") { center.makeDo(d) }
                    }
                }
            }
        } else if let note = d.record.note { Text(note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    }

    /// It doesn't fit. That is nobody's fault, and there are two ways out.
    private func noRoom(_ need: Int64) -> some View {
        Panel {
            Label(Words.lack(of: need, in: room?.folder == tightPlace ? room : nil), systemImage: "internaldrive").fixedSize(horizontal: false, vertical: true)
            // Only a file can begin again somewhere else. While the window asks, so can what comes from a link service.
            let canMove = d.record.source == nil || stage == .asking && d.growsInItsFolder
            if !isWorthATry {
                // What has arrived can't go along to another disk, and that may be most of it.
                let begins = d.received > 1_000_000 ? "Make some room, and it goes on where it is. On another disk, it begins again." : "Choose a folder on another disk, or make some room on this one."
                Text(canMove ? begins : "Make some room, and it can go on.").foregroundStyle(.secondary)
                if canMove { if d.received > 1_000_000 { Button("Choose another folder…", action: choose) } else { primary("Choose another folder…", choose) } }
            } else if canMove, stage == .running { Button("Choose another folder…", action: choose) }
        }
    }

    /// Nothing can be saved in its folder, perhaps because the disk isn't connected. That may change, but it doesn't have to wait for that.
    private var locked: some View {
        Panel {
            Label(Words.problem(d) ?? "", systemImage: "exclamationmark.triangle.fill").foregroundStyle(d.ink).fixedSize(horizontal: false, vertical: true)
            if d.record.ready != nil { Text("All of it has arrived. It only has to be put somewhere.").foregroundStyle(.secondary) }
            else if d.received > 1_000_000 { Text("Once \(Words.folder(d.record.part.deletingLastPathComponent())) can be used again, it goes on there. In another folder, it begins again.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Button("Choose another folder…", action: choose)
        }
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
                    Button("Show in Finder") { if windows.showInFinder([twin]) { windows.closeCard(d) } }
                }
            }
        }
    }

    /// Asks before something is lost, in the words that the list has for it.
    private func ask(_ question: CardState.Question) -> some View {
        Panel {
            Text(question == .remove ? Words.removal(of: [d]) : Words.startingOver).fontWeight(.medium).lineLimit(3).truncationMode(.middle)
            Text(question == .remove ? Words.removalCosts : Words.startingOverCosts(d.received)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Where to save

    private var destination: some View {
        VStack(alignment: .leading, spacing: 10) {
            place
            let file = folder.appendingPathComponent(FileNaming.sanitize(fullName))
            if picking == nil, FileManager.default.fileExists(atPath: file.path) {
                HStack(spacing: 6) {
                    Text("There is already a file with this name.").foregroundStyle(.secondary)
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
            Picker("Type", selection: Binding { category } set: { category = $0; folderIsMine = true; folder = center.settings.folder(for: center.settings.category(id: $0)) }) {
                ForEach(center.settings.categories) { Label($0.name, systemImage: $0.symbol).tag($0.id) }
            }
            .labelsHidden().fixedSize()
            Text(Words.folder(folder)).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).help(Words.path(folder)).accessibilityLabel(Words.spoken(folder: folder))
            Button("Choose…", action: choose)
        }
    }

    private func follow() {
        guard !folderIsMine else { return }
        let c = center.settings.category(for: fullName)
        category = c.id
        folder = center.settings.folder(for: c)
    }

    private func choose() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Save here"
        p.directoryURL = stage == .running ? d.record.folder : folder
        p.level = .modalPanel
        guard p.runModal() == .OK, let url = p.url else { return }
        if stage == .running { center.begin(d, in: url) } else { folder = url; folderIsMine = true }
    }

    // MARK: Buttons

    @ViewBuilder private var actions: some View {
        HStack(spacing: 10) {
            switch stage {
            case .asking:
                Button("Cancel", role: .cancel) { windows.closeCard(d) }.keyboardShortcut(.cancelAction)
                Spacer()
                // Without room, choosing another folder is the only thing that helps, and then it begins with “Download”.
                if d.status == .failed, d.lacksRoom == nil, !isWorthATry { Button("Try again") { center.begin(d) } }
                if isHere {
                    Button("Save and open") {
                        // It has only just taken the place of another button, which may be the one that was meant.
                        guard Date().timeIntervalSince(d.record.finished ?? .distantPast) > 0.4 else { return }
                        center.setAfter(.open, for: d)
                        accept(later: false)
                    }
                } else { later.disabled(picking?.isEmpty == true || someFiles?.isEmpty == true) }
                let title = (picking?.count ?? someFiles?.count).map { $0 == 1 ? "Download 1 file" : "Download \($0) files" } ?? (isHere ? "Save" : "Download")
                // The way on may be another button then, further up.
                if d.status == .failed, !isWorthATry { Button(title) {}.disabled(true) }
                else { primary(title) { accept(later: false) }.disabled(picking?.isEmpty == true || someFiles?.isEmpty == true) }
            case .running:
                if let question = state.question {
                    Spacer()
                    Button { answer(question) } label: { Text(question == .remove ? "Remove from list" : "Start over").foregroundStyle(Palette.clayButton) }
                    primary("Keep it") { state.question = nil }
                        // Escape means the same, and doesn't hide the window with the question in it.
                        .background { Button("Keep it") { state.question = nil }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
                } else {
                    // Not with Escape: that hides the window.
                    Button("Cancel") { put(.remove, ifMoreThan: 10_000_000) }.disabled(d.status == .finished)
                    options
                    Spacer()
                    Button("Hide") { windows.closeCard(d) }.keyboardShortcut(.cancelAction)
                    next
                }
            case .done:
                Toggle("Don’t show this again", isOn: Binding { !center.settings.showCompleteWindow } set: { center.settings.showCompleteWindow = !$0 }).foregroundStyle(.secondary)
                    .help("You can turn this back on in Settings > General")
                Spacer()
                Button("Close") { windows.closeCard(d) }.keyboardShortcut(.cancelAction)
                Button("Show in Finder", action: show)
                primary("Open") { if windows.openFiles([d]) { windows.closeCard(d) } }
            }
        }
    }

    /// What most people want next. While it downloads, that is nothing, so no button stands out then, and none belongs to Return.
    @ViewBuilder private var next: some View {
        if d.canPause { Button("Pause") { center.pause(d) }.help("It carries on later from the same place") }
        else if d.status == .failed, d.record.error?.needsRestart == true {
            Button("Start over…") { put(.startOver, ifMoreThan: 1_000_000) }
            // By now, somebody may have put it back.
            if case .partGone? = d.record.error { primary("Try again") { center.begin(d) } }
        }
        else if d.canResume, heldUntil == nil {
            let title = d.status == .failed ? "Try again" : "Resume"
            // The same link won't do, or the user wants another one. Then the way on is further up.
            if d.record.error?.needsFreshLink == true || d.isRefused || d.wantsPassword || d.lacksRoom != nil && !isWorthATry || state.isUpdatingLink { Button(title) { state.isUpdatingLink = false; center.begin(d) } } else { primary(title) { center.begin(d) } }
        }
    }

    /// Asks first if there is something to lose.
    private func put(_ question: CardState.Question, ifMoreThan bytes: Int64) {
        guard d.received > bytes else { return answer(question) }
        state.question = question
        AccessibilityNotification.Announcement(question == .remove ? Words.removal(of: [d]) : Words.startingOver).post()
    }

    private func answer(_ question: CardState.Question) {
        state.question = nil
        switch question {
        case .remove: windows.closeCard(d); center.remove([d], deleteFiles: false)
        case .startOver: center.startOver(d)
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
        Menu {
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
            Button("Start over…") { put(.startOver, ifMoreThan: 1_000_000) }
            if let page = d.record.page { Button("Open web page") { windows.launch(page) } }
        }
        // VoiceOver goes by the picture, and would call this one "More".
        label: { Image(nsImage: NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "Options") ?? NSImage()) }
        .menuIndicator(.hidden).fixedSize().help("Options")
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

/// Opens the page that a download came from, in a browser from which the next click on it comes here.
struct OpenPageButton: View {
    let d: Download
    let windows: WindowManager
    /// Whether something else is the way on already.
    var isSecond = false

    var body: some View {
        // If that isn't the browser that people expect, it says which.
        let other = windows.browser?.listener.flatMap { $0.isUsual ? nil : $0.browser.name }
        let button = Button(other.map { "Open in \($0)" } ?? (d.record.page == nil ? "Open the link" : "Open web page")) { windows.openPage(of: d) }
        // While something is downloading, no button stands out.
        if isSecond || d.isRunning { button } else { button.primary() }
    }
}

struct UpdateLinkFields: View {
    let d: Download
    let center: DownloadCenter
    let windows: WindowManager
    let done: () -> Void
    @State private var text = ""
    private var link: URL? { Links.entered(text).first }

    var body: some View {
        // A link that somebody has pasted comes from no page, but the browser can open it if the site lets it.
        let hasPage = d.record.page != nil || d.isRefused
        if hasPage, windows.browser?.everConnected == true {
            Text(way).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            OpenPageButton(d: d, windows: windows, isSecond: link != nil)
            Text("Or paste a new link to the same file.").foregroundStyle(.secondary)
            fields
        } else {
            Text((d.isRefused ? "You probably have to be signed in there. " : "") + "Paste a new link to the same file." + (d.received > 0 ? " The \(Words.size(d.received)) you have is kept." : "")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            fields
            if hasPage {
                HStack(spacing: 6) {
                    Text("Or get it from the web page it came from.").foregroundStyle(.secondary)
                    Button("Open web page") { windows.openPage(of: d) }.buttonStyle(.plain).foregroundStyle(Palette.waterText).fontWeight(.medium)
                }
            }
        }
    }

    /// Everything there is to do on that page. It covers this window once it is open, so this comes first.
    private var way: String {
        if d.record.page == nil { return "You probably have to be signed in there. Open the link in your browser and sign in, and the download comes here." }
        // The browser says so when it is clicked there. If Downpour hears from none, the link has to come by hand.
        let click = windows.browser?.listener != nil ? " and click the download there once more." : "\(d.isRefused ? "" : ",") right-click the download there, copy its link and paste it here."
        // Not divided at the end of a line.
        let end = d.received == 0 ? "" : " " + (Words.percent(d.progress).map { "It goes on at \($0)." } ?? "It goes on from here.").replacingOccurrences(of: " ", with: "\u{A0}")
        return (d.isRefused ? "You probably have to be signed in. Open the web page, sign in," : "Open the web page") + click + end
    }

    private var fields: some View {
        HStack {
            TextField("New link", text: $text, prompt: Text(verbatim: "https://")).textFieldStyle(.roundedBorder).labelsHidden().onSubmit(go)
            PasteButton(payloadType: String.self) { text = $0.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }.labelStyle(.iconOnly)
            // With a link in the field, this is the way on.
            if link != nil, !d.isRunning { Button("Continue", action: go).primary() } else { Button("Continue", action: go).disabled(link == nil) }
        }
    }

    private func go() {
        guard let link else { return }
        text = "" // Return can mean both the field and the button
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
            // With a name in the field, this is the way on, and Return means it.
            if user.isEmpty { Button("Sign in", action: go).disabled(true) } else { Button("Sign in", action: go).primary() }
        }
        .textFieldStyle(.roundedBorder)
        .onAppear { if let site, let saved = Logins.find(site) { user = saved.user; password = saved.password } }
        Toggle("Remember in my keychain", isOn: $remember)
    }

    private func go() {
        // The tests leave the keychain alone.
        if remember, !Snapshots.isRunning, let site { Logins.save(site, user: user, password: password) }
        submit(user, password)
    }
}

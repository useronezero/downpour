import DownpourCore
import SwiftUI

/// What looks through a page. Pictures and tests put something in its place that only pretends to.
protocol PageSearch: AnyObject {
    func start()
    func stop()
    func add(_ leads: [ContentFinder.Lead], cookies: [BrowserCookie])
    func news() -> (ContentFinder.Progress, [ContentFinder.Found])
}
extension ContentFinder: PageSearch {}

/// One page, what has been found on it so far, and what the user makes of that.
@MainActor @Observable
final class FinderModel {
    typealias Kind = FinderList.Kind
    /// A find that turns out to be of another type leaves its line, and gets a new one with its own kind.
    enum Line: Hashable { case title(Kind), find(Int, Kind), pictures([Int]) }
    enum When { case atOnce, inTurn, later }

    /// Nil until the user has said which.
    private(set) var page: URL?
    private(set) var title: String?
    private(set) var isLooking = false
    /// The browser is still going through the page, and what it comes across will follow.
    private(set) var isBrowserLooking = false
    /// The user has stopped it before it was done.
    private(set) var wasStopped = false
    private(set) var progress = ContentFinder.Progress()
    private(set) var list = FinderList()
    /// What has become of those that were taken.
    private(set) var downloads: [Int: Download] = [:]

    /// Nil for all types.
    var kind: Kind? { didSet { if kind != oldValue { arrange() } } }
    var words = "" { didSet { if words != oldValue { arrange() } } }
    var saveIn = SaveIn.types
    /// What the filters leave, in order, and how that is spread over lines.
    private(set) var shown: [Int] = []
    private(set) var lines: [Line] = []
    /// How many pictures fit side by side.
    var columns = 5 { didSet { if columns != oldValue { arrange() } } }
    /// The find that the keyboard is at. It is only pointed out to those who use the keyboard.
    private(set) var current: Int?
    private(set) var showsCurrent = false

    @ObservationIgnored private(set) var thumbnails: Thumbnails?
    @ObservationIgnored let cache = NSCache<NSURL, NSImage>()
    /// Gives the keyboard to the list.
    @ObservationIgnored var takeKeyboard: () -> Void = {}
    /// Opens the window of a download.
    @ObservationIgnored let showProgress: (Download) -> Void
    /// Typing in the list is looking for something. This passes the key on to the field for that.
    @ObservationIgnored var startTyping: (NSEvent) -> Void = { _ in }

    @ObservationIgnored private let center: DownloadCenter
    @ObservationIgnored private let engine: VideoEngine
    @ObservationIgnored private var visitor: RequestSpec?
    @ObservationIgnored private var leads: [ContentFinder.Lead]?
    @ObservationIgnored private var search: (any PageSearch)?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var leavesOutYouTube = false
    /// Until when the browser may still have something to say.
    @ObservationIgnored private var listensUntil = Date.distantPast
    /// What is on screen is from the search before, and stays there until this one has something to show.
    @ObservationIgnored private var startsOver = false

    #if DEBUG
    static var pretender: ((URL, [ContentFinder.Lead], RequestSpec) -> any PageSearch)? = Echo.isWanted ? Echo.init : nil
    #endif

    init(center: DownloadCenter, engine: VideoEngine, showProgress: @escaping (Download) -> Void) {
        self.center = center
        self.engine = engine
        self.showProgress = showProgress
        cache.totalCostLimit = 128 << 20
    }

    // MARK: Looking

    /// - Parameters:
    ///   - leads: what the browser has come across on the page. Nil if it doesn't have it open.
    ///   - visitor: who to be: the browser's cookies, for pages that need a login.
    ///   - isAll: false if the browser is still going through the page, and more will come.
    ///   - leavesOutYouTube: for the extension from Google's store.
    func look(at page: URL, title: String? = nil, leads: [ContentFinder.Lead]? = nil, visitor: RequestSpec? = nil, isAll: Bool = true, leavesOutYouTube: Bool = false) {
        search?.stop()
        self.page = page
        self.title = title.flatMap { $0.isEmpty ? nil : $0 }
        self.leads = leads
        self.visitor = visitor
        self.leavesOutYouTube = leavesOutYouTube
        progress = ContentFinder.Progress()
        startsOver = true
        thumbnails = Thumbnails(on: page, proxy: center.settings.proxy)
        search = nil
        #if DEBUG
        search = Self.pretender?(page, leads ?? [], visitor ?? RequestSpec(url: page))
        // The page is made up, but its pictures come from this Mac.
        if search != nil, let demo = ProcessInfo.processInfo.environment["DOWNPOUR_DEMO"].flatMap(URL.init(string:)) { thumbnails = Thumbnails(on: demo) }
        #endif
        search = search ?? ContentFinder(page: page, title: self.title, leads: leads, visitor: visitor, proxy: center.settings.proxy, leavesOutYouTube: leavesOutYouTube) { [engine] in await engine.renew() }
        search?.start()
        listen(isAll)
    }

    /// From the beginning, or if the user has stopped it, from there.
    func lookAgain() {
        if wasStopped, let search { search.start(); listen(true) }
        else if let page { look(at: page, title: title, leads: leads, visitor: visitor, leavesOutYouTube: leavesOutYouTube) }
    }

    /// More from the browser, which is going through the page while this does the same.
    func add(_ more: [ContentFinder.Lead], cookies: [BrowserCookie] = [], isAll: Bool) {
        if leads?.count ?? 0 < 20_000 { leads = (leads ?? []) + more }
        if let old = visitor?.cookies { visitor?.cookies = old + cookies.filter { !old.contains($0) }.prefix(5000) }
        search?.add(more, cookies: cookies)
        // Nobody wants to see more after pressing "Stop". It is there when they want to go on.
        if !wasStopped { listen(isAll) }
    }

    private func listen(_ isAll: Bool) {
        // The browser could be closed in the middle of it, and then there would be no end to the waiting.
        listensUntil = Date().addingTimeInterval(isAll ? 0.6 : 20)
        isLooking = true
        isBrowserLooking = !isAll
        wasStopped = false
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.update() } }
    }

    func update() {
        guard let (now, news) = search?.news() else { return }
        let isDone = now.isDone && Date() > listensUntil
        if startsOver, !news.isEmpty || isDone {
            startsOver = false
            (list, downloads, current, showsCurrent) = (FinderList(), [:], nil, false)
            arrange()
        }
        // The download of one that has gone belongs to the one that stands for it now, if there is one.
        for f in news where f.isGone { if let d = downloads.removeValue(forKey: f.id), let heir = f.heir { downloads[heir] = downloads[heir] ?? d } }
        if !news.isEmpty, list.add(news) { recognize(news); arrange() }
        if progress != now { progress = now }
        if isDone { rest() }
    }

    /// For the user. Once everything has been looked at here, it depends on the browser.
    var doing: String { progress.isDone && isBrowserLooking ? "Looking through the page in your browser" : progress.doing.isEmpty ? "Looking" : progress.doing }

    private func rest() {
        timer?.invalidate()
        timer = nil
        isLooking = false
    }

    func stop() {
        guard isLooking else { return }
        search?.stop()
        update()
        rest()
        wasStopped = true
    }

    /// Some of it may be among the user's downloads already.
    private func recognize(_ news: [ContentFinder.Found]) {
        let known = Dictionary(center.visible.map { ($0.record.request.url, $0) }) { $1 }
        guard !known.isEmpty else { return }
        for f in news where downloads[f.id] == nil {
            guard let offer = list.offer(for: f.id), let d = known[offer.request.url] else { continue }
            // Several videos on one page share its address. A player's belongs to a single one, whatever that is called by now.
            if case .tool = d.record.source, offer.request.url == page, (d.record.name as NSString).deletingPathExtension != (f.name as NSString).deletingPathExtension { continue }
            downloads[f.id] = d
            list.setTaken([f.id])
        }
    }

    // MARK: Showing

    /// The types there are.
    var kinds: [Kind] { Kind.allCases.filter { list.count(of: $0) > 0 } }

    private func arrange() {
        if let kind, list.count(of: kind) == 0 { self.kind = nil; return }
        let groups = list.groups(kind, matching: words), ids = groups.flatMap(\.ids)
        let new: [Line] = kind == .picture ? stride(from: 0, to: ids.count, by: columns).map { .pictures(Array(ids[$0..<min($0 + columns, ids.count)])) }
            : groups.flatMap { g in (kind == nil ? [.title(g.kind)] : []) + g.ids.map { .find($0, g.kind) } }
        if shown != ids { shown = ids }
        if lines != new { lines = new }
    }

    // MARK: Choosing

    /// A click ticks. With Shift, it does the same to everything since the last one. A double click downloads.
    func click(_ id: Int, count: Int, shift: Bool) {
        takeKeyboard()
        showsCurrent = false
        if count == 2 {
            list.tick([id], !list.ticked.contains(id)) // as it was before the first click
            // One that is on its way already isn't wanted a second time.
            if let d = download(of: id) { return showProgress(d) }
            return download([id], .atOnce)
        }
        guard count < 2 else { return }
        if shift, let last = current, let a = shown.firstIndex(of: last), let b = shown.firstIndex(of: id) { list.tick(shown[min(a, b)...max(a, b)], list.ticked.contains(last)) }
        else { list.tick([id], !list.ticked.contains(id)) }
        current = id
    }

    func setTicked(_ id: Int, _ on: Bool) { list.tick([id], on); current = id }
    func tickAll() {
        // What the user has removed from the list of downloads isn't theirs any more.
        list.setTaken(downloads.keys.filter { download(of: $0) == nil }, false)
        list.tick(list.selectable(of: shown), true)
    }
    func tickNone() { list.tick(shown, false) }
    var allAreTicked: Bool { !shown.isEmpty && list.ticked.isSuperset(of: list.selectable(of: shown)) }

    func choose(_ choice: MediaChoice, for id: Int) { list.choose(choice, for: id) }
    func choose(_ quality: FinderList.Quality) { list.choose(quality, for: list.ticked) }

    /// Moves the keyboard's place. Pressing an arrow key for the first time only shows where that is, but a leap is one.
    func move(by step: Int, isLeap: Bool = false) {
        guard !shown.isEmpty else { return }
        if isLeap { showsCurrent = true; current = current ?? shown[0] }
        let now = current.flatMap(shown.firstIndex(of:))
        current = shown[now.map { showsCurrent ? min(max($0 + step, 0), shown.count - 1) : $0 } ?? 0]
        showsCurrent = true
    }

    func tickCurrent() {
        guard let current, shown.contains(current) else { return }
        showsCurrent = true
        list.tick([current], !list.ticked.contains(current))
    }

    // MARK: Downloading

    /// In the order in which they are shown, which is also the order in which they will be downloaded.
    var picked: [Int] { list.groups().flatMap { $0.ids.filter(list.ticked.contains) } }

    func download(_ ids: [Int], _ when: When) {
        let folder = saveIn.folder(for: page?.host, center)
        let offers = ids.compactMap { id in list.offer(for: id, in: folder).map { (id, $0) } }, added = center.add(offers.map(\.1))
        for ((id, _), d) in zip(offers, added) { downloads[id] = d }
        list.setTaken(offers.map(\.0))
        switch when {
        case .atOnce: added.forEach(center.begin)
        case .inTurn: center.download(added)
        case .later: center.enqueue(added)
        }
    }

    /// Nil if it hasn't been taken, or has been removed from the list of downloads since.
    func download(of id: Int) -> Download? { downloads[id].flatMap { center[$0.id] } }
    /// Whether this window says what becomes of it.
    func isShowing(_ d: Download) -> Bool { downloads.values.contains { $0 === d } }
}

extension FinderList.Kind {
    var title: String {
        switch self { case .video: "Videos"; case .audio: "Music"; case .picture: "Pictures"; case .document: "Documents"; case .archive: "Archives"; case .program: "Programs"; case .other: "Other" }
    }
}

/// Everything on a page that can be downloaded, as it is found.
struct FinderView: View {
    @Bindable var model: FinderModel
    let center: DownloadCenter
    let windows: WindowManager

    @FocusState private var isTyping: Bool
    @State private var address: String

    init(model: FinderModel, center: DownloadCenter, windows: WindowManager, address: String = "") {
        self.model = model; self.center = center; self.windows = windows
        _address = State(initialValue: address)
    }

    var body: some View {
        VStack(spacing: 0) {
            Group { if model.page == nil { question } else { header } }.padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
            if model.list.count > 0 { filters.padding(.horizontal, 16).padding(.bottom, 12) }
            if let note = model.progress.note, !model.isLooking || model.list.count > 0 {
                Label(note, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 12)
            }
            Divider()
            if model.list.count > 0 {
                FindsTable(model: model).overlay { if model.shown.isEmpty { ContentUnavailableView.search(text: model.words) } }
                Divider()
                bottom.padding(12)
            } else { empty.frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .tint(Palette.water)
        .frame(minWidth: 620, minHeight: 420)
    }

    // MARK: Which page

    private var url: URL? { Links.typed(address).flatMap { $0.scheme?.lowercased().hasPrefix("http") == true ? $0 : nil } }

    private var question: some View {
        HStack {
            TextField("Address", text: $address, prompt: Text(verbatim: "example.com/video")).textFieldStyle(.roundedBorder).labelsHidden().focused($isTyping).onSubmit(look)
            PasteButton(payloadType: String.self) { address = $0.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }.labelStyle(.iconOnly)
            Button("Look", action: look).buttonStyle(.borderedProminent).disabled(url == nil)
        }
        .onAppear { isTyping = true }
    }

    private func look() {
        guard let url else { return }
        isTyping = false
        model.look(at: url)
    }

    private func address(of page: URL?) -> String {
        let text = page?.separated.url.absoluteString ?? ""
        return text.range(of: "://").map { String(text[$0.upperBound...]) } ?? text
    }

    /// Fills up as more is found, quickly at first.
    private var level: Double { 0.1 + 0.7 * Double(model.list.count) / Double(model.list.count + 25) }

    private var header: some View {
        HStack(spacing: 14) {
            Gauge(spans: [Stretch(start: 0, filled: level, end: 1, active: model.isLooking)], speed: 1e6, isActive: model.isLooking, radius: 8).frame(width: 40, height: 40).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.title ?? model.page?.host ?? "").font(.title3.weight(.semibold)).lineLimit(1)
                HStack(spacing: 14) {
                    // Without a title, the name of the website takes its place. Then this says which page.
                    Text(model.title == nil ? address(of: model.page) : model.page?.host ?? "").truncationMode(.middle).layoutPriority(model.title == nil ? 0 : 1)
                    if model.isLooking { Text(model.doing) }
                }
                .foregroundStyle(.secondary).lineLimit(1)
            }
            .help(model.page?.absoluteString ?? "")
            Spacer(minLength: 0)
            if model.isLooking { Button("Stop") { model.stop() } } else { Button(model.wasStopped ? "Go on" : "Look again") { model.lookAgain() } }
            if model.list.count > 0 { FilterField(model: model).frame(width: 150) }
        }
    }

    // MARK: What to show

    /// With a page that has some of everything in a narrow window, they can be scrolled.
    private var filters: some View {
        let chips = HStack(spacing: 6) {
            chip("All", nil, model.list.count)
            ForEach(model.kinds, id: \.self) { chip($0.title, $0, model.list.count(of: $0)) }
        }
        return ViewThatFits(in: .horizontal) {
            chips.fixedSize()
            ScrollView(.horizontal, showsIndicators: false) { chips.padding(.trailing, 24) }
                .mask { HStack(spacing: 0) { Color.black; LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 28) } }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chip(_ name: String, _ kind: FinderModel.Kind?, _ count: Int) -> some View {
        func label(_ count: Int) -> some View { HStack(spacing: 5) { Text(name); Text("\(count)").opacity(0.6).monospacedDigit() } }
        return Toggle(isOn: Binding { model.kind == kind } set: { _ in model.kind = kind }) {
            // With room for a larger number, so that counting up doesn't push the others around.
            label(max(count, kind == nil || kind == .picture ? 100 : 10)).hidden().overlay { label(count).fixedSize() }
        }
        .toggleStyle(ChipStyle())
        .accessibilityLabel("\(name), \(count)")
    }

    // MARK: Nothing to show

    @ViewBuilder private var empty: some View {
        if model.page == nil {
            ContentUnavailableView("Which page?", systemImage: "sparkle.magnifyingglass", description: Text("Downpour looks through it for videos, music, pictures and files. You choose what to download."))
        } else if model.isLooking {
            VStack(spacing: 16) {
                Gauge(spans: [], speed: 1e7, isActive: true, radius: 14).frame(width: 168, height: 96).accessibilityHidden(true)
                Text("Whatever can be downloaded shows up here.").foregroundStyle(.secondary)
            }
        } else {
            ContentUnavailableView {
                Label(model.progress.problem == nil ? "Nothing found" : "This page couldn’t be read", systemImage: "drop")
            } description: {
                Text(model.progress.problem ?? "If there is a video, start it in your browser, and use Downpour’s button there. If the page needs a login, log in there first.")
            } actions: {
                Button("Open the page") { if let page = model.page { NSWorkspace.shared.open(page) } }
            }
        }
    }

    // MARK: What to do with it

    private var bottom: some View {
        let picked = model.picked, size = model.list.size(of: picked), qualities = model.list.qualities(of: picked)
        return HStack(spacing: 10) {
            SaveInMenu(place: $model.saveIn, host: model.page?.host)
            Button { if model.allAreTicked { model.tickNone() } else { model.tickAll() } } label: { Text("Select none").hidden().overlay { Text(model.allAreTicked ? "Select none" : "Select all") } }.fixedSize()
                .accessibilityLabel(model.allAreTicked ? "Select none" : "Select all")
            if picked.count(where: { (model.list[$0]?.choices.count ?? 0) > 1 }) > 1 {
                Menu("Quality") { ForEach(qualities, id: \.self) { q in Button(q.name) { model.choose(q) } } }.fixedSize()
            }
            ViewThatFits(in: .horizontal) {
                if size.bytes > 0 {
                    Text((size.isAll ? "" : "over ") + Words.size(size.bytes)).fixedSize()
                    Text((size.isAll ? "" : "> ") + Words.size(size.bytes)).font(.callout).fixedSize()
                }
                Color.clear.frame(width: 0, height: 0)
            }
            .foregroundStyle(.secondary).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
            Button("Add to queue") { model.download(picked, .later) }.fixedSize().disabled(picked.isEmpty)
            Button(picked.isEmpty ? "Download" : picked.count == 1 ? "Download 1 file" : "Download \(picked.count) files") { model.download(picked, .inTurn) }.primary().fixedSize().disabled(picked.isEmpty)
        }
    }
}

/// AppKit's own search field, because typing in the list has to reach it without losing a letter.
private struct FilterField: NSViewRepresentable {
    let model: FinderModel

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = "Filter"
        field.delegate = context.coordinator
        model.startTyping = { [weak field] key in if field?.window?.makeFirstResponder(field) == true { field?.currentEditor()?.keyDown(with: key) } }
        return field
    }

    func updateNSView(_ field: Field, context: Context) { if field.stringValue != model.words { field.stringValue = model.words } }

    final class Field: NSSearchField {
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.charactersIgnoringModifiers == "f", event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return super.performKeyEquivalent(with: event) }
            return window?.makeFirstResponder(self) == true
        }
    }

    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        private let model: FinderModel
        init(_ model: FinderModel) { self.model = model }

        func controlTextDidChange(_ notification: Notification) { model.words = (notification.object as? NSSearchField)?.stringValue ?? "" }

        /// Escape shows everything again. The down arrow and Return go on in the list. Return must not download yet: it
        /// would also take what the filter hides.
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard [#selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertNewline(_:))].contains(command) else { return false }
            if command == #selector(NSResponder.cancelOperation(_:)) { model.words = "" }
            model.takeKeyboard()
            return true
        }
    }
}

extension Links {
    /// An address the way people type it, which is without "https://".
    static func typed(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return find(in: text.contains("://") ? text : "https://" + text).first.flatMap { $0.host?.contains(".") == true || $0.host == "localhost" ? $0 : nil }
    }

    /// The address on the clipboard. Newer versions of macOS ask the user before an app may look there by itself, unless
    /// they have allowed it for good. That would be more of a bother than pasting, so then it isn't even tried.
    @MainActor static var copied: String? {
        guard !Trace.isOn, !Snapshots.isRunning else { return nil }
        if #available(macOS 15.4, *), NSPasteboard.general.accessBehavior != .alwaysAllow { return nil }
        guard let text = NSPasteboard.general.string(forType: .string), text.count < 4000 else { return nil }
        let links = find(in: text)
        return links.count == 1 ? links[0].absoluteString : nil
    }
}

// MARK: - Where to put it

/// Where to save several files at once.
enum SaveIn: Hashable {
    case site, types, other(URL)

    /// Nil for the folder of each type.
    @MainActor func folder(for host: String?, _ center: DownloadCenter) -> URL? {
        switch self {
        case .types: nil
        case .other(let u): u
        case .site: center.settings.folder(for: .other).appendingPathComponent(Self.name(host), isDirectory: true)
        }
    }

    func title(for host: String?) -> String {
        switch self { case .site: "Save in “\(Self.name(host))”"; case .types: "Save by type"; case .other(let u): "Save in “\(u.lastPathComponent)”" }
    }

    private static func name(_ host: String?) -> String { FileNaming.sanitize(host ?? "Website") }
}

struct SaveInMenu<More: View>: View {
    @Binding var place: SaveIn
    let host: String?
    @ViewBuilder var more: More

    var body: some View {
        Menu(place.title(for: host)) {
            Picker("Save in", selection: $place) {
                Text("A folder for this website").tag(SaveIn.site)
                Text("The folder for each type").tag(SaveIn.types)
                if case .other(let u) = place { Text(u.lastPathComponent).tag(place) }
            }
            .pickerStyle(.inline)
            Button("Choose…", action: choose)
            more
        }
        .fixedSize()
    }

    private func choose() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Save here"
        if p.runModal() == .OK, let u = p.url { place = .other(u) }
    }
}

extension SaveInMenu where More == EmptyView {
    init(place: Binding<SaveIn>, host: String?) { self.init(place: place, host: host) {} }
}

import DownpourCore
import QuickLook
import SwiftUI

enum Shelf: Hashable {
    case all, unfinished, finished, queue(String), category(String)

    @MainActor func holds(_ d: Download) -> Bool {
        switch self {
        case .all: true
        case .unfinished: d.status != .finished
        case .finished: d.status == .finished
        case .queue(let id): d.record.inQueue && d.record.queue == id && d.status != .finished
        case .category(let id): d.record.category == id
        }
    }
}

/// What the main window shows, what is chosen there, and what can be done with that. The keys, the menu at the top of the screen and
/// the one behind a right click all do the same.
@MainActor @Observable
final class MainState {
    var shelf: Shelf? = .all
    var selection = Set<UUID>()
    var search = ""
    /// These wait for an answer: whether to delete them, and whether to open so many at once.
    var removing: [Download] = []
    /// Whether those are all that the list shows, and whether the answer counts from now on.
    private(set) var removesAll = false
    var remembers = false
    var opening: [Download] = []
    /// The finished files that Quick Look has, and the one that it shows.
    var preview: URL?
    private(set) var previews: [URL] = []

    @ObservationIgnored private let center: DownloadCenter
    @ObservationIgnored private let windows: WindowManager
    /// What macOS shows the list with.
    @ObservationIgnored weak var table: NSTableView?
    // The tests only want to know what would open.
    @ObservationIgnored lazy var openFiles: ([Download]) -> Void = { [unowned self] in windows.openFiles($0) }
    @ObservationIgnored lazy var showFiles: ([Download]) -> Void = { [unowned self] in windows.showInFinder($0) }

    init(center: DownloadCenter, windows: WindowManager) { self.center = center; self.windows = windows }

    func shows(_ d: Download) -> Bool {
        (shelf ?? .all).holds(d) && (search.isEmpty || d.record.name.localizedCaseInsensitiveContains(search) || (d.record.request.url.host ?? "").localizedCaseInsensitiveContains(search))
    }
    /// What the list shows: with a search, or for only one sort of downloads, that isn't everything.
    var inView: [Download] { center.visible.filter(shows) }
    /// Only of those in view. Nobody expects something to happen to what a search has hidden.
    var chosen: [Download] { selection.isEmpty ? [] : center.visible.filter { selection.contains($0.id) && shows($0) } }

    /// What a double click does, and Return: finished files open, and all others show how far they are.
    func open(_ list: [Download], isSure: Bool = false) {
        // Return is quickly pressed, also while everything is chosen.
        if list.count > 5, !isSure { opening = list; return }
        openFiles(list.filter { $0.status == .finished })
        list.filter { $0.status != .finished }.forEach { windows.showProgress($0) }
    }
    func showInFinder(_ list: [Download]) { showFiles(list.filter { $0.status == .finished }) }
    /// A click that the list hasn't heard of. It gets it again, because nobody knows better what Command, Shift and a second click mean.
    func click() {
        guard let table, let window = table.window else { return }
        let end = NSApp.currentEvent.flatMap { $0.type == .leftMouseUp && $0.window === window ? $0 : nil }, flags = end?.modifierFlags ?? NSEvent.modifierFlags
        func mouse(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: end?.locationInWindow ?? window.mouseLocationOutsideOfEventStream, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                               eventNumber: end?.eventNumber ?? 0, clickCount: end?.clickCount ?? 1, pressure: type == .leftMouseDown ? 1 : 0)
        }
        // With Control it asks for the menu, which is there already.
        guard !flags.contains(.control), let down = mouse(.leftMouseDown), let up = mouse(.leftMouseUp) else { return }
        window.makeFirstResponder(table)
        // The list waits for the end of the click, which is already over.
        window.postEvent(up, atStart: true)
        table.mouseDown(with: down)
    }

    /// The menu at the top has one command for both: as long as something chosen is running, it pauses.
    var isPausing: Bool { let chosen = chosen; return chosen.isEmpty || chosen.contains(where: \.isRunning) }
    var canPauseOrResume: Bool { isPausing ? chosen.contains(where: \.canPause) : chosen.contains(where: \.canResume) }
    func pauseOrResume() { if isPausing { pause(chosen) } else { resume(chosen) } }
    func pause(_ list: [Download]) { center.pause(list.filter(\.canPause)) }
    func resume(_ list: [Download]) { center.resume(list.filter(\.canResume)) }
    /// What that is called for each of them, or if they differ, what fits all.
    func resumeTitle(for list: [Download]) -> String {
        let some = list.filter(\.canResume), titles = Set(some.map(\.resumeTitle))
        // More of them than run at a time have their turns, before all others.
        if titles == ["Start now"], some.count > center.settings.queue(Queue.main).maxActive { return "Start next" }
        return titles.count == 1 ? titles.first! : "Resume"
    }
    func copyLinks(of list: [Download]) { Clipboard.put(list.map(\.record.request.url.absoluteString).joined(separator: "\n")) }

    /// What the Space bar does, as in Finder. Returns whether there was anything to show, or to put away again.
    func look() -> Bool {
        if preview != nil { preview = nil; return true }
        previews = chosen.filter { $0.status == .finished }.map(\.record.file).filter { FileManager.default.fileExists(atPath: $0.path) }
        preview = previews.first
        return preview != nil
    }

    /// Deletes these downloads. One question is enough for all of them, and none if somebody has answered it for good.
    func delete(_ list: [Download]) { ask(list, isAll: list.count > 1 && list.count == inView.count) }
    /// With nothing chosen, that is everything in view.
    func deleteChosenOrAll() { let some = chosen; if some.isEmpty { deleteAll() } else { delete(some) } }
    func deleteAll() { ask(inView, isAll: true) }

    private func ask(_ list: [Download], isAll: Bool) {
        guard !list.isEmpty else { return }
        // One click too many may not empty the whole list. And what has arrived of unfinished files doesn't go to the Trash, it is gone.
        let lost = list.filter { $0.status != .finished }.reduce(0) { $0 + $1.received }
        if let files = center.settings.deletesFiles, !isAll, lost <= 10_000_000 { return remove(list, files: files) }
        (removing, removesAll, remembers) = (list, isAll, false)
    }

    /// Whether there is a choice: not if nothing has arrived yet, and not if somebody has said already what is to become of the files.
    var asksAboutFiles: Bool { center.settings.deletesFiles == nil && removing.contains { $0.status == .finished } }

    var removalTitle: String {
        guard removesAll, removing.count > 1 else { return Words.removal(of: removing) }
        let all = removing.count == 2 ? "both" : "all \(removing.count)"
        if !search.isEmpty { return "Delete \(all) downloads that were found?" }
        switch shelf ?? .all {
        case .all: return "Delete \(all) downloads?"
        case .unfinished: return "Delete \(all) unfinished downloads?"
        case .finished: return "Delete \(all) finished downloads?"
        case .queue(let id): return "Delete \(all) downloads in “\(center.settings.queue(id).name)”?"
        case .category(let id): return "Delete \(all) downloads in “\(center.settings.category(id: id).name)”?"
        }
    }

    var removalText: String {
        let done = removing.count { $0.status == .finished }, isOne = done == 1
        let files = done == 0 ? nil : asksAboutFiles ? (isOne ? "Delete its file from disk too? You’ll find it in the Trash." : "Delete their files from disk too? You’ll find them in the Trash.")
            : center.settings.deletesFiles == true ? (isOne ? "Its file goes to the Trash too." : "Their files go to the Trash too.") : (isOne ? "Its file stays where it is." : "Their files stay where they are.")
        return [files, done < removing.count ? Words.removalCosts : nil].compactMap(\.self).joined(separator: "\n\n")
    }

    /// The answer to that question.
    func remove(files: Bool) {
        let list = removing
        removing = []
        if remembers { center.settings.deletesFiles = files }
        remove(list, files: files)
    }

    private func remove(_ list: [Download], files: Bool) {
        // They would go on offering what can't be done with it any more.
        list.forEach(windows.closeCard)
        // Not before the dialog has gone that has asked about this.
        center.remove(list, deleteFiles: files) { left in RunLoop.main.perform { MainActor.assumeIsolated { self.tell(left) } } }
        selection.formIntersection(center.downloads.map(\.id))
    }

    /// Some files are still there, although they should have gone to the Trash.
    private func tell(_ left: [(download: Download, why: String?)]) {
        let stuck = left.filter { $0.why != nil }, others = left.filter { $0.why == nil }.map(\.download)
        if let why = stuck.first?.why {
            let list = stuck.map(\.download)
            if windows.asks(Words.stillThere(list), "\(why) \(list.count == 1 ? "It’s" : "They’re") still in your list, too.", yes: "Show in Finder", no: "OK") { windows.showInFinder(list) }
        }
        guard !others.isEmpty else { return }
        let (title, text) = others.count == 1 ? ("“\(others[0].record.name)” wasn’t moved to the Trash.", "It isn’t the file that was downloaded any more, so you may still need it.")
            : ("\(others.count) files weren’t moved to the Trash.", "They aren’t the files that were downloaded any more, so you may still need them.")
        if windows.asks(title, text, yes: "Show in Finder", no: "OK") { windows.showInFinder(others) }
    }

    #if DEBUG
    /// For the tests: does what the menu of the list and the dialog after it do.
    func test(_ action: String?, _ names: [String], in folder: URL?) {
        let list = center.visible.filter { names.contains($0.record.name) }
        switch action {
        case "remove": removing = list; remove(files: false)
        case "throw away": removing = list; remove(files: true)
        case "move": if let folder { list.forEach { center.move($0, to: folder) } }
        default: break
        }
    }
    #endif

    /// Gives the keyboard to the list, so that the arrow keys go on there. Whoever has it now may be in the middle of something, so this
    /// waits for a moment, and then asks whether it can be taken from them.
    func takeKeyboard(from isFree: @escaping (NSResponder?) -> Bool) {
        DispatchQueue.main.async { [self] in if let window = table?.window, isFree(window.firstResponder) { window.makeFirstResponder(table) } }
    }

    /// The list is there. In a new window, it gets the keyboard at once.
    func found(_ new: NSTableView) {
        guard table !== new else { return }
        table = new
        takeKeyboard { !($0 is NSText) }
    }
}

struct MainView: View {
    let center: DownloadCenter
    let windows: WindowManager
    @Bindable var state: MainState
    @AppStorage("order", store: .own) private var order = Order.newest
    @State private var isTargeted = false
    @State private var isSearching = false

    enum Order: String, CaseIterable { case newest = "Newest first", name = "Name", size = "Size" }

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 260)
        } detail: {
            detail
        }
        .toolbar { toolbar }
        .searchable(text: $state.search, isPresented: $isSearching, placement: .toolbar, prompt: "Search")
        // From the search field, Return and Escape lead back to the list.
        .onSubmit(of: .search) { state.takeKeyboard { _ in true } }
        .onChange(of: isSearching) { if !isSearching { state.takeKeyboard { $0 is NSWindow } } }
        .dropDestination(for: URL.self) { urls, _ in windows.add(urls.filter { !$0.isFileURL }); return true } isTargeted: { isTargeted = $0 }
        .overlay { if isTargeted { RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.water, lineWidth: 3).padding(5).allowsHitTesting(false) } }
        .confirmationDialog(state.removalTitle, isPresented: isAsking(aboutFiles: true)) {
            Button("Delete from list only") { state.remove(files: false) }
            Button(state.removing.count { $0.status == .finished } == 1 ? "Delete file too" : "Delete files too", role: .destructive) { state.remove(files: true) }
        } message: { Text(state.removalText) }
        // Only for what is above this. The next question leaves no choice that could be remembered.
        .dialogSuppressionToggle("Remember my choice", isSuppressed: $state.remembers)
        .confirmationDialog(state.removalTitle, isPresented: isAsking(aboutFiles: false)) {
            Button(state.removesAll && state.removing.count > 1 ? "Delete all" : "Delete", role: .destructive) { state.remove(files: center.settings.deletesFiles ?? false) }
        } message: { Text(state.removalText) }
        .confirmationDialog("Open \(state.opening.count) downloads at once?", isPresented: Binding { !state.opening.isEmpty } set: { if !$0 { state.opening = [] } }) { Button("Open") { state.open(state.opening, isSure: true); state.opening = [] } }
        // Not in pictures and tests, because it opens a window of its own.
        .quickLookPreview(Snapshots.isRunning ? .constant(nil) : $state.preview, in: state.previews)
        .tint(Palette.water)
        .frame(minWidth: 640, minHeight: 400)
    }

    private func isAsking(aboutFiles: Bool) -> Binding<Bool> {
        Binding { !state.removing.isEmpty && state.asksAboutFiles == aboutFiles } set: { if !$0 { state.removing = [] } }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        List(selection: $state.shelf) {
            entry("All downloads", "tray.full", .all)
            entry("Unfinished", "arrow.down.circle", .unfinished)
            entry("Finished", "checkmark.circle", .finished)
            // One queue needs no explaining. It shows up in the list when there is something in it.
            if center.settings.queues.count > 1 {
                Section("Queues") {
                    ForEach(center.settings.queues) { q in
                        entry(q.name, center.isRunning(queue: q.id) ? "play.circle" : q.schedule.isOn ? "clock" : "list.bullet", .queue(q.id)).contextMenu {
                            Button(center.isRunning(queue: q.id) ? "Stop" : "Start") { center.toggle(queue: q.id) }
                            Button("Settings…") { windows.showSettings(.queues) }
                        }
                    }
                }
            }
            // Empty types are just noise.
            let used = center.settings.categories.filter { c in center.visible.contains { $0.record.category == c.id } }
            if !used.isEmpty { Section("Types") { ForEach(used) { entry($0.name, $0.symbol, .category($0.id)) } } }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if let version = windows.updater.offered {
                    Button { windows.showUpdate() } label: {
                        Label("Update to \(version)", systemImage: "arrow.down.app").font(.callout.weight(.medium)).foregroundStyle(Palette.waterText)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 10).padding(.bottom, windows.browser?.toDo == nil ? 12 : 0).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                connection
            }
        }
    }

    private func entry(_ title: String, _ symbol: String, _ s: Shelf) -> some View {
        Label { Text(title) } icon: {
            // macOS gives these their colour only on the screen, so in a picture they would be black.
            if Snapshots.isRunning { Image(systemName: symbol).foregroundStyle(Color.primary) } else { Image(systemName: symbol) }
        }
        .badge(center.visible.count { s.holds($0) }).tag(s)
    }

    /// Only there if somebody has to do something about a browser. That it is closed, or has nothing to say, is as it should be.
    @ViewBuilder private var connection: some View {
        if let toDo = windows.browser?.toDo {
            Button { windows.showBrowserSetup() } label: {
                HStack(spacing: 8) {
                    Circle().fill(Palette.lightning).frame(width: 7, height: 7)
                    Text(toDo.what).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 12).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(toDo.why)
        }
    }

    // MARK: List

    private struct Bunch: Identifiable { var id: String; var title: String; var rows: [Download]; var queue: String? }

    /// What needs doing comes first, then what is happening, then what is done.
    private var bunches: [Bunch] {
        let found = center.visible.filter(state.shows)
        let calendar = Calendar.current
        func sorted(_ list: [Download], by date: (Download) -> Date) -> [Download] {
            switch order {
            case .newest: list.sorted { date($0) > date($1) }
            case .name: list.sorted { $0.record.name.localizedStandardCompare($1.record.name) == .orderedAscending }
            case .size: list.sorted { ($0.record.total ?? 0) > ($1.record.total ?? 0) }
            }
        }
        var result: [Bunch] = []
        func add(_ title: String, _ rows: [Download]) { if !rows.isEmpty { result.append(Bunch(id: title, title: title, rows: rows)) } }
        add("Needs your help", sorted(found.filter { $0.status == .failed }) { $0.record.added })
        add("Downloading", sorted(found.filter { $0.status == .running }) { $0.record.added })
        add("Paused", sorted(found.filter { $0.status == .paused }) { $0.record.added })
        for q in center.settings.queues { // in the order it will run
            let rows = found.filter { $0.status == .queued && $0.record.queue == q.id }
            if !rows.isEmpty { result.append(Bunch(id: "queue-" + q.id, title: center.settings.queues.count == 1 ? "Queue" : q.name, rows: rows, queue: q.id)) }
        }
        let done = sorted(found.filter { $0.status == .finished }) { $0.record.finished ?? $0.record.added }
        let days = Dictionary(grouping: done) { d -> String in
            let date = d.record.finished ?? d.record.added
            if calendar.isDateInToday(date) { return "Today" }
            if calendar.isDateInYesterday(date) { return "Yesterday" }
            return date > Date().addingTimeInterval(-7 * 86400) ? "This week" : "Earlier"
        }
        for day in ["Today", "Yesterday", "This week", "Earlier"] { add(day, days[day] ?? []) }
        return result
    }

    private var detail: some View {
        let bunches = bunches
        return List(selection: $state.selection) {
            if let until = center.dataLimitUntil {
                DataLimitNote(center: center, until: until).listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)).selectionDisabled()
            }
            if !center.active.isEmpty, state.search.isEmpty {
                Reservoir(center: center).listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 10, trailing: 0)).selectionDisabled()
            }
            ForEach(bunches) { bunch in
                Section {
                    ForEach(Array(bunch.rows.enumerated()), id: \.element.id) { n, d in
                        let isChosen = state.selection.contains(d.id), next = n + 1 < bunch.rows.count ? bunch.rows[n + 1].id : nil
                        DownloadRow(d: d, center: center, windows: windows) { state.delete([d]) }.tag(d.id)
                            // Lines only separate downloads of the same group. A chosen one has edges of its own.
                            .listRowSeparator(isChosen || next.map(state.selection.contains) ?? true ? .hidden : .automatic, edges: .bottom)
                            .listRowBackground(Highlight(isChosen: isChosen).padding(.horizontal, 10).padding(.vertical, 1))
                    }
                } header: {
                    HStack {
                        Text(bunch.title).accessibilityAddTraits(.isHeader)
                        Spacer()
                        if let q = bunch.queue { Button(center.isRunning(queue: q) ? "Stop queue" : "Start queue") { center.toggle(queue: q) }.buttonStyle(.plain).foregroundStyle(Palette.waterText).font(.callout.weight(.medium)) }
                    }
                    .listRowSeparator(.hidden)
                    .background { TableFinder(found: state.found) }
                }
            }
        }
        .listStyle(.inset)
        .alternatingRowBackgrounds(.disabled)
        .accessibilityLabel("Downloads")
        .animation(.smooth(duration: 0.3), value: bunches.map { $0.rows.map(\.id) })
        .contextMenu(forSelectionType: UUID.self) { ids in menu(for: center.visible.filter { ids.contains($0.id) }) } primaryAction: { ids in state.open(center.visible.filter { ids.contains($0.id) }) }
        .onKeyPress(keys: [.return, "\u{3}"]) { _ in state.open(state.chosen); return .handled }
        .onKeyPress(.space) { state.look() ? .handled : .ignored }
        .onDeleteCommand { state.delete(state.chosen) }
        .overlay { if bunches.isEmpty { empty } }
    }

    @ViewBuilder private var empty: some View {
        if !state.search.isEmpty { ContentUnavailableView.search(text: state.search) }
        else if !center.visible.isEmpty { nothing }
        else {
            // Without a browser, no click on a download gets here. That is the first thing to do, and until then the only one in colour.
            let isFirst = windows.browser?.everConnected == false
            VStack(spacing: 18) {
                Glyph().fill(Palette.water).frame(width: 64, height: 60)
                VStack(spacing: 6) {
                    Text(isFirst ? "First, connect your browser" : "Ready when you are").font(.title2.weight(.semibold))
                    Text("\(isFirst ? "Then every download you click lands here by itself." : "Click a download in your browser and it lands here.")\nYou can also paste a link, or drop one on this window.").multilineTextAlignment(.center).foregroundStyle(.secondary)
                }
                HStack {
                    if isFirst {
                        Button("Connect a browser") { windows.showBrowserSetup() }.buttonStyle(.borderedProminent)
                        Button("Add link") { windows.showAdd() }
                    } else {
                        Button("Add link") { windows.showAdd() }.buttonStyle(.borderedProminent)
                        Button("Find downloadable content") { windows.showFinder() }
                    }
                }
                .controlSize(.large)
            }
        }
    }

    /// There are downloads, but none of this sort.
    private var nothing: some View {
        let (title, symbol, more) = switch state.shelf {
        case .unfinished: ("All done", "checkmark.circle", "")
        case .finished: ("Nothing finished yet", "tray", "")
        case .queue: ("This queue is empty", "tray", "“Download later” puts a download here.")
        default: ("Nothing here", "tray", "")
        }
        return ContentUnavailableView(title, systemImage: symbol, description: more.isEmpty ? nil : Text(more))
    }

    @ViewBuilder private func menu(for list: [Download]) -> some View {
        if list.isEmpty {
            Button("Add link…") { windows.showAdd() }
            if !state.inView.isEmpty { Divider(); Button("Delete all…") { state.deleteAll() } }
        } else {
            let one = list.count == 1 ? list[0] : nil
            let done = list.filter { $0.status == .finished }, open = list.filter { $0.status != .finished }
            if let one { Button(one.status == .finished ? "Open" : "Show progress") { state.open([one]) } }
            if !done.isEmpty { Button("Show in Finder") { state.showInFinder(list) } }
            if list.contains(where: \.canResume) { Button(state.resumeTitle(for: list)) { state.resume(list) } }
            if list.contains(where: \.canPause) { Button("Pause") { state.pause(list) } }
            if let one = open.first, list.count == 1, one.hasLink { Button("Update link…") { windows.updateLink(one) } }
            let idle = open.filter { !$0.isRunning }
            if !idle.isEmpty {
                if center.settings.queues.count > 1 {
                    Menu("Add to queue") { ForEach(center.settings.queues) { q in Button(q.name) { center.enqueue(idle, to: q.id) } } }
                } else if idle.contains(where: { $0.status != .queued }) { Button("Add to queue") { center.enqueue(idle) } }
            }
            if list.allSatisfy({ $0.status == .queued }) {
                Button("Move up") { center.move(Set(list.map(\.id)), by: -1) }
                Button("Move down") { center.move(Set(list.map(\.id)), by: 1) }
            }
            Divider()
            Button("Copy link") { state.copyLinks(of: list) }
            Button("Export links…") { windows.export(list.map(\.record)) }
            if let page = one?.record.page { Button("Open web page") { NSWorkspace.shared.open(page) } }
            Button("Move to…") { windows.chooseFolder(for: list) }
            if let one, one.status == .finished, one.record.source?.isVideo != false { Button("Check file…") { windows.check(one) } }
            Button(done.isEmpty ? "Start over…" : "Download again") { windows.startOver(list) }
            Divider()
            Button(center.settings.deletesFiles == nil ? "Delete…" : "Delete") { state.delete(list) }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Button("Add link…") { windows.showAdd() }
                Button("Find downloadable content…") { windows.showFinder() }
                Button("Grab a website…") { windows.showGrab() }
                Button("Import a list…") { windows.importList() }
            } label: { Label("Add", systemImage: "plus") } primaryAction: { windows.showAdd() }.help("Add a link. Hold for more")
            if !center.active.contains(where: \.canPause) {
                Button { center.resumeAll() } label: { Label("Resume all", systemImage: "play") }.disabled(!center.canResumeAll).help("Resume everything")
            } else {
                Button { center.pauseAll() } label: { Label("Pause all", systemImage: "pause") }.help("Pause everything")
            }
            let some = state.chosen.count
            Button { state.deleteChosenOrAll() } label: { Label(some == 0 ? "Delete all" : "Delete selected", systemImage: "trash") }
                .disabled(some == 0 && state.inView.isEmpty).help(some == 0 ? "Delete all" : some == 1 ? "Delete the selected download" : "Delete the \(some) selected downloads")
            Menu {
                Picker("Sort by", selection: $order) { ForEach(Order.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.inline)
            } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }.help("Sort")
        }
    }
}

/// Finds the table that macOS makes of the list. It marks chosen rows in a strong blue of its own, on which Downpour's colours can't be
/// read, and there is no other way to switch that off. `Highlight` marks them instead.
private struct TableFinder: NSViewRepresentable {
    let found: (NSTableView) -> Void

    final class Probe: NSView {
        var found: ((NSTableView) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, let table = sequence(first: self as NSView, next: \.superview).first(where: { $0 is NSTableView }) as? NSTableView else { return }
            table.selectionHighlightStyle = .none
            found?(table)
        }
    }

    func makeNSView(context: Context) -> Probe { let v = Probe(); v.found = found; return v }
    func updateNSView(_ v: Probe, context: Context) {}
}

// MARK: - The speed graph

/// How fast everything is going, and how that has changed over the last minute and a half.
struct Reservoir: View {
    let center: DownloadCenter

    var body: some View {
        ZStack {
            SpeedCurve(history: center.history)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    Text(Words.speed(center.speed)).font(.numerals(40))
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        LimitMenu(center: center)
                        SleepMenu(center: center)
                    }
                    .padding(.top, 5) // level with the top of the number
                }
                Text(summary).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 18).padding(.top, 7)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(height: 116)
        .background(Palette.sky)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var summary: String {
        let left = center.active.compactMap(\.eta).max()
        let count = center.active.count == 1 ? "1 download" : "\(center.active.count) downloads"
        return Words.time(left).map { "\(count), \($0) left" } ?? count
    }
}

struct SpeedCurve: View {
    let history: [Double]

    var body: some View {
        Canvas { g, size in
            guard history.count > 1, let top = history.max(), top > 0 else { return }
            // Always as wide as the panel, however little has happened yet. The tallest point leaves
            // room for the numbers above it.
            let step = size.width / Double(history.count - 1)
            let points = history.enumerated().map { CGPoint(x: step * Double($0), y: size.height - 3 - (size.height * 0.3) * $1 / top) }
            var line = Path()
            line.move(to: points[0])
            for (a, b) in zip(points, points.dropFirst()) {
                let middle = (a.x + b.x) / 2
                line.addCurve(to: b, control1: CGPoint(x: middle, y: a.y), control2: CGPoint(x: middle, y: b.y))
            }
            var water = line
            water.addLine(to: CGPoint(x: size.width, y: size.height))
            water.addLine(to: CGPoint(x: points[0].x, y: size.height))
            g.fill(water, with: .color(Palette.water.opacity(0.3)))
            g.stroke(line, with: .color(Palette.water), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}

/// The app's mark: rain that makes a download arrow.
struct Glyph: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let pitch = r.width / 5, w = pitch * 0.62
        for (i, length) in [0.38, 0.69, 1, 0.69, 0.38].enumerated() {
            p.addRoundedRect(in: CGRect(x: r.minX + pitch * (Double(i) + 0.5) - w / 2, y: r.minY, width: w, height: r.height * length), cornerSize: CGSize(width: w / 2, height: w / 2))
        }
        return p
    }
}

// MARK: - Rows

struct DownloadRow: View {
    let d: Download
    let center: DownloadCenter
    let windows: WindowManager
    let remove: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: d.icon).resizable().frame(width: d.status == .finished ? 32 : 40, height: d.status == .finished ? 32 : 40).frame(width: 40)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(d.record.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 12)
                    if d.status != .finished { Share(d: d) }
                }
                if d.isRunning { Level(d: d) } else if d.status != .finished, d.status != .queued { Bar(progress: d.progress, tint: d.tint) }
                details
            }
            HStack(spacing: 2) { buttons }.frame(width: 92, alignment: .trailing)
        }
        .padding(.vertical, d.status == .finished ? 5 : 9)
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .modifier(DragOut(file: d.status == .finished ? d.record.file : nil) { windows.main.click() })
        .modifier(Spoken(d: d))
        .accessibilityAction { windows.main.open([d]) }
        .accessibilityActions { actions }
    }

    /// Everything that the buttons do, also while the pointer is elsewhere.
    @ViewBuilder private var actions: some View {
        Button(d.status == .finished ? "Open" : "Show progress") { windows.main.open([d]) }
        if d.status == .finished { Button("Show in Finder") { windows.main.showInFinder([d]) } }
        else {
            if d.isRunning { if d.canPause { Button("Pause") { center.pause(d) } } }
            else if d.record.error?.needsFreshLink != true { Button(d.resumeTitle) { if d.status == .failed { center.begin(d) } else { center.startNow(d) } } }
            if d.hasLink { Button("Update link") { windows.updateLink(d) } }
        }
        Button("Delete", action: remove)
    }

    private var details: some View {
        HStack(spacing: 14) {
            if let problem = Words.problem(d) {
                Text(problem).foregroundStyle(d.ink).lineLimit(2).fixedSize(horizontal: false, vertical: true).help(Words.cause(d))
            } else if d.status == .finished {
                Text(Words.size(d.total))
                Text(d.host).lineLimit(1)
                if d.isMoving { Text(Words.status(d)) } else if let note = d.record.note { Text(note).lineLimit(1).help(note) }
            } else { Progress(d: d) }
        }
        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
    }

    // What changes all the time. As views of their own, so that the rest of the row isn't made again with them.

    private struct Share: View {
        let d: Download
        var body: some View {
            if let p = Words.percent(d.progress) { Text(p).font(.numerals(17)).foregroundStyle(d.ink) }
        }
    }

    private struct Level: View {
        let d: Download
        var body: some View {
            if d.live.spans.isEmpty || d.isElsewhere { Bar(progress: d.progress, tint: d.tint) }
            else { Gauge(spans: d.live.spans, speed: 0, isActive: false, tint: d.tint, radius: 4).frame(height: 18) }
        }
    }

    private struct Progress: View {
        let d: Download
        var body: some View {
            Text(d.amount ?? d.host)
            if d.speed > 0 { Text(Words.speed(d.speed)) } else if d.isRunning || d.record.waitsForData || d.record.tries > 0 || d.missingDisk != nil { StatusText(d: d).foregroundStyle(d.ink).lineLimit(1).help(Words.status(d)) }
            if let left = Words.time(d.eta), d.speed > 0 { Text("\(left) left") }
            if d.isRunning, let speed = d.live.speedElsewhere { Text(Words.speed(speed)) }
        }
    }

    @ViewBuilder private var buttons: some View {
        switch d.status {
        case .finished:
            if isHovered { icon("xmark", "Delete", remove) }
            icon("folder", "Show in Finder") { windows.main.showInFinder([d]) }
        case .failed where d.record.error?.needsFreshLink == true:
            icon("xmark", "Delete", remove).opacity(isHovered ? 1 : 0)
            Button("Get new link") { windows.updateLink(d) }.controlSize(.small).fixedSize()
        default:
            if isHovered { icon("xmark", "Delete", remove); if d.hasLink { icon("link", "Update link") { windows.updateLink(d) } } }
            if d.isRunning { if d.canPause { icon("pause.fill", "Pause") { center.pause(d) } } }
            else if d.status == .failed { icon("arrow.clockwise", "Try again") { center.begin(d) } }
            else { icon("play.fill", d.status == .queued ? "Start now" : "Resume") { center.startNow(d) } }
        }
    }

    private func icon(_ symbol: String, _ title: String, _ action: @escaping () -> Void) -> some View { IconButton(symbol: symbol, title: title, action: action) }
}

private extension Download {
    /// How much there is of it, if anybody knows that yet.
    @MainActor var amount: String? {
        if status == .finished { return Words.size(total) }
        if isElsewhere, isRunning { return total.map { "About \(Words.size($0))" } }
        return total.map { "\(Words.size(received)) of \(Words.size($0))" } ?? (received > 0 ? Words.size(received) : nil)
    }
    @MainActor var resumeTitle: String { status == .failed ? "Try again" : status == .queued ? "Start now" : "Resume" }
}

/// For VoiceOver, a row is one thing: its name, how far it is, and on request the rest of what it shows. A modifier of its own, so that
/// the row isn't made again with every percent.
private struct Spoken: ViewModifier {
    let d: Download
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn

    func body(content: Content) -> some View {
        // Nobody else asks for the rest, and it changes all the time.
        let hasMore = isVoiceOverOn || Snapshots.isRunning
        // Without a role, macOS would call it "unknown", and keep the value to itself.
        content.accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton).accessibilityLabel(d.record.name).accessibilityValue(Words.spoken(d))
            .modifier(Detail(name: "Amount", text: hasMore ? d.amount : nil)).modifier(Detail(name: "Speed", text: hasMore && d.speed > 0 ? Words.speed(d.speed) : nil))
            .modifier(Detail(name: "Time left", text: hasMore ? Words.time(d.eta) : nil)).modifier(Detail(name: "From", text: d.host)).modifier(Detail(name: "Note", text: d.record.note))
    }

    private struct Detail: ViewModifier {
        let name: LocalizedStringKey, text: String?
        func body(content: Content) -> some View { content.accessibilityCustomContent(AccessibilityCustomContentKey(name), text.map(Text.init(verbatim:))) }
    }
}

/// What a download is doing. The time until its next try goes by without anything happening to it, so this looks at the clock.
struct StatusText: View {
    let d: Download
    var body: some View {
        if d.status == .queued, d.record.notBefore != nil { TimelineView(.periodic(from: .now, by: 1)) { _ in Text(Words.status(d)) } } else { Text(Words.status(d)) }
    }
}

/// Lets a finished file be dragged to wherever it is needed.
private struct DragOut: ViewModifier {
    let file: URL?, click: () -> Void
    func body(content: Content) -> some View {
        // Whatever can be dragged like this gets every click, and the list hears of none. Its own way of dragging rows ("itemProvider")
        // would be simpler, but what that hands over has no address, so that Finder couldn't do anything with it.
        if let file { content.onDrag { NSItemProvider(contentsOf: file) ?? NSItemProvider() }.onTapGesture(perform: click) } else { content }
    }
}

/// Says why nothing is happening, and when it goes on.
struct DataLimitNote: View {
    let center: DownloadCenter
    let until: Date

    var body: some View {
        HStack {
            Label { Text("Your data limit of \(Words.size(center.settings.quota.bytes)) is used up. Downloads continue \(Words.moment(until)).").fixedSize(horizontal: false, vertical: true) }
                icon: { Image(systemName: "drop.halffull").symbolRenderingMode(.monochrome).foregroundStyle(Palette.water) }
            Spacer()
            Button("Continue now") { center.liftDataLimit() }
        }
        .padding(14)
        .background(Palette.sky, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct IconButton: View {
    let symbol: String
    let title: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).frame(width: 28, height: 28)
                .background(isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: Circle()).contentShape(Circle())
        }
        .buttonStyle(.plain).foregroundStyle(isHovered ? AnyShapeStyle(Palette.water) : AnyShapeStyle(.secondary))
        .onHover { isHovered = $0 }
        .help(title).accessibilityLabel(title)
    }
}

/// For menus that say how things are. They are grey, so that what has a colour is noticed: a limit that slows everything down.
private struct QuietLabel: View {
    let title: String
    var color: Color?

    var body: some View {
        // macOS gives the text of a menu a colour of its own, unless it has one already.
        HStack(spacing: 4) { Text(title); Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).accessibilityHidden(true) }
            .foregroundStyle(color.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary)).contentShape(Rectangle())
    }
}

struct LimitMenu: View {
    let center: DownloadCenter

    var body: some View {
        Menu {
            Toggle("No limit", isOn: Binding { !center.settings.limitOn } set: { _ in center.settings.limitOn = false })
            Divider()
            ForEach([250_000, 500_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000, 25_000_000] as [Int64], id: \.self) { rate in
                Toggle(Words.speed(Double(rate)), isOn: Binding { center.settings.limitOn && center.settings.limit == rate } set: { _ in
                    center.settings.limit = rate
                    center.settings.limitOn = true
                })
            }
        } label: {
            QuietLabel(title: center.settings.limitOn ? "Limited to \(Words.speed(Double(center.settings.limit)))" : "No speed limit", color: center.settings.limitOn ? Palette.lightningText : nil)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }
}

/// Whether the Mac stays awake for the downloads, and what it does after the last one.
struct SleepMenu: View {
    @Bindable var center: DownloadCenter

    var body: some View {
        let s = center.settings, isAwake = center.wakefulness != .asUsual
        Menu {
            Toggle("Keep this Mac awake until everything is done", isOn: $center.settings.staysAwake)
            if LidHelper.hasLid { Toggle("Even with the lid closed, while it is plugged in", isOn: $center.settings.staysAwakeClosed).disabled(!s.staysAwake) }
            Toggle("Then put it to sleep", isOn: $center.settings.sleepsWhenDone)
        } label: {
            QuietLabel(title: s.sleepsWhenDone ? "Sleeps when done" : isAwake ? "Stays awake" : "May fall asleep")
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(isAwake ? "This Mac doesn’t go to sleep before everything is done" : "This Mac may go to sleep before everything is done")
    }
}

extension DownloadCenter {
    func toggle(queue id: String) { if isRunning(queue: id) { stopQueue(id) } else { startQueue(id) } }
}

extension Download {
    @MainActor var canResume: Bool { [.paused, .failed, .queued].contains(status) }
    /// Not if everything would be lost. Whoever wants to end that can cancel it.
    @MainActor var canPause: Bool { status == .queued || isRunning && !isAllOrNothing }
}

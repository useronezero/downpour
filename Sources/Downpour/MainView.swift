import DownpourCore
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

struct MainView: View {
    let center: DownloadCenter
    let windows: WindowManager
    @State private var shelf: Shelf? = .all
    @State private var selection = Set<UUID>()
    @State private var search = ""
    @AppStorage("order", store: .own) private var order = Order.newest
    @State private var removing: [Download] = []
    @State private var isTargeted = false

    enum Order: String, CaseIterable { case newest = "Newest first", name = "Name", size = "Size" }

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 260)
        } detail: {
            detail
        }
        .toolbar { toolbar }
        .searchable(text: $search, placement: .toolbar, prompt: "Search")
        .dropDestination(for: URL.self) { urls, _ in windows.add(urls.filter { !$0.isFileURL }); return true } isTargeted: { isTargeted = $0 }
        .overlay { if isTargeted { RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.water, lineWidth: 3).padding(5).allowsHitTesting(false) } }
        .confirmationDialog(removalTitle, isPresented: Binding { !removing.isEmpty } set: { if !$0 { removing = [] } }) {
            Button("Remove from list") { remove(files: false) }
            if removing.contains(where: { $0.status == .finished }) { Button("Remove and move files to Trash", role: .destructive) { remove(files: true) } }
        } message: {
            if removing.contains(where: { $0.status != .finished }) { Text("What has been downloaded of unfinished files will be deleted.") }
        }
        .tint(Palette.water)
        .frame(minWidth: 640, minHeight: 400)
    }

    private var removalTitle: String { removing.count == 1 ? "Remove “\(removing[0].record.name)”?" : "Remove \(removing.count) downloads?" }

    private func remove(files: Bool) {
        center.remove(removing, deleteFiles: files)
        selection.subtract(removing.map(\.id))
        removing = []
    }

    // MARK: Sidebar

    private var sidebar: some View {
        List(selection: $shelf) {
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
                        Label("Update to \(version)", systemImage: "arrow.down.app").font(.callout.weight(.medium)).foregroundStyle(Palette.water)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 10).contentShape(Rectangle())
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

    @ViewBuilder private var connection: some View {
        if let browser = windows.browser {
            Button { windows.showBrowserSetup() } label: {
                HStack(spacing: 8) {
                    Circle().fill(browser.names.isEmpty || !browser.needNewAddOn.isEmpty || !browser.strayNames.isEmpty ? Palette.lightning : Palette.water).frame(width: 7, height: 7)
                    Text(browser.names.isEmpty ? "Connect a browser" : !browser.needNewAddOn.isEmpty ? "New add-on for Firefox" : browser.strayNames.first.map { "New extension for \($0)" } ?? browser.names.formatted()).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 12).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(browser.names.isEmpty ? "Add the extension, so downloads come here by themselves" : !browser.needNewAddOn.isEmpty ? "\(browser.needNewAddOn.sorted().formatted()) still has the one from another version of Downpour" : browser.strayNames.isEmpty ? "Downloads from here are taken over" : "\(browser.strayNames.formatted()) uses a copy of the extension that gets no updates")
        }
    }

    // MARK: List

    private struct Bunch: Identifiable { var id: String; var title: String; var rows: [Download]; var queue: String? }

    /// What needs doing comes first, then what is happening, then what is done.
    private var bunches: [Bunch] {
        let shelf = shelf ?? .all
        let found = center.visible.filter { d in
            shelf.holds(d) && (search.isEmpty || d.record.name.localizedCaseInsensitiveContains(search) || (d.record.request.url.host ?? "").localizedCaseInsensitiveContains(search))
        }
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
        return List(selection: $selection) {
            if let until = center.dataLimitUntil {
                DataLimitNote(center: center, until: until).listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: 6, leading: 4, bottom: 6, trailing: 4)).selectionDisabled()
            }
            if !center.active.isEmpty, search.isEmpty {
                Reservoir(center: center).listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: 6, leading: 4, bottom: 10, trailing: 4)).selectionDisabled()
            }
            ForEach(bunches) { bunch in
                Section {
                    ForEach(bunch.rows) { d in DownloadRow(d: d, center: center, windows: windows) { removing = [d] }.tag(d.id) }
                } header: {
                    HStack {
                        Text(bunch.title)
                        Spacer()
                        if let q = bunch.queue { Button(center.isRunning(queue: q) ? "Stop queue" : "Start queue") { center.toggle(queue: q) }.buttonStyle(.plain).foregroundStyle(Palette.water).font(.callout.weight(.medium)) }
                    }
                }
            }
        }
        .listStyle(.inset)
        .alternatingRowBackgrounds(.disabled)
        .animation(.smooth(duration: 0.3), value: bunches.map { $0.rows.map(\.id) })
        .contextMenu(forSelectionType: UUID.self) { ids in menu(for: center.visible.filter { ids.contains($0.id) }) } primaryAction: { ids in
            ids.compactMap { center[$0] }.forEach { d in if d.status == .finished { NSWorkspace.shared.open(d.record.file) } else { windows.showProgress(d) } }
        }
        .onDeleteCommand { removing = center.visible.filter { selection.contains($0.id) } }
        .overlay { if bunches.isEmpty { empty } }
    }

    @ViewBuilder private var empty: some View {
        if !search.isEmpty { ContentUnavailableView.search(text: search) }
        else if !center.visible.isEmpty { ContentUnavailableView("Nothing here", systemImage: "tray") }
        else {
            VStack(spacing: 18) {
                Glyph().fill(Palette.water).frame(width: 64, height: 60)
                VStack(spacing: 6) {
                    Text("Ready when you are").font(.title2.weight(.semibold))
                    Text("Click a download in your browser and it lands here.\nYou can also paste a link, or drop one on this window.").multilineTextAlignment(.center).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Add link") { windows.showAdd() }.buttonStyle(.borderedProminent)
                    if windows.browser?.names.isEmpty == true { Button("Connect a browser") { windows.showBrowserSetup() } }
                    else { Button("Find downloadable content") { windows.showFinder() } }
                }
                .controlSize(.large)
            }
        }
    }

    @ViewBuilder private func menu(for list: [Download]) -> some View {
        if list.isEmpty {
            Button("Add link…") { windows.showAdd() }
        } else {
            let one = list.count == 1 ? list[0] : nil
            let done = list.filter { $0.status == .finished }, open = list.filter { $0.status != .finished }
            if let one, one.status == .finished { Button("Open") { NSWorkspace.shared.open(one.record.file) } }
            if !done.isEmpty { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(done.map(\.record.file)) } }
            if let one = open.first, list.count == 1 { Button("Show progress") { windows.showProgress(one) } }
            if list.contains(where: \.canResume) { Button(list.allSatisfy { $0.status == .queued } ? "Start now" : "Resume") { list.filter(\.canResume).forEach(center.startNow) } }
            if list.contains(where: \.canPause) { Button("Pause") { list.filter(\.canPause).forEach(center.pause) } }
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
            Button("Copy link") {
                Clipboard.put(list.map(\.record.request.url.absoluteString).joined(separator: "\n"))
            }
            Button("Export links…") { windows.export(list.map(\.record)) }
            if let page = one?.record.page { Button("Open web page") { NSWorkspace.shared.open(page) } }
            Button("Move to…") { windows.chooseFolder(for: list) }
            if let one, one.status == .finished, one.record.source?.isVideo != false { Button("Check file…") { windows.check(one) } }
            Button(done.isEmpty ? "Start over" : "Download again") { list.forEach(center.startOver) }
            Divider()
            Button("Remove…") { removing = list }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Button("Add links…") { windows.showAdd() }
                Button("Find downloadable content…") { windows.showFinder() }
                Button("Grab a website…") { windows.showGrab() }
                Button("Import a list…") { windows.importList() }
            } label: { Label("Add", systemImage: "plus") } primaryAction: { windows.showAdd() }.help("Add links. Hold for more")
            let resumable = center.visible.filter { $0.status == .paused || $0.status == .failed && $0.record.error?.needsFreshLink != true }
            if center.active.isEmpty {
                Button { center.resumeAll() } label: { Label("Resume all", systemImage: "play") }.disabled(resumable.isEmpty).help("Resume everything")
            } else {
                Button { center.pauseAll() } label: { Label("Pause all", systemImage: "pause") }.help("Pause everything")
            }
            Menu {
                Picker("Sort by", selection: $order) { ForEach(Order.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.inline)
            } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }.help("Sort")
        }
    }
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
                }
                Text(summary).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(height: 134)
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
            let points = history.enumerated().map { CGPoint(x: step * Double($0), y: size.height - 3 - (size.height * 0.4) * $1 / top) }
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
        .modifier(DragOut(file: d.status == .finished ? d.record.file : nil))
    }

    private var details: some View {
        HStack(spacing: 14) {
            if let problem = Words.problem(d) {
                Text(problem).foregroundStyle(d.tint).lineLimit(2).fixedSize(horizontal: false, vertical: true).help(problem)
            } else if d.status == .finished {
                Text(Words.size(d.total))
                Text(d.host).lineLimit(1)
                if let note = d.record.note { Text(note).lineLimit(1).help(note) }
            } else { Progress(d: d) }
        }
        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
    }

    // What changes all the time. As views of their own, so that the rest of the row isn't made again with them.

    private struct Share: View {
        let d: Download
        var body: some View {
            if let p = Words.percent(d.progress) { Text(p).font(.numerals(17)).foregroundStyle(d.tint) }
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
            Text(d.isElsewhere && d.isRunning ? d.total.map { "About \(Words.size($0))" } ?? d.host : d.total.map { "\(Words.size(d.received)) of \(Words.size($0))" } ?? (d.received > 0 ? Words.size(d.received) : d.host))
            if d.speed > 0 { Text(Words.speed(d.speed)) } else if d.isRunning || d.record.waitsForData || d.record.tries > 0 { StatusText(d: d).foregroundStyle(d.tint).lineLimit(1).help(Words.status(d)) }
            if let left = Words.time(d.eta), d.speed > 0 { Text("\(left) left") }
            if d.isRunning, let speed = d.live.speedElsewhere { Text(Words.speed(speed)) }
        }
    }

    @ViewBuilder private var buttons: some View {
        switch d.status {
        case .finished:
            if isHovered { icon("xmark", "Remove", remove) }
            icon("folder", "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([d.record.file]) }
        case .failed where d.record.error?.needsFreshLink == true:
            icon("xmark", "Remove", remove).opacity(isHovered ? 1 : 0)
            Button("Update link") { windows.updateLink(d) }.controlSize(.small).fixedSize()
        default:
            if isHovered { icon("xmark", "Remove", remove); if d.hasLink { icon("link", "Update link") { windows.updateLink(d) } } }
            if d.isRunning { icon("pause.fill", "Pause") { center.pause(d) } }
            else if d.status == .failed { icon("arrow.clockwise", "Try again") { center.begin(d) } }
            else { icon("play.fill", d.status == .queued ? "Start now" : "Resume") { center.startNow(d) } }
        }
    }

    private func icon(_ symbol: String, _ title: String, _ action: @escaping () -> Void) -> some View { IconButton(symbol: symbol, title: title, action: action) }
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
    let file: URL?
    func body(content: Content) -> some View {
        if let file { content.onDrag { NSItemProvider(contentsOf: file) ?? NSItemProvider() } } else { content }
    }
}

/// Says why nothing is happening, and when it goes on.
struct DataLimitNote: View {
    let center: DownloadCenter
    let until: Date

    var body: some View {
        HStack {
            Label { Text("You have used up \(Words.size(center.settings.quota.bytes)). Downloading goes on \(Words.moment(until)).").fixedSize(horizontal: false, vertical: true) }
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

struct LimitMenu: View {
    let center: DownloadCenter

    var body: some View {
        Menu(center.settings.limitOn ? "Limited to \(Words.speed(Double(center.settings.limit)))" : "No speed limit") {
            Toggle("No limit", isOn: Binding { !center.settings.limitOn } set: { _ in center.settings.limitOn = false })
            Divider()
            ForEach([250_000, 500_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000, 25_000_000] as [Int64], id: \.self) { rate in
                Toggle(Words.speed(Double(rate)), isOn: Binding { center.settings.limitOn && center.settings.limit == rate } set: { _ in
                    center.settings.limit = rate
                    center.settings.limitOn = true
                })
            }
        }
        .fixedSize()
        .menuStyle(.borderlessButton)
        .foregroundStyle(center.settings.limitOn ? Palette.lightning : .secondary)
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
            Label(s.sleepsWhenDone ? "Sleeps when done" : isAwake ? "Stays awake" : "May fall asleep", systemImage: s.sleepsWhenDone ? "moon.zzz.fill" : isAwake ? "cup.and.saucer.fill" : "moon.fill")
        }
        .fixedSize()
        .menuStyle(.borderlessButton)
        .foregroundStyle(.secondary)
        .help(isAwake ? "This Mac doesn’t go to sleep before everything is done" : "This Mac may go to sleep before everything is done")
    }
}

extension DownloadCenter {
    func toggle(queue id: String) { if isRunning(queue: id) { stopQueue(id) } else { startQueue(id) } }
}

extension Download {
    @MainActor var canResume: Bool { [.paused, .failed, .queued].contains(status) }
    @MainActor var canPause: Bool { [.running, .queued].contains(status) }
}

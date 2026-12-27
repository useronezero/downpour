import DownpourCore
import SwiftUI

/// What a search through a website has turned up so far.
@MainActor @Observable
final class GrabModel {
    struct Row: Identifiable { let id: Int; var found: SiteGrabber.Found }

    private(set) var progress: SiteGrabber.Progress?
    private(set) var rows: [Row] = []
    var chosen = Set<Int>()
    @ObservationIgnored private var grabber: SiteGrabber?
    @ObservationIgnored private var timer: Timer?

    var isLooking: Bool { progress.map { !$0.isDone } ?? false }

    func start(_ plan: GrabPlan, spec: RequestSpec?, proxy: ProxySettings?) {
        stop()
        rows = []
        chosen = []
        progress = SiteGrabber.Progress()
        let g = SiteGrabber(plan: plan, spec: spec, proxy: proxy)
        grabber = g
        g.start()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.update(plan.minimum) } }
    }

    private func update(_ minimum: Int64) {
        guard let (now, news) = grabber?.news() else { return }
        for f in news {
            if f.id < rows.count { rows[f.id].found = f } else { rows.append(Row(id: f.id, found: f)); chosen.insert(f.id) }
            if let size = f.size, size < minimum { chosen.remove(f.id) }
        }
        if progress != now { progress = now }
        if now.isDone { timer?.invalidate() }
    }

    func stop() {
        grabber?.stop()
        update(0)
        timer?.invalidate()
        grabber = nil
        progress?.isDone = true
    }
}

struct GrabView: View {
    let center: DownloadCenter
    let windows: WindowManager
    let spec: RequestSpec?
    let close: () -> Void

    private enum Goal { case files, site }
    private enum SaveIn: Hashable { case site, types, other(URL) }

    @State private var model = GrabModel()
    @State private var goal = Goal.files
    @State private var address: String
    @State private var types: Set<String> = []
    @AppStorage("grabDepth") private var depth = 1
    @AppStorage("grabReach") private var reach = GrabPlan.Reach.site
    @AppStorage("grabMinimum") private var minimum = 0
    @AppStorage("grabKeepsFolders") private var keepsFolders = false
    @State private var saveIn = SaveIn.site
    @FocusState private var isTyping: Bool

    init(center: DownloadCenter, windows: WindowManager, start: String, spec: RequestSpec?, close: @escaping () -> Void) {
        self.center = center; self.windows = windows; self.spec = spec; self.close = close
        _address = State(initialValue: start)
    }

    private var url: URL? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return Links.find(in: text.contains("://") ? text : "https://" + text).first.flatMap { $0.host?.contains(".") == true || $0.host == "localhost" ? $0 : nil }
    }

    private var plan: GrabPlan? {
        guard let url else { return nil }
        var p = GrabPlan(start: url)
        p.depth = depth
        p.reach = reach
        p.minimum = Int64(minimum) * 1000
        p.types = Set(center.settings.categories.filter { types.contains($0.id) }.flatMap(\.extensions))
        if depth > 3 { p.mostPages = 5000 }
        return p
    }

    var body: some View {
        VStack(spacing: 0) {
            form.padding(16)
            Divider()
            if goal == .files { results } else { offline }
            Divider()
            bottom.padding(12)
        }
        .tint(Palette.water)
        .frame(minWidth: 680, minHeight: 440)
        .onAppear { isTyping = address.isEmpty; if Snapshots.isRunning { look(); address = "https://fieldguide.example" } }
        .onDisappear { model.stop() }
    }

    // MARK: What to look for

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Address", text: $address, prompt: Text(verbatim: "example.com/photos")).textFieldStyle(.roundedBorder).labelsHidden().focused($isTyping).onSubmit { if goal == .files { look() } }
                if goal == .files {
                    if model.isLooking { Button("Stop") { model.stop() } }
                    else if shown.isEmpty { Button("Look", action: look).buttonStyle(.borderedProminent).disabled(url == nil) }
                    else { Button("Look again", action: look).disabled(url == nil) }
                }
            }
            HStack {
                Picker("Goal", selection: $goal) {
                    Text("Find files").tag(Goal.files)
                    Text("Save the site to read offline").tag(Goal.site)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
            }
            if goal == .files {
                HStack(spacing: 6) {
                    Toggle("Everything", isOn: Binding { types.isEmpty } set: { _ in types = [] })
                    ForEach(center.settings.categories.filter { $0.id != Category.other.id }) { c in
                        Toggle(c.name, isOn: Binding { types.contains(c.id) } set: { if $0 { types.insert(c.id) } else { types.remove(c.id) } })
                    }
                }
                .toggleStyle(ChipStyle())
            }
            HStack(spacing: 18) {
                Picker("Read", selection: $depth) {
                    Text("only this page").tag(0)
                    Text("this page and those it links to").tag(1)
                    Text("two links deep").tag(2)
                    Text("three links deep").tag(3)
                    Text("as far as it goes").tag(50)
                }
                .fixedSize()
                Picker("Stay", selection: $reach) {
                    Text("in this folder").tag(GrabPlan.Reach.folder)
                    Text("on this website").tag(GrabPlan.Reach.site)
                    Text("on it and its subdomains").tag(GrabPlan.Reach.domain)
                }
                .fixedSize()
                if goal == .files {
                    HStack(spacing: 5) {
                        Text("At least")
                        TextField("", value: $minimum, format: .number).textFieldStyle(.roundedBorder).labelsHidden().frame(width: 54).multilineTextAlignment(.trailing)
                        Text("KB")
                    }
                }
            }
        }
    }

    private func look() {
        guard let plan else { return }
        model.start(plan, spec: spec.map { var s = $0; s.url = plan.start; return s }, proxy: center.settings.proxy)
    }

    // MARK: Files

    /// Files that turned out to be too small aren't shown at all.
    private var shown: [GrabModel.Row] { minimum == 0 ? model.rows : model.rows.filter { $0.found.size.map { $0 >= Int64(minimum) * 1000 } ?? true } }
    private var picked: [GrabModel.Row] { shown.filter { model.chosen.contains($0.id) } }

    @ViewBuilder private var results: some View {
        if shown.isEmpty {
            ContentUnavailableView {
                Label(model.progress == nil ? "Which website?" : model.isLooking ? "Looking" : "No files found", systemImage: "globe")
            } description: {
                if let problem = model.progress?.problem { Text(problem) }
                else if model.progress == nil { Text("Downpour reads its pages and lists the files they link to. You choose what to download.") }
                else if !model.isLooking { Text("Try reading more pages, or look for other types.") }
            }
            .frame(maxHeight: .infinity)
        } else {
            Table(shown) {
                TableColumn("") { r in
                    Toggle("Download \(r.found.name)", isOn: Binding { model.chosen.contains(r.id) } set: { if $0 { model.chosen.insert(r.id) } else { model.chosen.remove(r.id) } }).labelsHidden()
                }
                .width(20)
                TableColumn("Name") { r in
                    HStack(spacing: 8) { Image(nsImage: IconCache.icon(for: r.found.name)).resizable().frame(width: 16, height: 16); Text(r.found.name).lineLimit(1).truncationMode(.middle) }.help(r.found.url.absoluteString)
                }
                .width(min: 180, ideal: 300)
                TableColumn("Size") { r in Text(r.found.size.map { Words.size($0) } ?? "").monospacedDigit().foregroundStyle(.secondary) }.width(min: 60, ideal: 80)
                TableColumn("Link text") { r in Text(r.found.text ?? "").lineLimit(1).foregroundStyle(.secondary) }.width(min: 80, ideal: 150)
                TableColumn("Found on") { r in Text(r.found.page.path.isEmpty ? "/" : r.found.page.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary) }
            }
        }
    }

    private var offline: some View {
        ContentUnavailableView {
            Label("A copy that works without a connection", systemImage: "books.vertical")
        } description: {
            Text("Downpour saves the pages with their pictures and styles in one folder, and points the links at each other. Open index.html to start reading.\n\nSites that build their pages with scripts may not look right.")
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: Where to put it

    private var folder: URL? {
        switch saveIn {
        case .types: nil
        case .other(let u): u
        case .site: center.settings.folder(for: .other).appendingPathComponent(FileNaming.sanitize(url?.host ?? "Website"), isDirectory: true)
        }
    }

    private var bottom: some View {
        HStack(spacing: 12) {
            if goal == .files {
                Menu(title) {
                    Picker("Save in", selection: $saveIn) {
                        Text("A folder for this website").tag(SaveIn.site)
                        Text("The folder for each type").tag(SaveIn.types)
                        if case .other(let u) = saveIn { Text(u.lastPathComponent).tag(saveIn) }
                    }
                    .pickerStyle(.inline)
                    Button("Choose…", action: choose)
                    Divider()
                    Toggle("Keep the website’s own folders", isOn: $keepsFolders).disabled(saveIn == .types)
                }
                .fixedSize()
                if !shown.isEmpty { Button(picked.count == shown.count ? "Select none" : "Select all") { if picked.count == shown.count { model.chosen = [] } else { model.chosen.formUnion(shown.map(\.id)) } } }
            }
            Text(status).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
            Spacer()
            if goal == .files {
                Button("Add to queue") { take(startNow: false) }.disabled(picked.isEmpty)
                Button(picked.count == 1 ? "Download 1 file" : "Download \(picked.count) files") { take(startNow: true) }.primary().disabled(picked.isEmpty)
            } else {
                Button("Save site", action: saveSite).primary().disabled(url == nil)
            }
        }
    }

    private var title: String {
        switch saveIn { case .site: "Save in “\(FileNaming.sanitize(url?.host ?? "Website"))”"; case .types: "Save by type"; case .other(let u): "Save in “\(u.lastPathComponent)”" }
    }

    private var status: String {
        guard goal == .files, let p = model.progress else { return "" }
        if model.isLooking, p.pagesRead < p.pagesKnown { return "Read \(p.pagesRead) of \(p.pagesKnown) pages" }
        if model.isLooking { return "Checking sizes" }
        return p.hitLimit ? "Stopped after \(p.pagesRead) pages" : p.pagesRead == 1 ? "Read 1 page" : "Read \(p.pagesRead) pages"
    }

    private func choose() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Save here"
        if p.runModal() == .OK, let u = p.url { saveIn = .other(u) }
    }

    private func take(startNow: Bool) {
        let list = picked.map { r -> Download in
            var request = spec ?? RequestSpec(url: r.found.url)
            request.url = r.found.url
            request.referrer = r.found.page.absoluteString
            var target = folder
            if keepsFolders, let base = target { target = r.found.url.deletingLastPathComponent().path.split(separator: "/").reduce(base) { $0.appendingPathComponent(FileNaming.sanitize(String($1)), isDirectory: true) } }
            return center.add(.init(request: request, name: r.found.name, size: r.found.size, page: r.found.page, folder: target))
        }
        close()
        center.enqueue(list)
        if startNow { center.startQueue() }
        windows.showMain()
    }

    private func saveSite() {
        guard var plan else { return }
        plan.types = []
        var request = spec ?? RequestSpec(url: plan.start)
        request.url = plan.start
        let d = center.add(.init(request: request, name: plan.start.host ?? "Website", source: .site(plan: plan), page: plan.start))
        close()
        center.begin(d)
        windows.showProgress(d)
    }
}

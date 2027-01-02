import DownpourCore
import SwiftUI

/// What a search through a website has turned up so far.
@MainActor @Observable
final class GrabModel {
    struct Row: Identifiable { let id: Int; var found: SiteGrabber.Found; var isHidden = false }

    private(set) var progress: SiteGrabber.Progress?
    private(set) var rows: [Row] = []
    var chosen = Set<Int>()
    @ObservationIgnored private var grabber: SiteGrabber?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var desk: ServiceDesk?

    var isLooking: Bool { progress.map { !$0.isDone } ?? false }

    func start(_ plan: GrabPlan, spec: RequestSpec?, center: DownloadCenter) {
        stop()
        rows = []
        chosen = []
        progress = SiteGrabber.Progress()
        let g = SiteGrabber(plan: plan, spec: spec, proxy: center.settings.proxy)
        grabber = g
        g.start()
        desk = center.desk
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.update(plan.minimum) } }
    }

    private func update(_ minimum: Int64) {
        guard let (now, news) = grabber?.news() else { return }
        for f in news {
            if f.id < rows.count { rows[f.id].found = f } else { rows.append(Row(id: f.id, found: f)); chosen.insert(f.id) }
            if let size = f.size, size < minimum { chosen.remove(f.id) }
            if f.isPage, desk?.order(for: f.url) == nil { rows[f.id].isHidden = true; chosen.remove(f.id) }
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

    @State private var model = GrabModel()
    @State private var goal = Goal.files
    @State private var address: String
    @State private var types: Set<String> = []
    @AppStorage("grabDepth", store: .own) private var depth = 1
    @AppStorage("grabReach", store: .own) private var reach = GrabPlan.Reach.site
    @AppStorage("grabMinimum", store: .own) private var minimum = 0
    @AppStorage("grabKeepsFolders", store: .own) private var keepsFolders = false
    @State private var saveIn = SaveIn.site
    @FocusState private var isTyping: Bool

    init(center: DownloadCenter, windows: WindowManager, start: String, spec: RequestSpec?, close: @escaping () -> Void) {
        self.center = center; self.windows = windows; self.spec = spec; self.close = close
        _address = State(initialValue: start)
    }

    private var url: URL? { Links.typed(address) }
    /// In bytes. Somebody can type any number, and it is still there the next time.
    private var smallest: Int64 { Int64(min(max(minimum, 0), 1_000_000_000)) * 1000 }

    private var plan: GrabPlan? {
        guard let url else { return nil }
        var p = GrabPlan(start: url)
        p.depth = depth
        p.reach = reach
        p.minimum = smallest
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
                        Text("kB")
                    }
                }
            }
        }
    }

    private func look() {
        guard let plan else { return }
        // The keyboard is for the list now. The window may have given it to the field by itself, which `isTyping` knows nothing of.
        isTyping = false
        NSApp.keyWindow?.makeFirstResponder(nil)
        model.start(plan, spec: spec?.aimed(at: plan.start), center: center)
    }

    // MARK: Files

    /// Files that turned out to be too small, or no files, aren't shown at all.
    private var shown: [GrabModel.Row] { let smallest = smallest; return model.rows.filter { !$0.isHidden && $0.found.size.map { $0 >= smallest } ?? true } }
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
            TickTable(rows: shown, ticked: $model.chosen, columns: [
                .init(title: "Name", width: 300, icon: { IconCache.icon(for: $0.found.name) }) { $0.found.name },
                .init(title: "Size", width: 80, cut: .byTruncatingTail) { $0.found.size.map { Words.size($0) } ?? "" },
                .init(title: "Link text", width: 150, cut: .byTruncatingTail) { $0.found.text ?? "" },
                .init(title: "Found on", width: 130) { $0.found.page.path.isEmpty ? "/" : $0.found.page.path },
            ], help: { $0.found.url.absoluteString })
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

    private var bottom: some View {
        HStack(spacing: 12) {
            if goal == .files {
                SaveInMenu(place: $saveIn, host: url?.host) {
                    Divider()
                    Toggle("Keep the website’s own folders", isOn: $keepsFolders).disabled(saveIn == .types)
                }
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

    private var status: String {
        guard goal == .files, let p = model.progress else { return "" }
        if model.isLooking, p.pagesRead + p.pagesMissing < p.pagesKnown { return "Read \(p.pagesRead) of \(p.pagesKnown) pages" + (p.isWaiting ? ", waiting for the website" : "") }
        if model.isLooking { return "Checking sizes" }
        return (p.hitLimit ? "Stopped after \(p.pagesRead) pages" : p.pagesRead == 1 ? "Read 1 page" : "Read \(p.pagesRead) pages") + (p.pagesMissing > 0 ? ", \(p.pagesMissing) didn’t answer" : "")
    }

    private func take(startNow: Bool) {
        let list = center.add(picked.map { r -> DownloadCenter.Offer in
            let request = (spec ?? RequestSpec(url: r.found.url)).aimed(at: r.found.url, from: r.found.page)
            var target = saveIn.folder(for: url?.host, center)
            if keepsFolders, let base = target { target = r.found.url.deletingLastPathComponent().path.split(separator: "/").reduce(base) { $0.appendingPathComponent(FileNaming.sanitize(String($1)), isDirectory: true) } }
            return .init(request: request, name: r.found.name, size: r.found.size, page: r.found.page, folder: target)
        })
        close()
        if startNow { center.download(list) } else { center.enqueue(list) }
        windows.showMain()
    }

    private func saveSite() {
        guard var plan else { return }
        plan.types = []
        let request = (spec ?? RequestSpec(url: plan.start)).aimed(at: plan.start)
        let d = center.add(.init(request: request, name: FileNaming.folder(for: plan.start.host), source: .site(plan: plan), page: plan.start))
        close()
        center.begin(d)
        windows.showProgress(d)
    }
}

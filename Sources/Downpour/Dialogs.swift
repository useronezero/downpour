import Combine
import DownpourCore
import SwiftUI

struct LinkItem: Identifiable {
    let id = UUID()
    let offer: DownloadCenter.Offer
    let text: String?
    /// What it will be called, as far as the address says. Worked out once, because long lists are sorted by it.
    let name: String

    init(offer: DownloadCenter.Offer, text: String? = nil) {
        self.offer = offer; self.text = text
        name = offer.name ?? (offer.request.url.isMagnet ? Links.Copied(url: offer.request.url).name : FileNaming.name(disposition: nil, url: offer.request.url, mime: nil))
    }
}

struct LinksView: View {
    let center: DownloadCenter
    let accept: ([LinkItem], _ startNow: Bool) -> Void
    let cancel: () -> Void
    private let links: [LinkItem]
    private let types: [(id: String, name: String, count: Int)]
    @State private var chosen: Set<UUID>
    @State private var type = ""
    @State private var search = ""

    init(links: [LinkItem], center: DownloadCenter, accept: @escaping ([LinkItem], Bool) -> Void, cancel: @escaping () -> Void) {
        self.center = center; self.accept = accept; self.cancel = cancel
        // Files first, web pages last.
        func rank(_ l: LinkItem) -> Int { center.settings.categories.firstIndex { $0.id == center.settings.category(for: l.name).id } ?? 99 }
        self.links = links.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        let counts = Dictionary(grouping: links) { center.settings.category(for: $0.name).id }
        types = center.settings.categories.compactMap { c in counts[c.id].map { (c.id, c.name, $0.count) } }
        // A torrent is worth something whatever it is called, and so is a video or what a link service can fetch.
        let files = links.filter { l in center.settings.category(for: l.name).id != Category.other.id || l.offer.source != nil || center.desk.order(for: l.offer.request.url) != nil }
        _chosen = State(initialValue: Set((files.isEmpty ? links : files).map(\.id)))
    }

    private var shown: [LinkItem] {
        links.filter { (type.isEmpty || center.settings.category(for: $0.name).id == type) && (search.isEmpty || $0.offer.request.url.absoluteString.localizedCaseInsensitiveContains(search) || ($0.text ?? "").localizedCaseInsensitiveContains(search)) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Show", selection: $type) {
                    Text("All \(links.count) links").tag("")
                    ForEach(types, id: \.id) { Text("\($0.name) (\($0.count))").tag($0.id) }
                }
                .fixedSize()
                TextField("Filter", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                Spacer()
                Button("Select all") { chosen.formUnion(shown.map(\.id)) }
                Button("Select none") { chosen.subtract(shown.map(\.id)) }
            }
            .padding(12)
            // Only links from a page have a text of their own.
            let texts: [TickTable<LinkItem>.Column] = links.contains { $0.text != nil } ? [.init(title: "Link text", width: 150, cut: .byTruncatingTail) { $0.text ?? "" }] : []
            TickTable(rows: shown, ticked: $chosen, columns: [.init(title: "Name", width: 240, icon: { IconCache.icon(for: $0.name, at: $0.offer.request.url) }) { $0.name.isEmpty ? $0.offer.request.url.host ?? "" : $0.name }]
                + texts + [.init(title: "Address", width: 260) { $0.offer.request.url.absoluteString }])
            HStack {
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Spacer()
                let picked = links.filter { chosen.contains($0.id) }
                Button("Add to queue") { accept(picked, false) }.disabled(picked.isEmpty)
                Button(picked.count == 1 ? "Download 1 file" : "Download \(picked.count) files") { accept(picked, true) }.primary().disabled(picked.isEmpty)
            }
            .padding(12)
        }
        .frame(minWidth: 620, minHeight: 360)
        .tint(Palette.water)
    }
}

struct CountdownView: View {
    let action: WhenDone
    let countdown: Countdown

    var body: some View {
        let (what, no, yes) = switch action {
        case .sleep: ("This Mac goes to sleep", "Stay awake", "Sleep now")
        case .shutDown: ("This Mac shuts down", "Stay on", "Shut down now")
        default: ("Downpour quits", "Stay open", "Quit now")
        }
        VStack(alignment: .leading, spacing: 14) {
            Text("\(what) in \(countdown.left) \(countdown.left == 1 ? "second" : "seconds").").monospacedDigit().fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(no, role: .cancel) { countdown.answer(false) }.keyboardShortcut(.cancelAction)
                Button(yes) { countdown.answer(true) }
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

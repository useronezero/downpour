import Combine
import DownpourCore
import SwiftUI

// MARK: - Adding by hand

struct AddLinksView: View {
    let add: ([URL]) -> Void
    @State private var text = ""
    private var links: [URL] { Links.find(in: text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Paste one or more links")
                Spacer()
                PasteButton(payloadType: String.self) { strings in text = strings.joined(separator: "\n") }.controlSize(.small)
            }
            TextEditor(text: $text).font(.system(size: 13)).frame(height: 96).scrollContentBackground(.hidden).padding(6)
                .background(.background, in: RoundedRectangle(cornerRadius: 6)).overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
            Text(verbatim: "For a numbered series, write the range: https://example.com/photo[01-20].jpg").font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(links.count > 1 ? "Choose from \(links.count) links" : "Download") { add(links) }.primary().disabled(links.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

struct LinkItem: Identifiable {
    let id = UUID()
    var offer: DownloadCenter.Offer
    var text: String?
    var name: String { offer.name ?? (offer.request.url.isMagnet ? Links.Copied(url: offer.request.url).name : offer.request.url.lastPathComponent.removingPercentEncoding ?? "") }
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
            Table(shown) {
                TableColumn("") { l in
                    Toggle("Download \(l.name)", isOn: Binding { chosen.contains(l.id) } set: { if $0 { chosen.insert(l.id) } else { chosen.remove(l.id) } }).labelsHidden()
                }
                .width(20)
                TableColumn("Name") { l in
                    HStack(spacing: 8) { Image(nsImage: IconCache.icon(for: l.name, at: l.offer.request.url)).resizable().frame(width: 16, height: 16); Text(l.name.isEmpty ? l.offer.request.url.host ?? "" : l.name).lineLimit(1).truncationMode(.middle) }
                }
                .width(min: 160, ideal: 240)
                TableColumn("Link text") { Text($0.text ?? "").lineLimit(1).foregroundStyle(.secondary) }.width(min: 80, ideal: 150)
                TableColumn("Address") { Text($0.offer.request.url.absoluteString).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary) }
            }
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
    let message: String
    let countdown: Countdown

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("\(message) \(countdown.left) \(countdown.left == 1 ? "second" : "seconds").").monospacedDigit().fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { countdown.answer(false) }.keyboardShortcut(.cancelAction)
                Button("Do it now") { countdown.answer(true) }
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

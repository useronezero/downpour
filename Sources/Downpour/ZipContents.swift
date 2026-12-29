import DownpourCore
import SwiftUI

/// The files of a torrent, as the link service has them, to choose from.
struct TorrentContents: View {
    let files: [RemoteFile]
    @Binding var picked: Set<String>
    @State private var search = ""

    private var shown: [RemoteFile] { search.isEmpty ? files : files.filter { $0.path.localizedCaseInsensitiveContains(search) } }
    private var isAll: Bool { shown.allSatisfy { picked.contains($0.path) } }

    var body: some View {
        // The one that all of them are in is called like the torrent, and says nothing.
        let outer = Set(files.map { $0.path.prefix { $0 != "/" } }).count == 1 ? 1 : 0
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(picked.count < files.count ? "\(picked.count) of \(files.count) files" : "\(files.count) files").fontWeight(.medium)
                if !picked.isEmpty { Text(Words.size(files.reduce(0) { $0.plus(picked.contains($1.path) ? $1.size ?? 0 : 0) })).foregroundStyle(.secondary) }
                Spacer()
                if files.count > 8 { TextField("Filter", text: $search).textFieldStyle(.roundedBorder).frame(width: 130) }
                AllButton(isAll: isAll) { if isAll { picked.subtract(shown.map(\.path)) } else { picked.formUnion(shown.map(\.path)) } }
            }
            List(shown, id: \.path) { f in
                let name = (f.path as NSString).lastPathComponent
                HStack(spacing: 8) {
                    Toggle(f.path, isOn: Binding { picked.contains(f.path) } set: { if $0 { picked.insert(f.path) } else { picked.remove(f.path) } }).labelsHidden()
                    Image(nsImage: IconCache.icon(for: name)).resizable().frame(width: 16, height: 16)
                    Text(name).lineLimit(1).truncationMode(.middle)
                    Text(f.path.split(separator: "/").dropFirst(outer).dropLast().joined(separator: "/")).lineLimit(1).truncationMode(.head).foregroundStyle(.tertiary)
                    Spacer(minLength: 8)
                    if let size = f.size { Text(Words.size(size)).foregroundStyle(.secondary).monospacedDigit() }
                }
                .help(f.path)
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
            .frame(height: min(190, CGFloat(files.count) * 25 + 8))
        }
        .padding(12)
        .background(Palette.sky.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// As wide as the longer of its two titles, so that nothing moves when it is pressed.
private struct AllButton: View {
    let isAll: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) { Text("Select none").hidden().overlay { Text(isAll ? "Select none" : "Select all") } }.fixedSize().accessibilityLabel(isAll ? "Select none" : "Select all")
    }
}

/// The files inside a ZIP that hasn't been downloaded yet, to choose from.
struct ZipContents: View {
    let index: ZipIndex
    @Binding var picked: Set<Int64>
    @State private var search = ""

    private var shown: [ZipIndex.Entry] { search.isEmpty ? index.entries : index.entries.filter { $0.path.localizedCaseInsensitiveContains(search) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(index.entries.count == 1 ? "1 file inside" : "\(index.entries.count) files inside").fontWeight(.medium)
                Text(Words.size(index.entries.reduce(0) { $0.plus($1.size) })).foregroundStyle(.secondary)
                Spacer()
                if index.entries.count > 8 { TextField("Filter", text: $search).textFieldStyle(.roundedBorder).frame(width: 130) }
                AllButton(isAll: shown.allSatisfy { picked.contains($0.id) || !$0.canBePicked }) {
                    let ids = shown.filter(\.canBePicked).map(\.id)
                    if ids.allSatisfy(picked.contains) { picked.subtract(ids) } else { picked.formUnion(ids) }
                }
            }
            List(shown) { e in
                HStack(spacing: 8) {
                    Toggle(e.path, isOn: Binding { picked.contains(e.id) } set: { if $0 { picked.insert(e.id) } else { picked.remove(e.id) } }).labelsHidden().disabled(!e.canBePicked)
                    Image(nsImage: IconCache.icon(for: e.name)).resizable().frame(width: 16, height: 16)
                    Text(e.name).lineLimit(1).truncationMode(.middle)
                    Text(e.folder).lineLimit(1).truncationMode(.head).foregroundStyle(.tertiary)
                    Spacer(minLength: 8)
                    Text(Words.size(e.size)).foregroundStyle(.secondary).monospacedDigit()
                }
                .help(e.canBePicked ? e.path : "This one can only be opened from the complete archive")
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
            .frame(height: 190)
        }
        .padding(12)
        .background(Palette.sky.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

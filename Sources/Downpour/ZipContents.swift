import DownpourCore
import SwiftUI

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
                Button(shown.allSatisfy { picked.contains($0.id) || !$0.canBePicked } ? "None" : "All") {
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

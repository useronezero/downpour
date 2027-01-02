import DownpourCore
import SwiftUI

/// Compares a file with the fingerprint its website gives for it.
struct CheckFileView: View {
    let name: String
    let file: URL
    @State private var text = ""
    @State private var result: (kind: Checksum, value: String)?
    @State private var progress = 0.0
    @State private var problem: String?
    @State private var expected: (kind: Checksum, values: Set<String>)?

    private var kind: Checksum { expected?.kind ?? .sha256 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Paste the checksum from the website to make sure “\(name)” arrived unchanged.").fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Checksum", text: $text, prompt: Text("MD5, SHA-1, SHA-256 or SHA-512")).textFieldStyle(.roundedBorder).labelsHidden()
                PasteButton(payloadType: String.self) { text = $0.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }.labelStyle(.iconOnly)
            }
            Group {
                if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Palette.clay) }
                else if let result, result.kind == kind {
                    if let expected {
                        if expected.values.contains(result.value) { Label("It matches. This is the original file.", systemImage: "checkmark.seal.fill").foregroundStyle(Palette.waterText).fontWeight(.medium) }
                        else if expected.values.count == 1 { Label("It doesn’t match. The file is damaged, or not the one the website means.", systemImage: "xmark.seal.fill").foregroundStyle(Palette.clay).fontWeight(.medium) }
                        else { Label("None of these matches. To be sure, paste only the checksum of this file.", systemImage: "questionmark.circle.fill").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Its \(result.kind.rawValue) checksum is").foregroundStyle(.secondary)
                            Text(result.value).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else { ProgressView(value: progress) { Text("Reading the file").foregroundStyle(.secondary) } }
            }
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        }
        .padding(20)
        .frame(width: 440)
        .tint(Palette.water)
        // Some lists are long, and this is drawn again with every bit of progress.
        .onChange(of: text) { expected = Checksum.find(in: text, for: name) }
        .task(id: kind) {
            progress = 0
            do {
                let kind = kind
                let value = try await kind.compute(file) { p in Task { @MainActor in progress = max(progress, p) } }
                result = (kind, value)
            } catch is CancellationError {} catch { problem = "The file can’t be read. It may have been moved." }
        }
    }
}

/// A small floating window to drop links on.
struct DropTarget: View {
    let center: DownloadCenter
    let windows: WindowManager
    @State private var isTargeted = false

    private var progress: Double? {
        let known = center.active.compactMap { d in d.total.map { (Double(d.received), Double($0)) } }
        let total = known.reduce(0) { $0 + $1.1 }
        return total > 0 ? known.reduce(0) { $0 + $1.0 } / total : nil
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous).fill(isTargeted ? Palette.water : Palette.sky)
            if let progress {
                GeometryReader { g in Palette.water.opacity(0.35).frame(height: g.size.height * progress).frame(maxHeight: .infinity, alignment: .bottom) }
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous)).animation(.smooth, value: progress)
            }
            Glyph().fill(isTargeted ? Color.white : Palette.water).frame(width: 34, height: 32)
        }
        .frame(width: 72, height: 72).padding(2)
        .scaleEffect(isTargeted ? 1.05 : 1).animation(.smooth(duration: 0.15), value: isTargeted)
        .onDrop(of: [.url, .plainText], isTargeted: $isTargeted) { take($0); return true }
        .onTapGesture(count: 2) { windows.showMain() }
        .contextMenu {
            Button("Open Downpour") { windows.showMain() }
            Button("Add link…") { windows.showAdd() }
            Divider()
            Button("Hide drop target") { center.settings.showDropTarget = false }
        }
        .help("Drop links here to download them")
        .accessibilityLabel("Drop target for links")
    }

    private func take(_ items: [NSItemProvider]) {
        Task { @MainActor in
            var links: [URL] = []
            for item in items {
                let text: String? = await withCheckedContinuation { c in
                    if item.canLoadObject(ofClass: URL.self) { _ = item.loadObject(ofClass: URL.self) { url, _ in c.resume(returning: url?.absoluteString) } }
                    else { _ = item.loadObject(ofClass: String.self) { s, _ in c.resume(returning: s) } }
                }
                for url in Links.find(in: text ?? "") where !links.contains(url) { links.append(url) }
            }
            windows.add(links)
        }
    }
}

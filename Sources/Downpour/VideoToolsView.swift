import DownpourCore
import SwiftUI

/// Explains the helper that sites like YouTube need, and fetches it.
struct VideoToolsView: View {
    let tools: VideoTools
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if tools.state == .ready {
                Label("Ready", systemImage: "checkmark.circle.fill").font(.title3.weight(.semibold)).foregroundStyle(Palette.water)
                Text("Go back to the video and click Download again.").fixedSize(horizontal: false, vertical: true)
                HStack { Spacer(); Button("Done", action: close).primary() }
            } else {
                Text("YouTube and many other sites hide their videos. A free helper called yt-dlp knows how to find them.").fixedSize(horizontal: false, vertical: true)
                Text("Downpour gets it from its official page on GitHub, checks it, and keeps it up to date. It is about 60 MB.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                switch tools.state {
                case .installing(let share): ProgressView(value: share) { Text(share >= 1 ? "Setting up" : "Downloading").foregroundStyle(.secondary) }
                case .failed(let why): Label(why, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Palette.clay).fixedSize(horizontal: false, vertical: true)
                default: EmptyView()
                }
                HStack {
                    Link("About yt-dlp", destination: URL(string: "https://github.com/yt-dlp/yt-dlp")!)
                    Spacer()
                    if case .installing = tools.state { Button("Cancel") { tools.cancel() }.keyboardShortcut(.cancelAction) }
                    else {
                        Button("Not now", action: close).keyboardShortcut(.cancelAction)
                        Button("Get it") { tools.install() }.primary()
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 400)
        .tint(Palette.water)
    }
}

/// The same in one line, for the settings.
struct VideoToolsRow: View {
    let tools: VideoTools

    var body: some View {
        switch tools.state {
        case .ready:
            LabeledContent { if tools.version != nil { Button("Remove") { tools.remove() } } } label: {
                Text("Video helper (yt-dlp)")
                Text(tools.version.map { "Version \($0), kept up to date" } ?? "Using the copy you installed yourself")
            }
        case .installing(let share):
            LabeledContent { Button("Cancel") { tools.cancel() } } label: { ProgressView(value: share) { Text("Getting the video helper") } }
        case .missing, .failed:
            LabeledContent { Button("Get it") { tools.install() } } label: {
                Text("Video helper (yt-dlp)")
                if case .failed(let why) = tools.state { Text(why) } else { Text("Free, about 60 MB, from GitHub") }
            }
        }
    }
}

import DownpourCore
import SwiftUI

/// For the address of a page with a video on it, rather than of a file: finds the video and offers its qualities.
/// The browser's button does the same, but not everybody uses a browser that can have one.
struct VideoPageView: View {
    let page: URL
    /// False when the address came from outside the app. Then nothing happens before the user says so.
    let startsAtOnce: Bool
    let center: DownloadCenter
    let windows: WindowManager
    let close: () -> Void

    @State private var isLooking = false
    @State private var offer: MediaOffer?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(offer?.title ?? "Video on \(page.host ?? "a web page")").font(.title3.weight(.semibold)).lineLimit(2)
                Text(page.absoluteString).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(page.absoluteString)
            }
            if windows.tools.state != .ready { VideoToolsRow(tools: windows.tools).padding(14).background(Palette.sky.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous)) }
            else if let offer, !offer.choices.isEmpty { choices(offer) }
            else if let problem = offer?.problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Palette.lightning).fixedSize(horizontal: false, vertical: true) }
            else if isLooking { ProgressView { Text("Looking for the video").foregroundStyle(.secondary) }.frame(maxWidth: .infinity) }
            HStack {
                Button("Save the page itself") { close(); windows.showNew(for: .init(request: RequestSpec(url: page), name: (page.host ?? "page") + ".html")) }
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                if windows.tools.state == .ready, !isLooking, offer?.choices.isEmpty != false { Button(offer == nil ? "Find the video" : "Try again", action: look).primary() }
            }
        }
        .padding(22)
        .frame(width: 440)
        .tint(Palette.water)
        .onAppear { if startsAtOnce { look() } }
        .onChange(of: windows.tools.state) { if windows.tools.state == .ready { look() } }
    }

    private func choices(_ offer: MediaOffer) -> some View {
        VStack(spacing: 0) {
            ForEach(offer.choices) { c in
                Row(choice: c) { take(c, offer.title) }
                if c.id != offer.choices.last?.id { Divider().padding(.leading, 14) }
            }
        }
        .background(Palette.sky.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func look() {
        guard windows.tools.state == .ready, !isLooking else { return }
        isLooking = true
        offer = nil
        let tools = windows.tools
        Task {
            offer = await MediaInspector.inspectPage(page) { await tools.update(force: true) }
            isLooking = false
        }
    }

    private func take(_ c: MediaChoice, _ title: String?) {
        // Slashes in a title are punctuation, not folders.
        let name = (title ?? page.host ?? "Video").replacingOccurrences(of: "/", with: "-") + "." + c.ext
        let d = center.add(.init(request: RequestSpec(url: c.url), name: name, size: c.size, source: c.source, page: page), provisional: true)
        close()
        center.begin(d)
        windows.ask(about: d)
    }

    private struct Row: View {
        let choice: MediaChoice
        let take: () -> Void
        @State private var isHovered = false

        var body: some View {
            Button(action: take) {
                HStack(spacing: 14) {
                    Text(choice.label).fontWeight(.medium)
                    Spacer()
                    Text(choice.detail ?? "").foregroundStyle(.secondary)
                    Text(choice.size.map { Words.size($0) } ?? "").foregroundStyle(.secondary).frame(width: 74, alignment: .trailing)
                }
                .monospacedDigit().padding(.horizontal, 14).padding(.vertical, 8)
                .background(Palette.water.opacity(isHovered ? 0.16 : 0)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).onHover { isHovered = $0 }
        }
    }
}

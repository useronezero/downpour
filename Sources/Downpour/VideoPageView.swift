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
    @State private var question: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(offer?.title ?? "Video on \(page.host ?? "a web page")").font(.title3.weight(.semibold)).lineLimit(2)
                Text(page.absoluteString).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(page.absoluteString)
            }
            if let offer, !offer.choices.isEmpty {
                choices(offer)
                if let note = offer.note { Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            else if let problem = offer?.problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Palette.lightningText).fixedSize(horizontal: false, vertical: true) }
            else if isLooking { ProgressView { Text("Looking for the video").foregroundStyle(.secondary) }.frame(maxWidth: .infinity) }
            HStack {
                // There may be more than the one video. And now and then, somebody does want the page.
                Menu("Find everything on this page") {
                    Button("Save the page itself") { close(); windows.showNew(for: .init(request: RequestSpec(url: page), name: (page.host ?? "page") + ".html")) }
                } primaryAction: { close(); windows.showFinder(on: page, title: offer?.title) }
                .fixedSize()
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                if !isLooking, offer?.choices.isEmpty != false { Button(offer == nil ? "Find the video" : "Try again", action: look).primary() }
            }
        }
        .padding(22)
        .frame(width: 440)
        .tint(Palette.water)
        .onAppear { if startsAtOnce { look() } }
        .onDisappear { question?.cancel() }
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
        guard !isLooking else { return }
        isLooking = true
        offer = nil
        let engine = windows.engine
        question = Task {
            let answer = await MediaInspector.inspectPage(page) { await engine.renew() }
            guard !Task.isCancelled else { return }
            offer = answer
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

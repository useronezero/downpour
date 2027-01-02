import AppKit
import DownpourCore
import SwiftUI

/// Speed in the menu bar, and a small panel with everything that is downloading, or else with the files that have come last.
@MainActor
final class StatusItem: NSObject, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let center: DownloadCenter
    private let windows: WindowManager
    private let popover = NSPopover()
    private let visit = PanelVisit()
    private var timer: Timer?

    init(center: DownloadCenter, windows: WindowManager) {
        self.center = center
        self.windows = windows
        super.init()
        let image = Bundle.main.image(forResource: "MenuBar") ?? NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
        image?.isTemplate = true
        image?.size = NSSize(width: 18, height: 18)
        item.button?.image = image
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        item.button?.setAccessibilityLabel("Downpour")
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        popover.delegate = self
        let host = NSHostingController(rootView: MenuBarPanel(center: center, windows: windows, visit: visit) { [weak self] in self?.popover.performClose(nil) })
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }

    func remove() {
        timer?.invalidate()
        NSStatusBar.system.removeStatusItem(item)
    }

    private func refresh() {
        let text = center.speed > 1000 ? " " + Words.speed(center.speed) : ""
        if item.button?.title != text { item.button?.title = text }
    }

    func popoverWillShow(_ notification: Notification) { windows.isPanelOpen = true; visit.began = Date() }
    func popoverDidClose(_ notification: Notification) { windows.isPanelOpen = false }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown { return popover.performClose(nil) }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }
}

/// When the panel was opened. Files are moved and deleted without anybody telling Downpour, so it looks for them each time.
@MainActor @Observable
final class PanelVisit {
    var began = Date()
    /// Those that weren't where they had been put, when somebody last looked.
    private(set) var gone = Set<UUID>()
    @ObservationIgnored private var isLooking = false

    /// Looks for the files that have come last, until there are enough. A disk in the network can take minutes to answer, and the app doesn't wait for that.
    func look(for list: [Download]) async {
        guard !isLooking else { return }
        isLooking = true
        let files = list.map { ($0.id, $0.record.file.path) }
        gone = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                var gone = Set<UUID>(), there = 0
                for (id, path) in files where there < MenuBarPanel.most { if FileManager.default.fileExists(atPath: path) { there += 1 } else { gone.insert(id) } }
                c.resume(returning: gone)
            }
        }
        isLooking = false
    }
}

struct MenuBarPanel: View {
    let center: DownloadCenter
    let windows: WindowManager
    var visit = PanelVisit()
    let close: () -> Void

    nonisolated static let most = 5
    /// The files that have come last, and those of them that are still where they were put.
    private var arrived: [Download] {
        func date(_ d: Download) -> Date { d.record.finished ?? d.record.added }
        return center.visible.filter { $0.status == .finished && $0.record.ready == nil }.sorted { date($0) > date($1) }
    }
    private var latest: [Download] { Array(arrived.lazy.filter { !visit.gone.contains($0.id) }.prefix(Self.most)) }

    var body: some View {
        VStack(spacing: 0) {
            let failed = center.visible.count { $0.status == .failed }
            if failed > 0 {
                Button { close(); windows.showMain() } label: {
                    Label(failed == 1 ? "1 needs your help" : "\(failed) need your help", systemImage: "exclamationmark.triangle.fill").fontWeight(.medium).foregroundStyle(Palette.lightningText)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 10).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Open Downpour")
                Divider()
            }
            if center.active.isEmpty {
                let latest = latest
                if latest.isEmpty {
                    VStack(spacing: 8) {
                        Glyph().fill(Palette.rain.opacity(0.6)).frame(width: 30, height: 28)
                        Text("Nothing downloading").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 26)
                } else {
                    VStack(spacing: 0) { ForEach(latest) { d in FileRow(d: d, now: visit.began, close: close) } }.padding(6)
                }
            } else {
                Reservoir(center: center).padding(10)
                VStack(spacing: 12) { ForEach(center.active.prefix(5)) { d in Row(d: d) { close(); windows.showProgress(d) } } }.padding(.horizontal, 16).padding(.bottom, 14).padding(.top, 4)
                if center.active.count > 5 { Text("and \(center.active.count - 5) more").font(.callout).foregroundStyle(.secondary).padding(.bottom, 12) }
            }
            Divider()
            HStack(spacing: 4) {
                Button("Open Downpour") { close(); windows.showMain() }.buttonStyle(.plain).foregroundStyle(Palette.waterText).fontWeight(.medium)
                Spacer()
                IconButton(symbol: "plus", title: "Add link") { close(); windows.showAdd() }
                // What would be lost by that goes on, so there may be nothing for this button to do.
                if center.active.contains(where: \.canPause) { IconButton(symbol: "pause.fill", title: "Pause everything") { center.pauseAll() } }
                else if center.canResumeAll { IconButton(symbol: "play.fill", title: "Resume everything") { center.resumeAll() } }
                IconButton(symbol: "gearshape.fill", title: "Settings") { close(); windows.showSettings() }
                IconButton(symbol: "power", title: "Quit Downpour") { Power.quit() }
            }
            .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 6)
        }
        .frame(width: 340)
        .tint(Palette.water)
        .task(id: visit.began) { await visit.look(for: arrived) }
    }

    private struct Row: View {
        let d: Download
        let open: () -> Void
        var body: some View {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(d.record.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 10)
                        Text(Words.percent(d.progress) ?? (d.isElsewhere ? "0%" : Words.size(d.received))).font(.numerals(15)).foregroundStyle(d.ink)
                    }
                    Gauge(spans: d.live.spans, speed: 0, isActive: false, tint: d.tint, radius: 3).frame(height: 14).accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// A file that has arrived. A click opens it, and it can be dragged to wherever it is needed.
    private struct FileRow: View {
        let d: Download
        let now: Date
        let close: () -> Void
        @State private var isHovered = false

        var body: some View {
            HStack(spacing: 4) {
                HStack(spacing: 10) {
                    Image(nsImage: d.icon).resizable().frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(d.record.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 14) { Text(Words.size(d.total)); Text(age) }.font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 10).padding(.vertical, 6).contentShape(Rectangle())
                .onDrag { NSItemProvider(contentsOf: d.record.file) ?? NSItemProvider() }
                .onTapGesture(perform: open)
                .accessibilityHidden(true)
                // Nothing can be dragged by a button. So that is behind it, for the keyboard and for VoiceOver.
                .background { Button(action: open) { Color.clear.contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityLabel("Open \(d.record.name)").accessibilityValue("\(Words.size(d.total)), \(age)") }
                .help("Click to open it, or drag it to where you need it")
                IconButton(symbol: "folder", title: "Show in Finder") { close(); NSWorkspace.shared.activateFileViewerSelecting([d.record.file]) }.accessibilityLabel("Show \(d.record.name) in Finder")
            }
            .background(isHovered ? AnyShapeStyle(.quaternary.opacity(0.5)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { isHovered = $0 }
        }

        private func open() { close(); Main.delegate.open(d) }

        private var age: String {
            let date = d.record.finished ?? d.record.added
            return now.timeIntervalSince(date) < 60 ? "Just now" : date.formatted(.relative(presentation: .named, unitsStyle: .wide))
        }
    }
}

/// Overall progress, drawn on the Dock icon as rising water.
@MainActor
final class DockProgress: NSView {
    private var progress = 0.0

    static func update(_ progress: Double?) {
        let tile = NSApp.dockTile
        guard let progress else {
            if tile.contentView != nil { tile.contentView = nil; tile.display() }
            return
        }
        let view = tile.contentView as? DockProgress ?? DockProgress(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
        guard tile.contentView !== view || abs(view.progress - progress) >= 0.01 else { return }
        view.progress = progress
        tile.contentView = view
        tile.display()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSApp.applicationIconImage?.draw(in: bounds)
        let track = NSRect(x: bounds.width * 0.17, y: bounds.height * 0.13, width: bounds.width * 0.66, height: bounds.height * 0.085)
        NSColor.black.withAlphaComponent(0.6).setFill()
        NSBezierPath(roundedRect: track.insetBy(dx: -3, dy: -3), xRadius: track.height, yRadius: track.height).fill()
        NSColor(hex: 0x8FDDEC).setFill()
        var fill = track
        fill.size.width = max(track.height, track.width * progress)
        NSBezierPath(roundedRect: fill, xRadius: track.height / 2, yRadius: track.height / 2).fill()
    }
}

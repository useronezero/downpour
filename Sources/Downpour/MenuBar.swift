import AppKit
import DownpourCore
import SwiftUI

/// Speed in the menu bar, and a small panel with everything that is downloading.
@MainActor
final class StatusItem: NSObject, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let center: DownloadCenter
    private let windows: WindowManager
    private let popover = NSPopover()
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
        let host = NSHostingController(rootView: MenuBarPanel(center: center, windows: windows) { [weak self] in self?.popover.performClose(nil) })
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

    func popoverWillShow(_ notification: Notification) { windows.isPanelOpen = true }
    func popoverDidClose(_ notification: Notification) { windows.isPanelOpen = false }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown { return popover.performClose(nil) }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }
}

struct MenuBarPanel: View {
    let center: DownloadCenter
    let windows: WindowManager
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if center.active.isEmpty {
                VStack(spacing: 8) {
                    Glyph().fill(Palette.rain.opacity(0.6)).frame(width: 30, height: 28)
                    Text("Nothing downloading").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 26)
            } else {
                Reservoir(center: center).padding(10)
                VStack(spacing: 12) { ForEach(center.active.prefix(5)) { d in Row(d: d) { close(); windows.showProgress(d) } } }.padding(.horizontal, 16).padding(.bottom, 14).padding(.top, 4)
                if center.active.count > 5 { Text("and \(center.active.count - 5) more").font(.callout).foregroundStyle(.secondary).padding(.bottom, 12) }
            }
            Divider()
            HStack(spacing: 4) {
                Button("Open Downpour") { close(); windows.showMain() }.buttonStyle(.plain).foregroundStyle(Palette.water).fontWeight(.medium)
                Spacer()
                IconButton(symbol: "plus", title: "Add link") { close(); windows.showAdd() }
                if !center.active.isEmpty { IconButton(symbol: "pause.fill", title: "Pause everything") { center.pauseAll() } }
                IconButton(symbol: "gearshape.fill", title: "Settings") { close(); windows.showSettings() }
                IconButton(symbol: "power", title: "Quit Downpour") { Power.quit() }
            }
            .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 6)
        }
        .frame(width: 340)
        .tint(Palette.water)
    }

    private struct Row: View {
        let d: Download
        let open: () -> Void
        var body: some View {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(d.record.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 10)
                    Text(Words.percent(d.progress) ?? (d.isElsewhere ? "0%" : Words.size(d.received))).font(.numerals(15)).foregroundStyle(d.tint)
                }
                Gauge(spans: d.live.spans, speed: 0, isActive: false, tint: d.tint, radius: 3).frame(height: 14)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: open)
            .accessibilityAddTraits(.isButton)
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

import AppKit
import DownpourCore
import SwiftUI

/// For development: fills the app with sample downloads and saves pictures of every window, without
/// needing to look at the screen. Only runs when DOWNPOUR_SNAPSHOTS names a folder.
@MainActor
enum Snapshots {
    /// Pictures are of windows that have been used, so those open themselves up.
    static let isRunning = ProcessInfo.processInfo.environment["DOWNPOUR_SNAPSHOTS"] != nil

    static func start(_ app: AppDelegate, folder: URL) {
        #if DEBUG
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let base = ProcessInfo.processInfo.environment["DOWNPOUR_DEMO"] else { return }
        pretendToBeActive()
        let c = app.center, w = app.windows
        func url(_ path: String) -> URL { URL(string: base + path)! }
        func offer(_ path: String, _ name: String) -> DownloadCenter.Offer { .init(request: RequestSpec(url: url(path)), name: name, page: url("/page")) }
        Task {
            c.settings.playSound = false
            setvbuf(stdout, nil, _IOLBF, 0)
            @MainActor func shoot(_ key: String, _ name: String) { if let w = w.open[key] { save(w, folder.appendingPathComponent(name + ".png")) } }
            @MainActor func dark(_ on: Bool) async { NSApp.appearance = NSAppearance(named: on ? .darkAqua : .aqua); try? await Task.sleep(for: .seconds(0.5)) }
            let only = ProcessInfo.processInfo.environment["DOWNPOUR_APPEARANCE"]
            await dark(only == "dark")
            shoot("main", "main-empty")

            let finished = ["annual-report-2026.pdf": "/quick?size=4200000", "Field recordings.zip": "/quick?size=88000000", "Keynote handout.pages": "/quick?size=1900000"].map { c.add(offer($0.value, $0.key)) }
            finished.forEach(c.begin)
            browserIsConnected(app)
            try? await Task.sleep(for: .seconds(1))
            shoot("card-\(finished[0].id)", "card-done")
            finished.forEach(w.closeCard)

            let big = c.add(offer("/slow?size=940000000", "ubuntu-26.04-desktop-arm64.iso")); c.begin(big)
            let second = c.add(offer("/slow?size=610000000", "Rainforest at dawn 4K.mp4")); c.begin(second)
            let video = c.add(offer("/slow?size=310000000", "Lecture 12 - Fluid dynamics.mp4")); c.begin(video)
            let gone = c.add(offer("/dies?size=400000000", "design-assets.7z")); c.begin(gone)
            c.enqueue(["dataset-part-01.tar.gz", "dataset-part-02.tar.gz"].map { c.add(offer("/slow?size=300000000", $0)) })
            let asked = c.add(offer("/slow?size=1450000000", "Xcode-tools.dmg"), provisional: true); c.begin(asked); w.ask(about: asked)
            w.showProgress(big)
            try? await Task.sleep(for: .seconds(4))
            c.pause(video)
            try? await Task.sleep(for: .seconds(4))
            w.updateLink(video)
            w.showAdd()
            w.showBrowserSetup()
            let panel = NSWindow(contentViewController: NSHostingController(rootView: MenuBarPanel(center: c, windows: w) {}))
            panel.orderFront(nil)
            for on in only == nil ? [false, true] : [only == "dark"] {
                await dark(on)
                let end = on ? "dark" : "light"
                shoot("main", "main-\(end)"); shoot("card-\(big.id)", "card-running-\(end)"); shoot("card-\(asked.id)", "card-asking-\(end)")
                shoot("card-\(gone.id)", "card-expired-\(end)"); shoot("card-\(video.id)", "card-update-\(end)"); shoot("browser", "browser-\(end)")
                save(panel, folder.appendingPathComponent("menubar-\(end).png"))
            }
            // One card through its whole life. It should grow and shrink in place, not jump around.
            await dark(false)
            let life = c.add(offer("/slow?size=130000000", "One window, three states.dmg"), provisional: true); c.begin(life); w.ask(about: life)
            let key = "card-\(life.id)"
            @MainActor func frame(_ when: String) { if let f = w.open[key]?.frame { print("\(when): top \(Int(f.maxY)) left \(Int(f.minX)) size \(Int(f.width))x\(Int(f.height))") } else { print("\(when): no window") } }
            try? await Task.sleep(for: .seconds(0.8)); shoot(key, "life-1-asking"); frame("asking")
            w.accept(life, name: "One window, three states.dmg", folder: life.record.folder, later: false)
            try? await Task.sleep(for: .seconds(0.9)); shoot(key, "life-2-running"); frame("running")
            for _ in 0..<80 where life.status != .finished { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .seconds(0.9)); shoot(key, "life-3-done"); frame("done"); print("file saved:", FileManager.default.fileExists(atPath: life.record.file.path))
            // The new-download card with a ZIP opened up, and one that is in the list already.
            let zip = c.add(offer("/bundle.zip", "Holiday photos.zip"), provisional: true); c.begin(zip); w.ask(about: zip)
            let twin = c.add(offer("/quick?size=88000000", "Field recordings.zip"), provisional: true); c.begin(twin); w.ask(about: twin)
            w.showNew(for: offer("/slow?size=50000000", "From a link on a web page.dmg"), startNow: false)
            let linked = c.downloads.last!
            w.showVideo(on: URL(string: "https://www.youtube.com/watch?v=aqz-KE-bpKQ")!, startNow: false)
            let page = c.add(offer("/site/", "Field Guide.html"), provisional: true); c.begin(page); w.ask(about: page)
            w.showGrab(start: base + "/site/")
            w.check(finished[1])
            w.showVideoTools()
            try? await Task.sleep(for: .seconds(2.5))
            shoot("card-\(zip.id)", "card-zip"); shoot("card-\(twin.id)", "card-twin"); shoot("card-\(linked.id)", "card-linked"); shoot("card-\(page.id)", "card-page"); if let key = w.open.keys.first(where: { $0.hasPrefix("video-") }) { shoot(key, "video-page") }; shoot("check-\(finished[1].id)", "check"); shoot("tools", "tools")
            if let key = w.open.keys.first(where: { $0.hasPrefix("grab-") }) { shoot(key, "grab") }
            // Two queues, and a data limit that has been reached.
            c.settings.queues.append(Queue(id: "night", name: "Overnight"))
            c.settings.queues[1].schedule.isOn = true
            c.enqueue(["backup-2026-12.tar.gz", "Season 2.zip"].map { c.add(offer("/slow?size=700000000", $0)) }, to: "night")
            c.settings.quota.isOn = true
            c.settings.quota.bytes = 1_000_000
            c.begin(c.add(offer("/quick?size=3000000", "last-one.zip")))
            try? await Task.sleep(for: .seconds(1.6))
            shoot("main", "main-queues")
            c.settings.quota.isOn = false
            for tab in SettingsPane.Tab.allCases {
                w.showSettings(tab)
                try? await Task.sleep(for: .seconds(0.6))
                shoot("settings", "settings-\(tab)")
            }
            let drop = NSWindow(contentViewController: NSHostingController(rootView: DropTarget(center: c, windows: w)))
            drop.orderFront(nil)
            try? await Task.sleep(for: .seconds(0.4))
            save(drop, folder.appendingPathComponent("drop.png"))
            exit(0)
        }
        #endif
    }

    /// The pictures are taken without a browser, but most people will have one.
    private static func browserIsConnected(_ app: AppDelegate) {
        guard let fd = SocketServer.connect(to: SocketServer.defaultPath) else { return }
        _ = "{\"type\":\"hello\",\"browser\":\"Chrome\"}\n".withCString { write(fd, $0, strlen($0)) }
    }

    /// With round corners and a shadow, as on screen.
    private static func save(_ window: NSWindow, _ file: URL) {
        guard let view = window.contentView?.superview, let shot = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: shot)
        let margin: CGFloat = 32, size = NSSize(width: view.bounds.width + margin * 2, height: view.bounds.height + margin * 2)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let frame = NSRect(x: margin, y: margin + 4, width: view.bounds.width, height: view.bounds.height), shape = NSBezierPath(roundedRect: frame, xRadius: 12, yRadius: 12)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.32); shadow.shadowBlurRadius = 24; shadow.shadowOffset = NSSize(width: 0, height: -8)
        shadow.set()
        NSColor.windowBackgroundColor.setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()
        shape.addClip()
        shot.draw(in: frame)
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: file)
    }

    /// Draws every window as if it were the one in use, without taking the keyboard from anybody.
    private static func pretendToBeActive() {
        let yes = imp_implementationWithBlock({ _ in true } as @convention(block) (AnyObject) -> Bool)
        for name in ["isKeyWindow", "isMainWindow", "hasKeyAppearance", "hasMainAppearance", "_hasActiveControls"] {
            if let m = class_getInstanceMethod(NSWindow.self, NSSelectorFromString(name)) { method_setImplementation(m, yes) }
        }
    }
}

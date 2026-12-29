import AppKit
import DownpourCore
import SwiftUI

/// For development: fills the app with sample downloads and saves pictures of every window, without
/// needing to look at the screen. Only runs when DOWNPOUR_SNAPSHOTS names a folder. The windows are open, but
/// completely transparent, so whoever is using the Mac doesn't notice.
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
            // One or the other for the whole run: in a window that nobody can see, some buttons don't notice a change.
            let isDark = ProcessInfo.processInfo.environment["DOWNPOUR_APPEARANCE"] == "dark", end = isDark ? "dark" : "light", part = ProcessInfo.processInfo.environment["DOWNPOUR_ONLY"]
            await dark(isDark)
            if let page = ProcessInfo.processInfo.environment["DOWNPOUR_PAGE"].flatMap(URL.init(string:)) { await visit(page, app, end, shoot); exit(0) }
            if part == "keys" { await keys(app, base); exit(0) }
            if part == "finder" { await finder(app, base, end, shoot); exit(0) }
            if part == "links" { await links(app, end, shoot); exit(0) }
            if !isDark { shoot("main", "main-empty") }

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
            hide(panel)
            panel.orderFront(nil)
            try? await Task.sleep(for: .seconds(0.5))
            shoot("main", "main-\(end)"); shoot("card-\(big.id)", "card-running-\(end)"); shoot("card-\(asked.id)", "card-asking-\(end)")
            shoot("card-\(gone.id)", "card-expired-\(end)"); shoot("card-\(video.id)", "card-update-\(end)"); shoot("browser", "browser-\(end)")
            save(panel, folder.appendingPathComponent("menubar-\(end).png"))
            await finder(app, base, end, shoot)
            if isDark { exit(0) }
            // One card through its whole life. It should grow and shrink in place, not jump around.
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
            var stream = offer("/stream", "Late show.mp4")
            stream.source = .hls(playlist: url("/gone.m3u8"), audio: nil)
            let show = c.add(stream); c.begin(show); w.showProgress(show)
            w.showGrab(start: base + "/site/")
            w.check(finished[1])
            try? await Task.sleep(for: .seconds(2.5))
            shoot("card-\(zip.id)", "card-zip"); shoot("card-\(twin.id)", "card-twin"); shoot("card-\(linked.id)", "card-linked"); shoot("card-\(page.id)", "card-page"); shoot("card-\(show.id)", "card-stream"); if let key = w.open.keys.first(where: { $0.hasPrefix("video-") }) { shoot(key, "video-page") }; shoot("check-\(finished[1].id)", "check")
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
            hide(drop)
            drop.orderFront(nil)
            try? await Task.sleep(for: .seconds(0.4))
            save(drop, folder.appendingPathComponent("drop.png"))
            w.countDown(to: .sleep) { _ in }
            try? await Task.sleep(for: .seconds(0.4))
            shoot("power", "countdown")
            exit(0)
        }
        #endif
    }

    #if DEBUG
    // MARK: What is on a page

    /// A page about birds, with some of everything.
    private static func finds(_ base: String, on page: URL) -> [ContentFinder.Found] {
        var list: [ContentFinder.Found] = []
        func add(_ kind: ContentFinder.Kind, _ name: String, _ title: String? = nil, _ size: Int64? = nil, _ detail: String? = nil, picture: Int? = nil, choices: [(String, Int64)] = [], at path: String? = nil) {
            let url = URL(string: base + (path ?? "/slow?size=\(size ?? 90_000_000)&n=\(list.count)"))!
            let choices = choices.map { MediaChoice(id: $0.0, label: $0.0, size: $0.1, ext: $0.0 == "Audio only" ? "m4a" : "mp4", url: url) }
            list.append(.init(pretending: list.count, kind, name, title, url, on: page, size: size, detail: detail, picture: picture.flatMap { URL(string: base + "/landscape/\($0).png") }, choices: choices, request: RequestSpec(url: url)))
        }
        add(.video, "Dawn chorus at the marsh.mp4", nil, nil, "12:04", picture: 1, choices: [("4K", 2_410_000_000), ("1440p", 1_120_000_000), ("1080p", 488_000_000), ("720p", 251_000_000), ("480p", 118_000_000), ("Audio only", 11_700_000)])
        add(.document, "north-loop.pdf", "North loop", 2_840_000)
        add(.video, "Heron fishing in slow motion.mp4", nil, nil, "3:41", picture: 2, choices: [("1080p60", 214_000_000), ("720p60", 96_000_000), ("Audio only", 3_500_000)])
        add(.audio, "reed-warbler.mp3", "Recorded in May, just after four in the morning", 5_290_000, "2:12")
        add(.audio, "lapwing.mp3", "Lapwing", 3_120_000, "1:18")
        add(.document, "checklist-2026.pdf", "Everything you may see here, month by month", 1_460_000)
        for i in 0..<56 { add(.picture, "DSC_\(1040 + i * 3).jpg", i % 4 == 0 ? "The marsh, seen from the \(["north hide", "footbridge", "old pump house"][i % 3])" : nil, 2_100_000 + Int64(i * 7919 % 97) * 21_000, ["2400 × 1600", "1600 × 2400", "3000 × 2000"][i * 5 % 3], at: "/landscape/\(i + 3).png") }
        add(.video, "clip-0417.mp4", "A kingfisher dives", 48_300_000, "0:38", picture: 4)
        add(.audio, "bittern.flac", "The boom of a bittern, two kilometres away", 28_400_000, "4:50")
        add(.document, "tide-table.xlsx")
        add(.archive, "field-recordings.zip", "All recordings on this page", 1_240_000_000)
        add(.program, "BirdSongID.dmg", "Tells you what you are hearing", 84_600_000)
        add(.other, "north-loop.gpx", "The same walk for your GPS")
        return list
    }

    /// The settings for links, what is shown of something that was copied, and a torrent on its way.
    private static func links(_ app: AppDelegate, _ end: String, _ shoot: (String, String) -> Void) async {
        let c = app.center, w = app.windows
        func wait(_ s: Double = 0.6) async { try? await Task.sleep(for: .seconds(s)) }
        w.showSettings(.links); await wait(); shoot("settings", "links-none-\(end)")
        c.settings.watchClipboard = true
        c.settings.services = [ServiceChoice(.realDebrid, isOn: true), ServiceChoice(.torBox, isOn: true), ServiceChoice(.allDebrid, isOn: true), ServiceChoice(.debridLink), ServiceChoice(.premiumize)]
        let day = 86400.0
        w.services.pretend([.realDebrid: .good(ServiceAccount(name: "marsh_heron", isPremium: true, until: Date(timeIntervalSince1970: 1_804_000_000))), .torBox: .good(ServiceAccount(name: "heron@example.com", isPremium: true, until: Date(timeIntervalSince1970: 1_800_000_000 + 40 * day))), .allDebrid: .bad("AllDebrid doesn’t accept this key.")])
        await wait(); shoot("settings", "links-some-\(end)")
        for (name, list) in [("one", ["https://downloads.example.org/field-recordings-2026.zip"]), ("many", ["https://downloads.example.org/dawn-chorus.mp4", "https://downloads.example.org/north-loop.pdf", "https://downloads.example.org/lapwing.mp3", "https://downloads.example.org/a.zip", "https://downloads.example.org/b.zip"])] {
            w.showCopied(list.map { Links.Copied(url: URL(string: $0)!) }); await wait(); shoot("copied", "copied-\(name)-\(end)")
        }
        guard ProcessInfo.processInfo.environment["DOWNPOUR_SERVICES"] != nil else { return }
        let magnet = URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Sounds+of+the+marsh")!
        let asked = c.add(.init(request: RequestSpec(url: magnet)), provisional: true); c.begin(asked); w.ask(about: asked)
        for _ in 0..<60 where asked.live.contents.count < 2 { await wait(0.2) }
        await wait(); shoot("card-\(asked.id)", "torrent-asking-\(end)")
        w.accept(asked, name: asked.record.name, folder: asked.record.folder, later: false); w.showMain()
        for _ in 0..<40 where !asked.live.isElsewhere || asked.live.fraction ?? 0 < 0.2 { await wait(0.2) }
        await wait(0.3); shoot("card-\(asked.id)", "torrent-elsewhere-\(end)"); shoot("main", "torrent-main-\(end)")
    }

    private static func finder(_ app: AppDelegate, _ base: String, _ end: String, _ shoot: (String, String) -> Void) async {
        let w = app.windows, page = URL(string: "https://fieldguide.example/marsh")!, all = finds(base, on: page)
        @MainActor func open(_ search: Pretender, _ name: String) -> (FinderModel, String) {
            FinderModel.pretender = { _, _, _ in search }
            let old = Set(w.open.keys), model = w.showFinder(on: page.appendingPathComponent(name), title: "The marsh at dawn")
            return (model, w.open.keys.first { !old.contains($0) } ?? "")
        }
        var early = Array(all.prefix(7))
        for i in [1, 3, 6] { early[i].size = nil }
        let (_, looking) = open(Pretender(early, doing: "Reading 3 of 8 scripts"), "a"), (_, start) = open(Pretender([], doing: "Reading the page"), "b"), (_, nothing) = open(Pretender([]), "c")
        let (_, problem) = open(Pretender([], problem: DownloadError.http(503).message), "d")
        let (many, full) = open(Pretender(all), "e"), (pictures, grid) = open(Pretender(all), "f"), (narrow, small) = open(Pretender(all), "g"), (filtered, few) = open(Pretender(all, note: "A video on this page is protected by DRM and can’t be downloaded."), "h")
        w.showFinder()
        let asking = w.open.keys.first { $0.hasPrefix("find-") && ![looking, start, nothing, problem, full, grid, small, few].contains($0) } ?? ""
        w.open[small]?.setContentSize(NSSize(width: 620, height: 420))
        try? await Task.sleep(for: .seconds(0.8))
        many.download([2], .atOnce)
        for i in [0, 3, 62] { many.setTicked(i, true) }
        pictures.kind = .picture
        for i in [6, 9, 10, 14] { pictures.setTicked(i, true) }
        narrow.tickAll()
        filtered.words = "marsh"
        try? await Task.sleep(for: .seconds(1.5))
        // With everything else that is going on, this can take a while to get anywhere.
        for _ in 0..<80 where many.download(of: 2)?.progress ?? 0 < 0.3 { try? await Task.sleep(for: .seconds(0.1)) }
        for (key, name) in [(looking, "looking"), (start, "start"), (nothing, "nothing"), (problem, "problem"), (full, "many"), (grid, "pictures"), (small, "small"), (few, "filter"), (asking, "asking")] { shoot(key, "finder-\(name)-\(end)") }
        w.open.keys.filter { $0.hasPrefix("find-") }.forEach(w.close)
    }

    /// Gives it a few seconds, because the Mac may be busy with something else.
    /// Pictures of a search through a real page. Only looks, and downloads nothing.
    private static func visit(_ page: URL, _ app: AppDelegate, _ end: String, _ shoot: (String, String) -> Void) async {
        let model = app.windows.showFinder(on: page), key = app.windows.open.keys.first { $0.hasPrefix("find-") } ?? "", start = Date()
        func say() { print(String(format: "%5.1f s  %d finds, %d ticked, \(model.progress)", Date().timeIntervalSince(start), model.list.count, model.list.ticked.count)) }
        for n in 0..<90 where n < 3 || model.isLooking {
            try? await Task.sleep(for: .seconds(1))
            if n % 5 == 2 { say() }
            if n == 2 { shoot(key, "visit-early-\(end)") }
        }
        say()
        for id in model.shown.prefix(60) { if let f = model.list[id] { print("  \(f.kind)  \(f.name)  |  \(FinderList.caption(of: f) ?? "-")  |  \(f.detail ?? "-")  \(model.list.size(of: id) ?? -1)  \(f.choices.map(\.label))") } }
        try? await Task.sleep(for: .seconds(1.5))
        shoot(key, "visit-done-\(end)")
        if model.list.count(of: .picture) > 0 { model.kind = .picture; try? await Task.sleep(for: .seconds(8)); shoot(key, "visit-pictures-\(end)") }
    }

    private static func check(_ what: String, _ ok: @autoclosure () -> Bool, _ why: @autoclosure () -> Any = "") async {
        for _ in 0..<60 where !ok() { try? await Task.sleep(for: .seconds(0.05)) }
        print(ok() ? "ok   \(what)" : "FAIL \(what): \(why())")
    }

    /// Uses the window the way a person would, with real key presses and clicks, and says what came of it.
    private static func keys(_ app: AppDelegate, _ base: String) async {
        struct Held { weak var model: FinderModel?; weak var window: NSWindow? }
        let page = URL(string: "https://fieldguide.example/marsh")!, all = finds(base, on: page), search = Pretender(all, doing: "Reading the page")
        FinderModel.pretender = { _, _, _ in search }
        let held = Held(model: app.windows.showFinder(on: page, title: "The marsh at dawn"), window: app.windows.open.first { $0.key.hasPrefix("find-") }?.value)
        guard held.model != nil, held.window != nil else { return print("FAIL no window") }
        await use(held.window!, held.model!, search, all)
        held.window?.close()
        for _ in 0..<30 where held.model != nil { try? await Task.sleep(for: .seconds(0.1)) }
        await check("closing it lets go of everything", held.model == nil)
    }

    private static func use(_ window: NSWindow, _ model: FinderModel, _ search: Pretender, _ all: [ContentFinder.Found]) async {
        func wait(_ s: Double = 0.12) async { try? await Task.sleep(for: .seconds(s)) }
        func press(_ key: Character, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) async {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                NSApp.postEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: String(key), charactersIgnoringModifiers: String(key), isARepeat: false, keyCode: code)!, atStart: false)
            }
            await wait()
        }
        func click(_ p: NSPoint, count: Int = 1, _ flags: NSEvent.ModifierFlags = []) async {
            for n in 1...count { for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 1)!, atStart: false)
            } }
            await wait()
        }
        let up = Character(UnicodeScalar(NSUpArrowFunctionKey)!), down = Character(UnicodeScalar(NSDownArrowFunctionKey)!), left = Character(UnicodeScalar(NSLeftArrowFunctionKey)!), right = Character(UnicodeScalar(NSRightArrowFunctionKey)!)
        let arrows: NSEvent.ModifierFlags = [.numericPad, .function]
        // The first click on a window that isn't in use only brings it to the front.
        if let m = class_getInstanceMethod(NSHostingView<FindLine>.self, #selector(NSView.acceptsFirstMouse(for:))) { method_setImplementation(m, imp_implementationWithBlock({ _, _ in true } as @convention(block) (AnyObject, AnyObject?) -> Bool)) }
        await wait(1)
        guard let table = find(FindsTable.Table.self, in: window.contentView!) else { return print("FAIL no table") }
        func place(_ id: Int) -> NSRect { table.convert(table.rect(ofRow: model.lines.firstIndex { $0.holds(id) } ?? 0), to: nil) }

        await check("the list has the keyboard", window.firstResponder === table, window.firstResponder as Any)
        await press(down, 125, arrows); await press(down, 125, arrows)
        await check("arrow keys", model.showsCurrent && model.current == model.shown[1], model.current as Any)
        await press(" ", 49)
        await check("Space ticks", model.list.ticked == [model.shown[1]], model.list.ticked)
        await press(up, 126, arrows); await press(" ", 49)
        await check("and again", model.list.ticked == Set(model.shown.prefix(2)), model.list.ticked)
        window.firstResponder?.tryToPerform(#selector(NSResponder.selectAll(_:)), with: nil) // as the Edit menu does
        await check("Command-A ticks everything", model.list.ticked.count == all.count, model.list.ticked.count)
        model.tickNone()
        let first = model.shown[0], third = model.shown[2], name = { (id: Int) in NSPoint(x: place(id).minX + 200, y: place(id).midY) }
        await click(name(first))
        await check("a click ticks", model.list.ticked == [first], model.list.ticked)
        await wait(0.6); await click(name(third), .shift)
        await check("Shift-click ticks everything between", model.list.ticked == Set(model.shown.prefix(3)), model.list.ticked)
        await wait(0.6); await click(NSPoint(x: place(first).minX + 24, y: place(first).midY))
        await check("the box itself", model.list.ticked == Set(model.shown[1...2]), model.list.ticked)
        await wait(0.6); await click(name(first), count: 2)
        await check("a double click downloads that one", model.downloads.count == 1 && model.download(of: first)?.isRunning == true && model.list.ticked == Set(model.shown[1...2]), (model.downloads.count, model.list.ticked))
        await wait(0.6); await click(NSPoint(x: place(third).maxX - 24, y: place(third).midY))
        await check("so does the arrow", model.download(of: third)?.isRunning == true && !model.list.ticked.contains(third), model.downloads.count)
        await press("\r", 36)
        await check("no other window opens when something is finished", model.download(of: first)?.status == .finished && !Main.delegate.windows.open.keys.contains { $0.hasPrefix("card-") }, model.download(of: first)?.status as Any)
        await check("Return downloads what is ticked", model.list.ticked.isEmpty && model.downloads.count == 3, model.downloads.count)

        await press("h", 4); await press("e", 14); await press("r", 15)
        await check("typing filters", model.words == "her" && (1..<all.count).contains(model.shown.count), (model.words, model.shown.count))
        model.setTicked(third, true) // the filter hides it
        await press("\r", 36)
        await check("Return in the filter goes to the list, and downloads nothing", model.downloads.count == 3 && window.firstResponder === table && model.list.ticked == [third], (model.downloads.count, window.firstResponder as Any))
        model.setTicked(third, false)
        await press("e", 14)
        await press("\u{1b}", 53)
        await check("Escape shows everything again", model.words.isEmpty && model.shown.count == all.count && window.firstResponder === table, (model.words, window.firstResponder as Any))

        await wait(0.6); await click(name(first), count: 2)
        await check("a double click on a finished one shows it, and doesn't download it again", model.downloads.count == 3 && Main.delegate.windows.open.keys.contains { $0.hasPrefix("card-") }, model.downloads.count)
        Main.delegate.windows.open.filter { $0.key.hasPrefix("card-") }.values.forEach { $0.close() }
        window.makeKeyAndOrderFront(nil); window.makeFirstResponder(table)
        await press(Character(UnicodeScalar(NSEndFunctionKey)!), 119, .function)
        await check("End goes to the last one", model.current == model.shown.last, model.current as Any)
        await press(up, 126, arrows)
        await check("and the arrows go on from there", model.current == model.shown[model.shown.count - 2], model.current as Any)
        await press(Character(UnicodeScalar(NSHomeFunctionKey)!), 115, .function)
        if let d = model.download(of: first) { Main.delegate.center.remove([d], deleteFiles: false) }
        model.tickAll()
        await check("what was removed from the downloads can be ticked again", model.list.ticked.contains(first) && !model.list.ticked.contains(third), model.list.ticked.count)
        model.tickNone()

        model.kind = .picture
        await wait(0.3)
        await press(right, 124, arrows); await press(right, 124, arrows); await press(down, 125, arrows); await press(left, 123, arrows)
        await check("arrow keys in the grid", model.current == model.shown[model.columns], model.current.flatMap(model.shown.firstIndex(of:)) as Any)
        model.kind = nil
        await wait(0.3)

        // More comes in above what the user is looking at.
        let scroll = table.enclosingScrollView!, watched = model.shown[30]
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1300)); await wait()
        let before = place(watched).minY
        var more = all[0], gone = all[3]
        more.id = 900; gone.isGone = true
        search.add([more, gone])
        for _ in 0..<8 { await wait(0.05) }
        await check("rows stay where they are", model.list[900] != nil && model.list[3] == nil && abs(place(watched).minY - before) < 0.5, (before, place(watched).minY))

        // Whatever happens, every line shows what it should.
        func isRight() -> Bool {
            let rows = table.rows(in: table.visibleRect)
            return table.numberOfRows == model.lines.count && (rows.location..<rows.location + rows.length).allSatisfy { (table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSHostingView<FindLine>)?.rootView.line == model.lines[$0] }
        }
        var clearer = all[67] // "other", at the very end
        clearer.kind = .video
        scroll.contentView.scroll(to: .zero); await wait()
        search.add([clearer]); model.update(); await wait(0.4)
        await check("a find that turns out to be a video joins them", model.lines.firstIndex(of: .find(67, .video)) == 4 && isRight(), model.lines.prefix(8))
        var random = SystemRandomNumberGenerator(), worst = 0.0, problems = 0
        for round in 0..<60 {
            var news: [ContentFinder.Found] = []
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                var f = all[Int.random(in: 0..<all.count, using: &random)]
                f.id = Int.random(in: 0..<160, using: &random)
                f.kind = ContentFinder.Kind.allCases.randomElement(using: &random)!
                f.isGone = Int.random(in: 0..<4, using: &random) == 0
                news.append(f)
            }
            if round % 15 == 14 { model.kind = [nil, .picture, .document].randomElement(using: &random)! }
            await wait(0.02)
            // The first line in view should stay in its place, or if the pointer is on one, that one. If it goes, the next.
            let rows = table.rows(in: table.visibleRect), old = (rows.location..<rows.location + rows.length).map { (model.lines[$0], FindsTable.Table.top(of: $0, in: model.lines) - table.visibleRect.minY) }, kind = model.kind, offset = scroll.contentView.bounds.minY
            let pointer = table.convert(window.mouseLocationOutsideOfEventStream, from: nil), from = table.visibleRect.contains(pointer) ? table.row(at: pointer) - rows.location : 0
            search.add(news); model.update()
            await wait(0.25) // as often as the app looks for news
            if !isRight() || abs(table.rect(ofRow: model.lines.count - 1).maxY - FindsTable.Table.top(of: model.lines.count, in: model.lines)) > 0.01 { problems += 1 }
            // At either end there is no way to scroll any further.
            if model.kind == kind, kind != .picture, offset > 0, scroll.contentView.bounds.minY > 0, scroll.contentView.bounds.maxY < table.frame.height, let (line, y) = old.dropFirst(from).first(where: { model.lines.contains($0.0) }), let n = model.lines.firstIndex(of: line) { worst = max(worst, abs(FindsTable.Table.top(of: n, in: model.lines) - table.visibleRect.minY - y)) }
            if round % 5 == 4 { scroll.contentView.scroll(to: NSPoint(x: 0, y: Double.random(in: 0...max(0, table.frame.height - 400), using: &random).rounded())); scroll.reflectScrolledClipView(scroll.contentView) }
        }
        await check("in 60 rounds of things coming and going, too", problems == 0, "\(problems) rounds with a wrong line")
        await check("and what is in view stays there", worst < 0.5, worst)
        model.kind = nil

        // A page with a lot on it.
        func time(_ body: () -> Void) -> Double { let t = CACurrentMediaTime(); body(); window.contentView!.layoutSubtreeIfNeeded(); CATransaction.flush(); return (CACurrentMediaTime() - t) * 1000 }
        func scrolling() -> String {
            var each: [Double] = []
            for i in 0..<150 { each.append(time { scroll.contentView.scroll(to: NSPoint(x: 0, y: 300 + i * 60)); scroll.reflectScrolledClipView(scroll.contentView) }) }
            return String(format: "%.1f ms a step, %.1f at worst", each.reduce(0, +) / 150, each.max()!)
        }
        let crowd = (0..<2000).map { n -> ContentFinder.Found in var f = all[n % all.count]; f.id = 1000 + n; f.name = "\(n)-" + f.name; return f }
        var added: [Double] = []
        for n in stride(from: 0, to: 2000, by: 200) { search.add(Array(crowd[n..<n + 200])); added.append(time { model.update() }) }
        print(String(format: "     adding 200: %.1f ms on average, %.1f at worst, %d finds", added.reduce(0, +) / 10, added.max()!, model.list.count))
        print(String(format: "     asking about every line: %.2f ms", time { for n in model.lines.indices { _ = table.rect(ofRow: n) } }))
        print("     scrolling the list: \(scrolling())")
        print(String(format: "     filtering: %.1f ms", time { model.words = "marsh" }), "for", model.shown.count)
        model.words = ""
        print(String(format: "     ticking everything: %.1f ms", time { model.tickAll() }), String(format: "a size arriving: %.1f ms", { var f = crowd[5]; f.size = 1; search.add([f]); return time { model.update() } }()))
        model.kind = .picture
        await wait(0.3)
        print("     scrolling the grid: \(scrolling())")
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let v = view as? T { return v }
        for v in view.subviews { if let found = find(type, in: v) { return found } }
        return nil
    }
    #endif

    /// Out of sight, but still being drawn. Real clicks go to whatever is behind it.
    static func hide(_ w: NSWindow) {
        w.alphaValue = 0
        w.ignoresMouseEvents = true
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

import Accessibility
import AppKit
import DownpourCore
import SwiftUI

/// For development: fills the app with sample downloads and saves pictures of every window, without
/// needing to look at the screen. Only runs when DOWNPOUR_SNAPSHOTS names a folder. The windows are open, but
/// completely transparent, so whoever is using the Mac doesn't notice.
@MainActor
enum Snapshots {
    /// Pictures are of windows that have been used, so those open themselves up.
    static let isRunning = folder != nil
    private static let folder = ProcessInfo.processInfo.environment["DOWNPOUR_SNAPSHOTS"].map { URL(fileURLWithPath: $0) }

    static func start(_ app: AppDelegate, folder: URL) {
        #if DEBUG
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let base = ProcessInfo.processInfo.environment["DOWNPOUR_DEMO"] else { return }
        pretendToBeActive()
        // Whatever it is on this Mac, the pictures should be the same.
        Browsers.usual = ("com.google.Chrome", "Google Chrome")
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
            if part == "list" { await list(app, offer); exit(0) }
            if part == "delete" { await deletes(app, offer, folder, end); exit(0) }
            if part == "finder" { await finder(app, base, end, shoot); exit(0) }
            if part == "links" { await links(app, end, shoot); exit(0) }
            if part == "browser" { await setup(app, end, shoot); exit(0) }
            if part == "card" { await cards(app, base, end, shoot); exit(0) }
            if part == "cardkeys" { await answers(app, base); exit(0) }
            if part == "add" { await adding(app, base, folder, end, shoot); exit(0) }
            if part == "hands" { await hands(app, base); exit(0) }
            if part == "fields" { await fields(app, base); exit(0) }
            if part == "away" { await away(app, base); exit(0) }
            if part == "leave" { await leaves(app, offer); exit(0) }
            if !isDark { shoot("main", "main-empty") }

            let finished = ["annual-report-2026.pdf": "/quick?size=4200000", "Field recordings.zip": "/quick?size=88000000", "Keynote handout.pages": "/quick?size=1900000"].map { c.add(offer($0.value, $0.key)) }
            finished.forEach(c.begin)
            browserIsConnected(app)
            try? await Task.sleep(for: .seconds(1))
            shoot("card-\(finished[0].id)", "card-done")
            finished.forEach(w.closeCard)
            if !isDark {
                for (shelf, name) in [(Shelf.unfinished, "main-none-unfinished"), (.queue(Queue.main), "main-none-queue")] { w.main.shelf = shelf; try? await Task.sleep(for: .seconds(0.4)); shoot("main", name) }
                w.main.shelf = .all
            }
            menuBar(app, folder.appendingPathComponent("menubar-latest-\(end).png"))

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
            try? await Task.sleep(for: .seconds(0.5))
            shoot("main", "main-\(end)"); shoot("card-\(big.id)", "card-running-\(end)"); shoot("card-\(asked.id)", "card-asking-\(end)")
            shoot("card-\(gone.id)", "card-expired-\(end)"); shoot("card-\(video.id)", "card-update-\(end)"); shoot("browser", "browser-\(end)")
            menuBar(app, folder.appendingPathComponent("menubar-running-\(end).png"))
            // One that is running and one that needs help are chosen, and there is a limit.
            w.main.selection = [second.id, gone.id]
            c.settings.limitOn = true
            try? await Task.sleep(for: .seconds(0.4)); shoot("main", "main-chosen-\(end)")
            w.main.selection = []
            c.settings.limitOn = false
            /// Two queues, and a data limit that has been reached.
            @MainActor func queues() async {
                c.settings.queues.append(Queue(id: "night", name: "Overnight"))
                c.settings.queues[1].schedule.isOn = true
                c.enqueue(["backup-2026-12.tar.gz", "Season 2.zip"].map { c.add(offer("/slow?size=700000000", $0)) }, to: "night")
                c.settings.quota.isOn = true
                c.settings.quota.bytes = 1_000_000
                c.begin(c.add(offer("/quick?size=3000000", "last-one.zip")))
                try? await Task.sleep(for: .seconds(1.6))
                shoot("main", isDark ? "main-queues-dark" : "main-queues")
                c.settings.quota.isOn = false
            }
            if part == "main" { await queues(); exit(0) }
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
            await queues()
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
    // MARK: One download

    /// The window of a single download in all its states, and the questions that belong to it.
    private static func cards(_ app: AppDelegate, _ base: String, _ end: String, _ shoot: (String, String) -> Void) async {
        let c = app.center, w = app.windows
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func offer(_ path: String, _ name: String, hasPage: Bool = true) -> DownloadCenter.Offer { .init(request: RequestSpec(url: URL(string: base + path)!), name: name, page: hasPage ? URL(string: base + "/page") : nil) }
        /// - Parameter first: what has to be so before the window opens. For downloads from a browser, the size is known by then.
        @MainActor func ask(_ path: String, _ name: String, after first: (Download) -> Bool = { _ in true }) async -> Download { let d = c.add(offer(path, name), provisional: true); c.begin(d); while !first(d) { await wait(0.02) }; w.ask(about: d); return d }
        @MainActor func start(_ path: String, _ name: String, hasPage: Bool = true) -> Download { let d = c.add(offer(path, name, hasPage: hasPage)); c.begin(d); w.showProgress(d); return d }
        /// How large the window is, to see whether anything moves.
        @MainActor func size(_ d: Download) -> String { w.open["card-\(d.id)"].map { "\(Int($0.frame.width))x\(Int($0.frame.height)) at \(Int($0.frame.maxY))" } ?? "no window" }

        // Nobody has ever connected a browser.
        let alone = start("/members?2", "Members only.pdf"); await wait(0.8); shoot("card-\(alone.id)", "card-refused-alone-\(end)"); w.closeCard(alone)
        browserIsConnected(app)
        let coming = await ask("/slow?size=145000000&pace=0.1", "Xcode-tools.dmg"), small = await ask("/quick?size=182000", "Tax form 2025.pdf") { $0.status == .finished }, later = await ask("/quick?size=8800000", "Field recordings.wav")
        let little = await ask("/slow?size=4900000&pace=0.007", "Program 2026.pdf") { $0.total != nil }, turnedAway = await ask("/members?1", "lecture-notes.pdf")
        w.showNew(for: offer("/slow?size=50000000", "From a link on a web page.dmg"), startNow: false)
        let linked = c.downloads.last!
        w.showNew(for: offer("/bundle.zip", "Holiday photos.zip"), startNow: false)
        let linkedZip = c.downloads.last!, first = size(later)
        let running = start("/slow?size=94000000&pace=0.1", "ubuntu-26.04-desktop-arm64.iso"), whole = start("/whole?size=90000000&pace=0.1", "source-code.zip"), gone = start("/dies?size=40000000&pace=0.1", "design-assets.7z"), refused = start("/members?3", "Lecture 12 - Slides.pdf"), pasted = start("/members?4", "handout.pdf", hasPage: false), changed = start("/changes?size=40000000&pace=0.1", "dataset.csv")
        // After a while, nothing can be saved in the folder of this one any more. And the server of the other has no time for a look inside.
        let trips = DownloadCenter.defaultHome.appendingPathComponent("Backup/Field trips"); var there = offer("/slow?size=44000000&pace=0.5", "Recordings 2026.wav"); there.folder = trips
        let stuck = c.add(there), busy = await ask("/bundle.zip?busy=99", "Holiday photos.zip"); c.begin(stuck); w.showProgress(stuck)
        await wait(2); c.pause(changed); c.pause(stuck); await wait(1)
        for (file, mode) in [(stuck.record.part, 0o444), (trips, 0o555)] { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path) }
        c.begin(changed); c.begin(stuck)
        await wait(3.5)
        for (d, name) in [(coming, "asking"), (small, "here"), (little, "small"), (later, "here-later"), (linked, "linked"), (linkedZip, "linked-zip"), (running, "running"), (whole, "whole"), (gone, "expired"), (refused, "refused"), (turnedAway, "refused-asking"), (pasted, "refused-pasted"), (changed, "changed"), (stuck, "locked"), (busy, "inside-busy")] { shoot("card-\(d.id)", "card-\(name)-\(end)") }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: trips.path) // or nobody could clear up after this
        print("while asking: \(first), and once it is here: \(size(later))")
        // A website that has had enough, and what there is of it.
        let site = URL(string: base + "/closed/")!, closed = c.add(.init(request: RequestSpec(url: site), name: "fieldguide.example", source: .site(plan: GrabPlan(start: site)), page: site)); c.begin(closed); w.showProgress(closed)
        for _ in 0..<200 where closed.status != .failed { await wait(0.05) }
        await wait(0.8); shoot("card-\(closed.id)", "card-closed-\(end)"); c.makeDo(closed)
        for _ in 0..<200 where closed.status != .finished || closed.record.ready != nil { await wait(0.05) }
        await wait(0.8); shoot("card-\(closed.id)", "card-closed-taken-\(end)")
        c.pause(running); w.card(running)?.question = .remove; w.card(whole)?.question = .startOver
        await wait(0.6); shoot("card-\(running.id)", "card-cancel-\(end)"); shoot("card-\(whole.id)", "card-startover-\(end)"); w.card(running)?.question = nil
        await wait(0.6); shoot("card-\(running.id)", "card-paused-\(end)")
        w.showMain(); await wait(0.6); shoot("main", "main-card-\(end)")
        c.settings.quota.isOn = true; c.settings.quota.bytes = 1_000_000; c.begin(running)
        for _ in 0..<200 where !running.record.waitsForData { await wait(0.05) }
        await wait(0.6); shoot("card-\(running.id)", "card-held-\(end)"); c.settings.quota.isOn = false; c.pause(running)
        let done = c.add(offer("/quick?size=13000000", "One window, three states.dmg")); c.begin(done); w.showProgress(done)
        while done.status != .finished || done.record.ready != nil { await wait(0.05) }
        await wait(0.8); shoot("card-\(done.id)", "card-done-\(end)")
        // Never with the disk of whoever takes these pictures. DOWNPOUR_SMALL_DISK is one made for this, with a few megabytes.
        if let disk = ProcessInfo.processInfo.environment["DOWNPOUR_SMALL_DISK"] {
            let usual = c.settings.folder
            c.settings.folder = disk
            let asked = c.add(offer("/slow?size=212000000&pace=1&n=1", "Season archive.zip"), provisional: true), later = c.add(offer("/slow?size=212000000&pace=1&n=2", "Season archive.zip"))
            for d in [asked, later] { c.begin(d); while d.status != .failed { await wait(0.05) } }
            w.ask(about: asked); w.showProgress(later); await wait(1.2); shoot("card-\(asked.id)", "card-noroom-\(end)"); shoot("card-\(later.id)", "card-noroom-later-\(end)")
            c.settings.folder = usual
        }
        let missing = WindowManager.alert("“\(done.record.name)” isn’t in \(Words.folder(done.record.folder)) any more.", "It was moved or deleted.", yes: "Download again", no: "OK", isLoss: false)
        let quitting = WindowManager.alert("Quit and lose the 1.2 GB of “source-code.zip”?", "This server only sends the file from the beginning, so it would have to start over.", yes: "Quit", no: "Keep downloading", isLoss: true)
        for (a, name) in [(missing, "alert-missing"), (quitting, "alert-quit")] { a.layout(); hide(a.window); a.window.orderFrontRegardless(); await wait(0.4); save(a.window, folder!.appendingPathComponent("\(name)-\(end).png")); a.window.orderOut(nil) }
    }

    /// Answers the questions of these windows with real key presses, and says what came of it.
    private static func answers(_ app: AppDelegate, _ base: String) async {
        let c = app.center, w = app.windows
        func wait(_ s: Double = 0.15) async { try? await Task.sleep(for: .seconds(s)) }
        @MainActor func window(_ d: Download) -> NSWindow? { w.open["card-\(d.id)"] }
        @MainActor func ask(_ path: String, _ name: String) async -> Download {
            let d = c.add(.init(request: RequestSpec(url: URL(string: base + path)!), name: name, page: URL(string: base + "/page")), provisional: true)
            c.begin(d); w.ask(about: d); await wait(0.5); return d
        }
        @MainActor func press(_ key: String, _ code: UInt16, in d: Download, isRepeat: Bool = false) async {
            guard let window = window(d) else { return }
            onlyActive = window
            NSApp.postEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: isRepeat, keyCode: code)!, atStart: false)
            await wait()
        }
        @MainActor func editor(_ d: Download) -> NSTextView? { window(d)?.firstResponder as? NSTextView }
        @MainActor func fields(_ d: Download) -> [NSTextField] { func look(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + v.subviews.flatMap(look) }; return window(d)?.contentView.map(look) ?? [] }
        @MainActor func type(_ text: String, in d: Download) async { editor(d)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)); await wait() }
        @MainActor func marked(_ d: Download) -> String { editor(d).map { ($0.string as NSString).substring(with: $0.selectedRange()) } ?? "no field" }
        // What VoiceOver finds in the window. Without somebody who asks, SwiftUI doesn't make any of it.
        NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true as NSNumber, with: "AXEnhancedUserInterface")
        func ask(_ o: Any, _ what: String) -> Any? { (o as? NSObject).flatMap { $0.responds(to: NSSelectorFromString(what)) ? $0.perform(NSSelectorFromString(what))?.takeUnretainedValue() : nil } }
        @MainActor func buttons(_ d: Download) -> [(title: String, isOn: Bool, press: () -> Void)] {
            (window(d)?.contentView.flatMap { ask($0, "accessibilityChildren") } as? [Any] ?? []).filter { ["AXButton", "AXMenuButton"].contains(ask($0, "accessibilityRole") as? String) }.map { o in (["accessibilityLabel", "accessibilityTitle"].compactMap { ask(o, $0) as? String }.first { !$0.isEmpty } ?? "?", (o as? NSObject)?.value(forKey: "accessibilityEnabled") as? Bool ?? true, { (o as? NSObject)?.perform(NSSelectorFromString("accessibilityPerformPress")) }) }
        }
        @MainActor func titles(_ d: Download) -> String { buttons(d).map { $0.title + ($0.isOn ? "" : " (off)") }.joined(separator: ", ") }
        @MainActor func says(_ d: Download) -> String { (window(d)?.contentView.flatMap { ask($0, "accessibilityChildren") } as? [Any] ?? []).compactMap { ask($0, "accessibilityValue") as? String ?? ask($0, "accessibilityLabel") as? String }.joined(separator: " ") }
        @MainActor func click(_ title: String, in d: Download) async { if let b = buttons(d).first(where: { $0.title == title }) { b.press() } else { print("     no button \(title) among \(titles(d))") }; await wait(0.4) }

        // Otherwise the keys would go there.
        w.close("main"); w.close("browser"); await wait(0.3)
        let zip = await ask("/slow?size=90000000&pace=0.1", "export_2025-11(3).tar.gz")
        await check("only the name is marked, and not its ending", marked(zip) == "export_2025-11(3)", marked(zip))
        await type("Lisbon", in: zip)
        await check("so typing keeps the ending", editor(zip)?.string == "Lisbon.tar.gz", editor(zip)?.string as Any)
        editor(zip)?.selectAll(nil)
        await type("Tax form 12.2025", in: zip)
        await check("all of it can be replaced", editor(zip)?.string == "Tax form 12.2025" && titles(zip) == "Choose…, Cancel, Download later, Download", titles(zip))
        window(zip)?.becomeKey()
        await press("\r", 36, in: zip); await press("\u{1b}", 53, in: zip)
        await check("a question that has just been given the keyboard hears neither Return nor Escape", zip.isProvisional && window(zip) != nil, zip.status)
        await wait(0.6); await press("\r", 36, in: zip, isRepeat: true)
        await check("nor a Return that is held down", zip.isProvisional, zip.status)
        await press("\r", 36, in: zip); await wait(0.5)
        await check("then Return answers, and the ending comes back", !zip.isProvisional && zip.record.name == "Tax form 12.2025.tar.gz" && zip.record.folder.lastPathComponent == "Compressed", zip.record.name)
        await check("Cancel stays where it was, and Pause is one of several", titles(zip) == "\(zip.live.connections.count { $0.status == .receiving || $0.status == .waiting }) connections, Cancel, Options, Hide, Pause", titles(zip))
        await press("\r", 36, in: zip)
        await check("while it downloads, Return does nothing", zip.isRunning && window(zip) != nil, zip.status)
        await press("\u{1b}", 53, in: zip); await wait(0.3)
        await check("and Escape hides the window", window(zip) == nil && zip.isRunning, zip.status)
        w.showProgress(zip); await wait(0.5)
        for _ in 0..<60 where zip.received < 12_000_000 { await wait(0.1) }
        await click("Cancel", in: zip)
        await check("Cancel asks first", window(zip) != nil && titles(zip).hasSuffix(", Delete, Keep it") && !titles(zip).contains("Cancel") && c.visible.contains { $0 === zip }, titles(zip))
        await press("\u{1b}", 53, in: zip)
        await check("Escape keeps it, and the window", window(zip) != nil && titles(zip).contains("Pause"), titles(zip))
        await click("Cancel", in: zip); await press("\r", 36, in: zip)
        await check("so does Return", window(zip) != nil && titles(zip).contains("Pause"), titles(zip))
        await click("Pause", in: zip); await wait(0.5)
        await check("Pause pauses", zip.status == .paused, zip.status)
        await press("\r", 36, in: zip)
        await check("and Return resumes", zip.isRunning, zip.status)
        c.settings.quota.isOn = true; c.settings.quota.bytes = 1_000_000
        for _ in 0..<100 where !zip.record.waitsForData { await wait(0.1) }
        await wait(0.5)
        await check("the data limit says what holds it back, and until when", says(zip).contains("Held back by your data limit") && says(zip).contains("is used up. Downloads continue"), says(zip))
        await check("and there is no Resume that does nothing", !titles(zip).contains("Resume") && titles(zip).contains("Continue now"), titles(zip))
        c.pause(zip); await wait(0.3)
        await check("whoever pauses it can resume it", says(zip).contains("Paused") && !says(zip).contains("data limit") && titles(zip).hasSuffix("Hide, Resume"), (says(zip), titles(zip)))
        await press("\r", 36, in: zip)
        await check("and then hears of the limit again", says(zip).contains("Held back by your data limit") && !titles(zip).contains("Resume"), (says(zip), titles(zip)))
        buttons(zip).first { $0.title == "Continue now" }?.press()
        for _ in 0..<40 where !zip.isRunning { await wait(0.05) }
        let goesOn = zip.isRunning; c.settings.quota.isOn = false; await wait(0.3)
        await check("Continue now continues", goesOn && zip.isRunning && titles(zip).hasSuffix("Hide, Pause"), titles(zip))
        let part = zip.record.part
        await click("Cancel", in: zip); await click("Delete", in: zip)
        await check("then it is gone, and nothing is left behind", window(zip) == nil && !c.downloads.contains { $0 === zip } && !FileManager.default.fileExists(atPath: part.path), titles(zip))

        // A small file is here before anybody has read the question.
        let form = await ask("/quick?size=182000", "Tax form.pdf")
        await check("a file that is here is saved, and not downloaded", titles(form) == "Choose…, Cancel, Save and open, Save", titles(form))
        await press("\r", 36, in: form); await wait(0.5)
        await check("with one click", form.status == .finished && form.record.ready == nil && FileManager.default.fileExists(atPath: form.record.file.path) && window(form) == nil, form.status)

        // Whoever has chosen a type has chosen the folder, and can still think of another name.
        let tax = await ask("/quick?size=182000&n=2", "report.zip")
        if let types = window(tax)?.contentView.flatMap({ find(NSPopUpButton.self, in: $0) })?.menu { types.performActionForItem(at: types.indexOfItem(withTitle: "Documents")); await wait(0.3) } else { print("FAIL no menu with the types") }
        await type("Tax 2026", in: tax); await press("\r", 36, in: tax)
        await check("a folder that was chosen stays when the name changes", tax.record.name == "Tax 2026.zip" && tax.record.folder.lastPathComponent == "Documents", tax.record.file.path)

        // Some of the files in a ZIP, by a name of one's own. The server has no time for that at first.
        let photos = await ask("/bundle.zip?busy=3", "Holiday photos.zip")
        for _ in 0..<60 where !titles(photos).contains("Try again") { await wait(0.1) }
        await check("where looking inside has failed, there is another try", titles(photos) == "Try again, Choose…, Cancel, Download later, Download", titles(photos))
        await type("Lisbon with Eva", in: photos); await click("Try again", in: photos)
        for _ in 0..<60 where !titles(photos).contains("Take the whole file") { await wait(0.1) }
        await check("which shows what is inside", titles(photos).hasSuffix("Choose…, Cancel, Download later, Download 3 files"), titles(photos))
        await press("\r", 36, in: photos)
        await check("and the files that are chosen go by the name that was typed", !photos.isProvisional && photos.record.name == "Lisbon with Eva", photos.record.name); c.remove([photos], deleteFiles: false); w.closeCard(photos)

        let whole = await ask("/whole?size=90000000&pace=0.1", "source.zip")
        await press("\r", 36, in: whole); for _ in 0..<40 where !whole.isAllOrNothing { await wait(0.1) }
        await wait(0.3)
        await check("no Pause where everything would be lost", titles(whole) == "1 connection, Cancel, Options, Hide", titles(whole))
        c.remove([whole], deleteFiles: false)

        // Somebody who has typed a password and presses Return wants to sign in, and not to try the same thing once more.
        let minutes = c.add(.init(request: RequestSpec(url: URL(string: base + "/login?size=182000")!), name: "Minutes.pdf")); c.begin(minutes); w.showProgress(minutes)
        for _ in 0..<60 where minutes.status != .failed { await wait(0.1) }
        await wait(0.5)
        for (f, text) in Swift.zip(fields(minutes), ["heron", "marsh"]) { window(minutes)?.makeFirstResponder(f); await type(text, in: minutes) }
        await press("\r", 36, in: minutes)
        for _ in 0..<40 where minutes.status != .finished || minutes.record.ready != nil { await wait(0.1) }
        await check("Return signs in", minutes.status == .finished && FileManager.default.fileExists(atPath: minutes.record.file.path), (minutes.status, titles(minutes))); w.closeCard(minutes)

        // The link dies while the window still asks. Then there has to be a way on in it.
        let dying = await ask("/dies?size=40000000&pace=0.1", "design-assets.7z")
        for _ in 0..<200 where dying.status != .failed { await wait(0.1) }
        await wait(0.4); let had = dying.received
        await check("a link that dies while the window asks can be replaced there", had > 0 && titles(dying).contains("Continue (off), Open web page, Choose…, Cancel, Try again, Download later, Download (off)"), titles(dying))
        for f in fields(dying) where f.placeholderString == "https://" { window(dying)?.makeFirstResponder(f) }
        await type(base + "/slow?size=40000000&pace=0.1&new", in: dying); await press("\r", 36, in: dying); await wait(1)
        await check("and it goes on from where it was", dying.isProvisional && dying.isRunning && dying.received >= had && titles(dying) == "Choose…, Cancel, Download later, Download", (dying.status, dying.received, had, titles(dying))); w.closeCard(dying)

        // Somebody wants a new link for one that is in the list, and clicks it in their browser.
        func address(_ n: Int) -> String { base + "/slow?size=40000000&pace=0.1&film=\(n)" }
        let film = c.add(.init(request: RequestSpec(url: URL(string: address(1))!), name: "film.mkv", page: URL(string: base + "/page"))); c.begin(film); w.showProgress(film)
        for _ in 0..<60 where film.received == 0 { await wait(0.1) }
        c.pause(film); await wait(0.5); w.updateLink(film)
        await check("a window asks for a new link if somebody wants that", titles(film).contains("Continue (off)"), titles(film))
        // What “Open web page” does, without a browser.
        c.awaitLink(for: film)
        if let line = browserIsConnected(app) {
            _ = "{\"type\":\"download\",\"id\":\"1\",\"url\":\"\(address(2))\",\"name\":\"film.mkv\",\"size\":40000000}\n".withCString { write(line, $0, strlen($0)) }
            for _ in 0..<60 where !film.isRunning { await wait(0.1) }
            await check("and no more once the browser has sent it", film.isRunning && film.record.request.url.absoluteString == address(2) && !titles(film).contains("Continue"), titles(film)); close(line)
        } else { print("FAIL no line to the app") }
        c.remove([film], deleteFiles: false); w.closeCard(film)

        // A folder where nothing can be saved, as on a disk that isn't there, and then another one.
        let locked = DownloadCenter.defaultHome.appendingPathComponent("locked"), compressed = c.settings.categories.firstIndex { $0.id == "compressed" }!
        try? FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        c.settings.categories[compressed].folder = locked.appendingPathComponent("Compressed").path
        let map = await ask("/quick?size=182000&pace=1", "map.zip")
        await check("nothing can be saved there", map.status == .failed && titles(map) == "Choose…, Cancel, Try again, Download later, Download (off)", (map.status, titles(map)))
        editor(map)?.selectAll(nil); await type("map.pdf", in: map) // which belongs into another folder
        await check("in another folder, it can", titles(map) == "Choose…, Cancel, Download later, Download", titles(map))
        await press("\r", 36, in: map); for _ in 0..<40 where map.status != .finished || map.record.ready != nil { await wait(0.1) }
        await check("and Return downloads it there", map.record.folder.lastPathComponent == "Documents" && FileManager.default.fileExists(atPath: map.record.file.path), map.record.error as Any); w.closeCard(map)
        // The same for one that is in the list already.
        let chart = c.add(.init(request: RequestSpec(url: URL(string: base + "/quick?size=182000&pace=1&n=3")!), name: "chart.zip")); c.begin(chart); w.showProgress(chart)
        for _ in 0..<40 where chart.status != .failed { await wait(0.1) }
        await check("its window has a way on, too", titles(chart) == "Choose another folder…, Cancel, Options, Hide, Try again", titles(chart)); c.remove([chart], deleteFiles: false); w.closeCard(chart)
        c.settings.categories[compressed].folder = nil

        // Never with the disk of whoever runs this.
        guard let disk = ProcessInfo.processInfo.environment["DOWNPOUR_SMALL_DISK"].map({ URL(fileURLWithPath: $0) }) else { return print("     no small disk to fill up") }
        let ballast = disk.appendingPathComponent("ballast")
        try? Data(count: 40_000_000).write(to: ballast)
        c.settings.folder = disk.path
        let large = await ask("/quick?size=30000000&pace=1", "Season archive.7z")
        await check("a file that doesn't fit says so, and shows the way out", large.lacksRoom == 30_000_000 && titles(large) == "Choose another folder…, Choose…, Cancel, Download later, Download (off)", titles(large))
        try? FileManager.default.removeItem(at: ballast)
        for _ in 0..<100 where titles(large).contains("folder") { await wait(0.1) }
        await check("once somebody has made room, there is nothing more to say", titles(large) == "Choose…, Cancel, Download later, Download", titles(large))
        await press("\r", 36, in: large); for _ in 0..<60 where large.status != .finished || large.record.ready != nil { await wait(0.1) }
        await check("and Return downloads it", FileManager.default.fileExists(atPath: disk.appendingPathComponent("Compressed/Season archive.7z").path), large.record)

        // Some of this one is there when the disk gets full. That there is room in the folder where it will go in the end is of no use to the rest.
        c.remove([large], deleteFiles: false); try? FileManager.default.removeItem(at: disk.appendingPathComponent("Compressed/Season archive.7z")); w.closeCard(large)
        // With one connection, it grows from the front to the back. With several, it would take up nearly all of its room on such a disk right away.
        let moved = c.add(.init(request: RequestSpec(url: URL(string: base + "/slow?size=30000000&pace=0.5&n=3")!), name: "Season 3.7z")); c.setConnections(1, for: moved); c.begin(moved); w.showProgress(moved)
        for _ in 0..<100 where moved.received < 1_500_000 { await wait(0.1) }
        c.pause(moved); for _ in 0..<100 where moved.phase != .stopped { await wait(0.1) }
        await wait(0.5)
        // It also keeps the room that it has been given for the rest. A copy of it has none.
        let unfinished = moved.record.part, copy = unfinished.appendingPathExtension("copy")
        try? FileManager.default.copyItem(at: unfinished, to: copy); try? FileManager.default.removeItem(at: unfinished); try? FileManager.default.moveItem(at: copy, to: unfinished)
        try? Data(count: max(0, Int(DownloadCenter.room(in: disk)?.now ?? 0) - 3_000_000)).write(to: ballast)
        c.move(moved, to: DownloadCenter.defaultHome.appendingPathComponent("Elsewhere")); c.begin(moved)
        for _ in 0..<60 where moved.lacksRoom == nil { await wait(0.1) }
        await check("one that is under way needs room where it is", moved.lacksRoom != nil && moved.received > 0 && says(moved).contains("Make some room, and it goes on where it is"), (moved.status, moved.received, says(moved)))
        c.remove([moved], deleteFiles: false); w.closeCard(moved); try? FileManager.default.removeItem(at: ballast)
        for _ in 0..<100 where (DownloadCenter.room(in: disk)?.now ?? 0) < 50_000_000 { await wait(0.1) }

        // There would be enough for this one, but not next to another one that is under way.
        let first = c.add(.init(request: RequestSpec(url: URL(string: base + "/slow?size=40000000&pace=0.01")!), name: "Season 1.7z")); c.begin(first)
        for _ in 0..<60 where first.received == 0 { await wait(0.1) }
        let second = await ask("/quick?size=30000000&pace=1&n=2", "Season 2.7z"); await wait(1)
        await check("what others still need isn't free", second.lacksRoom == 30_000_000 && titles(second) == "Choose another folder…, Choose…, Cancel, Download later, Download (off)", titles(second))
        c.remove([first], deleteFiles: false)
        for _ in 0..<100 where titles(second).contains("folder") { await wait(0.1) }
        await check("once they are gone, it is", titles(second) == "Choose…, Cancel, Download later, Download", titles(second))
    }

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
        w.open["settings"]?.close(); Clipboard.isClosed = true; w.showSettings(.links); await wait(); shoot("settings", "links-closed-\(end)")
        w.open["settings"]?.close(); Clipboard.isClosed = false; w.showSettings(.links)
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

    /// From the first start to a connected browser, and what there is to do later.
    private static func setup(_ app: AppDelegate, _ end: String, _ shoot: (String, String) -> Void) async {
        let w = app.windows, chrome = (id: "com.google.Chrome", name: "Google Chrome"), fox = Browsers.installed.first { $0.family == .firefox }
        func wait(_ s: Double = 0.8) async { try? await Task.sleep(for: .seconds(s)) }
        func look(_ name: String) async { await wait(); shoot("browser", "browser-\(name)-\(end)") }
        func open(_ usual: (id: String, name: String)) async -> SetupModel? { w.close("browser"); Browsers.usual = usual; await wait(0.2); w.showBrowserSetup(); return w.setup }
        await wait(); shoot("main", "main-first-\(end)")
        _ = await open((id: "com.apple.Safari", name: "Safari")); await look("safari")
        guard let guide = await open(chrome) else { return print("FAIL no window") }
        for b in guide.installed where b.id == "com.google.Chrome" || b.id == "com.microsoft.edgemac" || b.id == fox?.id {
            guide.pretend(.start, in: b); await look("start-\(b.name)")
            guide.pretend(.steps, in: b); await look("steps-\(b.name)")
            guide.pretend(.steps, in: b, isLost: true); await look("lost-\(b.name)")
        }
        guard let b = guide.installed.first(where: { $0.id == chrome.id }) else { return print("FAIL no Chrome") }
        guide.pretend(.steps, in: b); await wait(); await firstPress(w)
        await twice(guide, b, w)
        for (stage, name) in [(SetupModel.Stage.connected, "connected"), (.trying, "trying"), (.kept, "kept"), (.finished, "finished")] { guide.pretend(stage, isDone: true); await look(name) }
        app.center.settings.captureOn = false; guide.pretend(.kept, isDone: true); await look("kept-off"); app.center.settings.captureOn = true
        app.center.settings.skipExtensions.append("png"); guide.pretend(.kept, isDone: true); await look("kept-left-out"); app.center.settings.skipExtensions.removeLast()
        _ = await open(chrome); let line = browserIsConnected(app); await look("done"); shoot("main", "main-ready-\(end)")
        w.showSettings(.browser); await wait(); shoot("settings", "settings-connected-\(end)")
        if let line { close(line) }
        await wait(); shoot("settings", "settings-closed-\(end)")
        w.close("browser"); await wait(0.2); w.showBrowserSetup(); w.setup.map { $0.choose(b) }; await look("asleep")
        guard let fox else { return }
        browserIsConnected(app, fox.name); await wait(); shoot("main", "main-new-add-on-\(end)")
        _ = await open(chrome); await look("new-add-on")
    }

    /// The browser is in use while somebody presses on the window with the steps. AppKit asks what is under the pointer whether that
    /// counts, or only wakes the window up. So does this, because a real press would take the keyboard from whoever is at this Mac.
    private static func firstPress(_ windows: WindowManager) async {
        guard let window = windows.open["browser"], let view = window.contentView, let handle = find(DragHandle.Handle.self, in: view) else { return print("FAIL no folder to drag") }
        let folder = handle.convert(handle.bounds, to: nil)
        func under(_ p: NSPoint) -> (NSView?, NSEvent?) {
            (view.superview.flatMap { view.hitTest($0.convert(p, from: nil)) }, NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        for (what, p) in [("the icon of the folder", NSPoint(x: folder.minX + 20, y: folder.midY)), ("its name", NSPoint(x: folder.maxX - 30, y: folder.midY)), ("the button next to it", NSPoint(x: folder.maxX + 50, y: folder.midY))] {
            let (hit, event) = under(p)
            await check("a first press on \(what) counts", hit?.acceptsFirstMouse(for: event) == true, hit as Any)
            await check("and leaves the keyboard where it is", hit?.needsPanelToBecomeKey == false, hit as Any)
        }
        await check("what is dragged is the folder itself", handle.file == Browsers.extensionFolder, handle.file as Any)
    }

    /// Many people click twice on everything. What takes the place of a button isn't what they mean.
    private static func twice(_ guide: SetupModel, _ b: Browsers.Browser, _ w: WindowManager) async {
        guard let window = w.open["browser"] else { return print("FAIL no window") }
        func click(_ x: CGFloat, count: Int = 2) async {
            for n in 1...count {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { NSApp.postEvent(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 38), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 1)!, atStart: false) }
                try? await Task.sleep(for: .seconds(0.15))
            }
            try? await Task.sleep(for: .seconds(1))
        }
        // The buttons are in the last line, at both ends of it.
        let right = window.frame.width - 50, left: CGFloat = 46
        for x in [right, right - 100] {
            guide.pretend(.start, in: b); try? await Task.sleep(for: .seconds(1)); let before = guide.opened; await click(x)
            await check("two clicks open one page, and close nothing", guide.stage == .steps && guide.opened == before + 1 && w.open["browser"] != nil, "\(guide.stage), \(guide.opened - before) pages")
        }
        let before = guide.opened; await click(right, count: 1); await check("a single one afterwards does what it says", guide.opened == before + 1, "\(guide.opened - before) pages")
        guide.pretend(.connected, isDone: true); try? await Task.sleep(for: .seconds(1)); await click(right); await check("two clicks on Try it don't skip it", guide.stage == .trying, guide.stage)
        await click(left, count: 1); await check("Skip is on the left", guide.stage == .finished, guide.stage)
        guide.pretend(.start, in: b); try? await Task.sleep(for: .seconds(1))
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

    static func check(_ what: String, _ ok: @autoclosure () -> Bool, _ why: @autoclosure () -> Any = "") async {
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
        await again(app, base)
    }

    /// The same page once more, with something new at the top of it. The window stays as it is, and so do most of its lines.
    private static func again(_ app: AppDelegate, _ base: String) async {
        let page = URL(string: "https://fieldguide.example/marsh")!, all = finds(base, on: page)
        app.center.remove(app.center.visible, deleteFiles: true) // what is there already has no arrow
        var looks = [[0, 2, 62], [62, 0, 2]].map { order in Pretender(order.enumerated().map { n, i in var f = all[i]; f.id = n; return f }) }
        FinderModel.pretender = { _, _, _ in looks.removeFirst() }
        let model = app.windows.showFinder(on: page, title: "The marsh at dawn")
        await wait(1)
        guard let window = app.windows.open.first(where: { $0.key.hasPrefix("find-") })?.value, let table = find(FindsTable.Table.self, in: window.contentView!) else { return print("FAIL no table") }
        /// What is to be seen next to each file, without the corners.
        func pictures() -> [URL: Data] {
            Dictionary(uniqueKeysWithValues: model.lines.enumerated().compactMap { n, line in
                guard case .find(let id, _) = line, let f = model.list[id] else { return nil }
                let row = table.rect(ofRow: n), place = NSRect(x: row.minX + 48, y: row.minY + 12, width: 56, height: 32), shot = table.bitmapImageRepForCachingDisplay(in: place)!
                table.cacheDisplay(in: place, to: shot)
                return (f.url, shot.tiffRepresentation!)
            })
        }
        func areThere() -> Bool { model.shown.allSatisfy { Thumbnails.address(for: model.list[$0]!).map { model.cache.object(forKey: $0 as NSURL) != nil } == true } }
        await check("three videos, each with its picture", areThere() && Set(pictures().values).count == 3, pictures().count)
        await wait(0.3)
        let before = pictures()
        model.lookAgain()
        await check("after another look, something else is first", model.shown.first.flatMap { model.list[$0] }?.url == all[62].url, model.shown.count)
        await check("and every file still has its own picture", pictures() == before, pictures().filter { before[$0.key] != $0.value }.map(\.key.absoluteString))

        // Many people click twice on everything. By the second time, the arrow is gone.
        func line(_ id: Int) -> NSRect { table.convert(table.rect(ofRow: model.lines.firstIndex { $0.holds(id) }!), to: nil) }
        func click(_ p: NSPoint, _ count: Int = 1, _ flags: NSEvent.ModifierFlags = []) async {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { NSApp.postEvent(NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!, atStart: false) }
            await wait(0.15)
        }
        for n in 1...2 { await click(NSPoint(x: line(1).maxX - 24, y: line(1).midY), n) }
        await check("the second click on an arrow shows how far it is", app.windows.open.keys.contains { $0.hasPrefix("card-") }, Array(app.windows.open.keys))
        await check("together they are one download, and nothing is ticked for another", model.downloads.count == 1 && model.list.taken == [1] && model.list.ticked.isEmpty, (model.downloads.count, model.list.ticked))
        await wait(0.6); await click(NSPoint(x: line(0).minX + 200, y: line(0).midY)); await click(NSPoint(x: line(2).minX + 200, y: line(2).midY), 1, .shift)
        await check("Shift-click leaves out what is on its way between the two", model.list.ticked == [0, 2], model.list.ticked)
        app.center.remove(Array(model.downloads.values), deleteFiles: true)
        app.windows.open.filter { $0.key.hasPrefix("card-") }.values.forEach { $0.close() }
        window.close()
    }

    private static func wait(_ s: Double = 0.12) async { try? await Task.sleep(for: .seconds(s)) }
    private static func press(_ key: Character, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow) async {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            NSApp.postEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: String(key), charactersIgnoringModifiers: String(key), isARepeat: false, keyCode: code)!, atStart: false)
        }
        await wait()
    }
    /// With Command. Menus take keys like the one above for others that also have Shift, so these are made the way a keyboard does it.
    private static func command(_ code: CGKeyCode, shift: Bool = false) async {
        let key = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
        key.flags = shift ? [.maskCommand, .maskShift] : .maskCommand
        NSApp.postEvent(NSEvent(cgEvent: key)!, atStart: false)
        await wait()
    }

    /// The same for the main window: what Mac users try without thinking.
    private static func list(_ app: AppDelegate, _ offer: (String, String) -> DownloadCenter.Offer) async {
        let c = app.center, w = app.windows, state = w.main, down = Character(UnicodeScalar(NSDownArrowFunctionKey)!), arrows: NSEvent.ModifierFlags = [.numericPad, .function]
        guard let window = w.open["main"], let name = ProcessInfo.processInfo.environment["DOWNPOUR_PASTEBOARD"] else { return print("FAIL no window, or no clipboard of its own") }
        let board = NSPasteboard(name: .init(name))
        // Whatever is copied in here stays off the clipboard of whoever is using the Mac, also if macOS does it by itself.
        if let m = class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general)) { method_setImplementation(m, imp_implementationWithBlock({ _ in board } as @convention(block) (AnyObject) -> NSPasteboard)) }
        func press(_ key: Character, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) async { await Self.press(key, code, flags, in: window) }
        func cards() -> Set<String> { Set(w.open.keys.filter { $0 != "main" }) }
        // Keys go to the window that was in front last.
        func closeAll() { cards().forEach(w.close); window.makeKeyAndOrderFront(nil) }
        var opened: [String] = [], shown: [String] = []
        state.openFiles = { opened += $0.map(\.record.name) }
        state.showFiles = { shown += $0.map(\.record.name) }
        /// What an entry of the menu at the top is called now, or nil if it is grey.
        func entry(_ action: Selector) -> String? {
            let item = NSApp.mainMenu!.items.lazy.compactMap { $0.submenu?.items.first { $0.action == action } }.first!
            return app.validateMenuItem(item) ? item.title : nil
        }

        c.settings.limitOn = true
        c.settings.limit = 500_000 // so that the slow one lasts, although it isn't large
        let done = ["a.pdf", "b.pdf", "c.pdf", "d.pdf", "e.pdf", "f.pdf"].map { c.add(offer("/quick?size=10000&name=\($0)", $0)) }, slow = c.add(offer("/slow?size=400000000", "slow.iso")), late = c.add(offer("/slow?size=300000000", "late.zip"))
        done.forEach(c.begin); c.begin(slow)
        await check("everything is there", done.allSatisfy { $0.status == .finished } && slow.phase == .downloading, slow.status)
        closeAll(); await wait(0.6)
        await check("the list has the keyboard", state.table != nil && window.firstResponder === state.table, window.firstResponder as Any)
        await check("nothing to do without a choice", [#selector(AppDelegate.openChosen), #selector(AppDelegate.showChosenInFinder), #selector(AppDelegate.pauseOrResumeChosen), #selector(AppDelegate.removeChosen), #selector(NSText.copy(_:))].allSatisfy { entry($0) == nil })
        await press(down, 125, arrows)
        await check("the arrow keys choose", state.chosen.map(\.record.name) == ["slow.iso"], state.chosen.map(\.record.name))
        if let table = state.table { await clicks(on: table, in: window, state) { let all = (opened, shown); opened = []; shown = []; return all } }
        state.selection = [slow.id]; await wait()

        await press("\r", 36)
        await check("Return shows how far one is", w.open["card-\(slow.id)"] != nil, cards()); closeAll()
        state.selection = [done[1].id]; await wait()
        await press("\r", 36)
        await check("and opens one that is finished", opened == ["b.pdf"] && cards().isEmpty, opened)
        state.selection = Set(done.map(\.id)); await wait()
        await press("\r", 36)
        await check("but not many without a question", state.opening.count == 6 && opened.count == 1, (state.opening.count, opened)); state.opening = []; await wait(0.5)

        await press(" ", 49)
        await check("Space shows what is finished", state.preview?.lastPathComponent == "a.pdf" && state.previews.count == 6, state.preview as Any)
        await press(" ", 49)
        await check("and puts it away", state.preview == nil)
        state.selection = [slow.id]; await wait()
        await press(" ", 49)
        await check("Space does nothing to what is still coming", state.preview == nil && slow.isRunning, slow.status)

        await check("the menu says what it would do", entry(#selector(AppDelegate.openChosen)) == "Show progress" && entry(#selector(AppDelegate.pauseOrResumeChosen)) == "Pause" && entry(#selector(AppDelegate.showChosenInFinder)) == nil)
        c.enqueue([late]); state.selection = [late.id]
        await check("also with one that waits for its turn", entry(#selector(AppDelegate.pauseOrResumeChosen)) == "Start now"); state.selection = [slow.id]
        app.pauseOrResumeChosen()
        await check("Pause", slow.status == .paused && entry(#selector(AppDelegate.pauseOrResumeChosen)) == "Resume", slow.status)
        await wait(0.5); app.pauseOrResumeChosen()
        await check("Resume", slow.isRunning && !late.isRunning, slow.status)
        c.pause(slow); c.enqueue([slow]); c.startQueue(); app.pauseAll()
        let again = entry(#selector(AppDelegate.resumeAll)), isQuiet = !slow.isRunning && !late.isRunning && entry(#selector(AppDelegate.pauseAll)) == nil; app.resumeAll()
        await check("Resume all after Pause all, also if everything was in a queue", isQuiet && again == "Resume all" && slow.isRunning && late.isRunning, (isQuiet, again as Any, slow.status, late.status)); c.stopQueue(); c.startNow(slow)
        for _ in 0..<60 where slow.speed == 0 || slow.progress ?? 0 < 0.01 { await wait(0.1) }
        await check("VoiceOver says how far each one is", Words.spoken(slow).hasSuffix("%, Downloading") && Words.spoken(late) == "In queue" && Words.spoken(done[0]) == "Finished", [slow, late, done[0]].map(Words.spoken))
        if let heard = rows() {
            func row(_ d: Download) -> Heard? { heard.first { $0.name == d.record.name } }
            await check("one thing for each row", heard.count > 5 && heard.allSatisfy { $0.parts == 0 }, heard)
            await check("with how far it is", row(slow)?.value.hasSuffix("Downloading") == true && row(done[0])?.value == "Finished" && row(late)?.value == "In queue", heard.map(\.value))
            await check("the rest on request", row(done[0])?.more == ["Amount: \(Words.size(done[0].total))", "From: \(done[0].host)"] && ["Amount", "Speed", "Time left"].allSatisfy { part in row(slow)?.more.contains { $0.hasPrefix(part) } == true }, heard.map(\.more))
            await check("and what can be done", Set(row(slow)?.actions ?? []) == ["AXPress", "Show progress", "Pause", "Update link", "Delete"] && Set(row(done[0])?.actions ?? []) == ["AXPress", "Open", "Show in Finder", "Delete"], heard.map(\.actions))
        } else { print("     macOS doesn't say what VoiceOver would hear: the screen is locked, or nobody has allowed this app to ask") }
        state.selection = [done[0].id, done[2].id]
        await check("the menu for what is finished", entry(#selector(AppDelegate.openChosen)) == "Open" && entry(#selector(AppDelegate.pauseOrResumeChosen)) == nil)
        app.showChosenInFinder()
        await check("Show in Finder", shown == ["a.pdf", "c.pdf"], shown)

        board.clearContents()
        await command(8)
        await check("Command-C copies the links", board.string(forType: .string) == [done[0], done[2]].map(\.record.request.url.absoluteString).joined(separator: "\n"), board.string(forType: .string) as Any)
        Clipboard.put(offer("/slow?size=100000000", "").request.url.absoluteString + "&new"); closeAll()
        await command(9)
        await check("Command-V asks where to save a link", cards().count == 1 && c.downloads.last?.isProvisional == true && c.downloads.last?.record.request.url.query?.hasSuffix("new") == true, cards()); closeAll()
        await command(8); await command(9)
        await check("and shows a list of several", cards().count == 1 && cards().first?.hasPrefix("links-") == true, cards()); closeAll()
        Clipboard.put("nothing to see here"); await command(9)
        await check("but nothing without a link", cards().isEmpty && !c.downloads.contains { $0.isProvisional }, cards())

        await command(51)
        await check("Command-Delete asks whether to remove them", state.removing.map(\.id) == [done[0].id, done[2].id], state.removing.count); state.removing = []; await wait(0.5)
        await command(3)
        await check("Command-F goes to the search field", window.firstResponder is NSText, window.firstResponder as Any)
        await press("a", 0); await command(51)
        await check("where Command-Delete removes no downloads", state.removing.isEmpty)
        await press("a", 0)
        await check("what is typed there filters", state.search.hasSuffix("a"), state.search)
        state.search = "a.pdf"; await wait()
        await check("nothing happens to what the search has hidden", state.chosen.map(\.id) == [done[0].id], state.chosen.count)
        await press("\r", 36)
        await check("Return goes back to the list", window.firstResponder === state.table, window.firstResponder as Any)
        await command(3); await press("\u{1b}", 53)
        await check("and so does Escape, which shows everything again", window.firstResponder === state.table && state.search.isEmpty, (window.firstResponder as Any, state.search))
        await command(3)
        await check("Command-F works again after that", window.firstResponder is NSText, window.firstResponder as Any)
        await check("words are darker than bars", slow.ink == Palette.waterText && late.ink == Palette.rainText && Palette.ink(Palette.lightning) == Palette.lightningText, (slow.status, late.status))
        await check("macOS keeps its own colour off the chosen ones", state.table?.selectionHighlightStyle == NSTableView.SelectionHighlightStyle.none, state.table?.selectionHighlightStyle.rawValue as Any)
        w.showSettings(.general); await wait(0.4)
        await check("the settings fit on a small screen", (w.open["settings"].map { $0.frame.height - SettingsPane.Tab.general.height() + SettingsPane.Tab.general.height(on: 640) } ?? .infinity) <= 640, w.open["settings"]?.frame as Any); w.close("settings")
        w.close("main"); await wait(0.3); w.showMain(); await wait(0.6)
        await check("a new window starts with everything", w.main !== state && w.main.selection.isEmpty && w.main.search.isEmpty)

        // The server has something to say against a second one, as long as the first one is coming.
        let first = c.add(offer("/whole?size=90000000&pace=0.1", "h.zip")), second = c.add(offer("/members", "i.zip")); c.begin(first)
        for _ in 0..<60 where !first.isAllOrNothing { await wait(0.1) }
        c.begin(second)
        for _ in 0..<60 where second.phase != .retrying && second.isRunning { await wait(0.1) }
        await check("what is refused next to another one says so, and when it goes on", first.isRunning && Words.status(second) == "Refused for now. Trying again when the others are done", Words.status(second))

        // The queue wants Downpour to quit after that. While this is counted down, somebody changes their mind.
        c.remove(c.downloads, deleteFiles: false); c.settings.queues[0].after = .quit
        c.enqueue([c.add(offer("/quick?size=10000&name=g.pdf", "g.pdf"))]); c.startQueue()
        for _ in 0..<80 where w.open["power"] == nil { await wait(0.1) }
        let isLeaving = w.open["power"] != nil; c.settings.queues[0].after = .nothing
        await check("and a queue that is told to do nothing calls off what it wanted", isLeaving && w.open["power"] == nil, isLeaving)
    }

    /// Deletes what is chosen, and everything, with the button at the top and with the keys. What is thrown away goes to a folder next to the downloads, and not to the Trash of whoever runs this.
    private static func deletes(_ app: AppDelegate, _ offer: (String, String) -> DownloadCenter.Offer, _ folder: URL, _ end: String) async {
        let c = app.center, w = app.windows, state = w.main, fm = FileManager.default, bin = URL(fileURLWithPath: c.settings.folder).appendingPathComponent("../Thrown away").standardizedFileURL
        guard let window = w.open["main"] else { return print("FAIL no window") }
        try? fm.createDirectory(at: bin, withIntermediateDirectories: true)
        c.trash = { try FileManager.default.moveItem(at: $0, to: bin.appendingPathComponent($0.lastPathComponent)) }
        func thrown() -> [String] { ((try? fm.contentsOfDirectory(atPath: bin.path)) ?? []).sorted() }
        func names() -> [String] { c.visible.map(\.record.name).sorted() }
        func button(_ name: String) async { _ = await voices(in: window.contentView?.superview, pressing: name, within: 0.3); await wait(0.5) }
        var question: NSWindow? { window.attachedSheet }
        /// What the question says, with its buttons.
        func words() async -> String { await voices(in: question?.contentView, within: 0.3).joined(separator: " | ") }
        func answer(_ name: String) async { _ = await voices(in: question?.contentView, pressing: name, within: 0.3); for _ in 0..<30 where question != nil { await wait(0.1) }; await wait(0.3) }
        func tick(_ box: String) {
            func look(in view: NSView?) { if let b = view as? NSButton, b.title == box { b.performClick(nil) }; view?.subviews.forEach(look) }
            look(in: question?.contentView)
        }
        /// Command-Delete, also with Shift.
        func deleteKey(shift: Bool = false) async { await command(51, shift: shift); await wait(0.5) }

        let done = ["a.pdf", "b.pdf", "c.pdf", "d.pdf"].map { c.add(offer("/quick?size=10000&name=\($0)", $0)) }, film = c.add(offer("/slow?size=400000000&pace=5", "film.iso"))
        done.forEach(c.begin); c.begin(film)
        for _ in 0..<100 where film.received < 11_000_000 || !done.allSatisfy({ $0.status == .finished }) { await wait(0.1) }
        done.forEach(w.closeCard); w.closeCard(film); c.pause(film); for _ in 0..<50 where film.phase != .stopped { await wait(0.1) }; window.makeKeyAndOrderFront(nil); await wait(0.6)

        await button("Delete all")
        var text = await words()
        await check("the button at the top offers to delete everything", state.removing.count == 5 && text.contains("Delete all 5 downloads?") && text.contains("Delete from list only") && text.contains("Delete files too"), text)
        await check("says what becomes of the files, and of what isn’t finished", text.contains("You’ll find them in the Trash.") && text.contains(Words.removalCosts), text)
        await check("and can remember the answer", text.contains("Remember my choice"), text)
        if let question { save(question, folder.appendingPathComponent("delete-all-\(end).png")) }; save(window, folder.appendingPathComponent("delete-window-\(end).png"))
        await answer("Cancel"); await check("Cancel deletes nothing", question == nil && names().count == 5 && thrown().isEmpty, names())

        state.selection = [done[0].id, done[1].id]; await wait(0.5); await button("Delete selected")
        text = await words(); await check("with something chosen, only that", state.removing.count == 2 && text.contains("Delete 2 downloads?") && !text.contains(Words.removalCosts), text)
        await answer("Delete from list only")
        await check("only from the list: the files stay", names() == ["c.pdf", "d.pdf", "film.iso"] && fm.fileExists(atPath: done[0].record.file.path) && fm.fileExists(atPath: done[1].record.file.path) && thrown().isEmpty, (names(), thrown()))
        await check("and it asks again the next time", c.settings.deletesFiles == nil)

        state.selection = [done[2].id]; await wait(0.5); await deleteKey()
        text = await words(); await check("one of them by name", text.contains("Delete “c.pdf”?") && text.contains("Delete file too") && text.contains("its file"), text)
        if let question { save(question, folder.appendingPathComponent("delete-one-\(end).png")) }
        tick("Remember my choice"); await wait(0.2); await answer("Delete file too")
        await check("the file goes, too", names() == ["d.pdf", "film.iso"] && thrown() == ["c.pdf"] && !fm.fileExists(atPath: done[2].record.file.path), (names(), thrown()))
        await check("and that is remembered", c.settings.deletesFiles == true, c.settings.deletesFiles as Any)

        state.selection = [done[3].id]; await wait(0.5); await deleteKey()
        await check("from now on, nobody is asked", question == nil && names() == ["film.iso"] && thrown() == ["c.pdf", "d.pdf"], (names(), thrown()))
        state.selection = [film.id]; await wait(0.5); await deleteKey()
        text = await words(); await check("but before something is lost for good", text.contains("Delete “film.iso”?") && text.contains(Words.removalCosts) && !text.contains("Remember"), text)
        await answer("Cancel")

        let more = ["e.pdf", "f.pdf"].map { c.add(offer("/quick?size=10000&name=\($0)", $0)) }; more.forEach(c.begin)
        for _ in 0..<50 where !more.allSatisfy({ $0.status == .finished }) { await wait(0.1) }
        more.forEach(w.closeCard); state.selection = []; state.shelf = .finished; window.makeKeyAndOrderFront(nil); await wait(0.6)
        await deleteKey(shift: true)
        text = await words(); await check("nor is everything ever deleted without a question", text.contains("Delete both finished downloads?") && text.contains("Their files go to the Trash too.") && !text.contains("Remember"), text)
        if let question { save(question, folder.appendingPathComponent("delete-both-\(end).png")) }
        await answer("Delete all")
        await check("and only what is in view goes", names() == ["film.iso"] && thrown() == ["c.pdf", "d.pdf", "e.pdf", "f.pdf"], (names(), thrown()))
        w.showSettings(.general); await wait(0.6)
        if let settings = w.open["settings"] {
            let said = await voices(in: settings.contentView).joined(separator: " | ")
            await check("the answer can be changed in the settings", said.contains("When I delete a download, delete its file too") && said.contains("Always"), said)
            func bottom(_ view: NSView?) { if let list = view as? NSScrollView, let all = list.documentView { all.scroll(NSPoint(x: 0, y: all.isFlipped ? all.frame.height : 0)) }; view?.subviews.forEach(bottom) }
            bottom(settings.contentView); await wait(0.4); save(settings, folder.appendingPathComponent("delete-settings-\(end).png")); w.close("settings")
        }
        window.makeKeyAndOrderFront(nil); state.shelf = .all; await wait(0.4); let part = film.record.part; await button("Delete all"); await answer("Delete")
        await check("in the end, nothing is left", names().isEmpty && !fm.fileExists(atPath: part.path), (names(), part.path))
        let all = await voices(in: window.contentView?.superview, within: 0.3); await check("and there is nothing more to delete", all.contains { $0.contains("Delete all") } && state.inView.isEmpty, all)
    }

    /// The mouse chooses like anywhere else on the Mac, also what has arrived and can be dragged out of the list.
    private static func clicks(on table: NSTableView, in window: NSWindow, _ state: MainState, done: () -> (opened: [String], shown: [String])) async {
        // As if the window were in use, or the first click would only bring it to the front.
        for view in sequence(first: table as NSView, next: \.superview) { if let m = class_getInstanceMethod(type(of: view), #selector(NSView.acceptsFirstMouse(for:))) { method_setImplementation(m, imp_implementationWithBlock({ _, _ in true } as @convention(block) (AnyObject, AnyObject?) -> Bool)) } }
        // Nothing is ever dragged for real. There is only one mouse on this Mac, and it is somebody else's.
        var dragged: [[String]] = []
        method_setImplementation(class_getInstanceMethod(NSView.self, #selector(NSView.beginDraggingSession(with:event:source:)))!, imp_implementationWithBlock({ _, items, _, _ in
            let board = NSPasteboard(name: .init("downpour-dragged-\(ProcessInfo.processInfo.processIdentifier)")); defer { board.releaseGlobally() }
            board.clearContents(); board.writeObjects(items.compactMap { ($0 as? NSDraggingItem)?.item as? NSPasteboardWriting })
            dragged.append((board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).map(\.path))
            return NSDraggingSession()
        } as @convention(block) (AnyObject, NSArray, AnyObject, AnyObject) -> NSDraggingSession))
        func mouse(_ type: NSEvent.EventType, _ row: Int, _ flags: NSEvent.ModifierFlags = [], count: Int = 1, at x: CGFloat = 160, by d: CGFloat = 0) async {
            let box = table.convert(table.rect(ofRow: row), to: nil)
            NSApp.postEvent(NSEvent.mouseEvent(with: type, location: NSPoint(x: box.minX + x + d, y: box.midY - d / 2), modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseUp ? 0 : 1)!, atStart: false)
            try? await Task.sleep(for: .milliseconds(40))
        }
        func click(_ row: Int, _ flags: NSEvent.ModifierFlags = [], count: Int = 1, at x: CGFloat = 160) async { for n in 1...count { await mouse(.leftMouseDown, row, flags, count: n, at: x); await mouse(.leftMouseUp, row, flags, count: n, at: x) }; await wait(0.5) }
        var rows: [Int] = [], names: [String] = []
        for r in 0..<table.numberOfRows where table.visibleRect.contains(NSPoint(x: 200, y: table.rect(ofRow: r).midY)) { state.selection = []; await wait(); await click(r); if let d = state.chosen.first { names.append(d.record.name); if d.status == .finished { rows.append(r) } } }
        await check("a click chooses, also one that has arrived", names.contains("slow.iso") && rows.count > 1, names)
        guard let one = rows.first, rows.count > 1 else { return }
        let two = rows[1]
        state.selection = []; await wait(); await click(one, .command); await click(two, .command)
        await check("with Command, several", state.chosen.count == 2, state.chosen.map(\.record.name))
        await click(two, .command); await check("and once more lets go of it", state.chosen.count == 1, state.chosen.map(\.record.name))
        state.selection = []; await wait(); await click(2); await click(two, .shift)
        await check("with Shift, all between", state.chosen.count == names.count - rows.count + 2, (names, state.chosen.map(\.record.name)))
        func drag(_ row: Int) async { await mouse(.leftMouseDown, row); for i in 1...12 { await mouse(.leftMouseDragged, row, by: CGFloat(i * 6)) }; await mouse(.leftMouseUp, row, by: 72); await wait(0.5) }
        state.selection = []; await wait(); _ = done(); window.makeFirstResponder(nil); await click(one, count: 2)
        let what = done(), name = state.chosen.first?.record.name, file = state.chosen.first?.record.file.path
        await check("a double click opens it", what.opened.count == 1 && what.opened.first == name && what.shown.isEmpty, what)
        await check("and the keyboard is in the list after that", window.firstResponder === table, window.firstResponder as Any)
        state.selection = []; await wait(); await click(one, at: table.rect(ofRow: one).width - 26)
        let button = done(); await check("its button only does what it is there for", button.shown == [name] && button.opened.isEmpty && state.chosen.isEmpty, (button, state.chosen.map(\.record.name)))
        state.selection = []; await wait(); await drag(one)
        await check("it can be dragged to wherever it is needed", dragged.count == 1 && dragged[0].count == 1 && dragged[0].first == file && FileManager.default.fileExists(atPath: file ?? ""), dragged)
        dragged = []; await drag(2)
        await check("but not what is still coming", dragged.isEmpty, dragged)
    }

    /// The rows of the main window as macOS describes them to VoiceOver, if it does.
    private struct Heard { var name = "", value = "", actions: [String] = [], more: [String] = [], parts = 0 }
    private static func rows() -> [Heard]? {
        func get(_ e: AXUIElement, _ what: String) -> AnyObject? { var v: AnyObject?; AXUIElementCopyAttributeValue(e, what as CFString, &v); return v }
        func role(_ e: AXUIElement) -> String { get(e, "AXRole") as? String ?? "" }
        func inside(_ e: AXUIElement) -> [AXUIElement] { get(e, "AXChildren") as? [AXUIElement] ?? [] }
        /// Some things in a window can lead back to the app itself, and there would be no end.
        func cells(_ e: AXUIElement) -> [AXUIElement] { role(e) == "AXCell" ? [e] : ["AXApplication", "AXWindow", "AXToolbar"].contains(role(e)) ? [] : inside(e).flatMap(cells) }
        let windows = get(AXUIElementCreateApplication(getpid()), "AXWindows") as? [AXUIElement] ?? []
        guard let window = windows.first(where: { role($0) == "AXWindow" && get($0, "AXTitle") as? String == "Downpour" }) else { return nil }
        return inside(window).flatMap(cells).flatMap(inside).filter { role($0) == "AXButton" }.map { e in
            var h = Heard(name: get(e, "AXDescription") as? String ?? "", value: get(e, "AXValue") as? String ?? "", parts: inside(e).count), names: CFArray?
            AXUIElementCopyActionNames(e, &names)
            h.actions = (names as? [String] ?? []).map { $0.split(separator: "\n")[0].replacingOccurrences(of: "Name:", with: "") }
            h.more = (get(e, "AXCustomContent") as? Data).flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [NSArray.self, AXCustomContent.self], from: $0) as? [AXCustomContent] }?.map { "\($0.label): \($0.value)" } ?? []
            return h
        }
    }

    private static func use(_ window: NSWindow, _ model: FinderModel, _ search: Pretender, _ all: [ContentFinder.Found]) async {
        func press(_ key: Character, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) async { await Self.press(key, code, flags, in: window) }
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
        var shown = 0
        model.showInFinder = { _ in shown += 1 }
        await check("it is finished", model.download(of: third)?.status == .finished, model.download(of: third)?.status as Any)
        await wait(0.6); await click(NSPoint(x: place(third).maxX - 24, y: place(third).midY))
        await check("then the check mark shows the file, and doesn't download it again", shown == 1 && model.downloads.count == 3, (shown, model.downloads.count))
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
            let pointer = table.convert(window.mouseLocationOutsideOfEventStream, from: nil), from = table.visibleRect.contains(pointer) ? max(0, table.row(at: pointer) - rows.location) : 0 // at the edge it is on none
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

    static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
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
    @discardableResult private static func browserIsConnected(_ app: AppDelegate, _ name: String = "Chrome") -> Int32? {
        guard let fd = SocketServer.connect(to: SocketServer.defaultPath) else { return nil }
        _ = "{\"type\":\"hello\",\"browser\":\"\(name)\"}\n".withCString { write(fd, $0, strlen($0)) }
        return fd
    }

    /// With round corners and a shadow, as on screen.
    static func save(_ window: NSWindow, _ file: URL) {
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

    /// The window that keys are sent to, once there are any. Until then, all of them look as if they were in use.
    private static weak var onlyActive: NSWindow?

    /// Draws every window as if it were the one in use, without taking the keyboard from anybody.
    private static func pretendToBeActive() {
        let yes = imp_implementationWithBlock({ w in MainActor.assumeIsolated { onlyActive == nil || onlyActive === w } } as @convention(block) (AnyObject) -> Bool)
        for name in ["isKeyWindow", "isMainWindow", "hasKeyAppearance", "hasMainAppearance", "_hasActiveControls"] {
            if let m = class_getInstanceMethod(NSWindow.self, NSSelectorFromString(name)) { method_setImplementation(m, yes) }
        }
        let front = imp_implementationWithBlock({ _ in MainActor.assumeIsolated { onlyActive } } as @convention(block) (AnyObject) -> NSWindow?)
        if let m = class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.keyWindow)) { method_setImplementation(m, front) }
    }
}

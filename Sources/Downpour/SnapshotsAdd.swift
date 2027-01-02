#if DEBUG
import AppKit
import DownpourCore
import SwiftUI

/// Pictures of the windows where links are added and chosen, and a test that uses them the way a person would.
extension Snapshots {
    private static func wait(_ s: Double = 0.5) async { try? await Task.sleep(for: .seconds(s)) }
    private static let ten = ["dawn-chorus.mp4", "north-loop.pdf", "lapwing.mp3", "reed-warbler.mp3", "marsh.jpg", "field-recordings.zip", "checklist-2026.pdf", "BirdSongID.dmg", "bittern.flac", "tide-table.xlsx"].map { "https://downloads.example.org/marsh/\($0)" }

    static func menuBar(_ app: AppDelegate, _ file: URL) {
        let panel = NSWindow(contentViewController: NSHostingController(rootView: MenuBarPanel(center: app.center, windows: app.windows) {}))
        hide(panel)
        panel.orderFront(nil)
        save(panel, file)
        panel.close()
    }

    static func adding(_ app: AppDelegate, _ base: String, _ folder: URL, _ end: String, _ shoot: (String, String) -> Void) async {
        let w = app.windows, c = app.center
        func show(_ name: String, copied: String? = nil, written: String? = nil, isClosed: Bool = false) async {
            NSPasteboard.pretend(copied)
            Clipboard.isClosed = isClosed
            w.showAdd()
            if let written { w.adding?.text = written; w.adding?.isDoneTyping = true }
            await wait(isClosed ? 1 : 0.5)
            shoot("add", "add-\(name)-\(end)")
            w.close("add")
            Clipboard.isClosed = false
        }
        await show("empty")
        await show("one", copied: "https://downloads.example.org/marsh/field-recordings-2026.zip")
        await show("many", copied: ten.joined(separator: "\n"))
        await show("video", copied: "https://www.youtube.com/watch?v=aqz-KE-bpKQ")
        await show("long", copied: "https://downloads.example.org/marsh/2026/december/recordings/the-marsh-at-dawn-with-a-very-long-name.zip?key=0a1b2c3d4e5f60718293a4b5c6d7e8f9&expires=1798564779&for=marsh.heron")
        await show("closed", copied: "https://downloads.example.org/marsh/field-recordings-2026.zip", isClosed: true)
        await show("page", written: "example.org/marsh/birds")
        await show("series", written: "https://example.org/marsh/photo[01-20].jpg")
        await show("wrong", written: "sftp://files.example.org/marsh.zip")
        await show("torrent", written: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Sounds+of+the+marsh")
        await show("mixed", written: "https://example.org/a.zip\nblob:https://example.org/1234\nhttps://example.org/b.zip")
        w.add(ten.map { Links.Copied(url: URL(string: $0)!) })
        await wait()
        guard let key = w.open.keys.first(where: { $0.hasPrefix("links-") }), let table = w.open[key]?.contentView.flatMap({ find(TickingTable.self, in: $0) }) else { return print("FAIL no list") }
        table.selectRowIndexes([1, 2, 3], byExtendingSelection: false)
        await wait(0.2)
        shoot(key, "choose-\(end)")

        // The panel in the menu bar. Small files will do for that.
        menuBar(app, folder.appendingPathComponent("menubar-empty-\(end).png"))
        func fetch(_ files: [(String, String)]) async {
            c.settings.showCompleteWindow = false; c.settings.showProgressWindow = false
            for (name, path) in files {
                let d = c.add(.init(request: RequestSpec(url: URL(string: base + path)!), name: name)); c.begin(d)
                for _ in 0..<60 where d.isRunning || d.record.ready != nil { await wait(0.1) }
            }
        }
        await fetch([("Keynote handout.pages", "/quick?size=1900000"), ("annual-report-2026.pdf", "/quick?size=4200000"), ("Field recordings.zip", "/quick?size=8800000")])
        menuBar(app, folder.appendingPathComponent("menubar-latest-\(end).png"))
        await fetch([("design-assets.7z", "/gone.m3u8?1"), ("map of the marsh.pdf", "/gone.m3u8?2")])
        menuBar(app, folder.appendingPathComponent("menubar-help-\(end).png"))
    }

    /// Key presses and clicks for one window. They go straight there, so nobody at the Mac notices.
    @MainActor private struct Hands {
        let window: NSWindow
        init(_ window: NSWindow) {
            self.window = window
            // Otherwise it would take the keyboard from whatever is in use on this Mac.
            window.styleMask.remove(.nonactivatingPanel)
            window.makeKeyAndOrderFront(nil)
        }
        func press(_ key: Character, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) async {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                NSApp.postEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: String(key), charactersIgnoringModifiers: String(key), isARepeat: false, keyCode: code)!, atStart: false)
            }
            await wait(0.12)
        }
        func write(_ text: String) async { for c in text { await press(c) } }
        /// Does what the Edit menu does.
        func choose(_ command: Selector) async { window.firstResponder?.tryToPerform(command, with: nil); await wait(0.12) }
        func mouse(_ type: NSEvent.EventType, _ p: NSPoint, _ flags: NSEvent.ModifierFlags = [], count: Int = 1) {
            NSApp.postEvent(NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!, atStart: false)
        }
        func click(_ p: NSPoint, _ flags: NSEvent.ModifierFlags = []) async { mouse(.leftMouseDown, p, flags); mouse(.leftMouseUp, p, flags); await wait(0.15) }
    }

    /// What VoiceOver finds in a window: "AXButton Open rain.zip". SwiftUI only has an answer once somebody has asked for it like this.
    /// - Parameters:
    ///   - button: one to press, by its name.
    ///   - time: how long the answer may take at most. The first is the slowest.
    static func voices(in view: NSView?, pressing button: String? = nil, within time: Double = 0.6) async -> [String] {
        NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true as NSNumber, with: "AXEnhancedUserInterface")
        await wait(time)
        var all: [String] = []
        func look(at thing: Any, _ depth: Int) {
            guard depth < 20, let thing = thing as? NSObject else { return }
            func ask(_ what: String) -> Any? { let s = NSSelectorFromString("accessibility" + what); return thing.responds(to: s) ? thing.perform(s)?.takeUnretainedValue() : nil }
            all.append([ask("Role"), ask("Label"), ask("Value")].compactMap { $0.map { "\($0)" } }.joined(separator: " "))
            if let button, ask("Role") as? String == "AXButton", [ask("Label"), ask("Title")].contains(where: { $0 as? String == button }) { thing.perform(NSSelectorFromString("accessibilityPerformPress")) }
            (ask("Children") as? [Any] ?? []).forEach { look(at: $0, depth + 1) }
        }
        if let view { look(at: view, 0) }
        return all
    }

    /// Uses the windows with real key presses and clicks, and says what came of it.
    static func hands(_ app: AppDelegate, _ base: String) async {
        await adds(app, base)
        await chooses(app, base)
        await drags(app, base)
    }

    /// Writes into the fields of the settings. Half of the data limit has been used up already, and a download is under way that can't go on again once it was stopped.
    static func fields(_ app: AppDelegate, _ base: String) async {
        let c = app.center, w = app.windows, used = c.dataUsed
        w.close("main"); w.close("browser")
        let d = c.add(.init(request: RequestSpec(url: URL(string: base + "/whole?size=90000000&pace=0.1")!), name: "source.zip")); c.begin(d)
        for _ in 0..<100 where !d.isAllOrNothing || d.received < 200_000 { await wait(0.1) }
        await check("half of the data limit is used up", used == 5_000_000_000 && c.settings.quota.bytes == 2 * used && d.isAllOrNothing, (used, c.settings.quota, d.status))
        w.showSettings(.speed); await wait()
        guard let window = w.open["settings"] else { return print("FAIL no settings") }
        let hands = Hands(window)
        func fields(in view: NSView?) -> [NSTextField] { view.map { v in ((v as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + v.subviews.flatMap { fields(in: $0) } } ?? [] }
        func field(_ n: Int) -> NSTextField? { let tabs = window.contentViewController as? NSTabViewController, all = fields(in: tabs?.tabViewItems[tabs!.selectedTabViewItemIndex].view); return all.indices.contains(n) ? all[n] : nil }
        /// Everything in a field is marked when the keyboard comes to it, so this takes its place.
        func write(_ text: String, in n: Int) async { for _ in 0..<100 where field(n) == nil { await wait(0.1) }; window.makeFirstResponder(field(n)); await wait(0.1); (window.firstResponder as? NSTextView)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)); await wait(0.1) }
        func shown(_ n: Int) -> String { field(n)?.stringValue ?? "no field" }

        let limit = 1, hours = 2, had = d.received
        await write("1", in: limit); await wait(0.6)
        await check("nothing is stopped while somebody writes 100", c.dataLimitUntil == nil && d.isRunning && c.settings.quota.bytes == 10_000_000_000, (c.settings.quota.bytes, d.status))
        await hands.write("00"); await hands.press("\r", 36)
        await check("Return makes it count", c.settings.quota.bytes == 100_000_000_000 && shown(limit) == "100", (c.settings.quota.bytes, shown(limit)))
        await check("and the download has never been stopped", d.isRunning && d.received > had, (d.status, had, d.received))
        await write("4", in: hours)
        await check("so it is with the hours", c.settings.quota.hours == 24, c.settings.quota.hours)
        await hands.write("8"); window.makeFirstResponder(field(limit)); await wait(0.2)
        await check("and going to the next field is enough", c.settings.quota.hours == 48, c.settings.quota.hours)
        await write("50000000000", in: limit); await hands.press("\r", 36)
        await check("a number that nobody means is the largest that makes sense", c.settings.quota.bytes == 1_000_000_000_000_000 && (try? Double(shown(limit), format: .number)) == 1_000_000, (c.settings.quota.bytes, shown(limit)))
        await write("99999999999999", in: 0); await hands.press("\r", 36)
        await check("also for the speed", c.settings.limit == 1_000_000_000_000, c.settings.limit)
        await write("0" + (Locale.current.decimalSeparator ?? ".") + "5", in: 0); await hands.press("\r", 36)
        await check("small ones are fine", c.settings.limit == 500_000, c.settings.limit)
        await write("0", in: 0); await hands.press("\r", 36)
        await check("but not nothing at all", c.settings.limit == 10_000, c.settings.limit)
        await write("rain", in: limit); await hands.press("\r", 36)
        await check("what is no number changes nothing", c.settings.quota.bytes == 1_000_000_000_000_000 && (try? Double(shown(limit), format: .number)) == 1_000_000, (c.settings.quota.bytes, shown(limit)))

        // Nobody has to press Return.
        await write("200", in: limit); window.resignKey(); await wait(0.2)
        await check("a click on another window makes it count", c.settings.quota.bytes == 200_000_000_000, c.settings.quota.bytes)
        // After that, the app doesn't wait for anything any more.
        await write("300", in: limit); NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp); let then = c.settings.quota.bytes
        await check("so does quitting", then == 300_000_000_000, then)
        // A switch leaves the keyboard where it is.
        func middle(_ v: NSView) -> NSPoint { let r = v.convert(v.bounds, to: nil); return NSPoint(x: r.midX, y: r.midY) }
        if let other = window.contentView.flatMap({ find(NSSwitch.self, in: $0) }) {
            await write("350", in: limit); await hands.click(middle(other))
            await check("a click on a switch makes it count too", !c.settings.limitOn && c.settings.quota.bytes == 350_000_000_000, (c.settings.limitOn, c.settings.quota.bytes))
        } else { print("FAIL no switch") }
        await write("400", in: limit); w.showSettings(.browser); await wait(0.6)
        await check("so does another page of the settings", c.settings.quota.bytes == 400_000_000_000, c.settings.quota.bytes)

        let size = 0, types = 1, sites = 2
        await write("99999999999999999999", in: size); await hands.press("\r", 36)
        await check("the smallest size can't be too large either", c.settings.captureMinimum == 1_000_000_000_000, c.settings.captureMinimum)
        await write(".zip *.ISO, rar", in: types); await hands.press("\r", 36)
        await check("file types are understood however they are written", c.settings.skipExtensions == ["zip", "iso", "rar"] && shown(types) == "zip iso rar", (c.settings.skipExtensions, shown(types)))
        await write("https://www.Bank.com/login, *.shop.example intranet", in: sites); await hands.press("\r", 36)
        await check("and so are websites", c.settings.skipHosts == ["bank.com", "shop.example", "intranet"] && shown(sites) == "bank.com shop.example intranet", (c.settings.skipHosts, shown(sites)))
        // What somebody has of a proxy is often a whole address.
        c.settings.proxy = ProxySettings(kind: .http, host: "", port: 8080); w.showSettings(.network); await wait(0.6)
        for (text, kind, port) in [("socks5://proxy.example:1080", ProxySettings.Kind.socks, 1080), ("http://proxy.example:3128/", .http, 3128), ("proxy.example:8081", .http, 8081), ("proxy.example", .http, 8081)] {
            await write(text, in: 0); await hands.press("\r", 36)
            await check("a proxy is understood when it is written as \(text)", c.settings.proxy == ProxySettings(kind: kind, host: "proxy.example", port: port) && shown(0) == "proxy.example" && shown(1) == "\(port)", (c.settings.proxy as Any, shown(0), shown(1)))
        }
        c.settings.proxy = nil; w.showSettings(.browser); await wait(0.6)
        await write("rain.example", in: sites); w.close("settings"); await wait(0.6)
        await check("closing the window makes it count as well", c.settings.skipHosts == ["rain.example"], c.settings.skipHosts)
    }

    /// Somebody has left a question open and has gone to bed. An update, or a Mac that is to be shut down when everything is done, can't wait for the answer.
    static func leaves(_ app: AppDelegate, _ offer: (String, String) -> DownloadCenter.Offer) async {
        let c = app.center, w = app.windows, state = w.main, list = (1...6).map { c.add(offer("/quick?size=10000&n=\($0)", "\($0).pdf")) }; var asked = 0
        w.close("browser")
        // It isn't to quit yet. All there is to know at first is whether macOS lets it get that far.
        guard let m = class_getInstanceMethod(AppDelegate.self, #selector(NSApplicationDelegate.applicationShouldTerminate(_:))) else { return print("FAIL nobody to ask") }
        let real = method_setImplementation(m, imp_implementationWithBlock({ _, _ in asked += 1; return NSApplication.TerminateReply.terminateCancel.rawValue } as @convention(block) (AnyObject, AnyObject) -> UInt))
        // A question is a window of its own, which nobody is to see either.
        let hiding = NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: nil) { _ in MainActor.assumeIsolated { NSApp.windows.forEach(hide) } }
        defer { NotificationCenter.default.removeObserver(hiding) }
        func quits(_ what: String, _ window: NSWindow?, asks: Bool = true) async {
            window?.setFrameOrigin(NSPoint(x: -9000, y: -9000))
            for _ in 0..<100 where (window?.attachedSheet != nil) != asks { await wait(0.1) }
            let before = asked, isOpen = window?.attachedSheet != nil
            Power.quit()
            for _ in 0..<50 where asked == before { await wait(0.1) }
            await check(what, isOpen == asks && asked == before + 1, (isOpen, asked - before, window?.attachedSheet.map { "\($0.frame) \($0.alphaValue)" } as Any))
        }
        guard let main = w.open["main"] else { return print("FAIL no window") }
        await quits("without a question, it quits", main, asks: false)
        state.removing = [list[0]]; await quits("so it does while it asks whether to remove something", main); state.removing = []
        await quits("and once that is answered", main, asks: false)
        state.opening = list; await quits("while it asks whether to open so many at once", main); state.opening = []
        w.showSettings(.links); await wait()
        for _ in 0..<20 where w.open["settings"]?.attachedSheet == nil { _ = await voices(in: w.open["settings"]?.contentView, pressing: "Set up Real-Debrid") }
        await quits("and while it waits for the key of a link service", w.open["settings"])

        // Downpour itself says that a file couldn't be moved, and nobody is there. Only what opens by way of the run loop leaves the rest of the app alone.
        func alert() async -> NSWindow? {
            RunLoop.main.perform { MainActor.assumeIsolated { _ = w.asks("“rain.zip” is still in Downloads.", "The other disk is full.", yes: "Show in Finder", no: "OK") } }
            for _ in 0..<50 where NSApp.modalWindow == nil { await wait(0.1) }
            return NSApp.modalWindow
        }
        var alone = await alert(), before = asked
        // Before a Mac shuts down, every app gets this. Here it never leaves this one.
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication), targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        var reply = AppleEvent()
        if let event = event.aeDesc { NSAppleEventManager.shared().dispatchRawAppleEvent(event, withRawReply: &reply, handlerRefCon: UnsafeMutableRawPointer(bitPattern: 1)!) }
        for _ in 0..<50 where asked == before { await wait(0.1) }
        await check("macOS can also end it behind an alert, such as before the Mac shuts down", alone != nil && NSApp.modalWindow === alone && asked == before + 1, (alone as Any, asked - before))

        // Whoever is there after all can still say no, with a click or with Escape. The alert is gone as soon as quitting has been refused, so there has to be another one.
        await wait(0.5); if NSApp.modalWindow == nil { alone = await alert() }
        var answer: Bool?
        func place(of button: String, in window: NSWindow) async -> NSPoint? {
            _ = await voices(in: window.contentView); var found: NSRect?
            func look(at thing: Any, _ depth: Int) {
                guard depth < 20, let thing = thing as? NSObject else { return }
                func ask(_ what: String) -> Any? { let s = NSSelectorFromString("accessibility" + what); return thing.responds(to: s) ? thing.perform(s)?.takeUnretainedValue() : nil }
                if ask("Role") as? String == "AXButton", [ask("Label"), ask("Title")].contains(where: { $0 as? String == button }) { found = (thing as? NSAccessibilityElementProtocol)?.accessibilityFrame() }
                (ask("Children") as? [Any] ?? []).forEach { look(at: $0, depth + 1) }
            }
            if let view = window.contentView { look(at: view, 0) }
            return found.map { window.convertPoint(fromScreen: NSPoint(x: $0.midX, y: $0.midY)) }
        }
        w.countDown(to: .quit) { answer = $0 }; await wait(0.4)
        if let panel = w.open["power"], let button = await place(of: "Stay open", in: panel) { await Hands(panel).click(button); for _ in 0..<30 where answer == nil { await wait(0.1) } } else { print("FAIL no button") }
        await check("somebody who is there can still say no, whatever else is open", answer == false && w.countdown == nil && alone != nil && NSApp.modalWindow === alone, (answer as Any, NSApp.modalWindow as Any)); w.stopCountdown()
        before = asked; Power.quit()
        for _ in 0..<50 where asked == before { await wait(0.1) }
        await check("and if nobody does, Downpour can end itself", alone != nil && asked == before + 1, asked - before)

        // What can't go on later is still asked about.
        func escape() { NSApp.modalWindow.map { NSApp.postEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: $0.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!, atStart: false) } }
        method_setImplementation(m, real)
        let whole = c.add(offer("/whole?size=90000000&pace=0.1", "source.zip")); c.begin(whole)
        for _ in 0..<100 where w.atStake.isEmpty { await wait(0.1) }
        if NSApp.modalWindow == nil { alone = await alert() }
        Power.quit(); for _ in 0..<50 where NSApp.modalWindow == nil || NSApp.modalWindow === alone { await wait(0.1) }
        await check("with something to lose, it still asks", !w.atStake.isEmpty && alone != nil && NSApp.modalWindow != nil && NSApp.modalWindow !== alone, (w.atStake.count, NSApp.modalWindow as Any))
        for _ in 0..<5 where NSApp.modalWindow != nil { escape(); await wait(0.5) }
        await check("and goes on if that is the answer", NSApp.modalWindow == nil && whole.isRunning, (NSApp.modalWindow as Any, whole.status)); c.remove([whole], deleteFiles: true); await wait(0.5)

        answer = nil
        w.countDown(to: .quit) { answer = $0 }; await wait(0.4)
        if let panel = w.open["power"] { await Hands(panel).press("\u{1b}", 53) }
        await check("Escape also means no, once that window has been clicked", answer == false && w.countdown == nil, answer as Any); w.stopCountdown()

        // Now it does, with an alert and the sheet still open.
        _ = await alert()
        Power.quit()
        for _ in 0..<300 { await wait(0.1) }
        print("FAIL it is still here")
    }

    /// The files are on a disk that may not answer for minutes, such as one in the network when the Mac isn't there any more. Then nothing in the app may wait
    /// for it, and least of all what is drawn.
    static func away(_ app: AppDelegate, _ base: String) async {
        let c = app.center, w = app.windows, folder = DownloadCenter.defaultHome.appendingPathComponent("Far away")
        w.close("main"); w.close("browser")
        (c.settings.folder, c.settings.sortByCategory, c.settings.showCompleteWindow, c.settings.showProgressWindow) = (folder.path, false, false, false)
        let list = ["Photos", "one.pdf", "two.pdf", "three.pdf", "four.pdf", "five.zip", "Rain.app"].map { c.add(.init(request: RequestSpec(url: URL(string: base + "/quick?size=10000&name=\($0)")!), name: $0)) }
        for d in list { c.begin(d); for _ in 0..<200 where d.status != .finished || d.record.ready != nil { await wait(0.05) } }
        let photos = list[0].record.file, rain = list[6].record.file, inside = rain.appendingPathComponent("Contents/Resources")
        for file in [photos, rain] { try? FileManager.default.removeItem(at: file) }
        try? FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(at: Bundle.main.url(forResource: "AppIcon", withExtension: "icns")!, to: inside.appendingPathComponent("AppIcon.icns"))
        try? PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "org.example.rain", "CFBundlePackageType": "APPL", "CFBundleIconFile": "AppIcon"], format: .xml, options: 0).write(to: rain.appendingPathComponent("Contents/Info.plist"))
        NSWorkspace.shared.setIcon(NSImage(systemSymbolName: "umbrella.fill", accessibilityDescription: nil), forFile: list[2].record.file.path)

        // Whoever asks about one of them on the main thread would hold up everything else.
        nonisolated(unsafe) var waited: [String] = []
        for (type, name) in [(FileManager.self as AnyClass, #selector(FileManager.fileExists(atPath:))), (FileManager.self, #selector(FileManager.displayName(atPath:))), (NSWorkspace.self, #selector(NSWorkspace.icon(forFile:)))] {
            guard let m = class_getInstanceMethod(type, name) else { continue }
            // One says yes or no, and the others give an object. Either fits in there, and goes on to whoever has asked.
            let real = unsafeBitCast(method_getImplementation(m), to: (@convention(c) (AnyObject, Selector, NSString) -> Int).self)
            method_setImplementation(m, imp_implementationWithBlock({ me, path in
                if Thread.isMainThread, path.contains("/Far away/") || path.hasPrefix("/Volumes/") { waited.append("\(name) \(path.lastPathComponent)") }
                return real(me, name, path)
            } as @convention(block) (AnyObject, NSString) -> Int))
        }
        func pixels(_ image: NSImage) -> Data? { image.tiffRepresentation }
        w.showMain()
        let visit = PanelVisit(), panel = NSWindow(contentViewController: NSHostingController(rootView: MenuBarPanel(center: c, windows: w, visit: visit) {}))
        hide(panel); panel.orderFront(nil)
        func isLikeOthers(_ d: Download) -> Bool { d.icon === IconCache.icon(for: d.record.name) }
        let special = [list[0], list[2], list[6]]
        for _ in 0..<200 where special.contains(where: isLikeOthers) { await wait(0.1) }
        await check("a folder, an app and what has been given an icon come by themselves", !special.contains(where: isLikeOthers), list.map(isLikeOthers))
        await check("all others share the one of their type", list.filter(isLikeOthers).count == 4, list.map(isLikeOthers))
        await check("an app has its own", pixels(list[6].icon) != nil && pixels(list[6].icon) != pixels(NSWorkspace.shared.icon(for: .application)))
        /// What can be opened in the panel, once this is among it.
        func offered(with name: String) async -> [String] { var all: [String] = []; for _ in 0..<15 where !all.contains(where: { $0.hasPrefix(name) }) { all = await voices(in: panel.contentView).filter { $0.hasPrefix("AXButton Open ") }.map { String($0.dropFirst(14)) } }; return all }
        let before = await offered(with: "Rain.app")
        await check("the newest are in the menu bar", ["Rain.app", "five.zip", "four.pdf", "three.pdf", "two.pdf"].allSatisfy { name in before.contains { $0.hasPrefix(name) } } && !before.contains { $0.hasPrefix("one.pdf") }, before)
        // It is a folder, and only the disk can have said so.
        if list[6].record.file.hasDirectoryPath { waited.append("the address of Rain.app") }
        await check("nobody has waited for the disk", waited.isEmpty, waited)
        await check("nor to say where something is", Words.folder(URL(fileURLWithPath: "/Volumes/Marsh/Downloads/Compressed", isDirectory: true)) == "Downloads › Compressed" && waited.isEmpty, waited)
        try? FileManager.default.removeItem(at: rain)
        for _ in 0..<100 where !isLikeOthers(list[6]) { await wait(0.1) }
        await check("one that has been deleted looks like any other", isLikeOthers(list[6]))
        visit.began = Date()
        let then = await offered(with: "one.pdf")
        await check("and in the menu bar, the next one takes its place", !then.contains { $0.hasPrefix("Rain.app") } && then.contains { $0.hasPrefix("one.pdf") }, then)
        panel.close()

        // The list keeps all its rows, not only those in view, and each of them draws itself again when its icon comes.
        let home = DownloadCenter.defaultHome.appendingPathComponent("Many"), there = folder.appendingPathComponent("Many"), names = (1...300).map { "\($0)." + ($0 % 10 == 0 ? "app" : "pdf") }
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: there, withIntermediateDirectories: true)
        for name in names { let file = there.appendingPathComponent(name, isDirectory: false); if name.hasSuffix("app") { try? FileManager.default.createDirectory(at: file, withIntermediateDirectories: false) } else { try? Data().write(to: file) } }
        try? JSONSerialization.data(withJSONObject: names.map { ["id": UUID().uuidString, "name": $0, "folder": there.absoluteString, "part": there.absoluteString, "status": "finished", "request": ["url": base]] as [String: Any] }).write(to: home.appendingPathComponent("downloads.json"))
        let many = DownloadCenter(home: home, startsWorking: false), apps = many.downloads.filter { $0.record.name.hasSuffix(".app") }
        let window = NSWindow(contentViewController: NSHostingController(rootView: MainView(center: many, windows: w, state: MainState(center: many, windows: w))))
        window.isReleasedWhenClosed = false; window.setContentSize(NSSize(width: 900, height: 620)); hide(window)
        window.orderFront(nil)
        for _ in 0..<200 where apps.contains(where: isLikeOthers) { await wait(0.1) }
        await check("the apps among hundreds get theirs", apps.count == 30 && !apps.contains(where: isLikeOthers), apps.count { isLikeOthers($0) })
        func used() -> Double { var u = rusage(); getrusage(RUSAGE_SELF, &u); return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1_000_000 }
        var least = 9.0
        for _ in 0..<15 where least > 0.2 { let before = used(); await wait(1); least = min(least, used() - before) }
        await check("and then the window comes to rest", least <= 0.2, least)
        window.close()
        await check("still without waiting for the disk", waited.isEmpty, waited)
    }

    private static func adds(_ app: AppDelegate, _ base: String) async {
        let w = app.windows, one = "https://downloads.example.org/rain.zip", other = "https://downloads.example.org/fog.zip"
        NSPasteboard.pretend(one)
        w.showAdd()
        await wait()
        guard let window = w.open["add"], let model = w.adding, let field = window.contentView.flatMap({ find(NSTextView.self, in: $0) }) else { return print("FAIL no window for links") }
        let hands = Hands(window)
        let said = await voices(in: window.contentView)
        await check("VoiceOver finds the question, the field, what is in it, and the button", said.contains { $0.contains("What would you like to download?") } && said.contains("AXTextArea Links " + one) && said.contains { $0.contains("rain.zip, downloads.example.org") && $0.contains("clipboard") } && said.contains { $0.hasPrefix("AXButton Download") }, said)
        await check("the link is there, and selected", field.string == one && field.selectedRange().length == one.count && window.firstResponder === field, (field.string, field.selectedRange(), window.firstResponder as Any))
        await hands.write("sftp")
        await check("typing replaces it", model.text == "sftp" && !model.isFromClipboard, model.text)
        await check("nobody is told what is wrong while they type", !model.isDoneTyping)
        await check("but soon after", model.isDoneTyping && model.trouble != nil, model.trouble as Any)
        await hands.press("\r", 36)
        await check("Return does nothing with that", w.open["add"] === window && model.text == "sftp", model.text)
        NSPasteboard.pretend(other)
        await hands.choose(#selector(NSResponder.selectAll(_:))); await hands.choose(#selector(NSText.paste(_:)))
        await check("pasting replaces it", model.text == other && model.links.count == 1, model.text)
        await hands.choose(#selector(NSText.paste(_:)))
        await check("a second link goes on a line of its own", model.text == other + "\n" + other && model.links.count == 1, model.text)
        let low = field.enclosingScrollView!.frame.height
        NSPasteboard.pretend(ten.joined(separator: "\n"))
        await hands.choose(#selector(NSText.paste(_:)))
        await check("there is room for many", model.links.count == 11 && field.enclosingScrollView!.frame.height > low + 60, (model.links.count, low, field.enclosingScrollView!.frame.height))
        await hands.press("\u{1b}", 53)
        await check("Escape closes it", w.open["add"] == nil && w.adding == nil)

        // The first click of the day: copy, open, Return.
        NSPasteboard.pretend(base + "/bundle.zip")
        w.showAdd()
        await wait()
        if let window = w.open["add"] { await Hands(window).press("\r", 36) }
        await check("Return is all it takes", w.open["add"] == nil && w.open.keys.contains { $0.hasPrefix("card-") }, Array(w.open.keys))
        w.open.filter { $0.key.hasPrefix("card-") }.values.forEach { $0.close() }
        let dock = app.applicationDockMenu(NSApp)?.items.first
        if let act = dock?.action { app.perform(act) }
        await check("the menu of the Dock icon opens it as well", dock?.title == "Add link…" && w.open["add"] != nil)
        w.close("add")
    }

    private static func chooses(_ app: AppDelegate, _ base: String) async {
        let w = app.windows
        w.add(ten.map { Links.Copied(url: URL(string: $0)!) })
        await wait()
        guard let window = w.open.first(where: { $0.key.hasPrefix("links-") })?.value, let table = window.contentView.flatMap({ find(TickingTable.self, in: $0) }) else { return print("FAIL no list") }
        let hands = Hands(window), up = Character(UnicodeScalar(NSUpArrowFunctionKey)!), down = Character(UnicodeScalar(NSDownArrowFunctionKey)!), arrows: NSEvent.ModifierFlags = [.numericPad, .function]
        func ticks() -> [Int] { (0..<table.numberOfRows).filter(table.showsTick) }
        func place(_ n: Int, _ x: Double) -> NSPoint { let r = table.convert(table.rect(ofRow: n), to: nil); return NSPoint(x: r.minX + x, y: r.midY) }
        let all = Array(0..<10)
        await check("the list has the keyboard", window.firstResponder === table, window.firstResponder as Any)
        await check("everything is ticked at first", ticks() == all, ticks())
        await hands.click(place(2, 200))
        await check("a click on a line takes its tick away", ticks() == all.filter { $0 != 2 } && table.selectedRowIndexes == [2], (ticks(), table.selectedRowIndexes))
        await wait(0.6); await hands.click(place(2, table.bounds.width - 30))
        await check("another, elsewhere on it, brings it back", ticks() == all, ticks())
        await wait(0.6); await hands.click(place(3, 30))
        await check("the box is a part of the line", ticks() == all.filter { $0 != 3 }, ticks())
        await wait(0.6); await hands.click(place(7, 300), .shift)
        await check("Shift does the same to all between", ticks() == [0, 1, 2, 8, 9] && table.selectedRowIndexes == IndexSet(3...7), (ticks(), table.selectedRowIndexes))
        await wait(0.6); await hands.click(place(5, 30))
        await check("the box of one that is marked stands for all that are", ticks() == all, ticks())
        await hands.press(" ", 49)
        await check("so does Space", ticks() == [0, 1, 2, 8, 9], ticks())
        await wait(0.6); await hands.click(place(0, 200), .command)
        await check("Command-click changes only this one", ticks() == [1, 2, 8, 9] && table.selectedRowIndexes == [0, 3, 4, 5, 6, 7], (ticks(), table.selectedRowIndexes))
        await wait(0.6); await hands.click(place(9, 200))
        await hands.press(up, 126, arrows); await hands.press(" ", 49)
        await check("arrow keys and Space", ticks() == [1, 2] && table.selectedRowIndexes == [8], (ticks(), table.selectedRowIndexes))
        await hands.press(up, 126, arrows); await hands.press(down, 125, arrows.union(.shift)); await hands.press(" ", 49)
        await check("Shift and an arrow key", ticks() == [1, 2, 7, 8] && table.selectedRowIndexes == [7, 8], (ticks(), table.selectedRowIndexes))
        await hands.choose(#selector(NSResponder.selectAll(_:)))
        await check("Command-A ticks everything", ticks() == all, ticks())
        let said = await voices(in: table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        await check("VoiceOver finds the boxes", said.contains("AXCheckBox Download dawn-chorus.mp4 1"), said)
        window.close()

        let had = app.center.visible.count
        w.add((1...3).map { Links.Copied(url: URL(string: base + "/bundle.zip?\($0)")!) })
        await wait()
        guard let window = w.open.first(where: { $0.key.hasPrefix("links-") })?.value, let table = window.contentView.flatMap({ find(TickingTable.self, in: $0) }) else { return print("FAIL no second list") }
        let again = Hands(window), first = table.convert(table.rect(ofRow: 0), to: nil)
        await again.click(NSPoint(x: first.minX + 200, y: first.midY)); await again.press("\r", 36)
        await check("Return downloads what is ticked", app.center.visible.count == had + 2 && !w.open.keys.contains { $0.hasPrefix("links-") }, app.center.visible.count - had)
        app.center.remove(app.center.visible, deleteFiles: false)
        w.open["main"]?.close()

        // The files of a website come one after the other.
        w.showGrab(start: base + "/site/")
        guard let site = w.open.first(where: { $0.key.hasPrefix("grab-") })?.value else { return print("FAIL no website") }
        let there = Hands(site)
        await wait(); await there.choose(#selector(NSResponder.selectAll(_:))); await there.write(base + "/site/"); await there.press("\r", 36)
        func files() -> TickingTable? { site.contentView.flatMap { find(TickingTable.self, in: $0) } }
        await check("the files of a website have the keyboard once there are some", (files()?.numberOfRows ?? 0) > 5 && site.firstResponder === files(), (files()?.numberOfRows as Any, site.firstResponder as Any))
        await there.press(down, 125, arrows); await there.press(" ", 49)
        await check("and are unticked with it", files()?.showsTick(0) == false && files()?.showsTick(1) == true)
        site.close()

        // As many as there can be.
        let many = Links.expand("https://downloads.example.org/marsh/[0001-9000].jpg").map { Links.Copied(url: $0) }, began = CACurrentMediaTime()
        w.add(many)
        guard let crowd = w.open.first(where: { $0.key.hasPrefix("links-") })?.value, let lines = crowd.contentView.flatMap({ find(TickingTable.self, in: $0) }) else { return print("FAIL no third list") }
        crowd.contentView!.layoutSubtreeIfNeeded()
        let opened = CACurrentMediaTime(); lines.selectAll(nil); crowd.contentView!.layoutSubtreeIfNeeded()
        let ticked = CACurrentMediaTime(); for y in stride(from: 0, to: 60_000, by: 300) { lines.scroll(NSPoint(x: 0, y: y)); crowd.contentView!.layoutSubtreeIfNeeded() }
        print(String(format: "     9000 links: %.0f ms to open, %.0f ms to tick all, %.1f ms for each page", (opened - began) * 1000, (ticked - opened) * 1000, (CACurrentMediaTime() - ticked) * 5))
        crowd.close()
    }

    /// A file is dragged out of the panel in the menu bar. Nothing leaves the window here: whether AppKit begins to drag is all there is to know.
    private static func drags(_ app: AppDelegate, _ base: String) async {
        let c = app.center, w = app.windows
        let d = c.add(.init(request: RequestSpec(url: URL(string: base + "/quick?size=300000&pace=1")!), name: "rain.zip")); c.begin(d)
        for _ in 0..<60 where d.status != .finished || d.record.ready != nil { await wait(0.1) }
        w.closeCard(d)
        var opened = 0, dragged = 0
        let window = NSWindow(contentViewController: NSHostingController(rootView: MenuBarPanel(center: c, windows: w) { opened += 1 }))
        hide(window); window.orderFront(nil); await wait()
        if let m = class_getInstanceMethod(NSView.self, #selector(NSView.beginDraggingSession(with:event:source:))) {
            method_setImplementation(m, imp_implementationWithBlock({ _, items, _, _ in dragged += items.count; return NSDraggingSession() } as @convention(block) (AnyObject, NSArray, NSEvent, AnyObject) -> NSDraggingSession))
        }
        let hands = Hands(window), row = NSPoint(x: 120, y: window.contentView!.bounds.height - 26)
        hands.mouse(.leftMouseDown, row); await wait(0.1)
        for x in 1...8 { hands.mouse(.leftMouseDragged, NSPoint(x: row.x + Double(x) * 6, y: row.y - Double(x) * 4)); await wait(0.03) }
        hands.mouse(.leftMouseUp, NSPoint(x: row.x + 60, y: row.y - 40)); await wait(0.2)
        await check("a file can be dragged out of the menu bar, which doesn’t open it", dragged == 1 && opened == 0, (dragged, opened))
        await hands.click(row)
        await check("a click opens it", opened == 1 && dragged == 1, (dragged, opened))
        let said = await voices(in: window.contentView)
        await check("for the keyboard and VoiceOver, there is a button", said.contains { $0.hasPrefix("AXButton Open rain.zip 300 kB") } && said.contains("AXButton Show rain.zip in Finder"), said)

        let whole = c.add(.init(request: RequestSpec(url: URL(string: base + "/whole?size=90000000&pace=0.1")!), name: "source.zip")); c.begin(whole)
        for _ in 0..<60 where !whole.isAllOrNothing { await wait(0.1) }
        let alone = await voices(in: window.contentView)
        await check("nothing to pause where everything would be lost", alone.contains { $0.hasPrefix("AXButton source.zip") } && !alone.contains("AXButton Pause everything"), alone)
        let other = c.add(.init(request: RequestSpec(url: URL(string: base + "/slow?size=300000000&pace=0.1")!), name: "fog.iso")); c.begin(other)
        for _ in 0..<60 where other.received == 0 { await wait(0.1) }
        let both = await voices(in: window.contentView)
        await check("but next to another one there is", both.contains("AXButton Pause everything") && both.contains { $0.hasPrefix("AXButton fog.iso, ") && !$0.contains("parts") }, both)
        c.pauseAll(); c.remove([whole], deleteFiles: false); await wait(0.3)
        let none = await voices(in: window.contentView)
        await check("once everything is paused, it can go on from there", none.contains("AXButton Resume everything") && !none.contains("AXButton Pause everything"), none)
        c.remove([whole, other], deleteFiles: false)
        window.close()
    }
}

private extension NSPasteboard {
    /// Puts something on the clipboard that this run has to itself.
    @MainActor static func pretend(_ text: String?) {
        let board = NSPasteboard(name: .init(ProcessInfo.processInfo.environment["DOWNPOUR_PASTEBOARD"] ?? "downpour-\(getpid())"))
        board.clearContents()
        if let text { board.setString(text, forType: .string) }
    }
}
#endif

import DownpourCore
import SwiftUI

/// Leads through connecting a browser, one thing at a time, with a picture of what that browser shows. Then somebody can try it out, and goes on with
/// the next browser.
struct BrowserSetupView: View {
    let model: SetupModel
    /// Hears whether something still has to be done in the browser. For that long, the window has to stay in view.
    let keepInView: (Bool) -> Void
    let openSettings: () -> Void
    let close: () -> Void
    /// Asks for a folder in every dialog that opens files. In one piece, wherever the line ends.
    private static let goTo = "Shift\u{2011}Command\u{2011}G"
    @State private var isByHand = false
    /// The folder is over the picture instead of the page, or somebody has clicked on it.
    @State private var isOnPicture = false
    /// Which browser and stage this is, and which it was a moment ago. The second click of a double one was meant for the button that has just been there.
    private var place: [String] { [model.id ?? "", "\(model.stage)"] }
    @State private var settled: [String]?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let browser = model.browser {
                if model.installed.count > 1 { browsers }
                if model.link.problems.contains(browser.id) { blocked(browser) }
                switch model.stage {
                case .start: start(browser)
                case .steps: steps(browser)
                case .connected: connected(browser)
                case .trying: trying(browser)
                case .kept: kept(browser)
                case .finished: finished(browser)
                }
            } else {
                Text("Downpour works with Chrome, Brave, Edge, Arc, Vivaldi, Opera and other browsers like them. Install one of them to have downloads taken over automatically.").fixedSize(horizontal: false, vertical: true)
                Text("From \(Browsers.outsider ?? "Safari"), drag links onto the Downpour window or its drop target (Window > Drop target).").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack { Spacer(); Button("Close", action: close).primary() }
            }
        }
        .padding(24)
        .frame(width: PagePicture.size.width + 48)
        .tint(Palette.water)
        .onChange(of: [model.link.names, model.link.strayNames, model.link.needNewAddOn.sorted()], initial: true) { model.heard() }
        .onChange(of: model.isBusy, initial: true) { keepInView($1) }
        .task(id: place) { [place] in try? await Task.sleep(for: .seconds(0.7)); if !Task.isCancelled { settled = place } }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in model.lookLater() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in model.look() }
    }

    /// All of them, and which are done.
    private var browsers: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72, maximum: 88), spacing: 4)], alignment: .leading, spacing: 4) {
            ForEach(model.installed) { b in
                let isDone = model.hasCheck(b), isChosen = b.id == model.id
                Button { model.choose(b) } label: {
                    VStack(spacing: 4) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: b.app.path)).resizable().frame(width: 32, height: 32)
                            .overlay(alignment: .bottomTrailing) { if isDone { CheckMark(size: 15).offset(x: 5, y: 3) } }
                        Text(b.name).font(.caption).lineLimit(1)
                    }
                    .padding(.vertical, 6).padding(.horizontal, 4).frame(maxWidth: .infinity)
                    .background(isChosen ? AnyShapeStyle(Palette.sky) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 9, style: .continuous)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(b.name)
                .accessibilityLabel(b.name).accessibilityValue(isDone ? "Connected" : "Not connected").accessibilityAddTraits(isChosen ? .isSelected : [])
            }
        }
    }

    // MARK: - One step after the other

    @ViewBuilder private func start(_ browser: Browsers.Browser) -> some View {
        if model.isAsleep(browser) {
            ConnectedPicture(browser: icon(browser))
            words("\(browser.name) is connected", "It is closed at the moment. Downpour hears from it as soon as you open it.")
            buttons {
                Button("Set it up again") { model.openPage() }
                Spacer()
                Button("Open \(browser.name)") { model.openBrowser() }
                Button("Done", action: close).primary()
            }
        } else {
            page(browser)
            if model.isStray(browser) { words("\(browser.name) needs the extension anew", "It uses a copy that gets no updates. On its extensions page, click Remove on Downpour’s card. The next step shows you how to add the right one.") }
            else if model.isSilent(browser) { words("Downpour doesn’t hear from \(browser.name)", "It has been connected before. On its extensions page, turn on the switch on Downpour’s card. If there is no card, the next step shows you how to add it.") }
            else { words("Connect \(browser.name)", "Add Downpour’s extension once, and every download in \(browser.name) comes here by itself. It takes two steps, and about a minute.") }
            if let name = Browsers.outsider { detail("\(name) can’t be connected. Use \(browser.name) for downloads, or copy a link in \(name) and click + in Downpour.") }
            buttons {
                later
                Spacer()
                Button(browser.family == .chromium ? "Open \(browser.name)’s extensions page" : "Open \(browser.name)’s settings") { model.openPage() }.primary()
            }
        }
    }

    @ViewBuilder private func steps(_ browser: Browsers.Browser) -> some View {
        // On a small screen there is no room for the picture and for what went wrong.
        if !model.isLost || NSScreen.main?.visibleFrame.height ?? 900 > 720 { page(browser, isNumbered: true) }
        VStack(alignment: .leading, spacing: 14) {
            // Adding it once more doesn't switch it on.
            if model.isKnown(browser) { detail(browser.family == .chromium ? "Is Downpour’s card on that page already? Then just turn on its switch." : "Is Downpour already among the add-ons, under about:addons? Then just turn it on.") }
            switch browser.family {
            case .chromium: chromium(browser)
            case .firefox: firefox(browser)
            }
        }
        if model.isLost { hint(browser) }
        buttons {
            later
            Spacer()
            Label("Not connected yet", systemImage: "circle.dashed").foregroundStyle(.secondary).padding(.trailing, 4)
            if browser.family == .chromium { Button("Open the page again") { model.openPage() }.help("If it doesn’t open, paste the address into \(browser.name). It is copied already.") }
            else if !isAllowed(browser) { Button("Open the page again") { model.openPage() }.help("If it doesn’t open, type about:config where addresses go in \(browser.name).") }
            else { Button("Open \(browser.name)") { model.openBrowser() } }
        }
    }

    @ViewBuilder private func chromium(_ browser: Browsers.Browser) -> some View {
        let isEdge = kind(browser) == .edge
        step(1, "Turn on Developer mode, at the \(isEdge ? "bottom left" : "top right")") {
            if isEdge { detail("Don’t see it? Click ☰ at the top left first.") }
            note("\(browser.name) needs this for extensions that aren’t from its store. Leave it on.")
        }
        step(2, "Drag this folder onto \(browser.name)’s page\(isEdge ? ", near the top" : "")") {
            item(Browsers.extensionFolder, NSWorkspace.shared.icon(for: .folder), "Downpour extension", byHand: "Click Load unpacked on the page. In the window that opens, press \(Self.goTo), paste, and press Return twice.")
        }
    }

    @ViewBuilder private func firefox(_ browser: Browsers.Browser) -> some View {
        if !isAllowed(browser) {
            step(1, "Change one setting in \(browser.name)") {
                detail("Click Accept the Risk and Continue. Paste xpinstall.signatures.required, which is copied already, and double-click it, so that it says false.")
                note("That allows add-ons that Mozilla hasn’t signed.")
            }
        }
        step(isAllowed(browser) ? 1 : 2, model.needsNewAddOn(browser) ? "Drag the new add-on onto a \(browser.name) window, and click Add" : "Drag this onto a \(browser.name) window, and click Add") {
            item(Browsers.addOn, NSWorkspace.shared.icon(forFile: Browsers.addOn.path), "Downpour for Firefox", byHand: "Open about:addons, and choose Install Add-on From File behind the gear. In the window that opens, press \(Self.goTo), paste, and press Return twice.")
            if model.needsNewAddOn(browser) { note("\(browser.name) still has the old one, and can’t get another by itself.") }
        }
    }

    /// It was let go over the browser, and Downpour still hears nothing.
    private func hint(_ browser: Browsers.Browser) -> some View {
        Panel {
            Label("That didn’t reach \(browser.name)", systemImage: "arrow.uturn.backward").foregroundStyle(Palette.lightningText).fontWeight(.medium)
            Text(browser.family == .firefox ? "Click Add when \(browser.name) asks. If it says that the add-on can’t be verified, the setting from step 1 doesn’t say false yet."
                 : kind(browser) == .edge ? "Did a list of files open? Close it, check that Developer mode is on, and let go of the folder near the top of the page, by Developer options."
                 : "Did a list of files open? Close it, turn on Developer mode, and drag the folder once more.").fixedSize(horizontal: false, vertical: true)
            if model.isKnown(browser) { Text("If Downpour is there, but switched off, just turn it on.").fixedSize(horizontal: false, vertical: true) }
            else if !isByHand { Text("If nothing happened, click Can’t drag it?").fixedSize(horizontal: false, vertical: true) }
        }
    }

    @ViewBuilder private func connected(_ browser: Browsers.Browser) -> some View {
        ConnectedPicture(browser: icon(browser))
        words("\(browser.name) is connected", model.isTried ? "Downloads come here from now on." : "See for yourself: click a download on a page that Downpour opens for you.")
        if browser.family == .chromium { detail("You can close \(browser.name)’s extensions page, but leave Developer mode on.") }
        if model.hasNoPage { Label("The page couldn’t be opened. Click any download in \(browser.name) instead.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Palette.lightningText).fixedSize(horizontal: false, vertical: true) }
        buttons {
            if !model.isTried { skip }
            Spacer()
            if model.isPreparing { ProgressView().controlSize(.small) }
            if model.isTried {
                Button("Try it") { model.tryIt() }.disabled(model.isPreparing)
                goOn
            } else { Button("Try it") { model.tryIt() }.primary().disabled(model.isPreparing) }
        }
    }

    @ViewBuilder private func trying(_ browser: Browsers.Browser) -> some View {
        TryPicture()
        words("Click “Download the wallpaper” in \(browser.name)", "Downpour opens a window for it, where you can change the name and the folder.")
        buttons {
            skip
            Spacer()
            Button("Open the page again") { model.tryIt() }.disabled(model.isPreparing)
        }
    }

    @ViewBuilder private func kept(_ browser: Browsers.Browser) -> some View {
        TryPicture(keeper: icon(browser))
        words("That went to \(browser.name)", reason(browser))
        buttons {
            skip
            Spacer()
            Button("Open the page again") { model.tryIt() }.disabled(model.isPreparing)
            switch model.reason {
            case .isSwitchedOff: Button("Take over downloads") { model.switchOn(); model.tryIt() }.primary()
            case .isLeftOut: Button("Open settings", action: openSettings).primary()
            case .unknown: EmptyView()
            }
        }
    }

    private func reason(_ browser: Browsers.Browser) -> String {
        switch model.reason {
        case .isSwitchedOff: "Downpour is set to leave downloads to the browser. Click Take over downloads, and try it once more."
        case .isLeftOut: "Downpour’s settings leave files like this one to the browser. If you don’t want that, change it there."
        case .unknown: "Is the extension of another download manager on? Turn it off on \(browser.name)’s extensions page, and try it once more."
        }
    }

    @ViewBuilder private func finished(_ browser: Browsers.Browser) -> some View {
        words(model.isTried ? "It works" : "\(browser.name) is connected", "Three things that are good to know:")
        VStack(alignment: .leading, spacing: 12) {
            tip("Copied a link?", Clipboard.isOpen ? "Click + in Downpour. The link is there already." : "Click + in Downpour, and paste it.") { Image(systemName: "plus").font(.system(size: 17, weight: .medium)).foregroundStyle(Palette.waterText) }
            tip("Watching a video?", "Point at it, and click Download in its corner.") { VideoPicture() }
            tip("Prefer \(browser.name) this once?", "Hold Option while you click.") {
                Text("⌥").font(.system(size: 16, weight: .medium)).frame(width: 30, height: 26).background(Palette.paper, in: RoundedRectangle(cornerRadius: 6, style: .continuous)).shadow(color: .black.opacity(0.25), radius: 1, y: 1)
            }
        }
        buttons { Spacer(); goOn }
    }

    /// To the next browser, if there is one, or out of here. Whoever is through with the first knows what comes, so the page of the next opens at once.
    @ViewBuilder private var goOn: some View {
        if let next = model.next { Button("Connect \(next.name) too") { model.choose(next); if !model.isSilent(next), next.family == .chromium { model.openPage() } } }
        Button("Done", action: close).primary()
    }
    private var skip: some View { Button("Skip") { model.finish() } }
    private var later: some View { Button("Later", action: close).keyboardShortcut(.cancelAction).help("You find this again under Downpour > Connect a browser") }

    // MARK: - What it is made of

    /// It looks a lot like the real thing, so somebody may take it for that.
    private func page(_ browser: Browsers.Browser, isNumbered: Bool = false) -> some View {
        // Every browser begins at the beginning.
        PagePicture(kind: kind(browser), isNumbered: isNumbered).id(kind(browser))
            .overlay {
                if isOnPicture {
                    Text("This is only a picture. The real page is in \(browser.name).").fontWeight(.medium).padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial, in: Capsule())
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { isOnPicture = true; model.openBrowser() }
            .dropDestination(for: URL.self) { _, _ in model.openBrowser(); return false } isTargeted: { isOnPicture = $0 }
            .task(id: isOnPicture) { if isOnPicture { try? await Task.sleep(for: .seconds(4)); isOnPicture = false } }
    }
    private func icon(_ b: Browsers.Browser) -> NSImage { NSWorkspace.shared.icon(forFile: b.app.path) }
    /// Whether it takes the add-on already.
    private func isAllowed(_ b: Browsers.Browser) -> Bool { Browsers.hasSignedAddOn || model.needsNewAddOn(b) }
    private func kind(_ b: Browsers.Browser) -> PagePicture.Kind {
        if b.family == .firefox { return .firefox(isSigned: isAllowed(b)) }
        if b.id.hasPrefix("com.microsoft.edgemac") { return .edge }
        let own = ["com.brave.Browser": "brave", "com.vivaldi.Vivaldi": "vivaldi", "com.operasoftware.Opera": "opera", "com.operasoftware.OperaGX": "opera"][b.id]
        return .chromium(address: "\(own ?? "chrome")://extensions")
    }

    private func words(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.title3).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            Text(text)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
    /// What nobody should miss is as dark as everything else, and what is only good to know is paler.
    private func detail(_ text: String) -> some View { Text(text).font(.callout).fixedSize(horizontal: false, vertical: true) }
    private func note(_ text: String) -> some View { Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    /// What leads on is on the right, and what leads out of here on the left, so that nobody ends up there who clicks twice.
    private func buttons<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 8, content: content).padding(.top, 2).allowsHitTesting(settled == nil || settled == place)
    }

    private func step<C: View>(_ n: Int, _ title: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(alignment: .top, spacing: 12) {
            StepNumber(n: n).accessibilityLabel("Step \(n)")
            VStack(alignment: .leading, spacing: 5) { Text(title).fontWeight(.medium).padding(.top, 2); content() }
        }
    }

    private func tip<P: View>(_ title: String, _ text: String, @ViewBuilder _ picture: () -> P) -> some View {
        HStack(spacing: 14) {
            picture().frame(width: 72, height: 50).background(Palette.sky, in: RoundedRectangle(cornerRadius: 9, style: .continuous)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) { Text(title).fontWeight(.medium); detail(text) }
        }
        .accessibilityElement(children: .combine)
    }

    /// Newer versions of macOS can keep apps out of a browser's folder. Only the user can change that.
    private func blocked(_ browser: Browsers.Browser) -> some View {
        Panel {
            Label("macOS is keeping Downpour away from \(browser.name)", systemImage: "hand.raised.fill").foregroundStyle(Palette.lightningText).fontWeight(.medium)
            Text("In System Settings, under Privacy & Security > Files & Folders, find Downpour and turn on \(browser.name).").fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open System Settings") { if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") { NSWorkspace.shared.open(u) } }
                Button("Try again") { model.link.problems = Browsers.register() }
            }
        }
    }

    /// Two ways to the same place: dragging, and the location for those who can't or don't want to.
    @ViewBuilder private func item(_ file: URL, _ icon: NSImage, _ name: String, byHand: String) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) { Image(nsImage: icon).resizable().frame(width: 40, height: 40); Text(name) }
                .padding(.leading, 8).padding(.trailing, 16).padding(.vertical, 4)
                .background(Palette.sky, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay { DragHandle(file: file, icon: icon) { model.dropped(isTaken: $0) } }
                .accessibilityElement(children: .ignore).accessibilityLabel(name)
            if isByHand { CopyButton(title: "Copy its location", text: file.path) } else { Button("Can’t drag it?") { isByHand = true } }
        }
        if isByHand { note("Copy its location. " + byHand) }
    }
}

struct CheckMark: View {
    let size: CGFloat
    var body: some View { Image(systemName: "checkmark.circle.fill").font(.system(size: size)).foregroundStyle(.white, Palette.deep).background(Circle().fill(.white).padding(size * 0.14)) }
}

/// Lies over what it lets people drag into another app. Before macOS 15, SwiftUI's own way doesn't get the first press on a window that
/// isn't in use, because that only wakes the window up. Here the browser is in use, so everybody would have to drag twice.
struct DragHandle: NSViewRepresentable {
    let file: URL
    let icon: NSImage
    /// Once it has been let go, whether anybody wanted it.
    let onEnd: (Bool) -> Void

    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) { view.file = file; view.icon = icon; view.onEnd = onEnd }

    final class Handle: NSView, NSDraggingSource {
        var file: URL?, icon: NSImage?, onEnd: ((Bool) -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) {
            guard let file else { return }
            let item = NSDraggingItem(pasteboardWriter: file as NSURL), p = convert(event.locationInWindow, from: nil)
            item.setDraggingFrame(NSRect(x: p.x - 28, y: p.y - 28, width: 56, height: 56), contents: icon)
            beginDraggingSession(with: [item], event: event, source: self)
        }
        /// Never moved: browsers load the extension from where it is.
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { onEnd?(!operation.isEmpty) }
    }
}

/// Says for a moment that it has worked, because nothing else would.
private struct CopyButton: View {
    let title: String, text: String
    @State private var isDone = false

    var body: some View {
        Button { Clipboard.put(text); isDone = true; AccessibilityNotification.Announcement("Copied").post() } label: {
            // It keeps its width, so nothing moves under the pointer.
            Text(title).opacity(isDone ? 0 : 1).overlay { if isDone { Text("Copied") } }
        }
        .accessibilityLabel(title)
        .task(id: isDone) { if isDone { try? await Task.sleep(for: .seconds(2)); isDone = false } }
    }
}

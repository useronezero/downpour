import DownpourCore
import SwiftUI

struct BrowserSetupView: View {
    let link: BrowserLink
    /// Hears whether the steps still have to be done in the browser. For that long, the window has to stay in view.
    let keepInView: (Bool) -> Void
    let close: () -> Void
    /// Asks for a folder in every dialog that opens files. In one piece, wherever the line ends.
    private static let goTo = "Shift\u{2011}Command\u{2011}G"
    @State private var id = (Browsers.installed.first { $0.id == Browsers.usual?.id } ?? Browsers.installed.first)?.id
    /// Those that have been connected since the window was opened. If they are closed after that, nobody has to be told.
    @State private var done = Set<String>()
    private let installed = Browsers.installed

    private var browser: Browsers.Browser? { installed.first { $0.id == id } }
    private var needsNewAddOn: Bool { browser.map { link.needNewAddOn.contains($0.name) } ?? false }
    private var isStray: Bool { browser.map { link.strayNames.contains($0.name) } ?? false }
    private var isConnected: Bool { browser.map { b in link.names.contains(b.name) || link.names.contains(b.app.deletingPathExtension().lastPathComponent) } ?? false }
    private var isDone: Bool { isConnected && !needsNewAddOn && !isStray }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let browser {
                Text("Add the Downpour extension once, and every download in that browser comes here.").fixedSize(horizontal: false, vertical: true)
                if let name = Browsers.outsider { note("\(name) can’t be connected. Use \(browser.name) for downloads, or copy a link in \(name) and click Add link in Downpour.") }
                if installed.count > 1 {
                    let picker = Picker("Browser", selection: $id) { ForEach(installed) { Text($0.name).tag(String?.some($0.id)) } }
                    if installed.count <= 4 { picker.pickerStyle(.segmented).labelsHidden() } else { picker.fixedSize() }
                }
                if link.problems.contains(browser.id) { blocked(browser) }
                switch browser.family {
                case .chromium: chromium(browser)
                case .firefox: firefox(browser)
                }
                Divider()
                HStack {
                    if needsNewAddOn {
                        Label("\(browser.name) still has the add-on from another version of Downpour. Drag the new one there.", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(Palette.lightningText).fixedSize(horizontal: false, vertical: true)
                    } else if isStray {
                        Label("\(browser.name) uses a copy of the extension that gets no updates. Click Remove on its card there, then drag this folder onto the page.", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(Palette.lightningText).fixedSize(horizontal: false, vertical: true)
                    } else if isConnected {
                        Label("Connected to \(browser.name)", systemImage: "checkmark.circle.fill").foregroundStyle(Palette.waterText)
                    } else {
                        ProgressView().controlSize(.small)
                        Text("Waiting for \(browser.name)").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isDone { Button("Done", action: close).primary() }
                    else { Button("Later", action: close).keyboardShortcut(.cancelAction) }
                }
                note("If you use another download manager’s extension, turn it off. Otherwise both will grab the same downloads.")
            } else {
                Text("Downpour works with Chrome, Brave, Edge, Arc, Vivaldi, Opera and other browsers like them. Install one of them to have downloads taken over automatically.").fixedSize(horizontal: false, vertical: true)
                Text("From \(Browsers.outsider ?? "Safari"), drag links onto the Downpour window or its drop target (Window > Drop target).").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack { Spacer(); Button("Close", action: close).primary() }
            }
        }
        .padding(24)
        .frame(width: 470)
        .tint(Palette.water)
        .onAppear { if let old = installed.first(where: { link.needNewAddOn.contains($0.name) || link.strayNames.contains($0.name) }) { id = old.id } }
        .onChange(of: isDone, initial: true) { if $1, let id { done.insert(id) } }
        .onChange(of: browser != nil && !isDone && !done.contains(id ?? ""), initial: true) { keepInView($1) }
    }

    @ViewBuilder private func chromium(_ browser: Browsers.Browser) -> some View {
        step(1, "Open the extensions page") {
            Button("Open in \(browser.name)") { open("chrome://extensions", in: browser) }
            note("If it doesn’t open, paste the address there. The button copies it for you.")
        }
        step(2, "Turn on Developer mode, \(browser.name == "Edge" ? "on the left" : "at the top right") of that page") {
            note("Leave it on, or the browser switches Downpour off again.")
        }
        step(3, "Drag this folder onto the page") {
            item(Browsers.extensionFolder, NSWorkspace.shared.icon(for: .folder), "Downpour extension")
            note("Or copy its location, click Load unpacked there, press \(Self.goTo), paste, and press Return twice.")
        }
    }

    @ViewBuilder private func firefox(_ browser: Browsers.Browser) -> some View {
        if !Browsers.hasSignedAddOn {
            step(1, "Allow add-ons that Mozilla hasn’t signed") {
                Button("Open settings in \(browser.name)") { open("about:config", in: browser, copying: "xpinstall.signatures.required") }
                note("Search for xpinstall.signatures.required, which has been copied for you, and double-click it so that it says false.")
            }
        }
        step(Browsers.hasSignedAddOn ? 1 : 2, "Drag this onto a \(browser.name) window, and click Add") {
            item(Browsers.addOn, NSWorkspace.shared.icon(forFile: Browsers.addOn.path), "Downpour for Firefox")
            note("Or copy its location, open about:addons, choose Install Add-on From File behind the gear, press \(Self.goTo), paste, and press Return twice.")
        }
    }

    /// Newer versions of macOS can keep apps out of a browser's folder. Only the user can change that.
    private func blocked(_ browser: Browsers.Browser) -> some View {
        Panel {
            Label("macOS is keeping Downpour away from \(browser.name)", systemImage: "hand.raised.fill").foregroundStyle(Palette.lightningText).fontWeight(.medium)
            Text("In System Settings, under Privacy & Security > Files & Folders, find Downpour and turn on \(browser.name).").fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open System Settings") { if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") { NSWorkspace.shared.open(u) } }
                Button("Try again") { link.problems = Browsers.register() }
            }
        }
    }

    /// Two ways to the same place: dragging, and the location for those who can't or don't want to.
    private func item(_ file: URL, _ icon: NSImage, _ name: String) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) { Image(nsImage: icon).resizable().frame(width: 44, height: 44); Text(name) }
                .padding(.leading, 8).padding(.trailing, 16).padding(.vertical, 5)
                .background(Palette.sky, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay { DragHandle(file: file, icon: icon) }
                .accessibilityElement(children: .ignore).accessibilityLabel(name)
            CopyButton(title: "Copy its location", text: file.path)
        }
    }

    private func note(_ text: String) -> some View { Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }

    private func step<C: View>(_ n: Int, _ title: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(n)").font(.numerals(20)).foregroundStyle(Palette.water).frame(width: 14)
            VStack(alignment: .leading, spacing: 7) { Text(title); content() }
        }
    }

    private func open(_ page: String, in browser: Browsers.Browser, copying text: String? = nil) {
        guard let url = URL(string: page) else { return }
        Clipboard.put(text ?? page)
        NSWorkspace.shared.open([url], withApplicationAt: browser.app, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// Lies over what it lets people drag into another app. Before macOS 15, SwiftUI's own way doesn't get the first press on a window that
/// isn't in use, because that only wakes the window up. Here the browser is in use, so everybody would have to drag twice.
struct DragHandle: NSViewRepresentable {
    let file: URL
    let icon: NSImage

    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) { view.file = file; view.icon = icon }

    final class Handle: NSView, NSDraggingSource {
        var file: URL?, icon: NSImage?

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

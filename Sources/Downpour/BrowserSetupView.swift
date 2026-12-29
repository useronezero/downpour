import DownpourCore
import SwiftUI

struct BrowserSetupView: View {
    let link: BrowserLink
    let close: () -> Void
    @State private var id = Browsers.installed.first?.id
    private let installed = Browsers.installed

    private var browser: Browsers.Browser? { installed.first { $0.id == id } }
    private var needsNewAddOn: Bool { browser.map { link.needNewAddOn.contains($0.name) } ?? false }
    private var isStray: Bool { browser.map { link.strayNames.contains($0.name) } ?? false }
    private var isConnected: Bool { browser.map { b in link.names.contains(b.name) || link.names.contains(b.app.deletingPathExtension().lastPathComponent) } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let browser {
                Text("Add the Downpour extension once, and every download in that browser comes here.").fixedSize(horizontal: false, vertical: true)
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
                        Label("\(browser.name) still has the add-on from another version of Downpour. Drag the new one there.", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(Palette.lightning).fixedSize(horizontal: false, vertical: true)
                    } else if isStray {
                        Label("\(browser.name) uses a copy of the extension that gets no updates. Click Remove on its card there, then drag this folder onto the page.", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(Palette.lightning).fixedSize(horizontal: false, vertical: true)
                    } else if isConnected {
                        Label("Connected to \(browser.name)", systemImage: "checkmark.circle.fill").foregroundStyle(Palette.water)
                    } else {
                        ProgressView().controlSize(.small)
                        Text("Waiting for \(browser.name)").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isConnected { Button("Done", action: close).primary() }
                    else { Button("Later", action: close).keyboardShortcut(.cancelAction) }
                }
                Text("If you use another download manager’s extension, turn it off. Otherwise both will grab the same downloads.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Downpour works with Chrome, Brave, Edge, Arc, Vivaldi, Opera and other browsers like them. Install one of them to have downloads taken over automatically.").fixedSize(horizontal: false, vertical: true)
                Text("From Safari, drag links onto the Downpour window or its drop target (Window > Drop target).").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack { Spacer(); Button("Close", action: close).primary() }
            }
        }
        .padding(24)
        .frame(width: 470)
        .tint(Palette.water)
        .onAppear { if let old = installed.first(where: { link.needNewAddOn.contains($0.name) || link.strayNames.contains($0.name) }) { id = old.id } }
    }

    @ViewBuilder private func chromium(_ browser: Browsers.Browser) -> some View {
        step(1, "Open the extensions page") {
            Button("Open in \(browser.name)") { open("chrome://extensions", in: browser) }
            Text("If it doesn’t open, paste the address. It has been copied for you.").font(.callout).foregroundStyle(.secondary)
        }
        step(2, "Turn on Developer mode, \(browser.name == "Edge" ? "on the left" : "at the top right") of that page") {}
        step(3, "Drag this folder onto the page") {
            item(Browsers.extensionFolder, NSWorkspace.shared.icon(for: .folder), "Downpour extension")
            Text("Or click Load unpacked there, and drag it into the window that opens.").font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func firefox(_ browser: Browsers.Browser) -> some View {
        if !Browsers.hasSignedAddOn {
            step(1, "Allow add-ons that Mozilla hasn’t signed") {
                Button("Open settings in \(browser.name)") { open("about:config", in: browser, copying: "xpinstall.signatures.required") }
                Text("Search for xpinstall.signatures.required, which has been copied for you, and double-click it so that it says false.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        step(Browsers.hasSignedAddOn ? 1 : 2, "Drag this onto a \(browser.name) window, and click Add") {
            item(Browsers.addOn, NSWorkspace.shared.icon(forFile: Browsers.addOn.path), "Downpour for Firefox")
        }
    }

    /// Newer versions of macOS can keep apps out of a browser's folder. Only the user can change that.
    private func blocked(_ browser: Browsers.Browser) -> some View {
        Panel {
            Label("macOS is keeping Downpour away from \(browser.name)", systemImage: "hand.raised.fill").foregroundStyle(Palette.lightning).fontWeight(.medium)
            Text("In System Settings, under Privacy & Security > Files & Folders, find Downpour and turn on \(browser.name).").fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open System Settings") { if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") { NSWorkspace.shared.open(u) } }
                Button("Try again") { link.problems = Browsers.register() }
            }
        }
    }

    private func item(_ file: URL, _ icon: NSImage, _ name: String) -> some View {
        HStack(spacing: 14) {
            Image(nsImage: icon).resizable().frame(width: 56, height: 56)
                .onDrag { NSItemProvider(contentsOf: file) ?? NSItemProvider() }
                .accessibilityLabel(name)
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }.controlSize(.small)
            }
        }
    }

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

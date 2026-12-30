import AppKit
import DownpourCore
import SwiftUI
import UniformTypeIdentifiers

/// What is in the window for adding links, and what could become of it. No server hears of a link before the user says that they want it.
@MainActor @Observable
final class AddModel {
    var text = "" { didSet { if text != oldValue { understand() } } }
    private(set) var links: [Links.Copied] = []
    private(set) var obstacles: [Links.Obstacle] = []
    /// There is probably a link on the clipboard, but macOS would first ask whether Downpour may look. So the user has to paste it.
    private(set) var isLinkWaiting = false
    /// Nobody wants to hear what is wrong while they are still typing.
    var isDoneTyping = false

    @ObservationIgnored private let center: DownloadCenter
    /// What has been put into the field for the user, and the links that it is about. Those know more than their addresses say.
    @ObservationIgnored private var given: (text: String, links: [Links.Copied]) = ("", [])
    @ObservationIgnored private var seen: Int?

    init(_ center: DownloadCenter) { self.center = center }

    /// Whether it is still what was on the clipboard when the window looked.
    var isFromClipboard: Bool { !text.isEmpty && text == given.text }

    private func understand() {
        let known = Dictionary(given.links.map { ($0.url, $0) }) { first, _ in first }
        links = isFromClipboard ? given.links : Links.entered(text).filter { !$0.isMagnet || center.desk.isOpen }.map { known[$0] ?? .init(url: $0) }
        obstacles = isFromClipboard ? [] : Links.obstacles(in: text, desk: center.desk)
        isDoneTyping = false
    }

    /// Looks at what was copied last, whenever the window opens or is used again. Whatever the user has written there stays.
    func look() {
        // They may have set up a link service in the meantime.
        if !obstacles.isEmpty { let was = isDoneTyping; understand(); isDoneTyping = was }
        guard text.isEmpty || isFromClipboard, seen != Clipboard.count else { return }
        seen = Clipboard.count
        let new = Clipboard.links(center, isAsked: true)
        if !new.isEmpty { put(new) }
        isLinkWaiting = false
        if !Clipboard.isOpen { Task { isLinkWaiting = await Clipboard.seemsToHaveLink(center) } }
    }

    private func put(_ new: [Links.Copied]) {
        given = (new.map(\.url.absoluteString).joined(separator: "\n"), new)
        text = given.text
    }

    // MARK: Pasting

    /// What to write for something that was pasted: the text itself, or if there is no link in it, those that are hidden in the piece of a web
    /// page that it comes from.
    func written(_ text: String?, _ html: Data?) -> String {
        let text = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let html, Links.entered(text).isEmpty else { return text }
        let hidden = Links.copied(text: nil, html: html, settings: center.settings, desk: center.desk, isAsked: true)
        if hidden.isEmpty { return text }
        given.links += hidden
        return hidden.map(\.url.absoluteString).joined(separator: "\n")
    }

    /// From the button for that. macOS hands it over without a question.
    func paste(_ items: [NSItemProvider]) {
        Task {
            var texts: [String] = [], html = Data()
            for item in items {
                if item.hasItemConformingToTypeIdentifier(UTType.html.identifier) {
                    html += await withCheckedContinuation { c in _ = item.loadDataRepresentation(forTypeIdentifier: UTType.html.identifier) { data, _ in c.resume(returning: data ?? Data()) } }
                }
                let text: String? = await withCheckedContinuation { c in
                    if item.canLoadObject(ofClass: String.self) { _ = item.loadObject(ofClass: String.self) { s, _ in c.resume(returning: s) } }
                    else if item.canLoadObject(ofClass: URL.self) { _ = item.loadObject(ofClass: URL.self) { url, _ in c.resume(returning: url?.absoluteString) } }
                    else { c.resume(returning: nil) }
                }
                if let text { texts.append(text) }
            }
            paste(texts.joined(separator: "\n"), html)
        }
    }

    func paste(_ text: String?, _ html: Data?) {
        self.text = written(text, html)
        isDoneTyping = true
    }

    // MARK: Words

    /// What it is, as far as the address says.
    var title: String { links.count == 1 ? links[0].name : "\(links.count) links" }
    var detail: String {
        guard links.count == 1 else { return links.names }
        return isClear ? links.origin(center.desk) : "Downpour finds out what is there"
    }
    /// Whether the address says that there is something to download, and doesn't look like that of a page.
    private var isClear: Bool { isFromClipboard || Links.isDownload(links[0].url, settings: center.settings, desk: center.desk) }
    var button: String { links.count > 1 ? "Choose from \(links.count) links" : "Download" }

    var trouble: String? {
        guard let first = obstacles.first else { return nil }
        if links.isEmpty { return first.message }
        return (obstacles.count == 1 ? "One more can’t be used. " : "\(obstacles.count) more can’t be used. ") + first.message
    }
    var needsService: Bool { obstacles.contains(.needsService) }
}

extension Links.Obstacle {
    var message: String {
        switch self {
        case .noLink: "There is no link in this. One looks like this: https://example.com/rain.zip"
        case .scheme(let kind): "Downpour can’t download from links that begin with “\(kind):”."
        case .insideBrowser: "This link only works inside your browser. If it is a video, play it there and use the Download button on it."
        case .onThisMac: "This file is on your Mac already."
        case .needsService: "Torrents need a link service, such as Real-Debrid or TorBox."
        case .tooMany: "That would be more than 10,000 links. Make the range smaller."
        }
    }
}

/// Asks what to download. A link that has been copied is there already, so that Return is all it takes.
struct AddLinksView: View {
    @Bindable var model: AddModel
    let center: DownloadCenter
    let windows: WindowManager
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What would you like to download?").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            HStack(alignment: .top, spacing: 8) {
                LinkField(model: model, go: go)
                if !asksToPaste { PasteButton(supportedContentTypes: Self.pasted) { model.paste($0) }.labelStyle(.iconOnly).padding(.top, 3) }
            }
            Group {
                if asksToPaste { waiting } else if !model.links.isEmpty { found } else if model.isDoneTyping, let trouble = model.trouble { wrong(trouble) } else { hint }
            }
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            if !model.links.isEmpty, model.isDoneTyping, let trouble = model.trouble { wrong(trouble) }
            HStack(spacing: 10) {
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Spacer()
                if model.links.count > 1 { Button("Download all") { close(); center.download(center.add(model.links.map(\.offer))); windows.showMain() } }
                Button(model.button, action: go).primary().disabled(model.links.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 500)
        .tint(Palette.water)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: asksToPaste)
        .task(id: model.text) {
            guard !model.isDoneTyping else { return }
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { model.isDoneTyping = true }
        }
        .onChange(of: model.isDoneTyping ? model.trouble : nil) { _, trouble in if let trouble { AccessibilityNotification.Announcement(trouble).post() } }
    }

    private static let pasted: [UTType] = [.html, .plainText, .url]
    private var asksToPaste: Bool { model.isLinkWaiting && model.text.isEmpty }

    private func go() {
        guard !model.links.isEmpty else { return model.isDoneTyping = !model.text.isEmpty }
        close()
        windows.add(model.links, title: model.isFromClipboard ? "Copied links" : nil)
    }

    // MARK: Below the field

    private var found: some View {
        HStack(spacing: 12) {
            CopiedIcons(links: model.links, size: 32).frame(width: 38, height: 36, alignment: .bottomLeading)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(model.title)
                HStack(spacing: 14) {
                    Text(model.detail).lineLimit(1).truncationMode(.middle)
                    if model.isFromClipboard { Label("From your clipboard", systemImage: "doc.on.clipboard").labelStyle(Near()).fixedSize() }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
    /// Symbol and words as near to each other as the letters are.
    private struct Near: LabelStyle { func makeBody(configuration: Configuration) -> some View { HStack(spacing: 4) { configuration.icon.imageScale(.small); configuration.title } } }

    private var waiting: some View {
        Panel {
            HStack {
                Text("Paste the link you’ve copied").fontWeight(.medium)
                Spacer()
                PasteButton(supportedContentTypes: Self.pasted) { model.paste($0) }
            }
        }
    }

    private func wrong(_ trouble: String) -> some View {
        HStack {
            Label(trouble, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Palette.lightningText).fixedSize(horizontal: false, vertical: true)
            if model.needsService { Spacer(minLength: 8); Button("Link services…") { windows.showSettings(.links) }.fixedSize() }
        }
    }

    private var hint: some View {
        Text(verbatim: "You can paste several at once. A numbered series goes like this:\nhttps://example.com/photo[01-20].jpg").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - The field

/// One line for one link, however long that is, and room for many. AppKit's own text view, because Return has to press the button here instead of
/// beginning a new line, and what is pasted next to a link goes on a line of its own.
private struct LinkField: View {
    let model: AddModel
    let go: () -> Void
    @State private var hasKeyboard = false
    @Environment(\.controlActiveState) private var state

    private static let line = ceil(NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 13))), margin = NSSize(width: 3, height: 5)

    var body: some View {
        let lines = min(8, model.text.reduce(1) { $1.isNewline ? $0 + 1 : $0 }), shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Field(model: model, go: go, hasKeyboard: $hasKeyboard)
            .frame(height: Self.line * Double(lines) + Self.margin.height * 2)
            .overlay(alignment: .topLeading) {
                if model.text.isEmpty { Text("Paste or type a link").foregroundStyle(.tertiary).padding(.leading, Self.margin.width + 5).padding(.top, Self.margin.height).allowsHitTesting(false).accessibilityHidden(true) }
            }
            .background(Color(nsColor: .textBackgroundColor), in: shape).clipShape(shape)
            .overlay { shape.strokeBorder(.separator) }
            .overlay { if hasKeyboard, state != .inactive { shape.inset(by: -2).strokeBorder(Palette.water.opacity(0.55), lineWidth: 3).allowsHitTesting(false) } }
    }

    struct Field: NSViewRepresentable {
        let model: AddModel
        let go: () -> Void
        @Binding var hasKeyboard: Bool

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeNSView(context: Context) -> NSScrollView {
            let view = Editor(usingTextLayoutManager: false), scroll = NSScrollView(), endless = CGFloat.greatestFiniteMagnitude
            view.model = model
            view.onKeyboard = { [weak coordinator = context.coordinator] has in DispatchQueue.main.async { MainActor.assumeIsolated { coordinator?.parent.hasKeyboard = has } } }
            view.delegate = context.coordinator
            view.string = model.text
            view.font = .systemFont(ofSize: 13)
            view.textColor = .textColor
            view.isRichText = false
            view.allowsUndo = true
            view.drawsBackground = false
            view.textContainerInset = LinkField.margin
            // An address is to stay as it was written.
            view.isAutomaticQuoteSubstitutionEnabled = false; view.isAutomaticDashSubstitutionEnabled = false; view.isAutomaticTextReplacementEnabled = false
            view.isAutomaticSpellingCorrectionEnabled = false; view.isContinuousSpellCheckingEnabled = false; view.isAutomaticLinkDetectionEnabled = false
            // Lines are as long as what is in them.
            view.isHorizontallyResizable = true
            view.maxSize = NSSize(width: endless, height: endless)
            view.autoresizingMask = [.width, .height]
            view.textContainer?.widthTracksTextView = false
            view.textContainer?.size = NSSize(width: endless, height: endless)
            view.setAccessibilityLabel("Links")
            view.setAccessibilityPlaceholderValue("Paste or type a link")
            scroll.documentView = view
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            return scroll
        }

        func updateNSView(_ scroll: NSScrollView, context: Context) {
            context.coordinator.parent = self
            guard let view = scroll.documentView as? Editor, view.string != model.text else { return }
            view.string = model.text
            // So that typing or pasting another one replaces it.
            view.selectAll(nil)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        fileprivate var parent: Field
        fileprivate init(_ parent: Field) { self.parent = parent }

        func textDidChange(_ notification: Notification) { if let view = notification.object as? NSTextView { parent.model.text = view.string } }

        func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            // With Shift, it begins a new line, as wherever else Return sends off what is there.
            case #selector(NSResponder.insertNewline(_:)): if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { view.insertNewlineIgnoringFieldEditor(nil) } else { parent.go() }
            case #selector(NSResponder.insertTab(_:)): view.window?.selectNextKeyView(nil)
            case #selector(NSResponder.insertBacktab(_:)): view.window?.selectPreviousKeyView(nil)
            case #selector(NSResponder.cancelOperation(_:)): view.window?.performClose(nil)
            default: return false
            }
            return true
        }
    }

    final class Editor: NSTextView {
        fileprivate weak var model: AddModel?
        fileprivate var onKeyboard: (Bool) -> Void = { _ in }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window?.makeFirstResponder(self) == true { selectAll(nil) }
        }
        override func becomeFirstResponder() -> Bool { let does = super.becomeFirstResponder(); if does { onKeyboard(true) }; return does }
        override func resignFirstResponder() -> Bool { let does = super.resignFirstResponder(); if does { onKeyboard(false) }; return does }

        override func paste(_ sender: Any?) {
            guard let model else { return super.paste(sender) }
            let (text, html) = Clipboard.paste()
            var new = model.written(text, html)
            guard !new.isEmpty else { return }
            // Two links in a row would be none.
            if !Links.entered(new).isEmpty {
                let all = string as NSString, place = selectedRange(), isBreak = { (n: Int) in n < 0 || n >= all.length || Character(UnicodeScalar(all.character(at: n)) ?? " ").isWhitespace }
                if !isBreak(place.location - 1) { new = "\n" + new }
                if !isBreak(place.location + place.length) { new += "\n" }
            }
            insertText(new, replacementRange: selectedRange())
            model.isDoneTyping = true
        }
    }
}

import AppKit
import DownpourCore
import SwiftUI

/// What was found, one below the other, or as a grid of pictures. This is a table of AppKit's own: with a few thousand
/// rows it scrolls several times faster than SwiftUI's lists, and it can keep what the user is looking at in its place
/// while more is added above.
struct FindsTable: NSViewRepresentable {
    let model: FinderModel

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = Table(model)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? Table)?.show(model.lines, .init(kind: model.kind, words: model.words))
    }

    /// What the user has asked to see. When that changes, the list starts from the top.
    struct Filter: Equatable { var kind: FinderModel.Kind?; var words: String }

    final class Table: NSTableView, NSTableViewDataSource, NSTableViewDelegate {
        private let model: FinderModel
        private var lines: [FinderModel.Line] = []
        private var filter = Filter(kind: nil, words: "")

        init(_ model: FinderModel) {
            self.model = model
            super.init(frame: .zero)
            addTableColumn(NSTableColumn(identifier: .init("find")))
            headerView = nil
            style = .plain
            intercellSpacing = .zero
            selectionHighlightStyle = .none
            columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            dataSource = self
            delegate = self
            setAccessibilityLabel("What was found")
            model.takeKeyboard = { [weak self] in self?.window?.makeFirstResponder(self) }
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            let columns = FindLine.columns(in: size.width)
            // Not from inside a layout pass, which this could be.
            if columns != model.columns { DispatchQueue.main.async { [model] in model.columns = columns } }
        }

        // MARK: Showing

        func show(_ new: [FinderModel.Line], _ wanted: Filter) {
            guard new != lines || wanted != filter else { return }
            let isOther = wanted != filter, old = lines, was = old.map(\.first), now = new.map(\.first), before = Set(was), after = Set(now)
            // The line that must not move: the one under the pointer, or else the first in view. If it goes, the next one.
            let view = visibleRect, pointer = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }, isPointing = pointer.map { view.contains($0) && row(at: $0) >= 0 } == true
            let start = isPointing ? row(at: pointer!) : rows(in: view).location
            let fixed = old.indices.contains(start) && !isOther ? (start..<old.count).lazy.compactMap { n in now.firstIndex(of: was[n]).map { (old: n, new: $0) } }.first : nil
            let isAbove = fixed.map { !was[..<$0.old].elementsEqual(now[..<$0.new]) } == true
            (lines, filter) = (new, wanted)
            if isOther { reloadData() } else {
                // What happens in view is shown happening, but it is over before there can be more. What happens above
                // it isn't shown.
                let motion: NSTableView.AnimationOptions = isAbove || old.isEmpty ? [] : .effectFade
                NSAnimationContext.beginGrouping()
                NSAnimationContext.current.duration = 0.18
                beginUpdates()
                removeRows(at: IndexSet(was.indices.filter { !after.contains(was[$0]) }), withAnimation: motion)
                insertRows(at: IndexSet(now.indices.filter { !before.contains(now[$0]) }), withAnimation: motion)
                endUpdates()
                NSAnimationContext.endGrouping()
                // A line of pictures goes by the first, and can have got others.
                enumerateAvailableRowViews { [model] row, n in
                    if let v = row.view(atColumn: 0) as? NSHostingView<FindLine>, new.indices.contains(n), v.rootView.line != new[n] { v.rootView = FindLine(line: new[n], model: model) }
                }
            }
            // Tables only guess how high the lines are that have never been in view. They would correct that later on, and
            // move what is in view by a little. Once they have been asked about every line, they know.
            for n in new.indices { _ = rect(ofRow: n) }
            guard let clip = enclosingScrollView?.contentView else { return }
            if isOther { clip.scroll(to: .zero) }
            else if let fixed, isAbove, isPointing || view.minY > 0 { clip.scroll(to: NSPoint(x: 0, y: max(0, view.minY + Self.top(of: fixed.new, in: new) - Self.top(of: fixed.old, in: old)))) }
            enclosingScrollView?.reflectScrolledClipView(clip)
        }

        /// Where a line begins.
        static func top(of n: Int, in lines: [FinderModel.Line]) -> CGFloat { lines[..<n].reduce(0) { $0 + FindLine.height(of: $1) } }

        func numberOfRows(in tableView: NSTableView) -> Int { lines.count }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { FindLine.height(of: lines[row]) }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            let line = FindLine(line: lines[row], model: model), id = NSUserInterfaceItemIdentifier(line.sort)
            if let used = makeView(withIdentifier: id, owner: nil) as? NSHostingView<FindLine> { used.rootView = line; return used }
            let new = NSHostingView(rootView: line)
            new.sizingOptions = []
            new.identifier = id
            return new
        }

        // MARK: Keyboard

        override func keyDown(with event: NSEvent) {
            let columns = model.kind == .picture ? model.columns : 1
            switch event.specialKey {
            case .upArrow: move(by: -columns)
            case .downArrow: move(by: columns)
            case .leftArrow where columns > 1: move(by: -1)
            case .rightArrow where columns > 1: move(by: 1)
            case .home: move(by: -lines.count * columns, isLeap: true)
            case .end: move(by: lines.count * columns, isLeap: true)
            case .pageUp: move(by: -columns * max(1, rows(in: visibleRect).length - 1), isLeap: true)
            case .pageDown: move(by: columns * max(1, rows(in: visibleRect).length - 1), isLeap: true)
            default:
                guard event.modifierFlags.isDisjoint(with: [.command, .control]), let typed = event.characters, let c = typed.unicodeScalars.first else { return super.keyDown(with: event) }
                if typed == " " { model.tickCurrent() }
                else if CharacterSet.alphanumerics.contains(c) { model.startTyping(event) }
                else { super.keyDown(with: event) }
            }
        }

        private func move(by step: Int, isLeap: Bool = false) {
            model.move(by: step, isLeap: isLeap)
            if let current = model.current, let n = lines.firstIndex(where: { $0.holds(current) }) { scrollRowToVisible(n) }
        }

        /// "Select all" in the Edit menu.
        override func selectAll(_ sender: Any?) { model.tickAll() }
        override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }
    }
}

private extension FinderModel.Line {
    /// Tells lines apart. One of pictures goes by its first.
    var first: FinderModel.Line { if case .pictures(let ids) = self { .find(ids[0], .picture) } else { self } }
}

extension FinderModel.Line {
    func holds(_ id: Int) -> Bool { switch self { case .title: false; case .find(let n, _): n == id; case .pictures(let ids): ids.contains(id) } }
}

// MARK: - One line

struct FindLine: View {
    let line: FinderModel.Line
    let model: FinderModel

    private static let margin: CGFloat = 16, gap: CGFloat = 12

    static func columns(in width: CGFloat) -> Int { max(2, Int((width - margin * 2 + gap) / (126 + gap))) }
    static func height(of line: FinderModel.Line) -> CGFloat { switch line { case .title: 38; case .find: 56; case .pictures: 152 } }
    /// Lines of the same sort can take each other's place while scrolling.
    var sort: String { switch line { case .title: "title"; case .find: "find"; case .pictures: "pictures" } }

    var body: some View {
        switch line {
        case .title(let kind):
            Text(kind.title).font(.callout.weight(.medium)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(.horizontal, Self.margin).padding(.bottom, 6)
        case .find(let id, _): if let f = model.list[id] { FindRow(f: f, model: model) }
        case .pictures(let ids):
            HStack(spacing: Self.gap) {
                // By place rather than by picture, so that a line can be used again for others. The last line has the
                // same places as the rest.
                ForEach(0..<max(ids.count, model.columns), id: \.self) { n in if n < ids.count, let f = model.list[ids[n]] { FindTile(f: f, model: model) } else { Color.clear } }
            }
            .padding(.horizontal, Self.margin).padding(.top, 12)
        }
    }
}

private struct FindRow: View {
    let f: ContentFinder.Found
    let model: FinderModel
    /// The find that the pointer is on. While scrolling, this view is used for one after the other.
    @State private var hovered: Int?

    var body: some View {
        let isTicked = model.list.ticked.contains(f.id), choice = model.list.choice(for: f.id), d = model.download(of: f.id), caption = d?.record.note ?? FinderList.caption(of: f)
        HStack(spacing: 12) {
            Tick(name: f.name, isOn: Binding { isTicked } set: { model.setTicked(f.id, $0) })
            Thumbnail(f: f, model: model).id(Thumbnails.address(for: f)).frame(width: 64, height: 40)
            VStack(alignment: .leading, spacing: 3) {
                // Its download knows what it is really called.
                Text(f.needsTitle ? d?.record.name ?? f.name : f.name).font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                if d != nil || caption != nil {
                    HStack(spacing: 14) {
                        if let d { FindStatus(d: d, model: model).layoutPriority(1) }
                        if let caption { Text(caption) }
                    }
                    .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let choice, f.choices.count == 1 { Text(choice.label) }
            else if let choice {
                Menu {
                    Picker("Quality", selection: Binding { choice.id } set: { id in if let c = f.choices.first(where: { $0.id == id }) { model.choose(c, for: f.id) } }) {
                        ForEach(f.choices) { c in Text([c.label, c.size.map { Words.size($0) }].compactMap { $0 }.joined(separator: "   ")).tag(c.id) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                } label: {
                    HStack(spacing: 4) { Text(choice.label).font(.body.weight(.medium)); Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)) }
                        .foregroundStyle(Palette.waterText).padding(.vertical, 8).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().accessibilityLabel("Quality of \(f.name)")
            }
            Text(f.detail ?? choice?.detail ?? "").frame(width: 76, alignment: .trailing)
            Text(model.list.size(of: f.id).map { Words.size($0) } ?? "").frame(width: 60, alignment: .trailing)
            FindButton(f: f, model: model, d: d)
        }
        .font(.callout).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
        .padding(.leading, 16).padding(.trailing, 10).frame(maxHeight: .infinity)
        .background { Highlight(isChosen: isTicked, isHovered: hovered == f.id, isCurrent: model.showsCurrent && model.current == f.id).padding(.horizontal, 6).padding(.vertical, 1) }
        .contentShape(Rectangle())
        .modifier(FindActions(f: f, model: model, hovered: $hovered))
    }
}

/// A picture in the grid.
private struct FindTile: View {
    let f: ContentFinder.Found
    let model: FinderModel
    @State private var hovered: Int?

    var body: some View {
        let isTicked = model.list.ticked.contains(f.id), d = model.download(of: f.id)
        VStack(alignment: .leading, spacing: 5) {
            Thumbnail(f: f, model: model).id(Thumbnails.address(for: f))
                .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.water, lineWidth: isTicked ? 3 : 0) }
                .overlay(alignment: .topLeading) { Tick(name: f.name, isOn: Binding { isTicked } set: { model.setTicked(f.id, $0) }, isOnPicture: true).padding(7) }
                .overlay(alignment: .bottomTrailing) { if d.map({ $0.status == .finished }) ?? (hovered == f.id) { FindButton(f: f, model: model, d: d).background(.regularMaterial, in: Circle()).padding(5) } }
            VStack(alignment: .leading, spacing: 1) {
                Text(f.name).truncationMode(.middle)
                HStack {
                    if let d { FindStatus(d: d, model: model) } else if let detail = f.detail { Text(detail) }
                    if d != nil || f.detail != nil { Spacer(minLength: 0) }
                    Text(model.list.size(of: f.id).map { Words.size($0) } ?? " ")
                }
                .foregroundStyle(.secondary).monospacedDigit()
            }
            .font(.caption).lineLimit(1)
        }
        .padding(4)
        .background { if model.showsCurrent, model.current == f.id { RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.water.opacity(0.2)) } }
        .padding(-4)
        .contentShape(Rectangle())
        .help(FinderList.caption(of: f) ?? f.name)
        .modifier(FindActions(f: f, model: model, hovered: $hovered))
    }
}

// MARK: - Pieces

/// What a find answers to, whatever it looks like.
private struct FindActions: ViewModifier {
    let f: ContentFinder.Found
    let model: FinderModel
    @Binding var hovered: Int?

    func body(content: Content) -> some View {
        content
            .onHover { hovered = $0 ? f.id : nil }
            .onTapGesture {
                let event = NSApp.currentEvent
                model.click(f.id, count: event?.clickCount ?? 1, shift: event?.modifierFlags.contains(.shift) == true)
            }
            .contextMenu {
                Button(model.download(of: f.id) == nil ? "Download" : "Download again") { model.download([f.id], .atOnce) }
                Button("Add to queue") { model.download([f.id], .later) }
                Divider()
                Button("Copy address") { Clipboard.put(f.url.absoluteString) }
                Button("Open the page it is on") { NSWorkspace.shared.open(f.page) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(f.name)
    }
}

/// Downloads this one at once. While it is on its way, its percentage says enough. A check mark means that it is here, and shows where.
private struct FindButton: View {
    let f: ContentFinder.Found
    let model: FinderModel
    let d: Download?

    var body: some View {
        if let d, d.status != .finished { Color.clear.frame(width: 28, height: 28) }
        else if let d { IconButton(symbol: "checkmark", title: "Show in Finder") { model.showInFinder(d) }.accessibilityLabel("Show \(f.name) in Finder") }
        else { IconButton(symbol: "arrow.down", title: "Download this one") { model.download([f.id], .atOnce) }.accessibilityLabel("Download \(f.name) now") }
    }
}

/// How far a download is that came from here. A click opens its window, which says more.
private struct FindStatus: View {
    let d: Download
    let model: FinderModel

    var body: some View {
        Button(Words.status(d)) { model.showProgress(d) }.buttonStyle(.plain).foregroundStyle(d.ink)
            .help(Words.problem(d) ?? "Show this download")
    }
}

/// Behind a line that is chosen, that the pointer is on, or that the keyboard is at. The main window has it, too.
struct Highlight: View {
    var isChosen = false, isHovered = false, isCurrent = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        // So faint a colour isn't enough for people who have asked macOS for more contrast.
        let hasEdge = isChosen && contrast == .increased
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(isChosen ? AnyShapeStyle(Palette.water.opacity(0.1)) : isHovered ? AnyShapeStyle(.quaternary.opacity(0.5)) : AnyShapeStyle(.clear))
            .strokeBorder(Palette.water.opacity(isCurrent || hasEdge ? 0.7 : 0), lineWidth: isCurrent ? 2 : 1)
    }
}

/// Drawn here, because a grid full of real check boxes takes too long to scroll.
private struct Tick: View {
    let name: String
    @Binding var isOn: Bool
    var isOnPicture = false

    var body: some View {
        Button { isOn.toggle() } label: {
            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                .fill(isOn ? AnyShapeStyle(Palette.deep) : isOnPicture ? AnyShapeStyle(.white.opacity(0.75)) : AnyShapeStyle(.background))
                .strokeBorder(isOn ? AnyShapeStyle(.clear) : isOnPicture ? AnyShapeStyle(.black.opacity(0.3)) : AnyShapeStyle(.secondary), lineWidth: 1)
                .overlay { if isOn { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white) } }
                .frame(width: 16, height: 16).padding(6).contentShape(Rectangle())
        }
        .buttonStyle(.plain).padding(-6)
        .accessibilityRepresentation { Toggle("Download \(name)", isOn: $isOn) }
    }
}

/// A small picture of it, or else the icon it will have in Finder. It goes by its address: in another search, the same number is
/// another find.
private struct Thumbnail: View {
    let f: ContentFinder.Found
    let model: FinderModel
    @State private var image: NSImage?

    init(f: ContentFinder.Found, model: FinderModel) {
        self.f = f; self.model = model
        _image = State(initialValue: Thumbnails.address(for: f).flatMap { model.cache.object(forKey: $0 as NSURL) })
    }

    var body: some View {
        Group {
            if let image, image.size.width < 130, image.size.height < 100 {
                // A logo or a button. Making it larger or cutting pieces off would do it no good.
                Palette.sky.overlay { Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: image.size.width, maxHeight: image.size.height).padding(4) }
            }
            else if let image { Color.clear.overlay { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }.background(Palette.sky) }
            else if f.kind == .picture { Palette.sky.overlay { Image(systemName: "photo").foregroundStyle(Palette.rain) } }
            else { Image(nsImage: IconCache.icon(for: f.name)).resizable().aspectRatio(contentMode: .fit).frame(width: 34, height: 34).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .accessibilityHidden(true)
        .task(id: Thumbnails.address(for: f)) {
            guard image == nil, let address = Thumbnails.address(for: f), let small = await model.thumbnails?.picture(of: f, side: 360) else { return }
            let new = NSImage(cgImage: small, size: .zero)
            model.cache.setObject(new, forKey: address as NSURL, cost: small.bytesPerRow * small.height)
            image = new
        }
    }
}

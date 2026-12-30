import AppKit
import SwiftUI

/// A list to choose from. A click anywhere on a line ticks it, and with Shift it does the same to all lines since the last one. What marks a
/// line is the selection that macOS has in every list, with all that belongs to it: the arrow keys move it, Shift makes it longer, and Space
/// ticks what is marked. A table of AppKit's own, because that stays quick with thousands of lines.
struct TickTable<Row: Identifiable>: NSViewRepresentable {
    struct Column {
        let title: String, width: CGFloat
        /// Where a text that is too long is cut. Addresses and names have something to say at both ends.
        var cut = NSLineBreakMode.byTruncatingMiddle
        var icon: ((Row) -> NSImage)?
        let text: (Row) -> String
    }

    let rows: [Row]
    @Binding var ticked: Set<Row.ID>
    /// The first says what a line is called.
    let columns: [Column]
    var help: (Row) -> String = { _ in "" }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = TickingTable(columns.map { ($0.title, $0.width, $0.cut, $0.icon != nil) })
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let rows = rows, columns = columns, binding = $ticked, now = ticked, help = help
        (scroll.documentView as? TickingTable)?.show(rows.map { AnyHashable($0.id) }, .init(
            text: { columns[$1].text(rows[$0]) }, icon: { columns[$1].icon?(rows[$0]) }, help: { help(rows[$0]) }, isTicked: { now.contains(rows[$0].id) },
            tick: { lines, on in let ids = lines.map { rows[$0].id }; if on { binding.wrappedValue.formUnion(ids) } else { binding.wrappedValue.subtract(ids) } }))
    }
}

final class TickingTable: NSTableView, NSTableViewDataSource, NSTableViewDelegate {
    /// What there is to say about a line, asked for by its number and that of the column.
    struct Contents {
        var text: (Int, Int) -> String = { _, _ in "" }, icon: (Int, Int) -> NSImage? = { _, _ in nil }, help: (Int) -> String = { _ in "" }
        var isTicked: (Int) -> Bool = { _ in false }, tick: (IndexSet, Bool) -> Void = { _, _ in }
    }
    private var ids: [AnyHashable] = [], contents = Contents()
    private let looks: [(title: String, width: CGFloat, cut: NSLineBreakMode, hasIcon: Bool)]

    init(_ columns: [(title: String, width: CGFloat, cut: NSLineBreakMode, hasIcon: Bool)]) {
        looks = columns
        super.init(frame: .zero)
        let box = NSTableColumn(identifier: .init("box"))
        (box.title, box.minWidth, box.maxWidth, box.width, box.resizingMask) = ("", 20, 20, 20, [])
        addTableColumn(box)
        for (n, c) in columns.enumerated() {
            let column = NSTableColumn(identifier: .init("\(n)"))
            (column.title, column.minWidth, column.width) = (c.title, min(60, c.width), c.width)
            addTableColumn(column)
        }
        style = .inset
        rowHeight = 24
        usesAlternatingRowBackgroundColors = true
        allowsMultipleSelection = true
        columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        dataSource = self
        delegate = self
    }
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Not from somebody who is writing something.
        if let window, !(window.firstResponder is NSText) { window.makeFirstResponder(self) }
    }

    /// The columns share whatever room there is.
    override func resize(withOldSuperviewSize oldSize: NSSize) { super.resize(withOldSuperviewSize: oldSize); sizeToFit() }

    func show(_ new: [AnyHashable], _ contents: Contents) {
        let old = ids
        (ids, self.contents) = (new, contents)
        // While a website is being looked through, more comes at the end, and nothing else happens.
        if new != old, !old.isEmpty, new.starts(with: old) { noteNumberOfRowsChanged() }
        else if new != old {
            let marked = Set(selectedRowIndexes.map { old[$0] })
            reloadData()
            selectRowIndexes(IndexSet(new.indices.filter { marked.contains(new[$0]) }), byExtendingSelection: false)
        }
        enumerateAvailableRowViews { line, n in
            for c in 0..<self.numberOfColumns where new.indices.contains(n) { if let cell = line.view(atColumn: c) as? NSView { self.fill(cell, c, n) } }
        }
    }

    // MARK: Ticking

    override func mouseDown(with event: NSEvent) {
        let place = convert(event.locationInWindow, from: nil), n = row(at: place), flags = event.modifierFlags
        guard ids.indices.contains(n) else { return super.mouseDown(with: event) }
        // The box of a line that is marked together with others stands for all of them.
        if column(at: place) == 0, selectedRowIndexes.count > 1, selectedRowIndexes.contains(n), flags.isDisjoint(with: [.shift, .command]) { return contents.tick(selectedRowIndexes, !contents.isTicked(n)) }
        // This comes back when the button is up again, and macOS has marked what there is to mark.
        super.mouseDown(with: event)
        guard event.clickCount == 1 else { return }
        let marked = selectedRowIndexes
        if marked.count > 1, marked.contains(n), !flags.contains(.command), let first = marked.first, let last = marked.last {
            // With Shift, the line at the other end is the one that was clicked before. Without it, the mark was drawn over all of them from here.
            contents.tick(marked, flags.contains(.shift) ? contents.isTicked(n == first ? last : first) : !contents.isTicked(n))
        } else { contents.tick([n], !contents.isTicked(n)) }
    }

    override func keyDown(with event: NSEvent) {
        if event.characters == " ", !selectedRowIndexes.isEmpty { contents.tick(selectedRowIndexes, !selectedRowIndexes.allSatisfy(contents.isTicked)) } else { super.keyDown(with: event) }
    }

    /// The same in the Edit menu as on the button below the list.
    override func selectAll(_ sender: Any?) { super.selectAll(sender); contents.tick(IndexSet(ids.indices), true) }

    #if DEBUG
    /// For the test that presses its keys and clicks on it.
    func showsTick(_ n: Int) -> Bool { (view(atColumn: 0, row: n, makeIfNecessary: true) as? BoxCell)?.box.rootView.isOn == true }
    #endif

    // MARK: Lines

    func numberOfRows(in tableView: NSTableView) -> Int { ids.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { Line() }
    /// Typing the beginning of a name goes there.
    func tableView(_ tableView: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? { column === tableColumns[1] ? contents.text(row, 0) : nil }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, let c = tableColumns.firstIndex(of: column), ids.indices.contains(row) else { return nil }
        let cell = makeView(withIdentifier: column.identifier, owner: nil) ?? (c == 0 ? BoxCell() : TextCell(looks[c - 1].cut, isFirst: c == 1, hasIcon: looks[c - 1].hasIcon))
        cell.identifier = column.identifier
        fill(cell, c, row)
        return cell
    }

    private func fill(_ cell: NSView, _ c: Int, _ n: Int) {
        if let cell = cell as? BoxCell {
            let isOn = contents.isTicked(n)
            // For those who press the box without a mouse.
            cell.box.rootView = Box(name: contents.text(n, 0), isOn: isOn) { [weak self] in if let self { contents.tick(selectedRowIndexes.contains(n) ? selectedRowIndexes : [n], !isOn) } }
        } else if let cell = cell as? TextCell {
            let text = contents.text(n, c - 1)
            if cell.textField?.stringValue != text { cell.textField?.stringValue = text }
            cell.imageView?.image = contents.icon(n, c - 1)
            cell.toolTip = c == 1 ? contents.help(n) : text
        }
    }

    private struct Box: View {
        let name: String, isOn: Bool
        let press: () -> Void
        var body: some View { Toggle("Download \(name)", isOn: Binding { isOn } set: { _ in press() }).toggleStyle(.checkbox).labelsHidden().tint(Palette.water) }
    }
    private final class BoxCell: NSTableCellView {
        let box = NSHostingView(rootView: Box(name: "", isOn: false) {})
        init() {
            super.init(frame: .zero)
            box.sizingOptions = []
            box.autoresizingMask = [.width, .height]
            addSubview(box)
        }
        required init?(coder: NSCoder) { nil }
        /// The whole line answers to a click, and so the box doesn't by itself.
        override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).map { _ in self } }
    }

    private final class TextCell: NSTableCellView {
        /// Draws by itself, and not with a view inside, which would be twice in a picture of the window.
        private final class Label: NSTextField { override func draw(_ dirtyRect: NSRect) { super.draw(dirtyRect) } }
        init(_ cut: NSLineBreakMode, isFirst: Bool, hasIcon: Bool) {
            super.init(frame: .zero)
            let label = Label(labelWithString: ""), picture = hasIcon ? NSImageView() : nil
            label.lineBreakMode = cut
            label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            label.textColor = isFirst ? .labelColor : .secondaryLabelColor
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            (textField, imageView) = (label, picture)
            for v in [label, picture].compactMap({ $0 as NSView? }) { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v); v.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true }
            if let picture { NSLayoutConstraint.activate([picture.leadingAnchor.constraint(equalTo: leadingAnchor), picture.widthAnchor.constraint(equalToConstant: 16), picture.heightAnchor.constraint(equalToConstant: 16)]) }
            NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: picture?.trailingAnchor ?? leadingAnchor, constant: hasIcon ? 6 : 0), label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor)])
        }
        required init?(coder: NSCoder) { nil }
    }

    /// Marked in the colour of the app, and so faintly that the text can stay as it is.
    private final class Line: NSTableRowView {
        override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
        override func drawSelection(in dirtyRect: NSRect) {
            NSColor(Palette.water).withAlphaComponent(isEmphasized ? 0.26 : 0.15).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 10, dy: 0.5), xRadius: 5, yRadius: 5).fill()
        }
    }
}

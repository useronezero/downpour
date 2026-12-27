// Dresses up a mounted disk image: the picture behind the icons, and where they are.
// Usage: swift dmg.swift <mounted volume>
//
// Finder keeps a window's looks in a file called .DS_Store. Writing it directly, instead of steering Finder
// with a script, needs no permissions and works on a build server too.
import AppKit

let volume = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let size = NSSize(width: 640, height: 400)
let appSpot = (x: 170, y: 190), folderSpot = (x: 470, y: 190)

// MARK: - Picture

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func draw() {
    // Finder writes the names in black or white, depending on the Mac's appearance. Both are readable on this.
    NSGradient(colors: [color(0x6C92A2), color(0x5A8092)])!.draw(in: NSRect(origin: .zero, size: size), angle: -90)
    // The arrow is the app's mark on its side: rain, falling towards the Applications folder.
    let lengths: [CGFloat] = [0.38, 0.69, 1, 0.69, 0.38], pitch: CGFloat = 13, width: CGFloat = 8, reach: CGFloat = 76
    for (i, length) in lengths.enumerated() {
        let y = size.height - CGFloat(appSpot.y) + (CGFloat(i) - 2) * pitch - width / 2
        (i == 2 ? NSColor.white : color(0xD5F1F8, 0.85 - 0.12 * abs(CGFloat(i) - 2))).setFill()
        NSBezierPath(roundedRect: NSRect(x: size.width / 2 - reach / 2, y: y, width: reach * length, height: width), xRadius: width / 2, yRadius: width / 2).fill()
    }
    func write(_ text: String, _ font: NSFont, _ y: CGFloat, _ alpha: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        text.draw(in: NSRect(x: 40, y: y, width: size.width - 80, height: 40), withAttributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(alpha), .paragraphStyle: style])
    }
    write("Drag Downpour onto Applications", .systemFont(ofSize: 17, weight: .semibold), size.height - 64, 1)
    write("The first time you open it, macOS asks you to confirm.\nGo to System Settings > Privacy & Security and click Open Anyway.", .systemFont(ofSize: 12), 26, 0.94)
}

let picture = NSImage(size: size)
for scale in [1, 2] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    picture.addRepresentation(rep)
}
let folder = volume.appendingPathComponent(".background"), file = folder.appendingPathComponent("background.tiff")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
try picture.tiffRepresentation(using: .lzw, factor: 1)!.write(to: file)

// MARK: - Bytes

extension Data {
    mutating func add<T: FixedWidthInteger>(_ n: T) { Swift.withUnsafeBytes(of: n.bigEndian) { append(contentsOf: $0) } }
    mutating func add(_ s: String) { append(contentsOf: s.utf8) }
    mutating func pad(to n: Int) { append(Data(count: Swift.max(0, n - count))) }
}

/// The old way of pointing to a file, which Finder still reads for background pictures.
func alias(to file: URL, on volume: URL) throws -> Data {
    let name = volume.lastPathComponent, parent = file.deletingLastPathComponent()
    func info(_ u: URL) throws -> (id: UInt32, date: UInt32) {
        let a = try FileManager.default.attributesOfItem(atPath: u.path)
        return (UInt32(truncatingIfNeeded: (a[.systemFileNumber] as! NSNumber).uint64Value), UInt32((a[.creationDate] as! Date).timeIntervalSince1970 + 2_082_844_800))
    }
    let target = try info(file), folder = try info(parent), root = try info(volume)
    var d = Data()
    func fixed(_ s: String, _ n: Int) { d.append(UInt8(min(s.utf8.count, n - 1))); var b = Data(s.utf8.prefix(n - 1)); b.pad(to: n - 1); d.append(b) }
    func tag(_ kind: Int16, _ body: Data) { d.add(kind); d.add(Int16(body.count)); d.append(body); if body.count % 2 == 1 { d.append(0) } }
    func wide(_ s: String) -> Data { var b = Data(); b.add(UInt16(s.utf16.count)); s.utf16.forEach { b.add($0) }; return b }

    d.add(UInt32(0)); d.add(Int16(0)); d.add(Int16(2)) // length goes here at the end; version 2
    d.add(Int16(0))
    fixed(name, 28); d.add(root.date); d.add("H+"); d.add(Int16(5))
    d.add(folder.id); fixed(file.lastPathComponent, 64); d.add(target.id); d.add(target.date)
    d.append(Data(count: 8)); d.add(Int16(-1)); d.add(Int16(-1)); d.add(UInt32(0)); d.append(Data(count: 12))
    tag(0, Data(parent.lastPathComponent.utf8))
    var seconds = Data(); seconds.add(UInt64(root.date) << 16); tag(16, seconds)
    seconds = Data(); seconds.add(UInt64(target.date) << 16); tag(17, seconds)
    var ids = Data(); ids.add(folder.id); tag(1, ids)
    tag(2, Data("\(name):\(parent.lastPathComponent):\0\(file.lastPathComponent)".utf8))
    tag(14, wide(file.lastPathComponent)); tag(15, wide(name))
    tag(18, Data("/\(parent.lastPathComponent)/\(file.lastPathComponent)".utf8)); tag(19, Data(volume.path.utf8))
    d.add(Int16(-1)); d.add(Int16(0))
    withUnsafeBytes(of: Int16(d.count).bigEndian) { d.replaceSubrange(4..<6, with: $0) }
    return d
}

// MARK: - .DS_Store

struct Entry { var name: String; var code: String; var type: String; var value: Data }
func blob(_ d: Data) -> Data { var b = Data(); b.add(UInt32(d.count)); b.append(d); return b }
func plist(_ p: [String: Any]) throws -> Data { blob(try PropertyListSerialization.data(fromPropertyList: p, format: .binary, options: 0)) }
func spot(_ s: (x: Int, y: Int)) -> Data { var b = Data(); b.add(UInt32(s.x)); b.add(UInt32(s.y)); b.append(contentsOf: [255, 255, 255, 255, 255, 255, 0, 0]); return blob(b) }

var entries = [
    Entry(name: ".", code: "bwsp", type: "blob", value: try plist([
        "ShowStatusBar": false, "ShowToolbar": false, "ShowTabView": false, "ShowSidebar": false, "ShowPathbar": false, "ContainerShowSidebar": false,
        "WindowBounds": "{{240, 240}, {\(Int(size.width)), \(Int(size.height) + 28)}}"])),
    Entry(name: ".", code: "icvp", type: "blob", value: try plist([
        "viewOptionsVersion": 1, "arrangeBy": "none", "iconSize": 112.0, "textSize": 13.0, "labelOnBottom": true, "showIconPreview": true, "showItemInfo": false,
        "gridOffsetX": 0.0, "gridOffsetY": 0.0, "gridSpacing": 100.0, "scrollPositionX": 0.0, "scrollPositionY": 0.0,
        "backgroundType": 2, "backgroundColorRed": 0.39, "backgroundColorGreen": 0.54, "backgroundColorBlue": 0.61, "backgroundImageAlias": try alias(to: file, on: volume)])),
    Entry(name: ".", code: "pBBk", type: "blob", value: blob(try file.bookmarkData())),
    Entry(name: ".", code: "vSrn", type: "long", value: { var b = Data(); b.add(UInt32(1)); return b }()),
    Entry(name: ".background", code: "Iloc", type: "blob", value: spot((x: 320, y: 700))),
    Entry(name: "Applications", code: "Iloc", type: "blob", value: spot(folderSpot)),
    Entry(name: "Downpour.app", code: "Iloc", type: "blob", value: spot(appSpot)),
]
entries.sort { ($0.name.lowercased(), $0.code) < ($1.name.lowercased(), $1.code) }

// One page with all entries. Positions in the file are four bytes further than the format says.
var page = Data()
page.add(UInt32(0)); page.add(UInt32(entries.count))
for e in entries {
    page.add(UInt32(e.name.utf16.count)); e.name.utf16.forEach { page.add($0) }
    page.add(e.code); page.add(e.type); page.append(e.value)
}
let pageBits = 13, pageAt = 1 << pageBits // 8 KB, at 8 KB
precondition(page.count <= 1 << pageBits, "too much for one page")
page.pad(to: 1 << pageBits)

var tree = Data()
for n in [2, 0, UInt32(entries.count), 1, 0x1000] as [UInt32] { tree.add(n) } // the page is block 2
tree.pad(to: 32)

var root = Data()
root.add(UInt32(3)); root.add(UInt32(0))
for address in [0x800 | 11, 0x20 | 5, pageAt | pageBits] { root.add(UInt32(address)) }
root.append(Data(count: (256 - 3) * 4))
root.add(UInt32(1)); root.append(4); root.add("DSDB"); root.add(UInt32(1))
for bits in 0..<32 { // what is still free, by size
    let isFree = (6...30).contains(bits) && bits != 11 && bits != pageBits
    root.add(UInt32(isFree ? 1 : 0))
    if isFree { root.add(UInt32(1) << UInt32(bits)) }
}
root.pad(to: 2048)

var store = Data()
store.add(UInt32(1)); store.add("Bud1"); store.add(UInt32(0x800)); store.add(UInt32(0x800)); store.add(UInt32(0x800))
store.append(contentsOf: [0, 0, 0x10, 0x0C, 0, 0, 0, 0x87, 0, 0, 0x20, 0x0B, 0, 0, 0, 0])
store.pad(to: 4 + 0x20); store.append(tree)
store.pad(to: 4 + 0x800); store.append(root)
store.pad(to: 4 + pageAt); store.append(page)
try store.write(to: volume.appendingPathComponent(".DS_Store"))
print("Laid out \(volume.lastPathComponent)")

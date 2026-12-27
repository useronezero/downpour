// Draws the app icon, menu bar glyph and extension icons. Usage: swift make-icons.swift <output folder>
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

/// Rain falling from the top edge. Together the lower ends make the point of a download arrow.
func streaks(_ c: CGContext, in r: CGRect, count: Int, fill: (Int) -> CGColor) {
    let pitch = r.width / CGFloat(count), width = pitch * 0.64, middle = CGFloat(count - 1) / 2
    for i in 0..<count {
        let distance = abs(CGFloat(i) - middle) / middle
        let bottom = r.minY + r.height * 0.62 * distance
        let x = r.minX + pitch * (CGFloat(i) + 0.5) - width / 2
        c.setFillColor(fill(i))
        c.addPath(CGPath(roundedRect: CGRect(x: x, y: bottom, width: width, height: r.maxY - bottom), cornerWidth: width / 2, cornerHeight: width / 2, transform: nil))
        c.fillPath()
    }
}

func image(_ size: Int, _ draw: (CGContext, CGFloat) -> Void) -> Data {
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    draw(c, CGFloat(size))
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}

/// - Parameter inset: empty border, as macOS icons have and browser icons don't.
func badge(_ c: CGContext, _ s: CGFloat, inset: CGFloat, count: Int) {
    let r = CGRect(x: 0, y: 0, width: s, height: s).insetBy(dx: s * inset, dy: s * inset)
    let shape = CGPath(roundedRect: r, cornerWidth: r.width * 0.225, cornerHeight: r.width * 0.225, transform: nil)
    c.saveGState()
    c.addPath(shape); c.clip()
    c.drawLinearGradient(CGGradient(colorsSpace: nil, colors: [color(0x2C4756), color(0x12222C)] as CFArray, locations: [0, 1])!,
                         start: CGPoint(x: 0, y: r.maxY), end: CGPoint(x: 0, y: r.minY), options: [])
    // The water it collects in.
    let level = r.minY + r.height * 0.17
    c.setFillColor(color(0x1B93AF)); c.fill(CGRect(x: r.minX, y: r.minY, width: r.width, height: level - r.minY))
    c.setFillColor(color(0x8FDDEC)); c.fill(CGRect(x: r.minX, y: level, width: r.width, height: max(1, r.height * 0.012)))
    // Starts above the edge, so the rounded tops are cut off and the rain comes from outside.
    streaks(c, in: CGRect(x: r.minX + r.width * 0.14, y: r.minY + r.height * 0.27, width: r.width * 0.72, height: r.height * 0.9), count: count) { i in
        i == count / 2 ? color(0xFFFFFF) : color(0x8FDDEC, 1 - 0.17 * abs(CGFloat(i) - CGFloat(count / 2)))
    }
    c.restoreGState()
}

let set = out.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = base * scale
        try image(size) { badge($0, $1, inset: 0.098, count: 5) }
            .write(to: set.appendingPathComponent("icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"))
    }
}
for size in [16, 32, 48, 128] { try image(size) { badge($0, $1, inset: 0, count: 5) }.write(to: out.appendingPathComponent("ext-\(size).png")) }
for scale in [1, 2] {
    try image(18 * scale) { c, s in streaks(c, in: CGRect(x: s * 0.06, y: s * 0.06, width: s * 0.88, height: s * 0.88), count: 5) { _ in color(0) } }
        .write(to: out.appendingPathComponent("MenuBar\(scale == 2 ? "@2x" : "").png"))
}

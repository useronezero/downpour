import AppKit
import Network

/// A page with one file on it, so that whoever has just connected a browser can see that a click on a download comes here. The app serves it by
/// itself: that works without the internet, and nobody else hears of it.
///
/// Only this Mac can reach it, under an address that nobody can guess, and there is nothing behind it but the page and the picture. It is gone
/// a moment after the window with the steps.
final class TryOut: @unchecked Sendable {
    static let name = "Downpour wallpaper.png"
    /// How long somebody may take to click, and how much time a download has once the window is closed.
    private static let longest: Double = {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["DOWNPOUR_TRY_OUT"].flatMap(Double.init) { return test }
        #endif
        return 1800
    }(), after = Trace.isOn ? 2.0 : 60

    private let queue = DispatchQueue(label: "downpour.try-out"), listener: NWListener
    /// Part of the address, so that no other page finds it.
    private let secret = UUID().uuidString.lowercased()
    private let picture: Data, preview: Data
    var size: Int { picture.count }
    /// Somebody has asked for the file. Whether that was the browser or Downpour, it can't tell.
    private let onFetch: @Sendable () -> Void
    /// The page is gone.
    private let onEnd: @Sendable () -> Void
    // Only touched on `queue`.
    private var port: UInt16 = 0, guests = 0

    /// Draws the picture, which takes a moment, and opens the page. - Returns: nil if this Mac doesn't let it.
    static func open(onFetch: @escaping @Sendable () -> Void, onEnd: @escaping @Sendable () -> Void) async -> (TryOut, URL)? {
        let pixels = await MainActor.run { NSScreen.main.map { CGSize(width: $0.frame.width * $0.backingScaleFactor, height: $0.frame.height * $0.backingScaleFactor) } } ?? CGSize(width: 2560, height: 1600)
        let drawn = await Task.detached(priority: .userInitiated) { (Wallpaper.png(pixels), Wallpaper.png(CGSize(width: 1120, height: 1120 * pixels.height / pixels.width))) }.value
        guard let (picture, preview) = drawn as? (Data, Data), let page = TryOut(picture, preview, onFetch, onEnd), let url = await page.start() else { return nil }
        return (page, url)
    }

    private init?(_ picture: Data, _ preview: Data, _ onFetch: @escaping @Sendable () -> Void, _ onEnd: @escaping @Sendable () -> Void) {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let l = try? NWListener(using: p) else { return nil }
        (listener, self.picture, self.preview, self.onFetch, self.onEnd) = (l, picture, preview, onFetch, onEnd)
    }

    private func start() async -> URL? {
        await withCheckedContinuation { (c: CheckedContinuation<URL?, Never>) in
            nonisolated(unsafe) var said = false
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready where !said:
                    said = true
                    port = listener.port?.rawValue ?? 0
                    c.resume(returning: URL(string: "http://127.0.0.1:\(port)/\(secret)/"))
                case .waiting where !said, .failed where !said, .cancelled where !said: said = true; c.resume(returning: nil)
                case .failed: listener.cancel()
                case .cancelled: onEnd()
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] in self?.receive($0) }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + Self.longest) { [weak self] in self?.listener.cancel() }
        }
    }

    /// The file may still be on its way to where somebody wants it, so this stays for a moment.
    func close() { queue.asyncAfter(deadline: .now() + Self.after) { [self] in listener.cancel() } }
    deinit { listener.cancel() }

    // MARK: - Answers

    private func receive(_ c: NWConnection) {
        guard guests < 64 else { return c.cancel() }
        guests += 1
        c.stateUpdateHandler = { [weak self] in if case .cancelled = $0 { self?.guests -= 1 } else if case .failed = $0 { c.cancel() } }
        c.start(queue: queue)
        read(c, Data())
        queue.asyncAfter(deadline: .now() + 30) { c.cancel() }
    }

    private func read(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16 << 10) { [weak self] data, _, isOver, error in
            let all = soFar + (data ?? Data())
            guard let self, error == nil, all.count < 32 << 10 else { return c.cancel() }
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else { return isOver ? c.cancel() : read(c, all) }
            c.send(content: answer(String(decoding: all[..<end.lowerBound], as: UTF8.self)), isComplete: true, completion: .contentProcessed { _ in c.cancel() })
        }
    }

    private func answer(_ request: String) -> Data {
        let lines = request.components(separatedBy: "\r\n"), first = lines[0].split(separator: " ").map(String.init)
        func field(_ name: String) -> String? { lines.dropFirst().first { $0.lowercased().hasPrefix(name + ":") }.map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) } }
        // A page somewhere else can have a name that leads to this Mac. It doesn't get to see anything.
        guard first.count == 3, ["GET", "HEAD"].contains(first[0]), field("host") == "127.0.0.1:\(port)", first[1].hasPrefix("/\(secret)/") else { return head("404 Not Found", 0) }
        let path = first[1].dropFirst(secret.count + 2).removingPercentEncoding, isHead = first[0] == "HEAD"
        switch path {
        case "": return head("200 OK", page.count, ["Content-Type: text/html; charset=utf-8", "Content-Security-Policy: default-src 'none'; img-src 'self'; style-src 'unsafe-inline'"]) + (isHead ? Data() : page)
        case "preview.png": return head("200 OK", preview.count, ["Content-Type: image/png"]) + (isHead ? Data() : preview)
        case Self.name:
            onFetch()
            let kind = ["Content-Type: image/png", "Content-Disposition: attachment; filename=\"\(Self.name)\"", "Accept-Ranges: bytes", "ETag: \"1\""]
            guard let range = field("range") else { return head("200 OK", picture.count, kind) + (isHead ? Data() : picture) }
            guard let part = Self.part(range, of: picture.count) else { return head("416 Range Not Satisfiable", 0, ["Content-Range: bytes */\(picture.count)"]) }
            return head("206 Partial Content", part.count, kind + ["Content-Range: bytes \(part.lowerBound)-\(part.upperBound - 1)/\(picture.count)"]) + (isHead ? Data() : picture[part])
        default: return head("404 Not Found", 0)
        }
    }

    private func head(_ status: String, _ size: Int, _ more: [String] = []) -> Data {
        Data((["HTTP/1.1 \(status)", "Content-Length: \(size)", "Cache-Control: no-store", "X-Content-Type-Options: nosniff", "Connection: close"] + more).joined(separator: "\r\n").utf8) + Data("\r\n\r\n".utf8)
    }

    /// "bytes=5-9", "bytes=5-" and "bytes=-5".
    static func part(_ range: String, of size: Int) -> Range<Int>? {
        guard range.lowercased().hasPrefix("bytes=") else { return nil }
        let ends = range.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard ends.count == 2, !range.contains(",") else { return nil }
        if ends[0].isEmpty { return Int(ends[1]).flatMap { $0 > 0 && size > 0 ? max(0, size - $0)..<size : nil } }
        guard let from = Int(ends[0]), from >= 0, from < size, let to = ends[1].isEmpty ? size - 1 : Int(ends[1]), to >= from else { return nil }
        return from..<(to < size ? to + 1 : size)
    }

    /// The button is at the top, because the window with the steps is at the bottom.
    private let page = Data("""
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Try Downpour</title><style>
        :root{color-scheme:light dark;--paper:#f3f7f8;--ink:#14242b;--soft:#4b6672;--water:#0e7c96;--deep:#0a657b}
        @media(prefers-color-scheme:dark){:root{--paper:#0f181d;--ink:#e8f0f3;--soft:#9fb7c1;--water:#0e7c96;--deep:#1390ad}}
        body{margin:0;font:18px/1.55 system-ui;background:var(--paper);color:var(--ink)}main{max-width:560px;margin:0 auto;padding:56px 24px}
        h1{font-size:32px;line-height:1.2;margin:0 0 12px;letter-spacing:-.01em;text-wrap:balance}p{margin:0 0 28px;color:var(--soft);text-wrap:pretty}
        a{display:inline-block;padding:13px 24px;border-radius:10px;background:var(--water);color:#fff;font-weight:600;text-decoration:none}a:hover{background:var(--deep)}a:focus-visible{outline:3px solid var(--water);outline-offset:3px}
        img{display:block;width:100%;margin-top:36px;border-radius:12px}
        </style></head><body><main><h1>One click, and you know that it works</h1><p>Click the button, and Downpour should open a window for this file. It is a wallpaper, drawn for the size of your screen, and yours to keep.</p><a id="get" href="\(TryOut.name.replacingOccurrences(of: " ", with: "%20"))">Download the wallpaper</a><img src="preview.png" alt="Rain falling on dark water"></main></body></html>
        """.utf8)
}

/// Rain on dark water, for a screen of any size.
enum Wallpaper {
    static func png(_ pixels: CGSize) -> Data? {
        // Nobody has a larger screen, and a mistake shouldn't take all the memory.
        let shrink = min(1, 6016 / max(pixels.width, pixels.height)), w = max(320, (pixels.width * shrink).rounded()), h = max(200, (pixels.height * shrink).rounded())
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let c = CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor { CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha) }
        func shade(_ colors: [CGColor], _ places: [CGFloat], from a: CGFloat, to b: CGFloat) {
            guard let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: places) else { return }
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: a), end: CGPoint(x: 0, y: b), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        // The same picture every time, whatever the size.
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func dice(_ range: ClosedRange<CGFloat>) -> CGFloat { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return range.lowerBound + CGFloat(seed % 10_000) / 10_000 * (range.upperBound - range.lowerBound) }
        let unit = h / 1000, sea = h * 0.2

        shade([color(0x0C1A21), color(0x12303C), color(0x1B4A5A)], [0, 0.55, 1], from: h, to: sea)
        // Far away the rain is thin and dim, and in front wide and bright.
        for i in 0..<420 {
            let near = CGFloat(i) / 420, x = dice(0...w), top = h * dice(0.25...1.25), length = unit * dice(60...(140 + near * 420)), width = unit * (0.9 + near * near * 4.2)
            let bottom = max(sea - unit * near * 60, top - length)
            guard top > bottom + width else { continue }
            c.saveGState()
            c.addPath(CGPath(roundedRect: CGRect(x: x, y: bottom, width: width, height: top - bottom), cornerWidth: width / 2, cornerHeight: min(width / 2, (top - bottom) / 2), transform: nil))
            c.clip()
            let tint: UInt32 = i % 5 == 0 ? 0xC9ECF4 : i % 3 == 0 ? 0x8FB4C1 : 0x43B9D3
            shade([color(tint, 0), color(tint, 0.10 + near * 0.62)], [0, 1], from: top, to: bottom)
            c.restoreGState()
        }
        // The water, with a line of light, and rings where drops have fallen.
        let surface = CGMutablePath()
        surface.move(to: CGPoint(x: 0, y: 0)); surface.addLine(to: CGPoint(x: 0, y: sea))
        for step in 0...240 { let x = w * CGFloat(step) / 240; surface.addLine(to: CGPoint(x: x, y: sea + unit * (7 * sin(x / unit / 170) + 4 * sin(x / unit / 67 + 1.3)))) }
        surface.addLine(to: CGPoint(x: w, y: 0)); surface.closeSubpath()
        c.saveGState(); c.addPath(surface); c.clip(); shade([color(0x1E6D82), color(0x0F3A48), color(0x0A1C23)], [0, 0.4, 1], from: sea + unit * 12, to: 0)
        for _ in 0..<26 {
            let depth = dice(0.05...0.8), y = sea * (1 - depth), rx = unit * (18 + depth * 95) * dice(0.7...1.3), ry = rx * 0.17, x = dice(0...w)
            for ring in 1...2 { let r = CGFloat(ring) / 2; c.setStrokeColor(color(0x9FDCEA, (0.34 - depth * 0.12) / CGFloat(ring))); c.setLineWidth(unit * (0.9 + depth)); c.strokeEllipse(in: CGRect(x: x - rx * r, y: y - ry * r, width: rx * 2 * r, height: ry * 2 * r)) }
        }
        c.restoreGState()
        guard let image = c.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}

import AppKit
import DownpourCore
import SwiftUI

/// The file as a row of rain gauges, one for each part being fetched.
///
/// Left to right is position in the file; each column fills from the bottom as its part arrives. Width
/// times height is bytes, so the filled area is always exactly the share of the file you have. Columns
/// divide as idle connections take over half of someone else's work.
struct Gauge: View {
    var spans: [Stretch]
    /// Shown as falling rain. Zero when nothing is flowing.
    var speed: Double
    var isActive: Bool
    var tint = Palette.water
    var radius: CGFloat = 10

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSeen) private var isSeen
    /// The Mac is in Low Power Mode. Moving drops cost more than anything else that Downpour shows.
    @State private var isSaving = ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        // Before the size is known, there is only rain.
        Layers(spans: spans, isRaining: isActive && (speed > 0 || spans.isEmpty), pace: speed > 0 && isSeen && !reduceMotion && !isSaving ? 60 + 60 * max(0, log10(speed / 1e4)) : 0, tint: tint, radius: radius)
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: RunLoop.main)) { _ in isSaving = ProcessInfo.processInfo.isLowPowerModeEnabled }
            .accessibilityElement()
            .accessibilityLabel("Progress of each part")
            .accessibilityValue("\(spans.filter { $0.filled >= $0.end }.count) of \(spans.count) parts complete")
    }

    fileprivate struct Layers: NSViewRepresentable {
        var spans: [Stretch]
        var isRaining: Bool
        /// Points per second. Faster downloads rain harder: 100 KB/s drizzles, 100 MB/s pours.
        var pace: Double
        var tint: Color
        var radius: CGFloat

        func makeNSView(context: Context) -> GaugeView { GaugeView() }
        func updateNSView(_ v: GaugeView, context: Context) { v.show(self) }
        static func dismantleNSView(_ v: GaugeView, coordinator: ()) { v.rest() }
    }
}

/// Draws the gauge with one layer for each thing in it. While it rains, only the drops are moved. Making a whole new picture
/// thirty times a second kept the processor busier than many a download.
private final class GaugeView: NSView {
    private final class Drop {
        let layer = CALayer(), haste: Double, length: Double
        var x = 0.0, y: Double
        init(haste: Double, length: Double, y: Double) { self.haste = haste; self.length = length; self.y = y }
    }
    /// One part of the file: the water in it, and the drops that fall into it from behind.
    private final class Column {
        let rain = CALayer(), water = CALayer(), shine = CALayer()
        var drops: [Drop] = []
        /// How far down the water begins.
        var free = 0.0
        var layers: [CALayer] { [rain, water, shine] }
    }
    private let glass = CALayer(), sky = CALayer()
    private var columns: [Column] = []
    private var shown: Gauge.Layers?
    private var link: CADisplayLink?, last = 0.0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer!.addSublayer(glass)
        glass.masksToBounds = true
        glass.cornerCurve = .continuous
        glass.addSublayer(sky)
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    /// Called whenever the colours may have changed, such as from light to dark.
    override func updateLayer() { change { paint() } }
    override func layout() { super.layout(); arrange() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); arrange() }
    /// Clicks are for what is behind it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ new: Gauge.Layers) {
        if shown?.tint != new.tint { needsDisplay = true }
        shown = new
        arrange()
    }

    /// Without the animations that layers have by themselves.
    private func change(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    private func arrange() {
        guard let shown, bounds.width > 0, bounds.height > 0 else { return }
        let size = bounds.size, scale = window?.backingScaleFactor ?? 2
        let spans = shown.spans.isEmpty ? [Stretch(start: 0, filled: 0, end: 1, active: true)] : shown.spans
        let gap: CGFloat = CGFloat(spans.count) * 5 < size.width ? 1.5 : 0
        var isNew = columns.count != spans.count
        change {
            glass.frame = bounds
            glass.cornerRadius = min(shown.radius, size.height / 2)
            sky.frame = bounds
            while columns.count > spans.count { columns.removeLast().layers.forEach { $0.removeFromSuperlayer() } }
            while columns.count < spans.count {
                let c = Column()
                sky.addSublayer(c.rain)
                glass.addSublayer(c.water)
                glass.addSublayer(c.shine)
                columns.append(c)
            }
            for (i, (s, c)) in zip(spans, columns).enumerated() {
                let x = s.start * size.width, w = max(0.5, (s.end - s.start) * size.width - (i == spans.count - 1 ? 0 : gap)), level = s.end > s.start ? (s.filled - s.start) / (s.end - s.start) : 0
                // In whole pixels. Nobody sees less, and macOS needn't hear about it.
                let height = (size.height * level * scale).rounded() / scale
                c.free = size.height - height
                move(c.water, CGRect(x: x, y: c.free, width: w, height: height))
                move(c.shine, CGRect(x: x, y: c.free, width: w, height: min(2, height)))
                hide(c.shine, level <= 0 || level >= 1)
                let rains = shown.isRaining && s.active && level < 1 && c.free > 4 && w > 1
                hide(c.rain, !rains)
                guard rains else { continue }
                move(c.rain, CGRect(x: x, y: 0, width: w, height: size.height))
                if fill(c, number: i, width: w) { isNew = true }
            }
            if isNew { paint() }
        }
        rain(shown.isRaining && shown.pace > 0)
    }

    private func move(_ l: CALayer, _ frame: CGRect) { if l.frame != frame { l.frame = frame } }
    private func hide(_ l: CALayer, _ yes: Bool) { if l.isHidden != yes { l.isHidden = yes } }

    private func paint() {
        guard let shown else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            glass.backgroundColor = NSColor(Palette.sky).cgColor
            let water = NSColor(shown.tint).cgColor, rain = NSColor(Palette.rain).cgColor, shine = NSColor.white.withAlphaComponent(0.42).cgColor
            for c in columns {
                c.water.backgroundColor = water
                c.shine.backgroundColor = shine
                c.drops.forEach { $0.layer.backgroundColor = rain }
            }
        }
    }

    // MARK: Rain

    /// Gives a column as many drops as there is room for. Returns whether there are new ones.
    private func fill(_ c: Column, number: Int, width: Double) -> Bool {
        let most = min(40, max(1, Int(width / 9))), isNew = c.drops.count < most
        while c.drops.count > most { c.drops.removeLast().layer.removeFromSuperlayer() }
        for n in c.drops.count..<most {
            let noise = Double((number * 31 + n * 17 + 7) % 23) / 23, length = 9 + 12 * noise
            // Scattered, so that neighbours don't fall side by side.
            let start = abs(sin(Double(number) * 12.9898 + Double(n) * 78.233) * 43758.5453).truncatingRemainder(dividingBy: 1)
            let d = Drop(haste: 0.8 + 0.4 * noise, length: length, y: (c.free + length) * start - length)
            d.layer.anchorPoint = .zero
            d.layer.bounds = CGRect(x: 0, y: 0, width: 1.2, height: length)
            d.layer.opacity = Float(0.35 + 0.35 * noise)
            c.rain.addSublayer(d.layer)
            c.drops.append(d)
        }
        for (n, d) in c.drops.enumerated() {
            d.x = (Double(n) + 0.5) * width / Double(most) - 0.6
            // While nothing falls, one that the water has covered has to find another place.
            if link == nil, d.y >= c.free { d.y = d.y.truncatingRemainder(dividingBy: c.free + d.length) - d.length }
            let place = CGPoint(x: d.x, y: d.y)
            if d.layer.position != place { d.layer.position = place }
        }
        return isNew
    }

    private func rain(_ yes: Bool) {
        guard yes, window != nil else { return rest() }
        guard link == nil else { return }
        let l = displayLink(target: self, selector: #selector(fall))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 30, preferred: 30)
        l.add(to: .main, forMode: .common)
        link = l
        last = 0
    }

    func rest() {
        link?.invalidate()
        link = nil
    }

    @objc private func fall(_ link: CADisplayLink) {
        defer { last = link.timestamp }
        guard let shown, last > 0 else { return }
        // After a pause, it goes on from where it was.
        let way = shown.pace * min(0.1, link.timestamp - last)
        change {
            for c in columns where !c.rain.isHidden {
                for d in c.drops {
                    d.y += way * d.haste
                    // It has vanished behind the water, and the next one comes from above.
                    if d.y >= c.free { d.y = -d.length }
                    d.layer.position = CGPoint(x: d.x, y: d.y)
                }
            }
        }
    }
}

/// The quiet version for lists.
struct Bar: View {
    var progress: Double?
    var tint: Color

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.sky)
                Capsule().fill(tint).frame(width: max(4, geometry.size.width * (progress ?? 0))).opacity(progress == nil ? 0 : 1)
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

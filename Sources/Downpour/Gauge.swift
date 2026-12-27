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

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !isActive || speed == 0 || reduceMotion)) { context in
            Canvas { g, size in draw(&g, size, context.date.timeIntervalSinceReferenceDate) }
        }
        .background(Palette.sky)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .accessibilityElement()
        .accessibilityLabel("Progress of each part")
        .accessibilityValue("\(spans.filter { $0.filled >= $0.end }.count) of \(spans.count) parts complete")
    }

    private func draw(_ g: inout GraphicsContext, _ size: CGSize, _ time: TimeInterval) {
        guard !spans.isEmpty else {
            // The size isn't known yet, so there is only rain.
            if isActive { rain(&g, CGRect(origin: .zero, size: size), time, seed: 0) }
            return
        }
        let gap: CGFloat = CGFloat(spans.count) * 5 < size.width ? 1.5 : 0
        for (i, s) in spans.enumerated() {
            let x = s.start * size.width, w = max(0.5, (s.end - s.start) * size.width - (i == spans.count - 1 ? 0 : gap))
            let level = s.end > s.start ? (s.filled - s.start) / (s.end - s.start) : 0
            let water = CGRect(x: x, y: size.height * (1 - level), width: w, height: size.height * level)
            if s.active, level < 1, speed > 0 {
                rain(&g, CGRect(x: x, y: 0, width: w, height: water.minY), time, seed: i)
            }
            g.fill(Path(water), with: .color(tint))
            if level > 0, level < 1 { g.fill(Path(CGRect(x: x, y: water.minY, width: w, height: min(2, water.height))), with: .color(.white.opacity(0.42))) }
        }
    }

    private func rain(_ g: inout GraphicsContext, _ area: CGRect, _ time: TimeInterval, seed: Int) {
        guard area.height > 4, area.width > 1 else { return }
        var g = g
        g.clip(to: Path(area))
        let drops = min(40, max(1, Int(area.width / 9)))
        // Faster downloads rain harder: 100 KB/s drizzles, 100 MB/s pours.
        let pace = 60 + 60 * max(0, log10(max(speed, 1) / 1e4))
        for n in 0..<drops {
            let noise = Double((seed * 31 + n * 17 + 7) % 23) / 23
            let length = 9 + 12 * noise
            let travel = area.height + length
            let y = ((time * pace * (0.8 + 0.4 * noise) + noise * 211).truncatingRemainder(dividingBy: travel)) - length
            let x = area.minX + (Double(n) + 0.5) * area.width / Double(drops)
            g.fill(Path(CGRect(x: x - 0.6, y: y, width: 1.2, height: length)), with: .color(Palette.rain.opacity(0.35 + 0.35 * noise)))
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

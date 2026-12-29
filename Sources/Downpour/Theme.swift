import AppKit
import DownpourCore
import SwiftUI

/// Colours come from weather: water for progress, storm slate behind it, lightning for anything that
/// needs attention, clay for failure.
enum Palette {
    static let water = dynamic(0x0E7C96, 0x43B9D3)
    static let sky = dynamic(0xE1EAEE, 0x18252E)
    static let rain = dynamic(0x6D93A1, 0x8FB4C1)
    static let lightning = dynamic(0xB87400, 0xF2B632)
    static let clay = dynamic(0xB93D2C, 0xF17A66)

    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light) })
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

enum Words {
    static func size(_ bytes: Int64?) -> String { bytes.map { $0.formatted(.byteCount(style: .file, allowedUnits: [.kb, .mb, .gb, .tb], spellsOutZero: false)) } ?? "Unknown" }

    static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond >= 1 else { return "0 kB/s" }
        return size(Int64(bytesPerSecond)) + "/s"
    }

    static func time(_ seconds: TimeInterval?) -> String? {
        guard let seconds, seconds.isFinite, seconds < 30 * 86400 else { return nil }
        let s = Int(seconds.rounded())
        switch s {
        case ..<60: return "\(max(1, s)) s"
        case ..<3600: return "\(s / 60) min \(s % 60) s"
        case ..<86400: return "\(s / 3600) h \(s / 60 % 60) min"
        default: return "\(s / 86400) d \(s / 3600 % 24) h"
        }
    }

    /// "today at 14:20", "tomorrow at 09:00"
    static func moment(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        let s = f.string(from: date)
        return Calendar.current.isDateInToday(date) || Calendar.current.isDateInTomorrow(date) ? s.prefix(1).lowercased() + s.dropFirst() : s
    }

    static func percent(_ p: Double?) -> String? { p.map { "\(Int(($0 * 100).rounded(.down)))%" } }

    @MainActor static func status(_ d: Download) -> String {
        switch d.status {
        case .finished: return "Finished"
        case .queued:
            if let next = d.record.notBefore, d.record.tries > 0 { return "Didn’t work. Trying again in \(time(next.timeIntervalSinceNow) ?? "a moment")" }
            return d.record.waitsForData ? "Waiting for the data limit" : "In queue"
        case .paused:
            if d.record.waitsForData { return "Waiting for the data limit" }
            return percent(d.progress).map { "Paused at \($0)" } ?? "Paused"
        case .failed: return d.record.error?.needsFreshLink == true ? "Link expired" : "Stopped"
        case .running:
            switch d.phase {
            case .connecting, .idle: return "Connecting"
            case .retrying: return d.live.isBusy ? "The server is busy, trying again soon" : "Trying again"
            case .offline: return "Waiting for network"
            case .processing(let what): return what
            default: return percent(d.progress) ?? "Downloading"
            }
        }
    }

    /// One sentence saying what is wrong, if anything is.
    @MainActor static func problem(_ d: Download) -> String? { d.status == .failed ? d.record.error?.message : nil }
}

extension Download {
    /// Whether a new address could be of any use. For a video on a page, Downpour gets that itself.
    @MainActor var hasLink: Bool { switch record.source { case .tool, .site, .service: false; default: true } }

    /// Where it comes from.
    @MainActor var host: String {
        if case .service(let order) = record.source, order.isTorrent { return "Torrent" }
        if Snapshots.isRunning { return "downloads.example.com" }
        return record.request.url.host ?? ""
    }

    @MainActor var tint: Color {
        switch status {
        case .failed: record.error?.needsFreshLink == true ? Palette.lightning : Palette.clay
        case .running: [.retrying, .offline].contains(phase) ? Palette.lightning : isElsewhere ? Palette.rain : Palette.water
        case .paused, .queued: Palette.rain
        case .finished: Palette.water
        }
    }

    /// The icon Finder would show for this file, before it exists.
    @MainActor var icon: NSImage {
        if status != .finished {
            // These end up as folders.
            if case .site = record.source { return NSWorkspace.shared.icon(for: .folder) }
            if case .zip(let entries) = record.source, entries.count > 1 { return NSWorkspace.shared.icon(for: .folder) }
            if case .service(let order) = record.source, order.isTorrent, contents.count != 1 { return NSWorkspace.shared.icon(for: .folder) }
        }
        if status == .finished, FileManager.default.fileExists(atPath: record.file.path) { return NSWorkspace.shared.icon(forFile: record.file.path) }
        return IconCache.icon(for: record.name)
    }
}

import UniformTypeIdentifiers

@MainActor enum IconCache {
    private static var icons: [String: NSImage] = [:]
    /// For something that nobody has asked for yet. A torrent usually ends up as a folder.
    static func icon(for name: String, at url: URL) -> NSImage { url.isMagnet ? NSWorkspace.shared.icon(for: .folder) : icon(for: name) }
    static func icon(for name: String) -> NSImage {
        let ext = (name as NSString).pathExtension.lowercased()
        if let known = icons[ext] { return known }
        let icon = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        icons[ext] = icon
        return icon
    }
}

extension View {
    /// The button that Return presses.
    func primary() -> some View { buttonStyle(.borderedProminent).tint(Palette.water).keyboardShortcut(.defaultAction) }
}

/// A choice among several, all of them in view.
struct ChipStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            configuration.label.font(.callout).padding(.horizontal, 10).padding(.vertical, 4).contentShape(Capsule())
                .foregroundStyle(configuration.isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .background(configuration.isOn ? AnyShapeStyle(Palette.water) : AnyShapeStyle(.quaternary.opacity(0.6)), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

/// Tall, narrow numerals, like the columns of the gauge.
extension Font {
    static func numerals(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight).width(.compressed).monospacedDigit()
    }
}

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
    /// What a window looks like in a drawing, on `sky`.
    static let paper = dynamic(0xFFFFFF, 0x2A3942)

    // Words need more contrast than a bar or a number as large as a thumb. Where the background is light, theirs are a little darker.
    static let waterText = dynamic(0x0B6F87, 0x43B9D3)
    static let rainText = dynamic(0x4A6E7C, 0x8FB4C1)
    static let lightningText = dynamic(0x8F5A00, 0xF2B632)
    /// For words on a button, which is grey in the dark. `clay` could hardly be read there.
    static let clayButton = dynamic(0xB93D2C, 0xFFCFC5)
    /// Behind white words and check marks. In the dark, `water` is too bright for that.
    static let deep = dynamic(0x0E7C96, 0x0E7C96)
    /// What one of the colours above is for words.
    static func ink(_ c: Color) -> Color { c == water ? waterText : c == rain ? rainText : c == lightning ? lightningText : c }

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

    /// "Downloads › Compressed": the last two folders, as Finder calls them. That is enough to find something, and nobody has to read a path.
    static func folder(_ url: URL) -> String {
        let fm = FileManager.default, places = [NSHomeDirectory(), "/Volumes", "/"]
        // Those on other disks are called what they are called, and one in the network can take minutes to say so.
        func name(_ u: URL) -> String { u.path.hasPrefix("/Volumes/") ? u.lastPathComponent : fm.displayName(atPath: u.path) }
        var names: [String] = [], at = url.standardizedFileURL
        while names.count < 2, !places.contains(at.path) { names.insert(name(at), at: 0); at.deleteLastPathComponent() }
        return names.isEmpty ? name(at) : names.joined(separator: " › ")
    }
    /// VoiceOver would read the sign between them as well.
    static func spoken(folder url: URL) -> String { folder(url).replacingOccurrences(of: " › ", with: ", ") }
    /// The same in full, for those who want to know exactly.
    static func path(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }

    static func percent(_ p: Double?) -> String? { p.map { "\(Int(($0 * 100).rounded(.down)))%" } }

    /// How far a download is, for VoiceOver. Nothing in it changes every second, or it would never get to the end of a sentence.
    @MainActor static func spoken(_ d: Download) -> String {
        let state = problem(d) ?? (d.isRunning && d.phase == .downloading ? "Downloading" : d.status == .queued && d.record.tries > 0 ? "Didn’t work. Trying again soon" : status(d))
        guard d.status != .finished, let progress = d.progress, progress > 0, let share = percent(progress), !state.contains(share) else { return state }
        return "\(share), \(state)"
    }

    @MainActor static func status(_ d: Download) -> String {
        if let disk = d.missingDisk, d.status == .queued || d.status == .running { return "The disk “\(disk)” isn’t connected" }
        switch d.status {
        case .finished: return d.record.ready == nil && !d.isMoving ? "Finished" : "Moving it to its folder"
        case .queued:
            if let next = d.record.notBefore, d.record.tries > 0 { return "Didn’t work. Trying again in \(time(next.timeIntervalSinceNow) ?? "a moment")" }
            return d.record.waitsForData ? "Held back by your data limit" : "In queue"
        case .paused:
            if d.record.waitsForData { return "Held back by your data limit" }
            return percent(d.progress).map { "Paused at \($0)" } ?? "Paused"
        case .failed: return d.record.error?.needsFreshLink == true ? "Link expired" : "Stopped"
        case .running:
            switch d.phase {
            case .connecting, .idle: return "Connecting"
            case .retrying: return d.live.isRefused ? "Refused for now. Trying again when the others are done" : d.live.isBusy ? "The server is busy, trying again soon" : "Trying again"
            case .offline: return "Waiting for network"
            case .processing(let what): return what
            default: return percent(d.progress) ?? "Downloading"
            }
        }
    }

    /// One sentence saying what is wrong, if anything is, and what helps.
    @MainActor static func problem(_ d: Download) -> String? {
        guard d.status == .failed, let error = d.record.error else { return nil }
        if d.isRefused { return "\(error == .sentPage ? "The site sent a web page instead of this file." : "The site doesn’t give this file to Downpour.") You probably have to be signed in there." }
        if let need = d.lacksRoom { return need == 0 ? "There is no room left for this file." : "This file needs \(size(need)), and there isn’t that much room for it." }
        guard case .linkExpired = error, d.received > 0 else { return error.message }
        return "This link has expired. Get a new one and it goes on" + (percent(d.progress).map { " at \($0)." } ?? " from here.")
    }
    /// For those who want to know what exactly went wrong.
    @MainActor static func cause(_ d: Download) -> String {
        switch d.record.error { case .linkExpired(let code)?, .http(let code)?: "The server answered with \(code)"; default: problem(d) ?? "" }
    }

    /// Both numbers, so that anybody can see how much is missing. Nothing is broken, so it doesn't sound like that.
    static func lack(of need: Int64, in room: Room?) -> String {
        let start = need == 0 ? "This file doesn’t fit." : "This file needs \(size(need))."
        guard let room else { return start }
        if need > 0, room.takes(need) { return "\(start.dropLast()), and there is enough room \(room.place) now." }
        // Otherwise it would look as if there were enough.
        if need > 0, room.now >= need, !room.mayTake(need) { return "\(start) There are \(size(room.now)) free \(room.place), but other downloads still need \(size(room.taken)) of that." }
        return "\(start) There are \(size(room.now)) free \(room.place)" + (need > 0 && room.mayTake(need) ? ", and macOS can clear away \(size(room.most - room.now)) more." : ".")
    }

    // MARK: Before something is lost

    /// Asked before something is deleted, in the list as well as in the window of a single download.
    @MainActor static func removal(of list: [Download]) -> String { list.count == 1 ? "Delete “\(list[0].record.name)”?" : "Delete \(list.count) downloads?" }
    /// Although they should have gone to the Trash, or to another folder.
    @MainActor static func stillThere(_ list: [Download]) -> String { list.count == 1 ? "“\(list[0].record.name)” is still in \(folder(list[0].record.folder))." : "\(list.count) files are still where they were." }
    static let removalCosts = "What has been downloaded of unfinished files will be deleted."
    static let startingOver = "Start over from the beginning?"
    static func startingOverCosts(_ bytes: Int64) -> String { "The \(size(bytes)) you have will be deleted." }
}

extension Download {
    /// Whether a new address could be of any use. For a video on a page, Downpour gets that itself.
    @MainActor var hasLink: Bool { switch record.source { case .tool, .site, .service: false; default: true } }

    /// The site has the file, but not for Downpour. A browser that is signed in there usually gets it.
    @MainActor var isRefused: Bool { status == .failed && record.source == nil && (record.error == .http(403) || record.error == .sentPage) }

    /// Somebody has to sign in first, or knows the password of the file. The window has fields for that.
    @MainActor var wantsPassword: Bool { switch record.error { case .authRequired?, .passwordRequired?: status == .failed; default: false } }

    /// Where it comes from.
    @MainActor var host: String {
        if case .service(let order) = record.source, order.isTorrent { return "Torrent" }
        if Snapshots.isRunning { return "downloads.example.com" }
        return record.request.url.host ?? ""
    }

    @MainActor var tint: Color {
        switch status {
        case .failed: record.error?.needsFreshLink == true || isRefused || lacksRoom != nil ? Palette.lightning : Palette.clay
        case .running: [.retrying, .offline].contains(phase) ? Palette.lightning : isElsewhere ? Palette.rain : Palette.water
        case .paused, .queued: Palette.rain
        case .finished: Palette.water
        }
    }

    /// The same for its words. The other is for its bar, its columns and its large number.
    @MainActor var ink: Color { Palette.ink(tint) }

    /// The icon Finder would show for this file, before it exists.
    @MainActor var icon: NSImage {
        if status == .finished, record.ready == nil, let own = IconCache.own(self) { return own }
        // These end up as folders. What was in a torrent is only known until the app is closed.
        if case .site = record.source { return NSWorkspace.shared.icon(for: .folder) }
        if case .zip(let entries) = record.source, entries.count > 1 { return NSWorkspace.shared.icon(for: .folder) }
        if case .service(let order) = record.source, order.isTorrent, status == .finished ? contents.count > 1 : contents.count != 1 { return NSWorkspace.shared.icon(for: .folder) }
        return IconCache.icon(for: record.name)
    }
}

/// How much room there is where a folder is.
struct Room: Equatable {
    var folder: URL
    /// Right now, and once macOS has cleared away what it doesn't need.
    var now: Int64, most: Int64
    /// What other downloads will still take of that.
    var taken: Int64
    /// "on this Mac", or "on “Backup”".
    var place: String

    /// If nobody knows how much it needs, it takes more than a few crumbs to be worth another try.
    func takes(_ need: Int64) -> Bool { now - taken >= (need == 0 ? 100_000_000 : need) }
    func mayTake(_ need: Int64) -> Bool { most - taken >= (need == 0 ? 100_000_000 : need) }

    /// macOS can take a moment to add it all up.
    static func look(in folder: URL) async -> Room? {
        await Task.detached {
            guard let (now, most, taken) = DownloadCenter.room(in: folder) else { return nil }
            var at = folder
            while at.path != "/", !FileManager.default.fileExists(atPath: at.path) { at.deleteLastPathComponent() }
            let disk = try? at.resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeIsRootFileSystemKey]), name = disk?.volumeIsRootFileSystem == true ? nil : disk?.volumeLocalizedName
            return Room(folder: folder, now: now, most: most, taken: taken, place: name.map { "on “\($0)”" } ?? "on this Mac")
        }.value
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

    /// What its file looks like, if that isn't like any other of its type. Nil also if it is gone, or if nobody knows yet. Whoever shows it hears of it when
    /// that changes.
    static func own(_ d: Download) -> NSImage? {
        let path = d.record.file.path, icon = (d.picture as? FileIcon).flatMap { $0.path == path ? $0 : nil } ?? FileIcon(path)
        d.picture = icon
        icon.look()
        return icon.image
    }
}

/// Only its disk knows the icon of a file, and one in the network can take minutes to answer. So nobody waits for that.
@MainActor @Observable
private final class FileIcon {
    private(set) var image: NSImage?
    let path: String
    private let queue: DispatchQueue
    /// When the file was last changed in any way, which it also is by getting another icon.
    @ObservationIgnored private var changed: Date?
    @ObservationIgnored private var isLooking = false
    @ObservationIgnored private var isAsked = false
    /// One for each disk, so that one that doesn't answer only holds up what is on it.
    private static var queues: [String: DispatchQueue] = [:]

    init(_ path: String) {
        let parts = path.split(separator: "/", maxSplits: 2), disk = parts.count > 2 && parts[0] == "Volumes" ? String(parts[1]) : ""
        self.path = path
        queue = Self.queues[disk] ?? DispatchQueue(label: "downpour.icons", qos: .userInitiated)
        Self.queues[disk] = queue
    }

    /// Files are moved and deleted without anybody telling Downpour. So this is done again each time that the icon is drawn, but not with every movement of
    /// the pointer.
    func look() {
        guard !isLooking else { isAsked = true; return }
        (isLooking, isAsked) = (true, false)
        queue.async { [path, changed] in
            let now = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.attributeModificationDateKey]).attributeModificationDate, new = now == nil || now == changed ? nil : Self.picture(of: path)
            DispatchQueue.main.async { MainActor.assumeIsolated {
                if now != changed { self.changed = now; if self.image !== new { self.image = new } } // whoever shows it draws it again then, even if it is the same
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { self.isLooking = false; if self.isAsked { self.look() } } }
            } }
        }
    }

    private nonisolated static let folder = NSWorkspace.shared.icon(for: .folder)

    /// Nearly all files look like any other of their type. Those share one picture, or each would take 50 kB. What doesn't is an app, a program without an
    /// extension, or something that has been given another icon.
    private nonisolated static func picture(of path: String) -> NSImage? {
        let file = URL(fileURLWithPath: path), v = try? file.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isExecutableKey]), isFolder = v?.isDirectory == true
        var info = [UInt8](repeating: 0, count: 32)
        let isGiven = getxattr(path, "com.apple.FinderInfo", &info, 32, 0, 0) > 8 && info[8] & 4 != 0
        if isGiven || (isFolder ? v?.isPackage == true : file.pathExtension.isEmpty && v?.isExecutable == true) { return draw(path) }
        return isFolder ? folder : nil
    }

    /// In the sizes that it is shown in. The icon that macOS gives out would only ask the disk while it is being drawn.
    private nonisolated static func draw(_ path: String) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: path), copy = NSImage(size: NSSize(width: 48, height: 48))
        for side in [32, 48] {
            // With the colours of current screens. Some icons have more than sRGB knows.
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side * 2, pixelsHigh: side * 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: .displayP3) else { continue }
            rep.size = NSSize(width: side, height: side)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
            NSGraphicsContext.restoreGraphicsState()
            copy.addRepresentation(rep)
        }
        return copy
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
            configuration.label.font(.callout).padding(.horizontal, 9).padding(.vertical, 4).contentShape(Capsule())
                .foregroundStyle(configuration.isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .background(configuration.isOn ? AnyShapeStyle(Palette.deep) : AnyShapeStyle(.quaternary.opacity(0.6)), in: Capsule())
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

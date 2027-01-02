import AppKit
import DownpourCore
import Security
import SwiftUI

/// Finds new versions on GitHub, and puts them in place of this one.
@MainActor @Observable
final class Updater {
    static let repository = "useronezero/downpour"
    static let website = URL(string: "https://github.com/\(repository)")!

    enum State: Equatable { case idle, looking, current, available, fetching(Double), ready, failed(String) }
    private(set) var state = State.idle
    private(set) var release: GitHubRelease?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var installing: Task<Void, Never>?
    @ObservationIgnored private weak var center: DownloadCenter?
    private var skipped = UserDefaults.own.string(forKey: "skippedVersion") ?? "" { didSet { UserDefaults.own.set(skipped, forKey: "skippedVersion") } }
    @ObservationIgnored @AppStorage("lastUpdateCheck", store: .own) private var lastCheck = 0.0

    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"

    /// What there is to install. Nil if this is the newest version, or if nobody knows.
    var newer: GitHubRelease? { release.flatMap { GitHubRelease.isNewer($0.version, than: version) ? $0 : nil } }
    /// A version worth mentioning without being asked.
    var offered: String? { newer.flatMap { state == .looking || $0.version == skipped ? nil : $0.version } }

    /// Looks once a day, unless the user would rather not.
    func start(_ center: DownloadCenter) {
        self.center = center
        guard ProcessInfo.processInfo.environment["DOWNPOUR_HOME"] == nil || ProcessInfo.processInfo.environment["DOWNPOUR_GITHUB"] != nil else { return }
        let look: @MainActor () -> Void = { [weak self] in
            guard let self, self.center?.settings.checkForUpdates == true, Date().timeIntervalSince1970 - lastCheck > 86000 else { return }
            check(quietly: true)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in MainActor.assumeIsolated { look() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MainActor.assumeIsolated { look() } }
    }

    /// - Parameter quietly: nobody has asked for it. Then it only says something if it finds something, and what is known already stays as it is.
    func check(quietly: Bool = false) {
        guard state != .looking, !isBusy else { return }
        if !quietly { state = .looking }
        Task {
            do {
                let found = try await GitHubRelease.latest(Self.repository)
                lastCheck = Date().timeIntervalSince1970
                // Somebody may be installing the one from before by now.
                guard !isBusy else { return }
                release = found
                state = newer == nil ? .current : .available
            } catch {
                guard !quietly, state == .looking else { return }
                // What was found before can still be installed.
                guard newer == nil else { state = .available; return }
                // GitHub only answers so many questions an hour, and everybody in an office or a school counts as one.
                if case .http(let code) = DownloadError(error) { state = .failed("GitHub answered with an error (\(code)). Try again in an hour or so.") } else { state = .failed(DownloadError(error).message) }
            }
        }
    }

    /// The new version is on its way, or in place already.
    var isBusy: Bool { if case .fetching = state { true } else { state == .ready } }

    /// Not now. Nothing has been replaced yet, and somebody can begin with it again at any time.
    func stop() {
        guard case .fetching = state else { return }
        installing?.cancel()
        state = .available
    }

    func skip() { skipped = release?.version ?? ""; stop() }

    /// Fetches the new version, checks it, swaps it in, and starts it.
    func install() {
        guard let release = newer, state == .available || isFailed else { return }
        guard let asset = release.assets.first(where: { $0.name == "Downpour.zip" }), Installer.canReplaceItself else {
            NSWorkspace.shared.open(release.page)
            return
        }
        // Now, and not when the script already waits for the end of the app: it would open it again whenever that is.
        let windows = Main.delegate.windows, agreed = windows.atStake
        guard windows.mayQuit() else { return }
        state = .fetching(0)
        let last = installing
        installing = Task {
            await last?.value // one that was called off may still be putting its things away
            do {
                let work = DownloadCenter.defaultHome.appendingPathComponent("Update", isDirectory: true)
                try? FileManager.default.removeItem(at: work)
                defer { try? FileManager.default.removeItem(at: work) }
                let zip = work.appendingPathComponent("Downpour.zip"), size = Double(max(1, asset.size))
                try await asset.fetch(to: zip) { done in Task { @MainActor in if case .fetching = self.state { self.state = .fetching(min(1, Double(done) / size)) } } }
                // On the disk where the app is. It couldn't take its place from another one, and some people have their home folder on one.
                let near = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: Bundle.main.bundleURL, create: true)
                defer { try? FileManager.default.removeItem(at: near) }
                let app = try await Installer.unpack(zip, in: near)
                try await Installer.check(app, version: release.version)
                try Task.checkCancellation()
                // That can have taken a while, and more may have come meanwhile that would be lost. Nobody can be asked from within a task: until they
                // have answered, nothing else would be done in the whole app.
                let isFine = await withCheckedContinuation { c in
                    RunLoop.main.perform { MainActor.assumeIsolated { c.resume(returning: windows.mayQuit(losing: agreed, because: "Downpour \(release.version) is ready and needs a restart.")) } }
                }
                try Task.checkCancellation()
                guard isFine else { state = .available; return }
                _ = try FileManager.default.replaceItemAt(Bundle.main.bundleURL, withItemAt: app)
                state = .ready
                Installer.restart()
            } catch { if !Task.isCancelled { state = .failed(DownloadError(error).message) } }
        }
    }

    var isFailed: Bool { if case .failed = state { true } else { false } }
}

struct UpdateView: View {
    let updater: Updater
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch updater.state {
            case .idle, .looking:
                ProgressView { Text("Looking for a new version") }.frame(maxWidth: .infinity)
            case .current:
                Text("You have the newest version").font(.title3.weight(.semibold))
                Text("Downpour \(updater.version)").foregroundStyle(.secondary)
                HStack { Spacer(); Button("OK", action: close).primary() }
            case .failed(let why) where updater.newer == nil:
                Text("Couldn’t look for a new version").font(.title3.weight(.semibold))
                Text("You have \(updater.version).").foregroundStyle(.secondary)
                trouble(why)
                HStack { Spacer(); Button("Close", action: close).keyboardShortcut(.cancelAction); Button("Try again") { updater.check() }.primary() }
            case .available, .fetching, .ready, .failed:
                Text("Downpour \(updater.release?.version ?? "") is available").font(.title3.weight(.semibold))
                Text("You have \(updater.version).").foregroundStyle(.secondary)
                if let notes = updater.release?.notes, !notes.isEmpty {
                    ScrollView { Text(Self.plain(notes)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                        .frame(height: 150).padding(12).background(Palette.sky.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                if case .failed(let why) = updater.state { trouble(why) }
                if case .fetching(let share) = updater.state { ProgressView(value: share) }
                HStack {
                    Button("Skip this version") { updater.skip(); close() }
                    Spacer()
                    Button("Later") { updater.stop(); close() }.keyboardShortcut(.cancelAction)
                    Button(updater.state == .ready ? "Restarting" : "Install and restart") { updater.install() }.primary().disabled(updater.isBusy)
                }
            }
        }
        .padding(22)
        .frame(width: 420)
        .tint(Palette.water)
    }

    private func trouble(_ why: String) -> some View { Label(why, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Palette.clay).fixedSize(horizontal: false, vertical: true) }

    /// Release notes are written for the web. A few symbols are all that has to go.
    static func plain(_ notes: String) -> AttributedString {
        let lines = notes.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") { return "**" + line.drop { $0 == "#" || $0 == " " } + "**" }
            return line.hasPrefix("- ") || line.hasPrefix("* ") ? "• " + line.dropFirst(2) : line
        }
        return (try? AttributedString(markdown: lines.joined(separator: "\n"), options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(notes)
    }
}

/// Getting the app to where it belongs, and swapping it for a newer one.
@MainActor
enum Installer {
    private static var here: URL { Bundle.main.bundleURL }
    private static var isTest: Bool { ProcessInfo.processInfo.environment["DOWNPOUR_HOME"] != nil }

    static var canReplaceItself: Bool { here.pathExtension == "app" && !isInTemporaryPlace && FileManager.default.isWritableFile(atPath: here.deletingLastPathComponent().path) && FileManager.default.isWritableFile(atPath: here.path) }

    /// Opened straight from the disk image, or from Downloads, where macOS runs a hidden copy that is gone
    /// after a restart. Browsers would then look for the helper in a place that no longer exists.
    private static var isInTemporaryPlace: Bool {
        if here.path.contains("/AppTranslocation/") { return true }
        return (try? here.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
    }

    /// Returns true if the app is on its way to the Applications folder and will start again from there.
    static func offerToMove() -> Bool {
        var practice: String?
        #if DEBUG
        practice = ProcessInfo.processInfo.environment["DOWNPOUR_MOVE_TO"] // for the tests: go there without asking
        #endif
        guard here.pathExtension == "app", !isTest || practice != nil else { return false }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? "/nowhere"
        guard isInTemporaryPlace || here.path.hasPrefix(downloads + "/") || practice != nil else { return false }

        let system = URL(fileURLWithPath: "/Applications"), own = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let folder = practice.map { URL(fileURLWithPath: $0) } ?? (FileManager.default.isWritableFile(atPath: system.path) ? system : own), target = folder.appendingPathComponent("Downpour.app")
        guard here.resolvingSymlinksInPath().path != target.resolvingSymlinksInPath().path else { return false } // it is there already
        let this = version(of: here) ?? "0", newer = version(of: target).flatMap { GitHubRelease.isNewer($0, than: this) ? $0 : nil }
        let a = NSAlert()
        if let newer {
            // This is probably the disk image from back then, which somebody has opened by mistake.
            a.messageText = "A newer Downpour is in your Applications folder already"
            a.informativeText = "That one is \(newer), and this one is \(this)."
            ["Open \(newer)", "Replace it with \(this)", "Quit"].forEach { a.addButton(withTitle: $0) }
        } else {
            a.messageText = "Move Downpour to your Applications folder?"
            a.informativeText = "Your browser can only find it there. Downpour then opens from its new place."
            ["Move and open", "Quit"].forEach { a.addButton(withTitle: $0) }
        }
        var answer = NSApplication.ModalResponse.alertFirstButtonReturn
        if practice == nil { NSApp.activate(); answer = a.runModal() } else if newer != nil {
            Trace.note("asks \(a.messageText)")
            if ProcessInfo.processInfo.environment["DOWNPOUR_ANSWER"] == "yes" { answer = .alertSecondButtonReturn }
        }
        if newer != nil, answer == .alertFirstButtonReturn { restart(target); return true }
        guard answer == (newer == nil ? .alertFirstButtonReturn : .alertSecondButtonReturn) else { exit(0) }
        // An older copy that is still open would carry on, and send the new one away again.
        let others = practice != nil ? [] : NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").filter { $0 != .current }
        others.forEach { $0.terminate() }
        for _ in 0..<60 where others.contains(where: { !$0.isTerminated }) { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // First next to the old one. If there isn't enough room, nothing has been lost.
            let fresh = folder.appendingPathComponent(".Downpour.new.app")
            try? FileManager.default.removeItem(at: fresh)
            do { try FileManager.default.copyItem(at: here, to: fresh) } catch { try? FileManager.default.removeItem(at: fresh); throw error }
            if FileManager.default.fileExists(atPath: target.path) {
                if practice != nil { try FileManager.default.removeItem(at: target) } else { try FileManager.default.trashItem(at: target, resultingItemURL: nil) }
            }
            try FileManager.default.moveItem(at: fresh, to: target)
            // The user has just approved this app. Without this, macOS would keep running a hidden copy.
            let clean = Process()
            clean.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            clean.arguments = ["-d", "-r", "com.apple.quarantine", target.path]
            clean.standardError = FileHandle.nullDevice
            try clean.run()
            clean.waitUntilExit()
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
        restart(target)
        return true
    }

    private static func version(of app: URL) -> String? { NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String }

    static func unpack(_ zip: URL, in folder: URL) async throws -> URL {
        let out = folder.appendingPathComponent("new", isDirectory: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zip.path, out.path]
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            // It has just been compared with its checksum. So if it can't be unpacked, there isn't enough room.
            let size = (try? zip.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            p.terminationHandler = { $0.terminationStatus == 0 ? c.resume() : c.resume(throwing: DownloadError.diskFull(needed: Int64(size) * 2)) }
            do { try p.run() } catch { p.terminationHandler = nil; c.resume(throwing: error) }
        }
        return out.appendingPathComponent("Downpour.app")
    }

    /// The right app, the right version, and not a byte changed since it was signed. If this copy was signed
    /// by a known developer, the new one has to be as well.
    nonisolated static func check(_ app: URL, version: String) async throws {
        let wrong = DownloadError.unsupported("The new version isn’t what it should be, so it wasn’t installed.")
        guard let bundle = Bundle(url: app), bundle.bundleIdentifier == Bundle.main.bundleIdentifier, bundle.infoDictionary?["CFBundleShortVersionString"] as? String == version else { throw wrong }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { throw wrong }
        var rule: SecRequirement?
        if let team = team(of: Bundle.main.bundleURL) { SecRequirementCreateWithString("anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"" as CFString, [], &rule) }
        guard SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate), rule) == errSecSuccess else { throw wrong }

        // It may be meant for newer Macs than this one.
        let needs = (bundle.infoDictionary?["LSMinimumSystemVersion"] as? String ?? "0").split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: needs[0], minorVersion: needs[1], patchVersion: needs[2])) else {
            throw DownloadError.unsupported("Downpour \(version) needs macOS \(needs[0])\(needs[1] > 0 ? ".\(needs[1])" : "") or newer. You can keep using this version.")
        }
        // The best proof that it runs here is that it does.
        let trial = Process()
        trial.executableURL = bundle.executableURL
        trial.arguments = [Main.trial]
        trial.standardOutput = FileHandle.nullDevice
        trial.standardError = FileHandle.nullDevice
        try trial.run()
        for _ in 0..<200 where trial.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        guard !trial.isRunning, trial.terminationStatus == 0 else {
            trial.terminate()
            throw DownloadError.unsupported("Downpour \(version) doesn’t run on this Mac. You can keep using this version.")
        }
    }

    nonisolated private static func team(of app: URL) -> String? {
        var code: SecStaticCode?, info: CFDictionary?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return (info as? [CFString: Any])?[kSecCodeInfoTeamIdentifier] as? String
    }

    /// Everybody has been asked, and the app ends in any case.
    private(set) static var isRestarting = false

    /// A small script waits for this copy to finish, so that nothing is cut off, and opens the app again.
    static func restart(_ app: URL? = nil) {
        isRestarting = true
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Apps opened this way don't inherit the environment, so tests pass theirs along.
        let passed = ["DOWNPOUR_HOME", "DOWNPOUR_TRACE"].flatMap { name in ProcessInfo.processInfo.environment[name].map { ["--env", "\(name)=\($0)"] } ?? [] }
        p.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; shift; exec /usr/bin/open \"$@\"", "sh", "\(ProcessInfo.processInfo.processIdentifier)"]
            + (passed.isEmpty ? [] : ["-n"] + passed) + [(app ?? here).path]
        try? p.run()
        Power.quit()
    }
}

import AppKit
import DownpourCore

/// What becomes of the Mac when there is nothing left to download: whatever the user has asked for, or going to sleep once
/// nobody is using it. Until then, it also looks after the lid.
@MainActor
final class Goodbye {
    private enum State: Equatable {
        case nothing
        /// Everything has been downloaded, and the Mac goes to sleep as soon as nobody is using it.
        case bedtime
        /// The user has asked for this, and it happens in a minute.
        case soon(WhenDone)
        /// The Mac is shutting down. Other apps may want to save something first.
        case leaving
    }
    private let center: DownloadCenter, windows: WindowManager
    private var state = State.nothing { didSet { if state != oldValue { prepare() } } }
    private var activity: NSObjectProtocol?
    /// The minute to object is over, so nobody is there.
    var isShuttingDown: Bool { state == .leaving }

    init(center: DownloadCenter, windows: WindowManager) {
        self.center = center; self.windows = windows
        center.onAllDone = { [unowned self] action in
            state = .soon(action)
            countDown(to: action)
        }
        center.onNothingLeft = { [unowned self] in if center.settings.sleepsWhenDone, state == .nothing { state = .bedtime } }
        // Whoever opens the lid later must not find a countdown that sends the Mac straight back to sleep. macOS may also have
        // been up for a moment with its lid closed, and says nothing when that is over.
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.callOff() } }
        }
    }

    /// To be called every second.
    func look() {
        windows.lid.ignoreLid(center.wakefulness == .evenClosed)
        switch state {
        case .nothing: break
        case .bedtime:
            guard center.settings.sleepsWhenDone else { return callOff() }
            // It comes back when there is nothing left again.
            guard !center.isBusy, !center.isExpecting else { callOff(); return center.postpone(nil) }
            if !Power.isUnused { windows.stopCountdown() } else if windows.countdown == nil { countDown(to: .sleep) }
        case .soon(let action):
            // Something new has begun, so it has to wait for that. Or the queue has been told otherwise.
            if center.isBusy { callOff(); center.postpone(action) } else if center.takeBack(action) { callOff() }
        // Another app has prevented it, and the user goes on.
        case .leaving: if center.isBusy { state = .nothing }
        }
    }

    private func countDown(to action: WhenDone) {
        // If macOS had to ask for its permission now, it would wait until somebody comes back, with the Mac on all night. Going to sleep is always allowed.
        let end = action == .shutDown && !Power.mayShutDown() ? .sleep : action
        windows.countDown(to: end) { [unowned self] go in
            // Something new may have begun within the last second.
            let wasAskedFor = state == .soon(action), isBusy = center.isBusy
            if go, !isBusy, end == .shutDown { return shutDown() }
            state = .nothing
            guard go else { return }
            if isBusy { center.postpone(wasAskedFor ? action : nil) } else if end == .sleep { Power.sleep() } else { Power.quit() }
        }
    }

    private func shutDown() {
        // Without a moment in between, in which the Mac could fall asleep.
        state = .leaving
        windows.lid.prepareToShutDown()
        Power.shutDown()
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in MainActor.assumeIsolated { if self?.state == .leaving { self?.state = .nothing } } }
    }

    private func callOff() {
        state = .nothing
        windows.stopCountdown()
    }

    private func prepare() {
        // Until then, it must not fall asleep.
        switch state { case .soon, .leaving: center.isLeaving = true; case .nothing, .bedtime: center.isLeaving = false }
        // An app that nobody looks at is slowed down by macOS, and would take far longer to notice that everybody has left.
        if state == .bedtime { activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Going to sleep soon") }
        else if let old = activity { ProcessInfo.processInfo.endActivity(old); activity = nil }
    }
}

/// A minute to object to something. It doesn't depend on being drawn, because at night the screen is off.
@MainActor @Observable
final class Countdown {
    private(set) var left = 60
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private let answered: (Bool) -> Void

    init(_ answered: @escaping (Bool) -> Void) {
        self.answered = answered
        #if DEBUG
        if let seconds = ProcessInfo.processInfo.environment["DOWNPOUR_COUNTDOWN"].flatMap(Int.init) { left = seconds }
        #endif
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        left -= 1
        if left <= 0 { answer(true) }
    }

    func answer(_ go: Bool) {
        guard timer != nil else { return }
        stop()
        answered(go)
    }

    func stop() { timer?.invalidate(); timer = nil }
}

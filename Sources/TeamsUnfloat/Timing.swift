// When teams-unfloat checks Teams, and the steps of a quiet minimize, apart
// from the timers that carry them out, so they can be tested with a clock
// that is not the real one.

import Foundation

/// Runs work later, on the main thread, and tells the time.
protocol Scheduler {
    var now: Date { get }
    func after(_ delay: TimeInterval, _ work: @escaping () -> Void) -> Cancellable
}

protocol Cancellable {
    func cancel()
}

extension DispatchWorkItem: Cancellable {}

/// The real one: the main queue and the system clock.
struct MainQueue: Scheduler {
    var now: Date { Date() }

    func after(_ delay: TimeInterval, _ work: @escaping () -> Void) -> Cancellable {
        let item = DispatchWorkItem(block: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }
}

final class Timing {
    /// Notifications can come while the meeting window is still leaving the
    /// screen, when nothing may be minimized yet, so each is followed by checks
    /// this long after it. They are the only timers: with no events, the
    /// service never wakes [F2, F21].
    static let settleDelays: [TimeInterval] = [0.3, 1]

    /// A check that Teams did not answer, slow or hung, is tried again this
    /// long after [F31], up to `maxRetries` times after one event, so that a
    /// floating window that appeared while Teams was busy is still minimized,
    /// and a hung Teams is not asked forever.
    static let retryDelay: TimeInterval = 0.5
    static let maxRetries = 10

    /// How long to give Teams between being hidden, its floating window being
    /// minimized and being shown again. Enough for the hide to take effect
    /// before the minimize, so that it has no animation [F22].
    static let hideSettle: TimeInterval = 0.05

    private let scheduler: Scheduler

    /// Checks Teams. `settled`: one of the checks that follow an event, not
    /// the one at once. Returns whether Teams left any of it unanswered.
    var check: (_ settled: Bool) -> Bool = { _ in false }

    /// The checks that follow the latest event, and its retries.
    private var pending: [Cancellable] = []
    /// Checks run again since the latest event because Teams did not answer.
    private var retries = 0

    /// Between hiding Teams for a quiet minimize and showing it again, when
    /// its windows say nothing about where you are, so no check runs.
    private(set) var minimizingQuietly = false
    private var lastQuietMinimize = Date.distantPast

    init(scheduler: Scheduler = MainQueue()) {
        self.scheduler = scheduler
    }

    /// Checks now, then again, settled, after each of `settleDelays`, in place
    /// of the checks of the event before. `unanswered`: Teams did not answer
    /// the work the event already did.
    func event(unanswered: Bool = false) {
        pending.forEach { $0.cancel() }
        retries = 0
        pending = Self.settleDelays.map { delay in
            scheduler.after(delay) { [weak self] in self?.settledCheck() }
        }
        let missed = runCheck(settled: false)
        retryIfNeeded(unanswered: unanswered || missed)
    }

    private func settledCheck() {
        retryIfNeeded(unanswered: runCheck(settled: true))
    }

    private func runCheck(settled: Bool) -> Bool {
        guard !minimizingQuietly else { return false }
        return check(settled)
    }

    /// Checks again a little later if Teams did not answer [F31], within the
    /// retries left after the latest event.
    private func retryIfNeeded(unanswered: Bool) {
        guard unanswered, retries < Self.maxRetries else { return }
        retries += 1
        pending.append(scheduler.after(Self.retryDelay) { [weak self] in self?.settledCheck() })
    }

    var secondsSinceLastQuiet: TimeInterval {
        scheduler.now.timeIntervalSince(lastQuietMinimize)
    }

    /// Hides Teams, minimizes, and shows Teams again, `hideSettle` apart
    /// [F22], then says how the minimize was answered. A minimize Teams did
    /// not answer in time is checked again; one it refused is for a window
    /// that is gone, as when Teams takes the floating window away itself
    /// during the hide. If `endQuietMinimize` comes before the minimize, as
    /// when the service quits and shows Teams itself, neither it nor the rest
    /// is done. `show` runs even if this object is gone by then, so that Teams
    /// is never left hidden.
    func minimizeQuietly(
        hide: () -> Void,
        minimize: @escaping () -> Rules.Answer,
        show: @escaping () -> Void,
        finished: @escaping (Rules.Answer) -> Void
    ) {
        minimizingQuietly = true
        lastQuietMinimize = scheduler.now
        hide()
        let scheduler = scheduler
        _ = scheduler.after(Self.hideSettle) { [weak self] in
            if let self, !self.minimizingQuietly { return }
            let answer = minimize()
            _ = scheduler.after(Self.hideSettle) { [weak self] in
                self?.endQuietMinimize()
                show()
                finished(answer)
                if answer == .unanswered { self?.retryIfNeeded(unanswered: true) }
            }
        }
    }

    /// Ends a quiet minimize, if one is under way: Teams is shown again.
    func endQuietMinimize() {
        minimizingQuietly = false
    }
}

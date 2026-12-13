// When Teams is checked after an event, and the steps of a quiet minimize,
// against a clock that only moves when a test moves it.

import Foundation
import Testing
@testable import teams_unfloat

/// A clock that stands still until `run` moves it, running what falls due in
/// order, work scheduled meanwhile included.
final class FakeScheduler: Scheduler {
    private final class Item: Cancellable {
        let due: TimeInterval
        let work: () -> Void
        var cancelled = false
        init(due: TimeInterval, work: @escaping () -> Void) {
            self.due = due
            self.work = work
        }
        func cancel() { cancelled = true }
    }

    private(set) var time: TimeInterval = 0
    private var items: [Item] = []

    var now: Date { Date(timeIntervalSinceReferenceDate: time) }

    /// The time in whole milliseconds, which a test can compare exactly.
    var ms: Int { Int((time * 1000).rounded()) }

    func after(_ delay: TimeInterval, _ work: @escaping () -> Void) -> Cancellable {
        let item = Item(due: time + delay, work: work)
        items.append(item)
        return item
    }

    /// Moves the clock on by `seconds`, running everything due by then.
    func run(for seconds: TimeInterval) {
        let end = time + seconds
        while let next = items.filter({ !$0.cancelled && $0.due <= end }).min(by: { $0.due < $1.due }) {
            items.removeAll { $0 === next }
            time = next.due
            next.work()
        }
        items.removeAll { $0.cancelled }
        time = end
    }

    var nothingPending: Bool { items.allSatisfy(\.cancelled) }
}

/// A `Timing` on a fake clock, with a Teams that answers as `answers` says,
/// recording when it was checked.
final class TimedTeams {
    let clock = FakeScheduler()
    let timing: Timing
    /// When each check ran, in milliseconds, and whether it was settled.
    var checks: [(ms: Int, settled: Bool)] = []
    /// Whether the next check goes unanswered.
    var answers: () -> Bool = { false }
    /// The steps of quiet minimizes, in order, with when each was taken.
    var steps: [String] = []

    init() {
        timing = Timing(scheduler: clock)
        timing.check = { [unowned self] settled in
            checks.append((clock.ms, settled))
            return answers()
        }
    }

    var checkTimes: [Int] { checks.map(\.ms) }

    func minimizeQuietly(answer: Rules.Answer = .done) {
        timing.minimizeQuietly(
            hide: { steps.append("hide@\(clock.ms)") },
            minimize: { [unowned self] in
                steps.append("minimize@\(clock.ms)")
                return answer
            },
            show: { [unowned self] in steps.append("show@\(clock.ms)") },
            finished: { [unowned self] answer in steps.append("finished \(answer)@\(clock.ms)") })
    }
}

@Suite("Timing")
struct TimingTests {
    @Test("an event is checked at once, and again 0.3s and 1s later, when the meeting window has left the screen")
    func checksAfterAnEvent() {
        let teams = TimedTeams()
        teams.timing.event()
        teams.clock.run(for: 5)
        #expect(teams.checks.map { "\($0.ms) \($0.settled)" } == ["0 false", "300 true", "1000 true"])
    }

    @Test("with no events, nothing runs: the service never wakes for nothing")
    func nothingWithoutEvents() {
        let teams = TimedTeams()
        teams.timing.event()
        teams.clock.run(for: 2)
        #expect(teams.clock.nothingPending)
        teams.clock.run(for: 3600)
        #expect(teams.checks.count == 3)
    }

    @Test("a newer event replaces the checks of the one before, so a burst of events costs no more than the last")
    func newerEventReplaces() {
        let teams = TimedTeams()
        teams.timing.event()
        teams.clock.run(for: 0.2)
        teams.timing.event()
        teams.clock.run(for: 5)
        #expect(teams.checkTimes == [0, 200, 500, 1200])
    }

    @Test("a check Teams did not answer is tried again 0.5s later, so a window that appeared while Teams was busy is still minimized")
    func retryUnanswered() {
        let teams = TimedTeams()
        var first = true
        teams.answers = { defer { first = false }; return first }
        teams.timing.event()
        teams.clock.run(for: 5)
        #expect(teams.checkTimes == [0, 300, 500, 1000])
    }

    @Test("work the event did that Teams did not answer is checked again, as for a new window Teams was too slow to describe")
    func retryUnansweredEvent() {
        let teams = TimedTeams()
        teams.timing.event(unanswered: true)
        teams.clock.run(for: 5)
        #expect(teams.checkTimes == [0, 300, 500, 1000])
    }

    @Test("a hung Teams is not asked forever: after one event, 10 retries, then nothing until the next event")
    func hungTeamsStops() {
        let teams = TimedTeams()
        teams.answers = { true }
        teams.timing.event()
        teams.clock.run(for: 3600)
        #expect(teams.checks.count == 1 + Timing.settleDelays.count + Timing.maxRetries)
        #expect(teams.clock.nothingPending)

        teams.timing.event()
        teams.clock.run(for: 3600)
        #expect(teams.checks.count == 2 * (1 + Timing.settleDelays.count + Timing.maxRetries))
    }

    @Test("a quiet minimize hides Teams, minimizes 50ms later and shows Teams 50ms after that, so the minimize has no animation")
    func quietSteps() {
        let teams = TimedTeams()
        teams.minimizeQuietly()
        #expect(teams.timing.minimizingQuietly)
        teams.clock.run(for: 1)
        #expect(teams.steps == ["hide@0", "minimize@50", "show@100", "finished done@100"])
        #expect(!teams.timing.minimizingQuietly)
    }

    @Test("no check runs while a quiet minimize has Teams hidden, when Teams' windows say nothing about where you are")
    func noCheckWhileHidden() {
        let teams = TimedTeams()
        teams.minimizeQuietly()
        teams.timing.event()
        teams.clock.run(for: 5)
        #expect(teams.checkTimes == [300, 1000])
    }

    @Test("a quit during a quiet minimize stops it before the minimize: the quit shows Teams itself")
    func quitStopsQuietMinimize() {
        let teams = TimedTeams()
        teams.minimizeQuietly()
        teams.clock.run(for: 0.01)
        teams.timing.endQuietMinimize()
        teams.clock.run(for: 1)
        #expect(teams.steps == ["hide@0"])
    }

    @Test("Teams is shown again even if the service is gone by then, so it is never left hidden")
    func showsWhenGone() {
        let clock = FakeScheduler()
        var steps: [String] = []
        var timing: Timing? = Timing(scheduler: clock)
        timing?.minimizeQuietly(
            hide: { steps.append("hide") }, minimize: { steps.append("minimize"); return .done },
            show: { steps.append("show") }, finished: { _ in })
        timing = nil
        clock.run(for: 1)
        #expect(steps == ["hide", "minimize", "show"])
    }

    @Test("a quiet minimize Teams did not answer in time is checked again, so the window is still minimized once Teams answers")
    func checkAgainAfterUnansweredMinimize() {
        let teams = TimedTeams()
        teams.minimizeQuietly(answer: .unanswered)
        teams.clock.run(for: 5)
        #expect(teams.checks.map { "\($0.ms) \($0.settled)" } == ["600 true"])
    }

    @Test("one Teams refused is not: the window is gone, as when Teams took it away during the hide", arguments: [
        Rules.Answer.refused, .done,
    ])
    func noCheckAfterRefusedMinimize(answer: Rules.Answer) {
        let teams = TimedTeams()
        teams.minimizeQuietly(answer: answer)
        teams.clock.run(for: 5)
        #expect(teams.checks.isEmpty)
    }

    @Test("time since the last quiet minimize counts from when Teams was hidden, for the guard against a loop")
    func timeSinceQuiet() {
        let teams = TimedTeams()
        teams.clock.run(for: 10)
        teams.minimizeQuietly()
        teams.clock.run(for: 1.5)
        #expect(abs(teams.timing.secondsSinceLastQuiet - 1.5) < 0.001)
    }
}

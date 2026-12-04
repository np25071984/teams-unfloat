// What teams-unfloat decides, apart from the Accessibility and window-server
// calls that carry it out, so it can be tested without a desktop.

import CoreGraphics
import Foundation

enum Rules {
    /// Teams' floating meeting window is titled "Meeting compact view | <meeting>"
    /// in English [F1].
    static let floatingTitlePrefix = "Meeting compact view"

    /// In any language, the floating window is the only Teams window seen with
    /// this subrole, at this window level, at this size [F1, F29]. All three
    /// are required, so that a Teams window not yet seen, such as a
    /// notification, is not taken for it.
    static let floatingSubrole = "AXSystemDialog"
    static let floatingLayer = 19
    static let floatingSize = CGSize(width: 465, height: 249)

    /// Teams for macOS, the current app (not "classic" Teams) [F1].
    static let teamsBundleID = "com.microsoft.teams2"

    /// How far apart two frames may be and still be the same window: the window
    /// server and Accessibility report whole points, so less than one point.
    static let frameTolerance: CGFloat = 1

    /// Notifications can come while the meeting window is still leaving the
    /// screen, when nothing may be minimized yet, so each is followed by checks
    /// this long after it. They are the only timers: with no events, the
    /// service never wakes [F2, F21].
    static let settleDelays: [TimeInterval] = [0.3, 1]

    /// How long to give Teams between being hidden, its floating window being
    /// minimized and being shown again. Enough for the hide to take effect
    /// before the minimize, so that it has no animation [F22].
    static let hideSettle: TimeInterval = 0.05

    /// A floating window that appears this soon after a quiet minimize is
    /// minimized the plain way, in case showing Teams again is what made Teams
    /// open it: hiding again would go round in a loop [F20].
    static let quietRepeatGuard: TimeInterval = 2

    /// How long a check may spend asking Teams before it gives up and counts
    /// as unanswered [F31], so that a slow Teams cannot hold the main thread,
    /// where every event is handled, for long.
    static let checkBudget: TimeInterval = 1

    /// A check that Teams did not answer, slow or hung, is tried again this
    /// long after [F31], up to `maxRetries` times after one event, so that a
    /// floating window that appeared while Teams was busy is still minimized,
    /// and a hung Teams is not asked forever.
    static let retryDelay: TimeInterval = 0.5
    static let maxRetries = 10

    /// Whether one of Teams' windows is the floating window: by its English
    /// title, or, in any language, by its subrole, level and size together.
    /// `layer` is the window server's level for the window, nil when it does
    /// not list it.
    static func isFloatingWindow(
        title: String?, subrole: String? = nil, size: CGSize? = nil, layer: Int? = nil
    ) -> Bool {
        if title?.hasPrefix(floatingTitlePrefix) == true { return true }
        guard subrole == floatingSubrole, layer == floatingLayer, let size else { return false }
        return abs(size.width - floatingSize.width) < frameTolerance
            && abs(size.height - floatingSize.height) < frameTolerance
    }

    /// Whether a switch from one app to another is worth a check: when Teams
    /// is the app left or the app activated, since leaving Teams is what makes
    /// it show the floating window [F1], and in Teams it is minimized only
    /// after the event settles [F30]; when a floating window is known, as in a
    /// call, where another app in front brings it back [F1, F24]; and while
    /// Teams runs but is not watched, since no new-window notification would
    /// tell of one. Not while Teams is not running: it has no windows, and its
    /// launch is checked. Outside a call there is no floating window, and the
    /// switches between other apps that make up most of them would each cost
    /// three checks for nothing.
    /// `teamsRunning` is asked last, only when nothing else decides, since it
    /// lists the running apps.
    static func switchMatters(
        from previous: String?, to activated: String?, floatingKnown: Bool,
        teamsRunning: @autoclosure () -> Bool, teamsWatched: Bool
    ) -> Bool {
        floatingKnown || previous == teamsBundleID || activated == teamsBundleID || (!teamsWatched && teamsRunning())
    }

    /// Whether a floating window counts as known after a check: one was found,
    /// or Teams did not answer, so one may be there unseen [F31].
    static func floatingKnown(found: Bool, unanswered: Bool) -> Bool {
        found || unanswered
    }

    /// Whether an app launching or quitting is worth a check: only Teams,
    /// whose windows are the only ones watched. Another app that opens in
    /// front is checked for when it becomes active.
    static func launchOrQuitMatters(of app: String?) -> Bool {
        app == teamsBundleID
    }

    /// Whether to minimize a floating window now, one that is on screen and
    /// not minimized yet. While another app is active, always. While Teams is
    /// active, as when you minimize the meeting window and work in another
    /// Teams window [F30], only once the event has settled, since Teams takes
    /// the floating window away itself when the meeting window is back in view
    /// [F3]; and not while the floating window has focus, as when you click it.
    /// "Teams is active", not "a Teams window is on screen", since the meeting
    /// window counts as on screen even when another app covers it [F24].
    static func shouldMinimize(isMinimized: Bool, teamsIsActive: Bool, isFocused: Bool, settled: Bool) -> Bool {
        guard !isMinimized else { return false }
        return !teamsIsActive || (settled && !isFocused)
    }

    /// Whether to minimize quietly: hide Teams, minimize, show Teams again,
    /// which has no animation [F22]. Not while Teams is the active app, since
    /// hiding it would take your focus away [F23]; not when Teams is already
    /// hidden, since showing it again would undo your ⌘H; and not soon after
    /// the last quiet minimize.
    static func shouldMinimizeQuietly(
        teamsIsActive: Bool, teamsIsHidden: Bool, secondsSinceLastQuiet: TimeInterval
    ) -> Bool {
        !teamsIsActive && !teamsIsHidden && secondsSinceLastQuiet >= quietRepeatGuard
    }

    /// Whether to check again after a check that Teams did not answer in full.
    static func shouldRetry(unanswered: Bool, retriesSoFar: Int) -> Bool {
        unanswered && retriesSoFar < maxRetries
    }

    /// How Teams answered a call: done; not in time, slow or hung [F31]; or
    /// refused, as for a window it has just closed.
    enum Answer: Equatable { case done, unanswered, refused }

    /// Whether to check again after a quiet minimize failed: only when Teams
    /// did not answer in time. A refused one is for a window that is gone, as
    /// when Teams takes the floating window away itself during the hide.
    static func shouldCheckAgain(afterMinimize answer: Answer) -> Bool {
        answer == .unanswered
    }

    /// Whether Teams is watched, from how it answered the two notifications
    /// asked for: new windows, which are what matter, must be accepted; focus
    /// changes may be refused, and Teams is then watched without them, but
    /// one left unanswered is asked for again by the next check [F31].
    static func isWatching(windowCreated: Answer, focusChanged: Answer) -> Bool {
        windowCreated == .done && focusChanged != .unanswered
    }

    static func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < frameTolerance && abs(a.minY - b.minY) < frameTolerance
            && abs(a.width - b.width) < frameTolerance && abs(a.height - b.height) < frameTolerance
    }
}

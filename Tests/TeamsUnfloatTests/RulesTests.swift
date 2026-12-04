// What happens to Teams' floating meeting window, and how it is minimized.

import CoreGraphics
import Testing
@testable import teams_unfloat

@Suite("Rules")
struct RulesTests {
    @Test("the floating window is recognised by its title, whatever the meeting is called", arguments: [
        "Meeting compact view | Meeting with Alex",
        "Meeting compact view | Weekly sync",
        "Meeting compact view",
    ])
    func floatingTitles(title: String) {
        #expect(Rules.isFloatingWindow(title: title))
    }

    @Test("the meeting window, other Teams windows and untitled windows are left alone", arguments: [
        "Meeting with Alex", "Calendar", "Chat | Alex", "", "Window",
    ])
    func otherTitles(title: String) {
        #expect(!Rules.isFloatingWindow(title: title))
    }

    @Test("a window with no title yet is not taken for the floating window")
    func noTitle() {
        #expect(!Rules.isFloatingWindow(title: nil))
    }

    @Test("in any language, the floating window is recognised by its subrole, level and size together", arguments: [
        "Kompaktansicht der Besprechung | Weekly sync", "Vue compacte de la réunion", nil,
    ])
    func floatingInAnyLanguage(title: String?) {
        #expect(Rules.isFloatingWindow(
            title: title, subrole: "AXSystemDialog", size: CGSize(width: 465, height: 249), layer: 19))
    }

    @Test("a Teams window that shares only some of them, such as a notification not yet seen, is left alone", arguments: [
        ("AXStandardWindow", CGSize(width: 465, height: 249), 19),
        ("AXDialog", CGSize(width: 465, height: 249), 19),
        ("AXSystemDialog", CGSize(width: 360, height: 100), 19),
        ("AXSystemDialog", CGSize(width: 465, height: 249), 0),
    ] as [(String, CGSize, Int)])
    func partialMatch(subrole: String, size: CGSize, layer: Int) {
        #expect(!Rules.isFloatingWindow(title: "Chat | Alex", subrole: subrole, size: size, layer: layer))
    }

    @Test("not when the window server does not list it, so its level is unknown")
    func unknownLayer() {
        #expect(!Rules.isFloatingWindow(
            title: nil, subrole: "AXSystemDialog", size: CGSize(width: 465, height: 249), layer: nil))
    }

    @Test("switching away from Teams is checked, since that is what makes Teams show the floating window")
    func switchFromTeams() {
        #expect(Rules.switchMatters(
            from: Rules.teamsBundleID, to: "com.apple.Safari",
            floatingKnown: false, teamsRunning: true, teamsWatched: true))
    }

    @Test("switching to Teams is checked, so a floating window left showing in Teams is minimized once settled")
    func switchToTeams() {
        #expect(Rules.switchMatters(
            from: "com.apple.Safari", to: Rules.teamsBundleID,
            floatingKnown: false, teamsRunning: true, teamsWatched: true))
    }

    @Test("a switch between two other apps is ignored outside a call, where there is no floating window to minimize")
    func switchBetweenOthers() {
        #expect(!Rules.switchMatters(
            from: "com.apple.Safari", to: "com.tinyspeck.slackmacgap",
            floatingKnown: false, teamsRunning: true, teamsWatched: true))
        #expect(!Rules.switchMatters(
            from: nil, to: nil,
            floatingKnown: false, teamsRunning: true, teamsWatched: true))
    }

    @Test("any switch is checked while a floating window is known, since another app in front can bring it back")
    func switchWhileFloatingKnown() {
        #expect(Rules.switchMatters(
            from: "com.apple.Safari", to: "com.tinyspeck.slackmacgap",
            floatingKnown: true, teamsRunning: true, teamsWatched: true))
    }

    @Test("any switch is checked while Teams runs but is not watched, since no new-window notification would tell of a floating window")
    func switchWhileUnwatched() {
        #expect(Rules.switchMatters(
            from: "com.apple.Safari", to: "com.tinyspeck.slackmacgap",
            floatingKnown: false, teamsRunning: true, teamsWatched: false))
    }

    @Test("a switch between two other apps is ignored while Teams is not running: it has no windows, and its launch is checked")
    func switchWithoutTeams() {
        #expect(!Rules.switchMatters(
            from: "com.apple.Safari", to: "com.tinyspeck.slackmacgap",
            floatingKnown: false, teamsRunning: false, teamsWatched: false))
    }

    @Test("a switch to or from Teams is checked even before its launch is reported, since Teams can be active first")
    func switchWithTeamsNotYetListed() {
        #expect(Rules.switchMatters(
            from: Rules.teamsBundleID, to: "com.apple.Safari",
            floatingKnown: false, teamsRunning: false, teamsWatched: false))
        #expect(Rules.switchMatters(
            from: "com.apple.Safari", to: Rules.teamsBundleID,
            floatingKnown: false, teamsRunning: false, teamsWatched: false))
    }

    @Test("a known floating window keeps switches checked whether or not Teams is found running")
    func switchWhileFloatingKnownWithoutTeams() {
        #expect(Rules.switchMatters(
            from: "com.apple.Safari", to: "com.tinyspeck.slackmacgap",
            floatingKnown: true, teamsRunning: false, teamsWatched: false))
    }

    @Test("whether Teams runs is asked only when nothing else decides, since it lists the running apps")
    func teamsRunningAskedLast() {
        var asked = false
        func running() -> Bool { asked = true; return true }
        _ = Rules.switchMatters(
            from: Rules.teamsBundleID, to: "com.apple.Safari",
            floatingKnown: true, teamsRunning: running(), teamsWatched: false)
        #expect(!asked)
        _ = Rules.switchMatters(
            from: "com.apple.Safari", to: "com.tinyspeck.slackmacgap",
            floatingKnown: false, teamsRunning: running(), teamsWatched: false)
        #expect(asked)
    }

    @Test("a floating window found by the latest check is known, so later switches are checked")
    func floatingKnownWhenFound() {
        #expect(Rules.floatingKnown(found: true, unanswered: false))
    }

    @Test("a check Teams did not answer counts as one known, since a floating window may be there unseen")
    func floatingKnownWhenUnanswered() {
        #expect(Rules.floatingKnown(found: false, unanswered: true))
    }

    @Test("a check that answered and found none leaves none known, so switches between other apps are ignored")
    func floatingNotKnown() {
        #expect(!Rules.floatingKnown(found: false, unanswered: false))
    }

    @Test("Teams launching or quitting is checked, to start or stop watching it")
    func teamsLaunchOrQuit() {
        #expect(Rules.launchOrQuitMatters(of: Rules.teamsBundleID))
    }

    @Test("another app launching or quitting is ignored: one that opens in front is checked for when it becomes active")
    func otherLaunchOrQuit() {
        #expect(!Rules.launchOrQuitMatters(of: "com.apple.Safari"))
        #expect(!Rules.launchOrQuitMatters(of: nil))
    }

    @Test("a floating window that is showing while another app is active is minimized, at once")
    func minimizes() {
        #expect(Rules.shouldMinimize(isMinimized: false, teamsIsActive: false, isFocused: false, settled: false))
    }

    @Test("one already minimized is left alone, so it is never minimized twice")
    func alreadyMinimized() {
        #expect(!Rules.shouldMinimize(isMinimized: true, teamsIsActive: false, isFocused: false, settled: true))
    }

    @Test("while Teams is active, as with the meeting window minimized, it is minimized once the event has settled")
    func atTeamsSettled() {
        #expect(Rules.shouldMinimize(isMinimized: false, teamsIsActive: true, isFocused: false, settled: true))
    }

    @Test("while Teams is active, not straight after an event: going back to the meeting window, Teams removes it itself")
    func atTeamsNotYetSettled() {
        #expect(!Rules.shouldMinimize(isMinimized: false, teamsIsActive: true, isFocused: false, settled: false))
    }

    @Test("while Teams is active, not while it has focus, as when you click it")
    func atTeamsFocused() {
        #expect(!Rules.shouldMinimize(isMinimized: false, teamsIsActive: true, isFocused: true, settled: true))
    }

    @Test("a floating window is minimized quietly, with no animation")
    func quiet() {
        #expect(Rules.shouldMinimizeQuietly(teamsIsActive: false, teamsIsHidden: false, secondsSinceLastQuiet: 60))
    }

    @Test("not quietly while Teams is active, since hiding it would take your focus away")
    func notQuietWhenActive() {
        #expect(!Rules.shouldMinimizeQuietly(teamsIsActive: true, teamsIsHidden: false, secondsSinceLastQuiet: 60))
    }

    @Test("not quietly when you hid Teams, since showing it again would undo your ⌘H")
    func notQuietWhenHidden() {
        #expect(!Rules.shouldMinimizeQuietly(teamsIsActive: false, teamsIsHidden: true, secondsSinceLastQuiet: 60))
    }

    @Test("not quietly again within 2 seconds, so a window Teams opens on being shown again cannot start a loop")
    func notQuietTwiceInARow() {
        #expect(!Rules.shouldMinimizeQuietly(teamsIsActive: false, teamsIsHidden: false, secondsSinceLastQuiet: 1.9))
        #expect(Rules.shouldMinimizeQuietly(teamsIsActive: false, teamsIsHidden: false, secondsSinceLastQuiet: 2))
    }

    @Test("a check Teams did not answer is tried again, so a floating window that appeared while Teams was busy is still minimized")
    func retryUnanswered() {
        #expect(Rules.shouldRetry(unanswered: true, retriesSoFar: 0))
    }

    @Test("a check Teams answered is not tried again: no timers without a reason")
    func noRetryWhenAnswered() {
        #expect(!Rules.shouldRetry(unanswered: false, retriesSoFar: 0))
    }

    @Test("a hung Teams is not asked forever: retries stop after a limit, until the next event")
    func retriesStop() {
        #expect(Rules.shouldRetry(unanswered: true, retriesSoFar: Rules.maxRetries - 1))
        #expect(!Rules.shouldRetry(unanswered: true, retriesSoFar: Rules.maxRetries))
    }

    @Test("a quiet minimize Teams did not answer in time is checked again, so the window is still minimized once Teams answers")
    func checkAgainAfterUnansweredMinimize() {
        #expect(Rules.shouldCheckAgain(afterMinimize: .unanswered))
    }

    @Test("a quiet minimize Teams refused is not: the window is gone, as when Teams took it away during the hide")
    func noCheckAfterRefusedMinimize() {
        #expect(!Rules.shouldCheckAgain(afterMinimize: .refused))
        #expect(!Rules.shouldCheckAgain(afterMinimize: .done))
    }

    @Test("Teams is watched once it accepts new-window notifications, which are what matter")
    func watchingWithBoth() {
        #expect(Rules.isWatching(windowCreated: .done, focusChanged: .done))
    }

    @Test("a refused focus notification does not stop Teams being watched for new windows")
    func watchingWithoutFocus() {
        #expect(Rules.isWatching(windowCreated: .done, focusChanged: .refused))
    }

    @Test("an unanswered notification leaves Teams unwatched, so the next check asks again", arguments: [
        (Rules.Answer.done, Rules.Answer.unanswered), (.unanswered, .refused),
    ])
    func notWatchingWhileUnanswered(windowCreated: Rules.Answer, focusChanged: Rules.Answer) {
        #expect(!Rules.isWatching(windowCreated: windowCreated, focusChanged: focusChanged))
    }

    @Test("Teams is not watched without new-window notifications")
    func notWatchingWithoutNewWindows() {
        #expect(!Rules.isWatching(windowCreated: .refused, focusChanged: .done))
    }

    @Test("frames less than a point apart are the same window, since both sources report whole points")
    func sameFrame() {
        let a = CGRect(x: 1263, y: 868, width: 465, height: 249)
        #expect(Rules.sameFrame(a, CGRect(x: 1263.5, y: 868, width: 465, height: 249)))
        #expect(!Rules.sameFrame(a, CGRect(x: 1264, y: 868, width: 465, height: 249)))
        #expect(!Rules.sameFrame(a, CGRect(x: 1263, y: 868, width: 1387, height: 867)))
    }
}

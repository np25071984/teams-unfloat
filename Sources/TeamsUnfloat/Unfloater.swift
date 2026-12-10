// Watches Microsoft Teams and minimizes its floating meeting window.
//
// Only events wake it: Teams creating or retitling a window, the focused
// window changing, another Space, and the app switches, launches and quits
// that Rules says matter. Each runs a check at once and two more shortly
// after [F2, F21]; with no events there is no work at all. What to do is
// decided in Rules; this class only asks macOS and acts.

import AppKit
import ApplicationServices

final class Unfloater {
    private var observer: AXObserver?
    private var observedPID: pid_t = 0
    /// The checks that follow the latest event; a newer event replaces them.
    private var settleChecks: [DispatchWorkItem] = []
    /// Teams, between hiding it for a quiet minimize and showing it again,
    /// when its windows say nothing about where you are.
    private var hiddenTeams: NSRunningApplication?
    private var minimizingQuietly: Bool { hiddenTeams != nil }
    private var lastQuietMinimize = Date.distantPast
    /// Checks run again since the latest event because Teams did not answer.
    private var retries = 0
    /// The active app's bundle ID, to tell a switch away from Teams.
    private var activeApp: String?
    /// Whether the latest check found a floating window, or could not tell.
    private var floatingKnown = false

    /// How long any Accessibility call waits for Teams, instead of the system's
    /// default of several seconds [F31]. Every call runs on the main thread,
    /// where every event is handled, so a hung Teams would freeze it. A
    /// responsive Teams answers in milliseconds; a check with a call that
    /// times out is tried again (`Rules.retryDelay`).
    static let messagingTimeout: Float = 0.5

    func start() {
        // On the system-wide element, it applies to every element this process
        // asks, Teams' windows included [F31].
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Self.messagingTimeout)
        let center = NSWorkspace.shared.notificationCenter
        activeApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) {
            [weak self] _ in self?.event()
        }
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
            [weak self] note in self?.activated(Self.bundleID(note))
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                if Rules.launchOrQuitMatters(of: Self.bundleID(note)) { self?.event() }
            }
        }
        event()
    }

    /// The app the notification is about.
    private static func bundleID(_ note: Notification) -> String? {
        (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
    }

    private func activated(_ app: String?) {
        let previous = activeApp
        activeApp = app
        if Rules.switchMatters(from: previous, to: app, floatingKnown: floatingKnown,
                                teamsRunning: Self.teams() != nil, teamsWatched: observer != nil) { event() }
    }

    // MARK: State for `status`

    /// What the latest check found, for `teams-unfloat status`, which reads it
    /// from the control socket's thread rather than wait for the main thread
    /// and ask Teams.
    struct Report {
        var teamsPID: pid_t?
        /// The floating window as `status` describes it.
        var floating = "not checked yet"
        var checked: Date?
        var minimizedCount = 0
    }

    let report = Shared(Report())

    // MARK: Checks

    /// Checks now, then again, settled, after each of `Rules.settleDelays`.
    /// `unanswered`: Teams did not answer the work the event already did.
    private func event(unanswered: Bool = false) {
        settleChecks.forEach { $0.cancel() }
        retries = 0
        settleChecks = Rules.settleDelays.map { delay in
            let item = DispatchWorkItem { [weak self] in self?.settledCheck() }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            return item
        }
        let missed = check(settled: false)
        retryIfNeeded(unanswered: unanswered || missed)
    }

    private func settledCheck() {
        retryIfNeeded(unanswered: check(settled: true))
    }

    /// Checks again a little later if Teams did not answer [F31].
    private func retryIfNeeded(unanswered: Bool) {
        guard Rules.shouldRetry(unanswered: unanswered, retriesSoFar: retries) else { return }
        retries += 1
        let item = DispatchWorkItem { [weak self] in self?.settledCheck() }
        settleChecks.append(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + Rules.retryDelay, execute: item)
    }

    /// `settled`: one of the checks that follow an event, not the one at once.
    /// Whether Teams left any of it unanswered.
    private func check(settled: Bool) -> Bool {
        guard !minimizingQuietly else { return false }
        guard let app = Self.teams() else {
            stopObserving()
            floatingKnown = false
            report.update {
                $0.teamsPID = nil
                $0.floating = "Teams is not running"
                $0.checked = Date()
            }
            return false
        }
        let pid = app.processIdentifier
        let ((found, showing), unanswered) = Self.withBudget { () -> (found: Bool, showing: Bool) in
            observe(pid: pid)
            let windows = floatingWindows(pid: pid)
            guard !windows.isEmpty else { return (false, false) }
            let onScreen = Self.serverWindows(pid: pid, onScreenOnly: true)
            var showing = false
            for window in windows where Self.isListed(window, in: onScreen) {
                if minimize(window, pid: pid, settled: settled, known: true, via: settled ? "check" : "event") {
                    showing = true
                }
            }
            return (true, showing)
        }
        floatingKnown = Rules.floatingKnown(found: found, unanswered: unanswered)
        report.update {
            $0.teamsPID = pid
            $0.floating = unanswered ? "unknown, Teams is not responding"
                : !found ? "none" : showing ? "showing" : "minimized or out of view"
            $0.checked = Date()
        }
        return unanswered
    }

    /// `known`: already found to be the floating window by this check, so its
    /// shape is not matched again. Whether the window is left showing: not
    /// minimized, by a rule or because Teams did not do it.
    @discardableResult
    private func minimize(
        _ window: AXUIElement, pid: pid_t, settled: Bool, known: Bool = false, via source: String
    ) -> Bool {
        guard !minimizingQuietly,
              known || isFloatingWindow(window, pid: pid),
              let app = NSRunningApplication(processIdentifier: pid)
        else { return false }
        let isMinimized = Self.isMinimized(window)
        // Focus matters only while Teams is active, so it is asked for only then.
        let isFocused = app.isActive && (focusedWindow(pid: pid).map { CFEqual($0, window) } ?? false)
        guard Rules.shouldMinimize(
            isMinimized: isMinimized, teamsIsActive: app.isActive, isFocused: isFocused, settled: settled)
        else { return !isMinimized }
        guard Rules.shouldMinimizeQuietly(
            teamsIsActive: app.isActive, teamsIsHidden: app.isHidden,
            secondsSinceLastQuiet: Date().timeIntervalSince(lastQuietMinimize))
        else {
            guard Self.setMinimized(window) == .done else { return true }
            report.update { $0.minimizedCount += 1 }
            Log.info("minimized the floating window (\(source))")
            return false
        }
        // Hidden, Teams' windows are off screen, and a window minimized then
        // goes to the Dock with no animation. Shown again, Teams brings back
        // its other windows and leaves that one in the Dock [F22].
        hiddenTeams = app
        lastQuietMinimize = Date()
        // Written first, so that a service that dies before showing Teams
        // again leaves word for the next one.
        Self.markHidden(pid: pid)
        app.hide()
        DispatchQueue.main.asyncAfter(deadline: .now() + Rules.hideSettle) { [weak self] in
            // Not once a quit has shown Teams again, while it waits for that.
            guard self?.minimizingQuietly != false else { return }
            let answer = Self.setMinimized(window)
            DispatchQueue.main.asyncAfter(deadline: .now() + Rules.hideSettle) {
                guard let self else {
                    app.unhide()
                    try? FileManager.default.removeItem(atPath: Self.hiddenMarker)
                    return
                }
                self.showTeamsAgain()
                if answer == .done {
                    self.report.update { $0.minimizedCount += 1 }
                    Log.info("minimized the floating window quietly (\(source))")
                } else if Rules.shouldCheckAgain(afterMinimize: answer) {
                    // Within the retries left after the latest event, so that
                    // a slow Teams is not hidden again and again.
                    self.retryIfNeeded(unanswered: true)
                }
            }
        }
        return false
    }

    // MARK: Never leaving Teams hidden

    /// Present while a quiet minimize has Teams hidden, and left by a service
    /// that quits or dies before it is sure Teams showed again: Teams' pid and
    /// when it was hidden, in seconds since 1970. In the per-user temporary
    /// directory, beside the control socket [F11].
    static var hiddenMarker: String {
        (Control.directory as NSString).appendingPathComponent("teams-unfloat.teams-hidden")
    }

    private static func markHidden(pid: pid_t) {
        let text = Rules.hiddenMarker(pid: pid, hiddenAt: Date())
        FileManager.default.createFile(atPath: hiddenMarker, contents: Data(text.utf8))
    }

    /// Shows Teams again if a quiet minimize has it hidden. `quitting`: the
    /// service exits straight after, so it first waits for Teams to be shown,
    /// and keeps the file if it is not, for the next start [F33].
    func showTeamsAgain(quitting: Bool = false) {
        guard let app = hiddenTeams else { return }
        app.unhide()
        hiddenTeams = nil
        if quitting, Rules.keepHiddenMarkerOnQuit(teamsShown: Self.waitUntilShown(app)) { return }
        try? FileManager.default.removeItem(atPath: Self.hiddenMarker)
    }

    /// Waits until Teams is shown or `Rules.showWait` has passed. Whether it
    /// was shown. Each look asks for Teams afresh, since an instance kept
    /// updates `isHidden` only as the main thread's events are handled, which
    /// they are not while it waits, as in a signal handler [F33].
    private static func waitUntilShown(_ app: NSRunningApplication) -> Bool {
        let pid = app.processIdentifier
        let deadline = Date().addingTimeInterval(Rules.showWait)
        while true {
            guard let current = NSRunningApplication(processIdentifier: pid) else { return true }
            if !current.isHidden { return true }
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: Rules.showPoll)
        }
    }

    /// At start, before the permission, which showing Teams does not need
    /// [F35]: shows Teams again if an earlier service hid it for a quiet
    /// minimize and stopped before it was sure Teams showed again, as `Rules`
    /// decides from the file it left. Waits for Teams to be shown, so that the
    /// first check does not take it for hidden by you.
    static func showTeamsLeftHidden() {
        guard let text = try? String(contentsOfFile: hiddenMarker, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(atPath: hiddenMarker)
        let (hiddenPID, hiddenAt) = Rules.parseHiddenMarker(text)
        let app = teams()
        guard Rules.shouldShowTeamsAtStart(
            teamsIsHidden: app?.isHidden ?? false, hiddenPID: hiddenPID, teamsPID: app?.processIdentifier,
            secondsSinceHidden: hiddenAt.map { Date().timeIntervalSince($0) }), let app
        else { return }
        app.unhide()
        Log.warn("an earlier run stopped while it had Teams hidden; showing Teams again")
        if !waitUntilShown(app) { Log.warn("Teams is still hidden") }
    }

    // MARK: Notifications

    /// Until Teams is watched, as `Rules.isWatching` decides, each check tries
    /// again; checks are retried while Teams does not answer [F31].
    private func observe(pid: pid_t) {
        guard pid != observedPID else { return }
        stopObserving()
        var created: AXObserver?
        guard AXObserverCreate(pid, Self.callback, &created) == .success, let new = created else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let app = AXUIElementCreateApplication(pid)
        // The meeting window losing focus to another Teams window can bring the
        // floating window back without a new one.
        let windowCreated = Self.answer(
            AXObserverAddNotification(new, app, kAXWindowCreatedNotification as CFString, refcon))
        let focusChanged = windowCreated == .done ? Self.answer(
            AXObserverAddNotification(new, app, kAXFocusedWindowChangedNotification as CFString, refcon)) : .refused
        guard Rules.isWatching(windowCreated: windowCreated, focusChanged: focusChanged) else { return }
        if focusChanged != .done { Log.warn("Teams refused focus notifications; watching new windows only") }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(new), .defaultMode)
        observer = new
        observedPID = pid
        Log.info("watching Teams, pid \(pid)")
    }

    private func stopObserving() {
        if let old = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(old), .defaultMode)
            observer = nil
        }
        observedPID = 0
    }

    /// A new window's title, which can come after it is created. If Teams does
    /// not answer, the checks retried after the event find the window by its
    /// title or shape instead [F31].
    private func watch(_ window: AXUIElement) {
        guard let observer else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        Self.answer(AXObserverAddNotification(observer, window, kAXTitleChangedNotification as CFString, refcon))
    }

    private static let callback: AXObserverCallback = { _, element, notification, refcon in
        guard let refcon else { return }
        Unmanaged<Unfloater>.fromOpaque(refcon).takeUnretainedValue()
            .handle(notification as String, element)
    }

    private func handle(_ name: String, _ element: AXUIElement) {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        switch name {
        case kAXWindowCreatedNotification:
            let (_, unanswered) = Self.withBudget {
                watch(element)
                minimize(element, pid: pid, settled: false, via: "new window")
            }
            event(unanswered: unanswered)
        case kAXTitleChangedNotification:
            let (_, unanswered) = Self.withBudget { minimize(element, pid: pid, settled: false, via: "title") }
            event(unanswered: unanswered)
        case kAXFocusedWindowChangedNotification:
            event()
        default:
            break
        }
    }

    // MARK: macOS

    private static func teams() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Rules.teamsBundleID).first
    }

    // MARK: Calls into Teams, within a budget

    /// Set by `withBudget`, on the main thread, where every call into Teams is made.
    private static var deadline = Date.distantFuture
    private static var unanswered = false

    /// Runs `work`, whose calls into Teams stop being made once
    /// `Rules.checkBudget` has passed, and says whether Teams left any call
    /// unanswered, timed out or not made [F31].
    @discardableResult
    private static func withBudget<T>(_ work: () -> T) -> (T, unanswered: Bool) {
        deadline = Date().addingTimeInterval(Rules.checkBudget)
        unanswered = false
        defer { deadline = .distantFuture }
        let result = work()
        return (result, unanswered)
    }

    /// How Teams answered a call, noting one it did not answer in time.
    @discardableResult
    private static func answer(_ error: AXError) -> Rules.Answer {
        switch error {
        case .success: return .done
        case .cannotComplete:
            unanswered = true
            return .unanswered
        default: return .refused
        }
    }

    /// Whether there is time left for another call.
    private static var inBudget: Bool {
        if Date() < deadline { return true }
        unanswered = true
        return false
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        guard inBudget else { return nil }
        var value: CFTypeRef?
        return answer(AXUIElementCopyAttributeValue(element, name as CFString, &value)) == .done ? value : nil
    }

    private static func title(_ window: AXUIElement) -> String? {
        attribute(window, kAXTitleAttribute) as? String
    }

    private static func isMinimized(_ window: AXUIElement) -> Bool {
        (attribute(window, kAXMinimizedAttribute) as? Bool) == true
    }

    private static func setMinimized(_ window: AXUIElement) -> Rules.Answer {
        guard inBudget else { return .unanswered }
        return answer(AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue))
    }

    private static func frame(of window: AXUIElement) -> CGRect? {
        guard let p = attribute(window, kAXPositionAttribute), let s = attribute(window, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private func focusedWindow(pid: pid_t) -> AXUIElement? {
        guard let window = Self.attribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
              CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return (window as! AXUIElement)
    }

    private func floatingWindows(pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        let windows = Self.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var server: [ServerWindow]?
        return windows.filter { window in
            Self.isFloatingWindow(window) {
                if server == nil { server = Self.serverWindows(pid: pid, onScreenOnly: false) }
                return server!
            }
        }
    }

    private func isFloatingWindow(_ window: AXUIElement, pid: pid_t) -> Bool {
        Self.isFloatingWindow(window) { Self.serverWindows(pid: pid, onScreenOnly: false) }
    }

    /// By its title, or by its subrole, size and level [F1, F29]. The level is
    /// the window server's, found by matching the frame, as titles there need
    /// Screen Recording permission [F3]. Its list is asked for only when the
    /// subrole already matches, as no other Teams window's does.
    private static func isFloatingWindow(_ window: AXUIElement, server: () -> [ServerWindow]) -> Bool {
        let title = title(window)
        if Rules.isFloatingWindow(title: title) { return true }
        let subrole = attribute(window, kAXSubroleAttribute) as? String
        guard subrole == Rules.floatingSubrole, let frame = frame(of: window) else { return false }
        // Another of Teams' windows can share the frame at another level, so
        // the floating level counts if any window with this frame has it.
        let sameFrame = server().filter { Rules.sameFrame($0.frame, frame) }
        let layer = sameFrame.contains { $0.layer == Rules.floatingLayer } ? Rules.floatingLayer : sameFrame.first?.layer
        return Rules.isFloatingWindow(title: title, subrole: subrole, size: frame.size, layer: layer)
    }

    struct ServerWindow {
        var frame: CGRect
        var layer: Int
    }

    /// Teams' windows as the window server lists them: all of them, or only
    /// those on screen on the current Space, the only way to tell whether the
    /// floating window is showing [F3].
    private static func serverWindows(pid: pid_t, onScreenOnly: Bool) -> [ServerWindow] {
        let options: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionAll]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return ServerWindow(frame: frame, layer: info[kCGWindowLayer as String] as? Int ?? 0)
        }
    }

    private static func isListed(_ window: AXUIElement, in server: [ServerWindow]) -> Bool {
        guard let target = frame(of: window) else { return false }
        return server.contains { Rules.sameFrame($0.frame, target) }
    }
}

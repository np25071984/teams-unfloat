// Watches Microsoft Teams and minimizes its floating meeting window.
//
// Only events wake it: Teams creating or retitling a window, the focused
// window changing, another app becoming active, another Space. Each runs a
// check at once and two more shortly after [F2, F21]; with no events there is
// no work at all. What to do is decided in Rules; this class only
// asks macOS and acts.

import AppKit
import ApplicationServices

final class Unfloater {
    private var observer: AXObserver?
    private var observedPID: pid_t = 0
    /// The checks that follow the latest event; a newer event replaces them.
    private var settleChecks: [DispatchWorkItem] = []
    /// Between hiding Teams and showing it again, when its windows say nothing
    /// about where you are.
    private var minimizingQuietly = false
    private var lastQuietMinimize = Date.distantPast
    private(set) var minimizedCount = 0
    /// Checks run again since the latest event because Teams did not answer.
    private var retries = 0

    /// How long any Accessibility call waits for Teams, instead of the system's
    /// default of several seconds [F31]. Every call runs on the main thread,
    /// which also answers `status`, so a hung Teams would freeze both. A
    /// responsive Teams answers in milliseconds; a check with a call that
    /// times out is tried again (`Rules.retryDelay`).
    static let messagingTimeout: Float = 0.5

    func start() {
        // On the system-wide element, it applies to every element this process
        // asks, Teams' windows included [F31].
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Self.messagingTimeout)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.event() }
        }
        event()
    }

    // MARK: State for `status`

    var teamsPID: pid_t? { Self.teams()?.processIdentifier }

    /// The floating window as `teams-unfloat status` describes it.
    var floatingState: String {
        guard let pid = teamsPID else { return "Teams is not running" }
        let (state, unanswered) = Self.withBudget { () -> String in
            let windows = floatingWindows(pid: pid)
            guard !windows.isEmpty else { return "none" }
            let onScreen = Self.serverWindows(pid: pid, onScreenOnly: true)
            if windows.contains(where: { !Self.isMinimized($0) && Self.isListed($0, in: onScreen) }) {
                return "showing"
            }
            return "minimized or out of view"
        }
        return unanswered ? "unknown, Teams is not responding" : state
    }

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
            return false
        }
        let pid = app.processIdentifier
        return Self.withBudget {
            observe(pid: pid)
            let windows = floatingWindows(pid: pid)
            guard !windows.isEmpty else { return }
            let onScreen = Self.serverWindows(pid: pid, onScreenOnly: true)
            for window in windows where Self.isListed(window, in: onScreen) {
                minimize(window, pid: pid, settled: settled, known: true, via: settled ? "check" : "event")
            }
        }.unanswered
    }

    /// `known`: already found to be the floating window by this check, so its
    /// shape is not matched again.
    private func minimize(_ window: AXUIElement, pid: pid_t, settled: Bool, known: Bool = false, via source: String) {
        guard !minimizingQuietly,
              known || isFloatingWindow(window, pid: pid),
              let app = NSRunningApplication(processIdentifier: pid)
        else { return }
        // Focus matters only while Teams is active, so it is asked for only then.
        let isFocused = app.isActive && (focusedWindow(pid: pid).map { CFEqual($0, window) } ?? false)
        guard Rules.shouldMinimize(
            isMinimized: Self.isMinimized(window), teamsIsActive: app.isActive, isFocused: isFocused, settled: settled)
        else { return }
        guard Rules.shouldMinimizeQuietly(
            teamsIsActive: app.isActive, teamsIsHidden: app.isHidden,
            secondsSinceLastQuiet: Date().timeIntervalSince(lastQuietMinimize))
        else {
            if Self.setMinimized(window) {
                minimizedCount += 1
                Log.info("minimized the floating window (\(source))")
            }
            return
        }
        // Hidden, Teams' windows are off screen, and a window minimized then
        // goes to the Dock with no animation. Shown again, Teams brings back
        // its other windows and leaves that one in the Dock [F22].
        minimizingQuietly = true
        lastQuietMinimize = Date()
        app.hide()
        DispatchQueue.main.asyncAfter(deadline: .now() + Rules.hideSettle) { [weak self] in
            let done = Self.setMinimized(window)
            DispatchQueue.main.asyncAfter(deadline: .now() + Rules.hideSettle) {
                app.unhide()
                guard let self else { return }
                self.minimizingQuietly = false
                if done {
                    self.minimizedCount += 1
                    Log.info("minimized the floating window quietly (\(source))")
                } else {
                    // Checked again once Teams answers.
                    self.event(unanswered: true)
                }
            }
        }
    }

    // MARK: Notifications

    /// Watched only once Teams has accepted both notifications; until then each
    /// check, retried while Teams does not answer, tries again [F31].
    private func observe(pid: pid_t) {
        guard pid != observedPID else { return }
        stopObserving()
        var created: AXObserver?
        guard AXObserverCreate(pid, Self.callback, &created) == .success, let new = created else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let app = AXUIElementCreateApplication(pid)
        // The meeting window losing focus to another Teams window can bring the
        // floating window back without a new one.
        for name in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification] {
            guard Self.answered(AXObserverAddNotification(new, app, name as CFString, refcon)) == .success
            else { return }
        }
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
        Self.answered(AXObserverAddNotification(observer, window, kAXTitleChangedNotification as CFString, refcon))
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

    /// Notes a call Teams did not answer in time.
    @discardableResult
    private static func answered(_ error: AXError) -> AXError {
        if error == .cannotComplete { unanswered = true }
        return error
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
        return answered(AXUIElementCopyAttributeValue(element, name as CFString, &value)) == .success ? value : nil
    }

    private static func title(_ window: AXUIElement) -> String? {
        attribute(window, kAXTitleAttribute) as? String
    }

    private static func isMinimized(_ window: AXUIElement) -> Bool {
        (attribute(window, kAXMinimizedAttribute) as? Bool) == true
    }

    /// Whether Teams minimized it.
    private static func setMinimized(_ window: AXUIElement) -> Bool {
        guard inBudget else { return false }
        return answered(AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue))
            == .success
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

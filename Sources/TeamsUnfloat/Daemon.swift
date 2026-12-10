// `teams-unfloat run`: the service itself, as launchd runs it.
//
// No Dock icon, no menu bar, no windows. SIGTERM and SIGINT quit.
//
// Accessibility: macOS gives the permission to whatever process launched the
// service. Started by launchd, that is this binary, identified by its path and
// signature [F6, F7]. Without the permission nothing works, so the service
// asks once, which adds it to the list in System Settings, and starts the
// moment it is allowed. If the permission is taken away while it runs, it
// exits, and launchd starts a fresh process that waits for it again [F26].

import AppKit

final class Daemon {
    private let unfloater = Unfloater()
    /// Whether it has started watching Teams; read by `status` too.
    private let running = Shared(false)
    private var permissionTimer: Timer?
    private var permissionCheck: DispatchWorkItem?
    private var permissionObserver: PermissionObserver?
    private var signals: [DispatchSourceSignal] = []
    private let launched = Date()

    /// Posted to every process when the Accessibility list changes [F26].
    static let permissionChanged = Notification.Name("com.apple.accessibility.api")

    /// When the notification arrives, `AXIsProcessTrusted` still gives the old
    /// answer; within half a second it gives the new one [F26]. Twice that, to
    /// be safe.
    static let permissionSettle: TimeInterval = 1

    /// While waiting for the permission, also checked this often, in case the
    /// notification does not come. Rare enough to cost nothing.
    static let permissionFallback: TimeInterval = 60

    /// Any exit but 0 makes launchd start the service again; 75 is
    /// `EX_TEMPFAIL`, "try again later".
    static let restartExitCode: Int32 = 75

    /// Left by a service that exits because the permission was taken away, and
    /// removed once it is granted again, so the services launchd starts in
    /// between wait without asking: switched off on purpose, it should not
    /// bring the permission dialog back.
    static var permissionTakenMarker: String {
        (Control.directory as NSString).appendingPathComponent("teams-unfloat.permission-taken")
    }

    /// Whether to ask for the permission, which shows the system's dialog: only
    /// when it has not been taken away from an earlier run.
    static func shouldPromptForPermission(takenAwayBefore: Bool) -> Bool { !takenAwayBefore }

    enum PermissionAction: Equatable { case start, restart, none }

    /// What to do once the Accessibility list has changed: start when the
    /// permission arrives; when it is taken away, exit to be started afresh,
    /// since this process would not see it given back [F26].
    static func afterPermissionChange(running: Bool, trusted: Bool) -> PermissionAction {
        switch (running, trusted) {
        case (false, true): return .start
        case (true, false): return .restart
        default: return .none
        }
    }

    func run() -> Never {
        // A control client that hangs up before its answer would otherwise
        // kill the service when the answer is written. Ignored for the whole
        // process, before the socket opens, since the socket's own option
        // cannot be set once the client is gone [F32].
        signal(SIGPIPE, SIG_IGN)
        if Control.request("ping", timeout: 1) != nil {
            fputs("teams-unfloat: already running (\(Control.path))\n", stderr)
            exit(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        // Without the socket, `status` cannot reach this service and a second
        // one would not see it running, so a broken socket means a restart.
        // Held strongly: the daemon lives as long as the process, and a way out
        // must never depend on it still being there.
        let served = Control.serve({ [weak self] in self?.answer($0) ?? "" }) { reason in
            DispatchQueue.main.async {
                Log.warn("control socket stopped accepting (\(reason)); restarting")
                self.quit(Self.restartExitCode)
            }
        }
        guard served else {
            fputs("teams-unfloat: cannot open the control socket at \(Control.path)\n", stderr)
            exit(1)
        }
        handleSignals()
        // AppKit holds back distributed notifications from an app that is not
        // active, and this one never is, so they are asked for at once [F27].
        permissionObserver = PermissionObserver { [weak self] in self?.permissionDidChange() }
        Log.info("teams-unfloat \(version) started, pid \(getpid())")
        Unfloater.showTeamsLeftHidden()

        if AXIsProcessTrusted() {
            start()
        } else {
            let takenAway = FileManager.default.fileExists(atPath: Self.permissionTakenMarker)
            if Self.shouldPromptForPermission(takenAwayBefore: takenAway) {
                Log.warn("no Accessibility permission yet; waiting for it")
                // Adds teams-unfloat to the list in System Settings, so there is a switch to flip.
                _ = AXIsProcessTrustedWithOptions(
                    [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            } else {
                Log.warn("Accessibility permission was switched off; waiting for it to be switched on")
            }
            waitForPermission()
        }

        app.run()
        exit(0)
    }

    private func start() {
        guard !running.current else { return }
        running.update { $0 = true }
        try? FileManager.default.removeItem(atPath: Self.permissionTakenMarker)
        permissionTimer?.invalidate()
        permissionTimer = nil
        unfloater.start()
        Log.info("watching for Teams' floating meeting window")
    }

    private func waitForPermission() {
        guard permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(
            withTimeInterval: Self.permissionFallback, repeats: true
        ) { [weak self] _ in self?.checkPermission() }
    }

    private func permissionDidChange() {
        permissionCheck?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.checkPermission() }
        permissionCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.permissionSettle, execute: item)
    }

    /// `confirming`: the second reading before a restart, which exits only if
    /// it agrees with the first, so that one wrong answer after a change to
    /// another app's entry does not restart the service.
    private func checkPermission(confirming: Bool = false) {
        switch Self.afterPermissionChange(running: running.current, trusted: AXIsProcessTrusted()) {
        case .start:
            Log.info("Accessibility permission granted")
            start()
        case .restart:
            guard confirming else {
                let item = DispatchWorkItem { [weak self] in self?.checkPermission(confirming: true) }
                permissionCheck = item
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.permissionSettle, execute: item)
                return
            }
            Log.warn("Accessibility permission taken away; restarting to wait for it")
            FileManager.default.createFile(atPath: Self.permissionTakenMarker, contents: nil)
            quit(Self.restartExitCode)
        case .none:
            break
        }
    }

    private func handleSignals() {
        for (sig, name) in [(SIGTERM, "SIGTERM"), (SIGINT, "SIGINT")] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            // Held strongly, like the socket's: SIGTERM is ignored otherwise,
            // so a stop must never depend on the daemon still being there.
            source.setEventHandler {
                Log.info("\(name): quitting")
                self.quit(0)
            }
            source.resume()
            signals.append(source)
        }
    }

    /// Every way out once running: shows Teams again if a quiet minimize has it
    /// hidden, so that it is not left hidden [F33], and removes the socket.
    /// `teams-unfloat stop` and `restart` arrive here as SIGTERM [F34]. Signals
    /// and the minimize's steps both run on the main thread, so a quit comes
    /// between two steps, never during one.
    private func quit(_ code: Int32) -> Never {
        unfloater.showTeamsAgain(quitting: true)
        Control.removeSocket()
        exit(code)
    }

    // MARK: Control socket

    /// Called on the socket's thread, which reads only what is `Shared`, so
    /// that it answers at once even while the main thread waits for Teams.
    private func answer(_ command: String) -> String {
        switch command {
        case "ping": return "pong\n"
        case "status": return status()
        default: return "unknown command: \(command)\n"
        }
    }

    private func status() -> String {
        let up = Int(Date().timeIntervalSince(launched))
        let report = unfloater.report.current
        let teams = report.teamsPID.map { "running, pid \($0)" } ?? "not running"
        let floating = !running.current ? "waiting for Accessibility permission"
            : report.checked.map {
                "\(report.floating) (checked \(Self.duration(Int(Date().timeIntervalSince($0)))) ago)"
            } ?? report.floating
        return [
            "version:         \(version)",
            "pid:             \(getpid())",
            "uptime:          \(Self.duration(up))",
            "binary:          \(CommandLine.executable)",
            "accessibility:   \(AXIsProcessTrusted() ? "allowed" : "NOT ALLOWED (System Settings → Privacy & Security → Accessibility, or Device Control and Data Access on macOS 27)")",
            "teams:           \(teams)",
            "floating window: \(floating)",
            "minimized:       \(report.minimizedCount) since start",
        ].joined(separator: "\n") + "\n"
    }

    static func duration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        if seconds < 86400 { return "\(seconds / 3600)h \(seconds % 3600 / 60)m" }
        return "\(seconds / 86400)d \(seconds % 86400 / 3600)h"
    }
}

/// Hears `com.apple.accessibility.api`. The selector form, unlike the block
/// form, can ask for immediate delivery [F27].
private final class PermissionObserver: NSObject {
    private let changed: () -> Void

    init(_ changed: @escaping () -> Void) {
        self.changed = changed
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(notified), name: Daemon.permissionChanged, object: nil,
            suspensionBehavior: .deliverImmediately)
    }

    @objc private func notified(_ notification: Notification) { changed() }
}

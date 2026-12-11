# Implementation

What teams-unfloat must do, the macOS and Teams behaviour that dictates how, and how the code is wired to it. Every rule that looks arbitrary exists because of a platform fact in [Platform facts](#platform-facts); the code cites it as **[Fn]**.

[README.md](README.md) covers using teams-unfloat. The decision logic is specified by tests rather than prose: what gets minimized and when, how, and the launchd file. Where a section says **Specified by** a test file, the test names state each rule and its reason, and `swift test` checks them. This document keeps what tests cannot reach: what macOS and Teams do, and how the pieces are wired to them.

## Required behaviour

- When Teams shows its floating meeting window, minimize it: whether you are in another app, or in Teams with the meeting window minimized.
- Never take your focus away, and leave the floating window alone while you click it.
- Minimize it without the minimize animation where possible.
- Never touch any other window, and never quit Teams. Teams is hidden only for the tenth of a second a quiet minimize takes, and never left hidden, even when the service stops in that tenth of a second.
- Cost nothing noticeable: no work at all between events, and no timer that runs on its own.

## Platform facts

Each is labelled *observed*, *documented* or *believed*. Relabel a fact when it is confirmed or disproved.

### Teams

- **F1.** Teams for macOS has the bundle ID `com.microsoft.teams2`. When the meeting window goes out of view (another Space, another app in front), Teams shows a floating window titled `Meeting compact view | <meeting title>`, with the Accessibility subrole `AXSystemDialog`, at window level 19 (normal windows are at 0), on every Space at once. Teams has no setting to turn it off. *(observed on Teams with Edge WebView 156; the setting's absence: documented by Microsoft's message center item MC1266027, which announces the window and no opt-out)*
- **F2.** Teams creates a new floating window each time the meeting window goes out of view. Accessibility posts `AXWindowCreated` for it with the title already set, within about a millisecond. *(observed)*
- **F3.** Teams keeps the floating window after the meeting window is back in view and takes it off screen itself. Accessibility still lists it, not minimized, so only the window server's on-screen list (`CGWindowListCopyWindowInfo` with `optionOnScreenOnly`) says whether it is showing. Window titles from that list need Screen Recording permission, so the floating window is matched by its frame against Accessibility's. *(observed; the titles: documented)*
- **F4.** The floating window exposes a close button through Accessibility, but pressing it does nothing. *(observed)*
- **F5.** Setting `kAXMinimizedAttribute` minimizes the floating window to the Dock, with the minimize animation, which System Settings offers as Genie or Scale and never off. Restoring it from the Dock posts `AXWindowDeminiaturized`. *(observed)*
- **F29.** In a call, the floating window is the only Teams window with the subrole `AXSystemDialog` or at level 19, and it is 465×249 points. The meeting window, the main window, the join window and a chat popped out of the meeting are `AXStandardWindow` at level 0; while the floating window shows, the meeting and main windows report `AXDialog`. When Accessibility first lists the floating window, the window server may not list it yet; half a second later it does. Teams' notifications and incoming-call windows have not been checked. *(observed on macOS 27.2, in a call with one participant)*
- **F30.** When you minimize the meeting window and Teams stays the active app, with another of its windows focused, Teams shows the floating window and keeps it on screen. *(observed)*

### Permission, signing, launchd

- **F6.** The Accessibility permission belongs to the *responsible* process. Started by launchd, that is the binary itself. Started from a shell, it is the terminal app, whatever binary runs. *(observed)*
- **F7.** An unbundled binary's permission is keyed to its **path** and its code signature's designated requirement. Same path, same certificate: the permission survives rebuilds. Another path, or an ad-hoc signature (which changes with every build): it must be granted again. *(observed)*
- **F8.** If the binary has a reverse-DNS signing identifier, or an `Info.plist`, tccd files the permission under a **bundle ID**, then fails to find an app with that ID and denies. The entry shows in System Settings with a folder icon; turning it on does nothing. *(observed in scope, by the same author)*
- **F9.** An untrusted self-signed code-signing certificate works for `codesign` and gives a stable designated requirement. `security find-identity -v` hides untrusted certificates; without `-v` it lists them. *(observed)*
- **F10.** Overwriting a signed binary in place while it runs is widely reported to get the process killed, because the kernel caches the old signature. Replacing the file by rename gives the new binary a new inode and cannot hit this. *(believed)*
- **F11.** launchd agents do not inherit the shell's environment, and `$TMPDIR` can differ between them. *(documented)* `confstr(_CS_DARWIN_USER_TEMP_DIR)` gives the same directory to both. *(observed)*
- **F12.** `log stream` shows `notice` and above by default; `info` and `debug` messages are hidden. *(documented)*
- **F13.** An Accessibility entry for a path stays switched on when a binary signed with another certificate replaces the one at that path, but does not apply to it: `AXIsProcessTrusted` stays false until the entry is removed with **−** and the binary added again. `tccutil reset Accessibility` takes only bundle IDs, so it cannot remove a bare binary's entry. *(observed)*
- **F14.** `launchctl bootstrap` straight after `bootout` of the same label can fail transiently with an I/O error. *(believed)*
- **F26.** macOS posts the distributed notification `com.apple.accessibility.api`, with no details, to every process whenever the Accessibility list changes. When it arrives, `AXIsProcessTrusted` still gives the old answer; within half a second it gives the new one. A process that loses the permission while it runs does not get it back: switched on again, `AXIsProcessTrusted` stays false for that process (still after 9 minutes), while a new process gets true at once. *(observed on macOS 27.2)*
- **F27.** A background app that is never active, as the service is, gets `com.apple.accessibility.api` when its observer asks for immediate delivery. *(observed on macOS 27.2)* Without that, AppKit holds back distributed notifications from an app that is not active. *(believed)*
- **F28.** On macOS 27 the Accessibility list in System Settings → Privacy & Security is called **Device Control and Data Access**. The URL `x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility` still opens it. *(observed on macOS 27.2)*
- **F31.** An Accessibility call into an app that does not answer waits for the messaging timeout, then fails with `kAXErrorCannotComplete`. `AXUIElementSetMessagingTimeout` on the system-wide element sets the timeout for every element the process asks; on any other element, for that one element only, not for others equal to it. *(documented, in `AXUIElement.h`)* The default is about 6 seconds. *(believed)*
- **F32.** Writing to a socket whose peer has closed raises `SIGPIPE`, which kills the process, unless `SIGPIPE` is ignored or the socket has `SO_NOSIGPIPE`. *(documented)* Setting `SO_NOSIGPIPE` on an accepted socket fails when the client has already closed it, so the write that follows still raises `SIGPIPE`. *(observed on macOS 27.2)*

### Homebrew

- **F15.** Homebrew installs each version of a formula into its own Cellar directory, so the binary's real path changes with every upgrade. `var` is shared by all versions. *(observed)*
- **F16.** Homebrew 7 labels a formula's service `sh.brew.<name>`; services started by older versions keep `homebrew.mxcl.<name>`. `brew services stop` removes the agent's file. `brew upgrade` does not restart a running service. *(observed)*
- **F17.** A formula that installs a prebuilt, signed binary with `bin.install` leaves it byte for byte as released, signature intact. *(observed)*
- **F18.** Homebrew 7 refuses to load a formula from a third-party tap until the user runs `brew trust <tap>`. *(observed)*

### Windows that cannot be hidden another way

- **F19.** macOS keeps part of a window on screen when it is moved past an edge: about 40 points of a 465-point-wide window at the left or right, about 32 points at the bottom, and none above the menu bar. Teams' floating window ignores a size change. *(observed)*
- **F20.** Hiding Teams (as ⌘H does) is instant, with no animation, but hides every Teams window, the meeting window included. Unhidden, Teams draws the floating window before the meeting window. *(observed)*
- **F21.** When `AXWindowCreated` arrives for the floating window, the meeting window can still be on screen while a Space switch animates, so the window server's list is not yet final; it is a fraction of a second later. *(believed)*
- **F22.** A window of a hidden app minimized through Accessibility goes to the Dock with no animation, and stays minimized when the app is shown again; the app's other windows come back. Hide, minimize and unhide, 50ms apart, took about 100ms. *(observed on a TextEdit window in a screen recording, and on Teams' floating window by eye)*
- **F23.** Hiding the active app makes another app active, and showing it again does not make it active. *(observed)*
- **F24.** A window covered by another app's window is still in the window server's on-screen list. So with another app in front of the meeting window on the same Space, the meeting window counts as on screen while Teams shows the floating window over the other app. *(observed, in a phone video of the floating window over Slack)*
- **F25.** Screen recordings and screenshots do not capture Teams' floating window, so it can only be checked by eye or with a camera. *(observed)*
- **F33.** `NSRunningApplication.unhide()` only asks the app to show itself; it takes effect a moment later. An `NSRunningApplication` kept updates `isHidden` only as the main thread handles events, which it does not inside a signal handler's block; a new one, made for the pid, reports the current state. Whether the request survives the asking process exiting straight after is not known. *(believed)*
- **F34.** `launchctl kickstart -k` and `launchctl bootout` stop a running agent with `SIGTERM`. *(observed on macOS 27.2, with an agent that logs the signal it gets)*
- **F35.** Hiding and showing another app with `NSRunningApplication` needs no Accessibility permission. *(believed)*

## Non-goals and known gaps

- **Animation in two cases.** When you have hidden Teams yourself, or within 2 seconds of the last quiet minimize, the window is minimized with the animation **[F5]**. Other ways to remove the window fail: moving it off screen leaves part of it showing **[F19]**, closing it does nothing **[F4]**, and making another app's window transparent or moving it between Spaces needs System Integrity Protection partly off.
- **Other languages.** The floating window is found by its English title, or by its subrole, level and size together **[F1, F29]**. Teams in another language has not been tried. If Teams gives the window another size there, or on another display, teams-unfloat leaves it alone.
- **Teams' notifications** have not been checked against that match **[F29]**. Requiring all three makes one being taken for the floating window unlikely.
- **Killed and not started again.** A service killed with `kill -9` during a quiet minimize leaves Teams hidden until launchd starts it again, within seconds. One kept stopped instead leaves Teams hidden until you show it; when a later start still shows it is **specified by** `RulesTests.swift`.
- **A stop that does not see Teams shown.** If Teams takes longer than the wait to show after a `stop` during a quiet minimize, the file stays, and a `start` soon after shows Teams even if you have hidden it since.
- **Classic Teams** (`com.microsoft.teams`) is not watched.
- **Several displays** have not been tried.

## Architecture

| Type | File | Job |
|---|---|---|
| `Rules` | `Rules.swift` | The decisions: what is the floating window, whether to minimize it and whether quietly. Pure, tested |
| `Timing` | `Timing.swift` | When to check: after each event, again when Teams does not answer; the steps of a quiet minimize. Runs on an injected clock, tested |
| `Unfloater` | `Unfloater.swift` | Asks Accessibility and the window server, and acts on `Rules` when `Timing` says |
| `Daemon` | `Daemon.swift` | `teams-unfloat run`: permission, signals, the control socket's answers |
| `Service` | `Service.swift` | launchd and `brew services`: start, stop, restart, status, uninstall |
| `Control` | `Control.swift` | The control socket |
| `main` | `main.swift` | The command line |

Everything runs on the main thread except the control socket's, which reads only the report the main thread keeps for it.

## Unfloater

- Events, and nothing else, start work: an `AXObserver` on Teams for `AXWindowCreated` and `AXFocusedWindowChanged`; on each new window `AXTitleChanged` **[F2]**; and `NSWorkspace` notifications for another Space, another active app, and an app launching or quitting. Each notification names its app, and the app left is the one activated before; which of them start a check is decided in `Rules`.
- Each event runs a check at once and again 0.3s and 1s later, replacing the checks of the event before **[F21]**. A check minimizes a floating window that is on screen **[F3]**; a new floating window is minimized at once **[F2]**, or, when it is found by its shape rather than its title, by the check 0.3s later **[F29]**.
- A floating window is one with the English title, or with the subrole, level and size of F29. The level is the window server's, found by matching frames; its list is copied only for a window whose subrole matches **[F3, F29]**.
- Every Accessibility call times out after 0.5s, set once on the system-wide element, and a check stops calling Teams after 1s **[F31]**. Each call's answer is sorted into done, unanswered (`kAXErrorCannotComplete`, or out of time) and refused (any other error); which of them lead to a retry is decided in `Timing`, and when Teams counts as watched in `Rules`.
- Each check records what it found in a report behind a lock: Teams' pid, the floating window's state, when it checked, and how many were minimized. `status` answers from it on the control socket's thread, without waiting for the main thread or asking Teams.
- Minimizing is quiet when `Rules` allows it: hide Teams, set `kAXMinimizedAttribute` 50ms later, unhide 50ms after that **[F22]**. `Timing` skips checks in between, when Teams' windows are hidden by teams-unfloat, not by you. Before hiding Teams it writes Teams' pid and the time to `teams-unfloat.teams-hidden` beside the control socket, and removes the file once Teams is shown again. Every exit of the service, `stop` and `restart` included **[F34]**, shows Teams first if it is hidden, waits up to half a second for it to be shown, and keeps the file only if it was not **[F33]**. A service that dies without exiting leaves the file too. The next service reads it before it waits for the permission **[F35]**; when `Rules` says to show Teams, it does, and waits for Teams to be shown before the first check, which would otherwise take Teams for hidden by you. Otherwise the window is minimized with the animation **[F5]**: always while Teams is active, since hiding Teams would take your focus **[F23]**.
- While Teams is active, a floating window is minimized only by the checks after an event, giving Teams time to remove it itself when the meeting window is back in view **[F3, F30]**, and not while it has focus. "Teams is active" means it is the active app, not that a Teams window is on screen **[F24]**.

**Specified by** `Tests/TeamsUnfloatTests/RulesTests.swift` and `Tests/TeamsUnfloatTests/TimingTests.swift`.

## Service

### `teams-unfloat run` (Daemon)

1. If the control socket answers `ping`, another instance runs: exit 1.
2. `NSApplication.shared` with activation policy `.prohibited`: no Dock icon, no menu bar.
3. Ignore `SIGPIPE`, before the socket opens, so a client that hangs up before its answer cannot kill the service **[F32]**. Open the control socket and install signal handlers: `SIGTERM` and `SIGINT` remove the socket and exit 0, so launchd does not restart it. If the socket stops accepting connections, exit with 75 to be restarted: without it, `status` cannot reach the service, and a second one would not see it running. Every exit shows Teams again first if a quiet minimize has it hidden **[F33]**.
4. If an earlier service left `teams-unfloat.teams-hidden`, it stopped during a quiet minimize: read and remove the file, and show Teams again when `Rules` says to **[F35]**. **Specified by** `Tests/TeamsUnfloatTests/RulesTests.swift`.
5. Observe `com.apple.accessibility.api` with immediate delivery **[F26, F27]**. If `AXIsProcessTrusted()`: start. Otherwise call `AXIsProcessTrustedWithOptions` with the prompt once, which adds the binary to the list in System Settings **[F6]**, and wait.
6. On each notification, check the permission a second later **[F26]**: granted, start; taken away while running, and still so a second later, exit with 75 so that launchd starts a fresh process, which waits for it again without the prompt: a file `teams-unfloat.permission-taken` beside the control socket says the permission was switched off, and is removed once it is granted. While waiting, also check every 60 seconds, in case no notification comes. **Specified by** `Tests/TeamsUnfloatTests/ServiceTests.swift`.
7. `NSApp.run()`.

### Control socket

`confstr(_CS_DARWIN_USER_TEMP_DIR)` + `teams-unfloat.sock`, mode 0600 **[F11]**. One request per connection: the client writes a command and a newline, reads text to EOF. What the server does after each `accept` error is **specified by** `ServiceTests.swift`. `ping` answers `pong`; `status` answers version, pid, uptime, binary path, permission, and from the latest check Teams' pid, the floating window's state with how long ago it was checked, and how many were minimized. Commands run from a shell go through the socket because they have the terminal's permission, not the service's **[F6]**.

### launchd

Label `io.github.np25071984.teams-unfloat`, file `~/Library/LaunchAgents/<label>.plist`, domain `gui/<uid>`. The file's contents are **specified by** `Tests/TeamsUnfloatTests/ServiceTests.swift`: this binary's real path **[F7]** with `run`, start at login, restart after a crash but not a clean exit, interactive, GUI sessions only. Output outside the unified log goes to `~/Library/Logs/teams-unfloat.log`.

- **start**: write the file if its contents differ; bootstrap, or bootout and bootstrap if it changed, or kickstart if loaded and not running. Then wait for the socket; if the permission is missing, say so and open the Accessibility pane.
- **stop**: `bootout`, then remove the file, so it stays off at the next login until `start` writes it again.
- **restart**: as start if not loaded or changed, else `kickstart -k`.
- `bootstrap` is retried every 200ms for up to 3s **[F14]**.
- **uninstall**: bootout, remove the plist, the log, the files left beside the control socket, and the binary.

`brew services` owns the service when its agent file exists (`sh.brew.teams-unfloat`, or `homebrew.mxcl.teams-unfloat` **[F16]**), or when the binary is Homebrew's: in a Cellar, or the service's copy in `var/teams-unfloat` (**specified by** `ServiceTests.swift`). Start, stop and restart then run `brew services <cmd> teams-unfloat`.

The formula, `Formula/teams-unfloat.rb` in this repository, installs the signed release rather than building from source, which would sign ad hoc **[F7, F17]**. Its post-install steps copy the binary to `var/teams-unfloat/teams-unfloat` by rename **[F10]**, and its service runs that copy: a path that stays the same across versions **[F15]**, so `brew upgrade` keeps the permission. Users trust the tap before installing **[F18]**.

### Logging

Unified log, subsystem `io.github.np25071984.teams-unfloat`, at `notice` **[F12]**: start, permission, and each minimize.

### Build, sign, install

- `swift build -c release`, executable `teams-unfloat`, macOS 13+. Releases are universal.
- Sign with `--identifier teams-unfloat`: plain, no `Info.plist` **[F8]**. The identity is `$TEAMS_UNFLOAT_SIGN_IDENTITY`, else the first *Developer ID Application*, *Apple Development* or *Teams Unfloat Dev* certificate (`find-identity` without `-v` **[F9]**), else ad hoc with a warning **[F7]**.
- Releases: a pushed `v*` tag runs `.github/workflows/release.yml`, which checks the tag against `version`, runs the tests, imports the release certificate into a temporary keychain, builds universal, checks the designated requirement, and publishes `teams-unfloat-macos.tar.gz` with its SHA-256 and the version's `CHANGELOG.md` entry.
- `install.sh` downloads the archive and checksum, verifies the checksum, the signature and the exact designated requirement, installs by rename **[F10]** to `~/.local/bin/teams-unfloat`, and runs `teams-unfloat restart`.

### Release certificate

Releases are signed with a self-signed code-signing certificate named **teams-unfloat release**. Its key lives only in the GitHub `release` environment's secrets, `TEAMS_UNFLOAT_RELEASE_P12` (the exported `.p12`, base64) and `TEAMS_UNFLOAT_RELEASE_P12_PASSWORD`. The designated requirement it gives, `identifier "teams-unfloat" and certificate leaf = H"96a3c4436ab5214fb81368c710dc42215dfdfa99"`, is written in `install.sh` and `release.yml`, which refuse anything else. Losing the key means a new certificate, and every user granting the permission again **[F7]**.

## Constants

Named on the type that owns them, with the reason:

| Constant | Value | Where |
|---|---|---|
| Checks after an event | 0.3s, 1s | `Timing.settleDelays` **[F21]** |
| Steps of a quiet minimize | 50ms | `Timing.hideSettle` **[F22]** |
| Wait for Teams to be shown, quitting or starting | 0.5s, looking every 10ms | `Rules.showWait`, `Rules.showPoll` **[F33]** |
| No second quiet minimize within | 2s | `Rules.quietRepeatGuard` **[F20]** |
| Frame tolerance | 1pt | `Rules.frameTolerance` |
| Show Teams again at start, after a quiet minimize cut short within | 60s | `Rules.hiddenRecoveryWindow` |
| The floating window's subrole, level, size | `AXSystemDialog`, 19, 465×249 | `Rules.floatingSubrole`, `floatingLayer`, `floatingSize` **[F29]** |
| Permission check after its notification | 1s | `Daemon.permissionSettle` **[F26]** |
| Permission check while waiting, without a notification | 60s | `Daemon.permissionFallback` |
| Accessibility call timeout | 0.5s | `Unfloater.messagingTimeout` **[F31]** |
| Calls into Teams per check | 1s | `Rules.checkBudget` **[F31]** |
| Check again after Teams did not answer | 0.5s, up to 10 times | `Timing.retryDelay`, `Timing.maxRetries` **[F31]** |
| A command's wait for the service's answer | 5s | `Control.requestTimeout` |
| Accept again when out of descriptors or memory | 1s | `Control.acceptBackOff` |
| Bootstrap retry | 200ms × 15 | `Service.bootstrap` **[F14]** |

## Verification

A change is done when `swift test` passes and these do, on a real desktop during a Teams call:

- [ ] Leaving the meeting's Space minimizes the floating window, once, with no animation and no flicker of other windows. Check by eye: recordings do not show the floating window **[F25]**.
- [ ] Putting another app in front of the meeting window, on the same Space, does the same.
- [ ] Going back to the meeting's Space leaves the meeting window alone.
- [ ] Minimizing the meeting window while staying in Teams minimizes the floating window, with the animation, and Teams stays the active app.
- [ ] Restoring the meeting window from the Dock: Teams removes the floating window, and the meeting window stays.
- [ ] A service that died while it had Teams hidden is made up for at the next start: hide Teams with ⌘H, write its pid and `date +%s` to `teams-unfloat.teams-hidden` beside the control socket, and `teams-unfloat restart`; Teams shows again, and the log says so.
- [ ] `teams-unfloat status` shows the floating window's state and the count.
- [ ] Outside calls, and in a call while nothing changes, `top -pid <pid> -stats cpu,idlew` shows about 0% CPU and no idle wakeups.
- [ ] After `teams-unfloat stop` and logging out and in, the service is not running.
- [ ] Switching teams-unfloat off in the Accessibility list restarts the service (`teams-unfloat logs`); switching it on again starts it within about a second.
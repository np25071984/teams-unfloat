# Changelog

## 0.1.2 — 2026-12-10

- **Teams never left hidden.** To minimize without the animation, the service hides Teams for about a tenth of a second. If it is stopped or restarted in that moment, it now shows Teams again before it quits; if it crashes, it shows Teams again when launchd starts it, within seconds.
- **Less work while Teams is not running.** Switching apps no longer makes the service look for Teams' windows when Teams is not running.

Nothing to do when upgrading.

## 0.1.1 — 2026-12-04

- **Less work outside calls.** Switching between other apps, or another app launching or quitting, no longer makes the service look at Teams' windows. It still checks when you switch to or from Teams, and on every switch while a floating window is around. Nothing to do when upgrading.

## 0.1.0 — 2026-12-03

- **Any language.** The floating window is found by its shape as well as its English title, so Teams in another language is no longer left alone.
- **Inside Teams too.** Minimize the meeting window and stay in Teams, and the floating window is minimized too, with the animation, so Teams keeps your focus. A floating window restored from the Dock is no longer kept: it is minimized again once you click away from it.
- **Permission picked up at once.** The service starts within a second of the Accessibility permission being switched on. Switched off while it runs, it restarts and waits for it, without asking again.
- **No stalls.** A slow or hung Teams no longer freezes the service or `teams-unfloat status`, which now answers at once and says when Teams is not responding. A `status` that gives up early no longer crashes the service.

## 0.0.1 — 2026-11-14

First release. teams-unfloat minimizes Microsoft Teams' floating meeting window when it appears, without the minimize animation, whether you leave the meeting for another Space or another app. A floating window you restore from the Dock stays until you go back to the meeting window or minimize it yourself. It wakes only on events, never on a timer, and `teams-unfloat stop` keeps it off until `teams-unfloat start`.
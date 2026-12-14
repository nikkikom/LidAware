# LidAwake

**Close your MacBook lid and keep working.** A tiny macOS menu bar app that stops your
Mac from sleeping on lid close — so **Claude Code**, **Codex**, builds, downloads, and
other long-running terminal jobs keep running with the laptop shut. No external display needed.

A focused, closed-lid alternative to **Amphetamine** / **Caffeine**.

<img src="docs/menu.png" width="354" alt="The LidAwake menu: the LidAwake switch is on with the status line Staying awake · Battery, below it Connected to Power and On Battery are both switched on under Keep awake when, followed by Turn Off External Display on Lid Close (checked), Repair Sleep Setup…, Uninstall LidAwake…, Launch at Login, About LidAwake, Check for Updates… and Quit.">

## Why

- macOS sleeps the instant you close the lid → your task dies mid-run.
- Clamshell mode needs an external monitor + keyboard you don't always have.
- LidAwake keeps the Mac awake lid-closed *and* switches the internal screen off, so nothing's wasted.

## Features

- **LidAwake switch** — pause or resume sleep prevention without clearing your AC, battery, or display preferences. The choice survives relaunches.
- ☕ / 🌙 **menu bar status** — staying awake vs. sleep enabled, at a glance.
- **Per power source** — independent AC and battery policies; auto-applied on plug/unplug.
- **Screen off when closed** — requests display sleep when the lid closes. With an external monitor attached, this is opt-in. Existing explicit preferences are preserved.
- **Launch at Login** (`⌘L`) — starts the installed copy, using SMAppService.mainApp.
- **Sleep restoration** — quitting restores the app's sleep override; the system daemon also restores it if the menu app crashes.
- **Manual update checks** — “Check for Updates…” checks [GitHub Releases](https://github.com/TurboKach/LidAwake/releases) and offers the newer release page.
- **Developer credits** — “About LidAwake” credits [TurboKach](https://github.com/TurboKach) and links to the source.
- Readable live status below the master switch, e.g. *“Sleep enabled · Battery”*.

Use the **LidAwake** switch at the top of the menu as the master control (`⌘E` while the
menu is open), then switch **Connected to Power** and/or
**On Battery** on under **Keep awake when:**. These two rows are switches, and the menu
stays open when you change them; click outside it to close it. With only AC switched on,
unplugging allows sleep and reconnecting keeps the Mac awake again. Turning the master off
restores sleep, stops LidAwake's display blanking, and dims the dependent controls while
keeping their selections. Setup, login, and update actions remain available. The master is
on only while at least one condition is on: switching off the last one turns the master off,
and turning the master on with none on switches both on. A fresh install starts with the
master off and both conditions on. Existing installs retain their saved power-source choices, which take effect after approval of the new service.

## How it works

Toggles `pmset disablesleep` (`0` = sleep, `1` = stay awake) — one live, system-wide
value, so LidAwake watches power changes and applies your per-source policy itself. The
status it shows comes from the `IOPMrootDomain` registry entry, which needs no process
launch. Decisions and the check after each write use `pmset -g` (on macOS 27, where that
output no longer lists `SleepDisabled`, the registry value instead). A write returns only
once the kernel has applied it. One signed LaunchDaemon owns the system-wide setting.
Its XPC service accepts the signed app from the same Developer ID team and checks
the active console account. The interface only exposes status, enable, restore, and
preparation for removal. A two-second registry check and power notifications handle
changes. With stable readings a full reconciliation runs once per minute.
An existing override without a recovery marker stays under external control.
Requires **macOS 27+ and Apple Silicon**.

> [!NOTE]
> Keeping a Mac awake lid-closed in a bag can get warm and drain the battery. Keep it
> ventilated; prefer AC-only if unsure.

## Install

1. Download `LidAwake.dmg` from [Releases](../../releases), open it, drag **LidAwake** → **Applications**.
2. For new signed releases, verify the publisher in macOS and compare the DMG with
   its published SHA-256 and GitHub attestation. If Gatekeeper blocks a download,
   keep quarantine enabled and build from reviewed source instead.

**First run.** Quit every older copy first. Run the signed app from /Applications.
Choose Enable Automatic Sleep Control and approve LidAwake under System Settings →
General → Login Items & Extensions. Approval of the background service and Launch at
Login are independent. If the service is disabled, enable it again before using sleep control.

**Upgrade.** No new sudoers entries are created. If the menu shows Remove Legacy Sleep
Rules, approve the new service first, then choose that command. The one-time migration
requests administrator approval for matching rules only. Unknown rules are retained.
If a previous version left a pending restore, choose Resolve Previous Sleep Setting.
Quit the old worker first. When sleep is already enabled, the app clears the journal
after checking the setting. Otherwise, choose Restore Sleep (administrator approval)
or Keep Current Setting if another tool needs it. Cancel leaves recovery pending.
The saved policy resumes after resolution. A warning stays visible while an enabled
policy is waiting for service approval.

On upgrades, use Check Previous Login Item before changing Launch at Login.
Allow access to System Events to check the current app path and confirm migration.
If you moved the app or denied access, inspect Login Items & Extensions manually
and remove any obsolete entry before confirming the manual check.

**Recovery.** The daemon journals its own changes under /private/var/db/local.lidawake.
It attempts restoration on XPC disconnect and on startup, including at boot when approved
and accessible. A revoked or missing service cannot guarantee recovery. Avoid concurrent
power managers. Two writes of the same global value are indistinguishable.

**Uninstall.** Use Uninstall LidAwake to restore sleep, remove recognized legacy rules,
unregister the daemon and login item, and remove local settings and the application.
Unregistering the daemon affects the whole Mac. Dragging to Trash cannot guarantee
cleanup. If the app is already gone, reinstall a signed copy and use its uninstall menu.

## Build

```sh
./build.sh                 # compile + bundle + install to /Applications
./build.sh --no-install    # build a local app without installing
swift test                # regression tests with simulated power settings
./release.sh --setup      # one-time local Keychain setup, see docs/release.md
./release.sh --check      # preflight without uploading
./release.sh --sign-only  # signed arm64 app
./release.sh --app        # notarize and staple the standalone arm64 app
./release.sh --dmg        # notarize and staple a signed arm64 DMG
./scripts/check-build.sh native  # verify architecture and macOS 27 target
```

Building the app needs full Xcode, not only the Command Line Tools, because the build
compiles the String Catalog with `xcrun xcstringstool`.

Both build paths use `Package.swift` for the macOS 27 deployment target and `Info.plist`
for bundle metadata. Before publishing a new release, increment `CFBundleShortVersionString`
and `CFBundleVersion` in `Info.plist`; use a corresponding GitHub release tag such as
`v1.2.0`. The update checker compares numeric stable versions, accepts an optional `v`
prefix, and never downloads or installs anything automatically. It contacts GitHub only
when you choose “Check for Updates…”.

The macOS CI workflow runs regression tests and verifies Apple Silicon builds. See [release setup](docs/release.md). See
[manual validation](docs/testing.md) for checks that require a real MacBook and displays.
The keep-awake lease integration in `docs/prompts/` remains a future feature.

## Credits

Developed by [TurboKach](https://github.com/TurboKach).
Source and releases: [TurboKach/LidAwake](https://github.com/TurboKach/LidAwake).

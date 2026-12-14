# LidAware

**LidAware is an independent fork of [LidAwake](https://github.com/TurboKach/LidAwake)
by [TurboKach](https://github.com/TurboKach), maintained by [nikkikom](https://github.com/nikkikom).**

Keep a MacBook awake with the lid closed while a build, download or terminal task runs.
Choose separate settings for battery and external power. No external display is required.

**Requirements** — Apple Silicon and macOS 27 or later.

## What changed in this fork

Compared with [LidAwake 1.3.2](https://github.com/TurboKach/LidAwake/tree/256aa5432d9736fc9ce44c4dba89d47d4ad1efa4), LidAware has the following changes.

- Replaces the old worker and passwordless sudo rules with a signed system daemon
  registered through SMAppService. The app and helper verify each other's signing identity.
- Records pending sleep restoration on disk. A failed command keeps the XPC connection
  open. If the app disconnects, the daemon attempts to restore its own change.
- Checks for an existing sleep override before writing, warns when the saved policy
  is waiting for approval, and makes external display blanking opt-in.
- Offers recovery for an old user journal and removes only recognized legacy rules
  with administrator approval. Modified rules are kept and reported.
- Adds Apple Silicon build checks, Developer ID signing, notarization and recovery tests.
  Manual update checks use only [LidAware releases](https://github.com/nikkikom/LidAware/releases).

## Switching from LidAwake

Quit LidAwake before starting LidAware. If you enabled a service in an earlier
LidAwake build, use that app’s uninstall command first to restore sleep and
unregister its service. Check Login Items & Extensions for an old login item.
Both apps control the same Mac-wide sleep setting. Avoid running them together.

LidAware uses its own bundle identifier, preferences and service registration.
Approve the new service and choose your power settings again. The legacy recovery
tools still recognize LidAwake’s old user journal and sudoers paths.

## Features

- **LidAware switch** — pause or resume sleep prevention without clearing your AC, battery, or display preferences. The choice survives relaunches.
- ☕ / 🌙 **menu bar status** — staying awake vs. sleep enabled, at a glance.
- **Per power source** — independent AC and battery policies; auto-applied on plug/unplug.
- **Screen off when closed** — requests display sleep when the lid closes. With an external monitor attached, this is opt-in. Existing explicit preferences are preserved.
- **Launch at Login** (`⌘L`) — starts the installed copy, using SMAppService.mainApp.
- **Sleep restoration** — quitting restores the app's sleep override; the system daemon also restores it if the menu app crashes.
- **Manual update checks** — “Check for Updates…” checks [GitHub Releases](https://github.com/nikkikom/LidAware/releases) and offers the newer release page.
- **Developer credits** — “About LidAware” identifies the fork maintainer and original author and links to this repository.
- Readable live status below the master switch, e.g. *“Sleep enabled · Battery”*.

Use the **LidAware** switch at the top of the menu as the master control (`⌘E` while the
menu is open), then switch **Connected to Power** and/or
**On Battery** on under **Keep awake when:**. These two rows are switches, and the menu
stays open when you change them; click outside it to close it. With only AC switched on,
unplugging allows sleep and reconnecting keeps the Mac awake again. Turning the master off
restores sleep, stops LidAware's display blanking, and dims the dependent controls while
keeping their selections. Setup, login, and update actions remain available. The master is
on only while at least one condition is on: switching off the last one turns the master off,
and turning the master on with none on switches both on. A fresh install starts with the
master off and both conditions on. Existing installs retain their saved power-source choices, which take effect after approval of the new service.

## How it works

Toggles `pmset disablesleep` (`0` = sleep, `1` = stay awake) — one live, system-wide
value, so LidAware watches power changes and applies your per-source policy itself. The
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

If no release is available yet, follow the [build instructions](#build).

1. Download `LidAware.dmg` from [Releases](https://github.com/nikkikom/LidAware/releases), open it, drag **LidAware** → **Applications**.
2. For new signed releases, verify the publisher in macOS and compare the DMG with
   its published SHA-256. If Gatekeeper blocks a download,
   keep quarantine enabled and build from reviewed source instead.

**First run.** Quit every older copy first. Run the signed app from /Applications.
Choose Enable Automatic Sleep Control and approve LidAware under System Settings →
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

**Recovery.** The daemon journals its own changes under /private/var/db/io.github.nikkikom.lidaware.
It attempts restoration on XPC disconnect and on startup, including at boot when approved
and accessible. A revoked or missing service cannot guarantee recovery. Avoid concurrent
power managers. Two writes of the same global value are indistinguishable.

**Uninstall.** Use Uninstall LidAware to restore sleep, remove recognized legacy rules,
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

The shared [Xcode project](LidAware.xcodeproj) builds the app and its helper, runs
the test suite and produces a macOS archive. [Xcode Cloud setup](docs/release.md#xcode-cloud)
covers the Apple workflow and local Developer ID notarization. [GitHub Actions](https://github.com/nikkikom/LidAware/actions/workflows/ci.yml)
checks repository files on Linux. See
[manual validation](docs/testing.md) for checks that require a real MacBook and displays.
The keep-awake lease integration in `docs/prompts/` remains a future feature.

## Credits

[TurboKach](https://github.com/TurboKach) created [LidAwake](https://github.com/TurboKach/LidAwake).
[nikkikom](https://github.com/nikkikom) maintains [LidAware](https://github.com/nikkikom/LidAware).
The original Git history is preserved. Earlier design notes and review reports refer to the project by its name at the time.

# Validation

`swift test` exercises the real control modules with simulated system settings. Tests
cover restoration on Quit and parent EOF, retry after a denied restore, recovery after
relaunch, journal failures, canceled toggles, master enable/disable and saved source
choices, power-source transitions, stable menu updates, command failures
and timeouts, exact sudo rules and legacy migration, login paths, and update comparisons.
`./scripts/test-recovery.sh` additionally kills a simulated GUI, including during an
in-flight write, and checks restoration using a legacy pipe test fixture. ServiceTests separately exercises anonymous XPC and the daemon coordinator.
No test changes the host's power settings, sudoers files, or login items.

`./scripts/build-app.sh native` produces an ad-hoc CI bundle. Use ./release.sh --sign-only for a working service.
`./scripts/check-build.sh native` checks the signature, plist, and both macOS 26
Mach-O deployment targets. `./scripts/check-strings.sh` checks that every text in the
code is in `Localization/Localizable.xcstrings` with an English and a Russian value.
GitHub Actions checks scripts and metadata on Linux. Use the shared LidAware scheme
for native tests and archives on a Mac or in Xcode Cloud. The registry test runs
only when LIDAWARE_REAL_REGISTRY_TEST is set to 1 on a suitable host.

## Manual checks before publishing on macOS 26 and 27

Use a separate ventilated Apple Silicon Mac with a known initial sleep state.
Run the Developer ID build from /Applications. Record the original state with
ioreg -r -c IOPMrootDomain -d 1 and check SleepDisabled after each transition.

1. Decline setup, then approve it in Login Items & Extensions. Check the service with
   launchctl print system/io.github.nikkikom.lidaware.helper. No new sudoers rule should appear.
2. Confirm separate registration of the login item, sleep policies on AC and battery,
   menu switches, English and Russian dialogs, external display preference and lid reopen.
3. Check another app instance cannot take over an active connection. Switch console users.
   Test Quit, loss of the GUI connection, daemon restart and recovery after reboot.
   Confirm that an external override remains untouched.
4. Test migration from the old version with a clean journal, with a pending journal,
   with administrator edits, and with an unrelated account’s rule. Check cancellation.
5. Check denial and revocation of daemon approval. Verify uninstall restores owned
   changes before unregistering the daemon and leaves unrelated resources intact.
   Test Finder Trash separately. Reinstall and use the menu if cleanup could not run.
6. Verify CPU, process counts and memory over a long idle run. Confirm the daemon does
   not launch repeated pmset commands when policy and registry readings remain stable.

## Upgrade regression checklist

- Leave a saved policy enabled, defer setup, then revoke and grant approval.
  Reopen the menu after a minute. Check the warning persists until approval.
- Test both values of SleepDisabled with an old journal. Try a running old worker,
  cancellation, a failed restore and a retry. Confirm Keep Current Setting never
  clears another tool’s override. Check unrelated files survive removal.
- Compare System Events and mainApp before and after a same-path upgrade and a move.
  Deny Automation, retry, migrate, toggle and log in again. Count actual launches.
- Trash a previous copy, replace the bundle in place, rename it and restore it from
  Trash. Check the prompt appears only for the running copy moved to Trash.
- Switch users while awake. A background restore must release only its own session.
  Check a single failed policy read leaves the current override enabled, then
  disconnect the owning client and verify a single restore.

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
`./scripts/check-build.sh native` checks the signature, plist, and both macOS 27
Mach-O deployment targets. `./scripts/check-strings.sh` checks that every text in the
code is in `Localization/Localizable.xcstrings` with an English and a Russian value.
GitHub Actions runs tests and these checks.

## Manual checks before publishing on macOS 27

Use a separate ventilated Apple Silicon Mac with a known initial sleep state.
Run the Developer ID build from /Applications. Record the original state with
ioreg -r -c IOPMrootDomain -d 1 and check SleepDisabled after each transition.

1. Decline setup, then approve it in Login Items & Extensions. Check the service with
   launchctl print system/local.lidawake.helper. No new sudoers rule should appear.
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

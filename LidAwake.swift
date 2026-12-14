import Cocoa
import ServiceManagement
import IOKit.ps
import CoreGraphics
import LidAwakeCore

private func L(_ key: String, _ args: CVarArg...) -> String {
    let text = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
    return args.isEmpty ? text : String(format: text, arguments: args)
}

private func onACPower() -> Bool {
    let blob = IOPSCopyPowerSourcesInfo().takeRetainedValue()
    return IOPSGetProvidingPowerSourceType(blob).takeUnretainedValue() as String == kIOPSACPowerValue
}

private struct MenuState {
    var policy = SleepPolicy()
    var awake: Bool?
    var onAC = true
    var setupReady = false
    var external = false
    var connected = false
    var hasLegacyRule = false
    var recoveryPending = false
    var unavailable: String?
    var loginEnabled: Bool?
    var error: String?
    var loginError: String?
}

/// All blocking work and mutable power policy live on AppDelegate.workQueue.
private final class AppRuntime {
    let runner = ProcessCommandRunner()
    let sleep = ServiceClient()
    let legacy = PrivilegeSetup(runner: InProcessAppleScriptRunner())
    let login = SMAppService.mainApp
    lazy var recovery = LegacyRecovery(directory: dataDirectory)
    private let dataDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LidAwake", isDirectory: true)
    private(set) lazy var controller = makeController(
        policy: SleepPolicy(isEnabled: UserDefaults.standard.bool(forKey: "lidAwakeEnabled"),
                            onAC: UserDefaults.standard.bool(forKey: "awakeOnAC"),
                            onBattery: UserDefaults.standard.bool(forKey: "awakeOnBattery")))
    private func makeController(policy: SleepPolicy) -> PolicyController {
        PolicyController(policy: policy, sleep: sleep, onACPower: onACPower, persist: { policy in
            UserDefaults.standard.set(policy.isEnabled, forKey: "lidAwakeEnabled")
            UserDefaults.standard.set(policy.onAC, forKey: "awakeOnAC")
            UserDefaults.standard.set(policy.onBattery, forKey: "awakeOnBattery")
        })
    }

    private var lastCheck: TimeInterval = 0
    private var lastSource: Bool?
    private var lastPolicy: SleepPolicy?

    func refreshPower() throws {
        try checkLegacyRecovery()
        guard sleep.enabled else { lastSource = nil; return }
        let now = ProcessInfo.processInfo.systemUptime
        let ac = onACPower()
        let policy = controller.policy
        if ac == lastSource, policy == lastPolicy, now - lastCheck < 60,
           let actual = try? sleep.isAwake(), actual == policy.desired(onACPower: ac) || (actual && !sleep.owned) {
            return
        }
        lastSource = nil
        try controller.reconcile()
        lastCheck = now
        lastSource = ac
        lastPolicy = policy
    }

    func checkLegacyRecovery() throws {
        if try recovery.pending() {
            throw ControlError.message(L("Resolve the old sleep setting before applying the saved policy."))
        }
    }

    func resolveLegacyRecovery() throws {
        if try recovery.pending(), sleep.enabled { _ = try sleep.isAwake() }
        try recovery.resolve {
            DispatchQueue.main.sync {
                let alert = NSAlert()
                alert.messageText = L("Resolve Previous Sleep Setting…")
                alert.informativeText = L("Sleep is disabled and there is a pending recovery from an older version. If another app needs this setting, keep it. Restoring sleep requires administrator approval. Your saved policy will resume afterwards.")
                alert.addButton(withTitle: L("Cancel"))
                alert.addButton(withTitle: L("Restore Sleep"))
                alert.addButton(withTitle: L("Keep Current Setting"))
                switch alert.runModal() {
                case .alertSecondButtonReturn: return .restore
                case .alertThirdButtonReturn: return .keepExternal
                default: return .cancel
                }
            }
        }
    }

    func removeLegacyRules() throws -> [String] {
        try checkLegacyRecovery()
        guard try !legacy.checkedRules().isEmpty else { return [] }
        return try legacy.removeRecognizedRules()
    }

    func uninstallApp() throws -> [String] {
        var warnings: [String] = []
        let kept = try ServiceRemoval.run(checkRecovery: resolveLegacyRecovery, restore: {
            if sleep.enabled { try sleep.setAwake(false) }
        }, rules: removeLegacyRules, unregister: sleep.unregister, login: {
            if login.status == .enabled || login.status == .requiresApproval { try login.unregister() }
            if UserDefaults.standard.bool(forKey: "legacyLoginPending") {
                do { try LegacyLogin(runner: runner, bundle: Bundle.main.bundleURL).remove() }
                catch { warnings.append(L("Check the old LidAwake entry manually in Login Items & Extensions.")) }
            }
        }, data: {
            try checkLegacyRecovery()
            // Leave any unknown files and the empty legacy journal in place.
            if rmdir(dataDirectory.path) != 0, errno != ENOENT, errno != ENOTEMPTY {
                throw ControlError.message(dataDirectory.path + " — " + String(cString: strerror(errno)))
            }
            if let domain = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: domain) }
        })
        return kept + warnings
    }

    func snapshot(error: Error? = nil) -> MenuState {
        var result = MenuState(policy: controller.policy, onAC: onACPower(), setupReady: sleep.enabled,
                               error: error?.localizedDescription)
        do { result.awake = try sleep.isAwake() }
        catch { result.awake = nil; result.error = result.error ?? error.localizedDescription }
        do { result.recoveryPending = try recovery.pending() }
        catch { result.error = error.localizedDescription }
        if result.recoveryPending {
            result.unavailable = L("Previous sleep setting unresolved")
        } else if SleepAvailability.warningNeeded(policy: controller.policy, status: sleep.status) {
            switch sleep.status {
            case .requiresApproval: result.unavailable = L("Approve LidAwake in Login Items & Extensions.")
            case .notFound: result.unavailable = L("Sleep service missing. Reinstall LidAwake in Applications.")
            default: result.unavailable = L("Sleep policy paused. Enable the system service.")
            }
        }
        result.error = result.error ?? result.unavailable
        result.external = result.awake == true && !sleep.owned
        result.connected = !sleep.enabled || sleep.connected
        result.hasLegacyRule = !legacy.remainingRules.isEmpty
        return result
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let workQueue = DispatchQueue(label: "local.lidawake.control", qos: .utility)
    private let runtime = AppRuntime()
    private var state = MenuState()
    private var busy = false
    private var pendingOperations = 0
    private var pendingUserOperations = 0
    private var menuRenderer: StableMenu?
    private var displayedSymbol: String?
    private var displayedIconDescription: String?
    private var refreshPending = false
    private let loginQueue = DispatchQueue(label: "local.lidawake.login", qos: .utility)
    private var loginBusy = false
    private var loginChecked: TimeInterval?
    private var loginRetry = false
    private var gate = TerminationGate()
    private var terminating: Bool { gate.terminating }
    private var checkingUpdates = false
    private var powerSource: CFRunLoopSource?
    private var timer: Timer?
    private var trashOffered = false
    private var askingAboutTrash = false
    private var observedBundle: Data?

    private static func trackedURL(_ bookmark: Data?) -> URL? {
        guard let bookmark else { return nil }
        var stale = false
        return try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    private static func inTrash(_ bookmark: Data?) -> Bool {
        guard let url = trackedURL(bookmark) else { return false }
        var relation = FileManager.URLRelationship.other
        do {
            try FileManager.default.getRelationship(&relation, of: .trashDirectory, in: .userDomainMask, toItemAt: url)
            return relation == .contains
        } catch { return false }
    }

    private func offerTrashCleanup() {
        guard !trashOffered, !busy, !loginBusy, !gate.locksMenuActions, state.connected else { return }
        trashOffered = true
        askingAboutTrash = true
        defer { askingAboutTrash = false }
        beginRemoval(trashCleanup: true)
    }

    private var offExternal: Bool {
        get { UserDefaults.standard.bool(forKey: "offExternalOnLidClose") }
        set { UserDefaults.standard.set(newValue, forKey: "offExternalOnLidClose") }
    }
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Existing installations keep applying their saved AC/battery choices.
        UserDefaults.standard.register(defaults: ["offExternalOnLidClose": false, "lidAwakeEnabled": true])
        NSApp.setActivationPolicy(.accessory)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        menuRenderer = StableMenu(menu: menu)
        updateUI()
        startPowerMonitor()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "legacyLoginPending") == nil {
            let upgrading = defaults.bool(forKey: "sleepSetupOfferedV2")
                || defaults.object(forKey: "installedBundleBookmark") != nil
                || defaults.object(forKey: "awakeOnAC") != nil || !runtime.legacy.remainingRules.isEmpty
            defaults.set(upgrading, forKey: "legacyLoginPending")
        }
        defaults.removeObject(forKey: "installedBundleBookmark")
        observedBundle = try? Bundle.main.bundleURL.bookmarkData()
        perform({ runtime in
            try runtime.checkLegacyRecovery()
            if !runtime.sleep.enabled { return }
            try runtime.controller.reconcile()
        }, completion: { [weak self] _ in
            guard let self = self else { return }
            if self.state.recoveryPending { self.resolvePreviousSleep(); return }
            if self.state.connected && !self.state.setupReady && !UserDefaults.standard.bool(forKey: "serviceSetupOfferedV1") {
                UserDefaults.standard.set(true, forKey: "serviceSetupOfferedV1")
                self.promptSetup()
            }
        })
    }

    // The daemon restores on XPC invalidation if the GUI dies before Quit.
    // A quit during an uninstall waits for the uninstall's outcome (see uninstallApp);
    // the quit after a successful uninstall has nothing to restore and terminates at once.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch gate.requestQuit() {
        case .terminateNow: return .terminateNow  // after a successful uninstall: nothing left to restore
        case .start: restoreSleepThenReply(sender); return .terminateLater
        case .alreadyTerminating, .afterUninstall: return .terminateLater
        }
    }

    private func restoreSleepThenReply(_ sender: NSApplication) {
        busy = true
        updateUI()
        workQueue.async {
            var failure: Error?
            do { try self.runtime.controller.stop() } catch { failure = error }
            DispatchQueue.main.async {
                if let failure = failure {
                    let alert = NSAlert()
                    alert.messageText = L("Sleep could not be restored")
                    alert.informativeText = L("The Mac may remain awake. Stay open to repair Sleep Setup and try again.\n\n") + failure.localizedDescription
                    alert.addButton(withTitle: L("Stay Open"))
                    alert.addButton(withTitle: L("Quit Anyway"))
                    let quit = alert.runModal() == .alertSecondButtonReturn
                    if !quit { self.gate.cancelQuit() }
                    self.busy = quit
                    sender.reply(toApplicationShouldTerminate: quit)
                    if !quit { self.updateUI(); self.tick() }
                } else { sender.reply(toApplicationShouldTerminate: true) }
            }
        }
    }

    private func perform(_ work: @escaping (AppRuntime) throws -> Void,
                         showFailure: Bool = false,
                         completion: ((Error?) -> Void)? = nil) {
        guard !terminating else { return }
        // Polls coalesce; an explicit action (including an admin alert response)
        // must remain queued if a timer fired while the alert was open.
        guard !busy || showFailure else { refreshPending = true; return }
        pendingOperations += 1
        busy = true
        if showFailure {
            pendingUserOperations += 1
            updateUI()
        }
        workQueue.async {
            var failure: Error?
            do { try work(self.runtime) } catch { failure = error }
            let snapshot = self.runtime.snapshot(error: failure)
            DispatchQueue.main.async {
                self.pendingOperations -= 1
                if showFailure { self.pendingUserOperations -= 1 }
                guard !self.terminating else { return }
                let previous = self.state
                self.state = snapshot
                self.state.loginEnabled = previous.loginEnabled
                self.state.loginError = previous.loginError
                self.busy = self.pendingOperations > 0
                self.updateUI()
                if showFailure, let failure = failure, failure as? ControlError != .canceled {
                    self.showError(failure.localizedDescription)
                }
                completion?(failure)
                if self.refreshPending && !self.busy {
                    self.refreshPending = false
                    self.tick()
                }
            }
        }
    }

    private func startPowerMonitor() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context = context else { return }
            Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue().tick()
        }, context)?.takeRetainedValue() else {
            // The two-second reconciliation timer also detects source changes.
            return
        }
        powerSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    private func tick() {
        guard !gate.locksMenuActions, !askingAboutTrash else { return }
        if !trashOffered, !busy, !loginBusy, state.connected,
           !FileManager.default.fileExists(atPath: Bundle.main.bundlePath), Self.inTrash(observedBundle) {
            offerTrashCleanup()
            return
        }
        perform { runtime in
            var failure: Error?
            do { try runtime.refreshPower() } catch { failure = error }
            // Blanking still matters if a failed restore left the machine awake.
            if runtime.controller.policy.isEnabled && runtime.sleep.owned, try runtime.sleep.isAwake(),
               DispatchQueue.main.sync(execute: { !self.gate.locksMenuActions && self.shouldBlankDisplay() }) {
                _ = try runtime.runner.run("/usr/bin/pmset", ["displaysleepnow"], timeout: 10)
            }
            if let failure = failure { throw failure }
        }
    }

    private func shouldBlankDisplay() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let property = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        guard property?.takeRetainedValue() as? Bool == true else { return false }
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return false }
        let online = displays.prefix(Int(count))
        if !offExternal && online.contains(where: { CGDisplayIsBuiltin($0) == 0 }) { return false }
        return online.contains { CGDisplayIsAsleep($0) == 0 }
    }

    private var sleepSymbol: String {
        state.awake == nil || state.error != nil ? "exclamationmark.triangle"
            : (state.awake == true ? "cup.and.saucer.fill" : "moon.zzz")
    }

    private func updateUI() {
        let unavailable = state.awake == nil || state.error != nil
        let symbol = sleepSymbol
        let description = state.awake.map { $0 ? L("Staying awake") : L("Sleep enabled") }
            ?? L("Sleep status unavailable")
        if let button = statusItem.button {
            if displayedSymbol != symbol || displayedIconDescription != description {
                let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
                image?.isTemplate = true
                button.image = image
                button.title = image == nil ? (unavailable ? "⚠" : (state.awake == true ? "☕" : "☾")) : ""
                displayedSymbol = symbol
                displayedIconDescription = description
            }
            let tooltip = state.error ?? description
            if button.toolTip != tooltip { button.toolTip = tooltip }
        }
        updateMenu()
    }

    private func updateMenu() {
        var entries = [MenuEntry]()
        // A running user operation never dims a row: each action refuses to start while one runs
        // (`pendingUserOperations`), and `operationInFlight` only holds a clicked switch in place.
        let controlsEnabled = !gate.locksMenuActions && state.connected
        let awakeControlsEnabled = controlsEnabled && state.policy.isEnabled
        func item(_ id: String, _ title: String, _ action: Selector? = nil, key: String = "",
                  checked: Bool? = false, enabled: Bool = true, indent: Int = 0, symbol: String? = nil,
                  style: MenuEntry.Style = .standard) {
            let checkState: NSControl.StateValue = checked.map { $0 ? .on : .off } ?? .mixed
            entries.append(MenuEntry(id: id, title: title, action: action, keyEquivalent: key,
                                     state: checkState, enabled: enabled, indentationLevel: indent, style: style, symbol: symbol))
        }
        let source = state.onAC ? L("AC power") : L("Battery")
        let status = state.unavailable ?? (state.external ? L("Managed externally") : state.awake.map { $0 ? L("Staying awake") : L("Sleep enabled") }
            ?? L("Sleep status unavailable"))
        entries.append(MenuEntry(id: "enabled", title: "LidAwake", action: #selector(toggleEnabled),
                                 keyEquivalent: "e", state: state.policy.isEnabled ? .on : .off,
                                 enabled: controlsEnabled, style: .toggle,
                                 subtitle: "\(status) · \(source)", symbol: sleepSymbol))
        if state.error != nil {
            item("error", L("Sleep setting needs attention…"), #selector(showSleepError))
        }
        entries.append(.separator("power-separator"))
        item("power-heading", L("Keep awake when:"))
        item("ac", L("Connected to Power"), #selector(toggleAC), checked: state.policy.onAC, enabled: awakeControlsEnabled, indent: 1, symbol: "powerplug.fill", style: .compactToggle)
        item("battery", L("On Battery"), #selector(toggleBattery), checked: state.policy.onBattery, enabled: awakeControlsEnabled, indent: 1, symbol: "battery.100", style: .compactToggle)
        entries.append(.separator("display-separator"))
        item("external", L("Turn Off External Display on Lid Close"), #selector(toggleExternal), checked: offExternal, enabled: awakeControlsEnabled)
        entries.append(.separator("setup-separator"))
        item("setup", state.setupReady ? L("Repair Sleep Setup…") : L("Enable Automatic Sleep Control…"), #selector(setupSleep), enabled: !gate.locksMenuActions)
        if state.recoveryPending {
            item("recovery", L("Resolve Previous Sleep Setting…"), #selector(resolvePreviousSleep), enabled: !gate.locksMenuActions)
        }
        if state.hasLegacyRule {
            item("migration", L("Remove Legacy Sleep Rules…"), #selector(cleanLegacy), enabled: controlsEnabled)
        }
        item("uninstall-app", L("Uninstall LidAwake…"), #selector(uninstallApp), enabled: controlsEnabled && !loginBusy)
        entries.append(.separator("login-separator"))
        if UserDefaults.standard.bool(forKey: "legacyLoginPending") {
            item("legacy-login", L("Check Previous Login Item…"), #selector(checkPreviousLogin), enabled: controlsEnabled && !loginBusy)
        }
        item("login", L("Launch at Login"), #selector(toggleLogin), key: "l", checked: state.loginEnabled, enabled: controlsEnabled && !loginBusy)
        if state.loginError != nil {
            item("login-error", L("Launch at Login is unavailable"), #selector(showLoginError))
        }
        entries.append(.separator("about-separator"))
        item("about", L("About LidAwake"), #selector(showAbout))
        item("updates", checkingUpdates ? L("Checking for Updates…") : L("Check for Updates…"), #selector(checkForUpdates), enabled: !checkingUpdates)
        entries.append(.separator("quit-separator"))
        item("quit", L("Quit"), #selector(quitApp), key: "q", enabled: !terminating)
        menuRenderer?.update(entries, target: self, operationInFlight: pendingUserOperations > 0)
    }

    @objc private func quitApp() { NSApp.terminate(nil) }

    func menuWillOpen(_ menu: NSMenu) {
        if let checked = loginChecked, ProcessInfo.processInfo.systemUptime - checked < 30 { return }
        updateLogin(toggle: false)
    }

    @objc private func checkPreviousLogin() {
        guard !loginBusy, !gate.locksMenuActions else { return }
        statusItem.menu?.cancelTracking()
        let alert = NSAlert()
        alert.messageText = L("Check Previous Login Item…")
        alert.informativeText = L("Check System Events for an older login item at this app’s path. If you moved LidAwake or denied access, check other paths in Login Items & Extensions first.")
        alert.addButton(withTitle: L("Cancel"))
        alert.addButton(withTitle: L("Check Login Item"))
        alert.addButton(withTitle: L("Already Checked Manually"))
        switch alert.runModal() {
        case .alertSecondButtonReturn: updateLogin(toggle: false, inspect: true)
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(false, forKey: "legacyLoginPending")
            updateLogin(toggle: false)
        default: break
        }
    }

    private func updateLogin(toggle: Bool, inspect: Bool = false) {
        guard !gate.locksMenuActions else { return }
        if loginBusy { loginRetry = !toggle; return }
        let pending = UserDefaults.standard.bool(forKey: "legacyLoginPending")
        if pending && !inspect {
            if toggle { checkPreviousLogin(); return }
            state.loginEnabled = SMAppService.mainApp.status == .enabled ? true : nil
            updateMenu()
            return
        }
        loginBusy = true
        updateMenu()
        let login = SMAppService.mainApp
        loginQueue.async {
            let result = Result { () -> Bool in
                if inspect {
                    let old = LegacyLogin(runner: ProcessCommandRunner(), bundle: Bundle.main.bundleURL)
                    do {
                        if try old.present() {
                            let migrate = DispatchQueue.main.sync {
                                let prompt = NSAlert()
                                prompt.messageText = L("Move the old login item to SMAppService?")
                                prompt.informativeText = L("Only the entry at this app’s exact path will be replaced. Other login items will stay unchanged.")
                                prompt.addButton(withTitle: L("Cancel"))
                                prompt.addButton(withTitle: L("Migrate Login Item"))
                                return prompt.runModal() == .alertSecondButtonReturn
                            }
                            guard migrate else { throw ControlError.canceled }
                            try old.migrate(status: { login.status }, register: { try login.register() })
                        }
                    } catch ControlError.canceled { throw ControlError.canceled }
                    catch {
                        throw ControlError.message(L("Check the old LidAwake entry manually in Login Items & Extensions.") + "\n" + error.localizedDescription)
                    }
                    UserDefaults.standard.set(false, forKey: "legacyLoginPending")
                }
                if toggle {
                    if login.status == .enabled { try login.unregister() }
                    else if login.status == .notRegistered { try login.register() }
                }
                if login.status == .requiresApproval {
                    if toggle { DispatchQueue.main.async { SMAppService.openSystemSettingsLoginItems() } }
                    throw ControlError.message(L("Approve LidAwake in Login Items & Extensions."))
                }
                return login.status == .enabled
            }
            DispatchQueue.main.async {
                self.loginBusy = false
                guard !self.gate.locksMenuActions else { return }
                switch result {
                case .success(let value):
                    self.state.loginEnabled = value
                    self.state.loginError = nil
                    self.loginChecked = ProcessInfo.processInfo.systemUptime
                case .failure(let error):
                    self.state.loginEnabled = nil
                    self.state.loginError = error.localizedDescription
                    self.loginChecked = nil
                    if (toggle || inspect) && error as? ControlError != .canceled { self.showError(error.localizedDescription) }
                }
                self.updateMenu()
                if self.loginRetry {
                    self.loginRetry = false
                    self.updateLogin(toggle: false)
                }
            }
        }
    }

    @objc private func toggleEnabled() {
        guard pendingUserOperations == 0 && !terminating else { return }
        if !state.policy.isEnabled && !state.setupReady {
            promptSetup { [weak self] in self?.toggleEnabled() }
        } else {
            perform({ try $0.checkLegacyRecovery(); try $0.controller.setEnabled(!$0.controller.policy.isEnabled) }, showFailure: true)
        }
    }
    @objc private func toggleAC() { toggle(onAC: true) }
    @objc private func toggleBattery() { toggle(onAC: false) }
    private func toggle(onAC: Bool) {
        guard state.policy.isEnabled && pendingUserOperations == 0 && !terminating else { return }
        let enabling = !(onAC ? state.policy.onAC : state.policy.onBattery)
        if enabling && !state.setupReady {
            promptSetup { [weak self] in self?.toggle(onAC: onAC) }
        } else { perform({ try $0.checkLegacyRecovery(); try $0.controller.toggle(onAC: onAC) }, showFailure: true) }
    }
    @objc private func toggleExternal() {
        guard state.policy.isEnabled && pendingUserOperations == 0 && !terminating else { return }
        offExternal.toggle()
        updateUI()
    }
    @objc private func resolvePreviousSleep() {
        guard pendingUserOperations == 0, !gate.locksMenuActions else { return }
        statusItem.menu?.cancelTracking()
        perform({ runtime in
            try runtime.resolveLegacyRecovery()
            try runtime.refreshPower()
        }, showFailure: true)
    }

    @objc private func setupSleep() {
        guard pendingUserOperations == 0 else { return }
        promptSetup()
    }
    private func promptSetup(afterSuccess: (() -> Void)? = nil) {
        statusItem.menu?.cancelTracking()
        let alert = NSAlert()
        alert.messageText = L("Let LidAwake manage sleep automatically?")
        alert.informativeText = L("Approve the signed LidAwake system service in Login Items & Extensions. It manages sleep and restores it if the app closes unexpectedly. No new sudoers rule is created.")
        alert.addButton(withTitle: L("Enable"))
        alert.addButton(withTitle: L("Not Now"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        perform({ runtime in
            try runtime.sleep.register()
            try runtime.checkLegacyRecovery()
            try runtime.controller.reconcile()
        }, showFailure: true, completion: { error in if error == nil { afterSuccess?() } })
    }
    @objc private func cleanLegacy() {
        guard pendingUserOperations == 0, !gate.locksMenuActions else { return }
        let alert = NSAlert()
        alert.messageText = L("Remove Legacy Sleep Rules…")
        alert.informativeText = L("Quit older copies first. macOS will ask for approval to remove only recognized LidAwake sudoers rules for this account.")
        alert.addButton(withTitle: L("Cancel"))
        alert.addButton(withTitle: L("Remove Sleep Rules"))
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        perform({ runtime in
            if runtime.sleep.enabled { _ = try runtime.sleep.isAwake() }
            try runtime.resolveLegacyRecovery()
            let kept = try runtime.removeLegacyRules()
            if !kept.isEmpty {
                throw ControlError.message(L("Left unchanged") + "\n" + kept.joined(separator: "\n"))
            }
        }, showFailure: true)
    }

    @objc private func uninstallApp() { beginRemoval(trashCleanup: false) }

    private func beginRemoval(trashCleanup: Bool) {
        guard pendingUserOperations == 0, !loginBusy, state.connected else { return }
        statusItem.menu?.cancelTracking()
        let alert = NSAlert()
        if trashCleanup {
            alert.messageText = L("LidAwake was moved to Trash")
            alert.informativeText = L("Restore sleep and unregister the system service? Settings, login registration and recognized legacy rules will also be removed. Other copies will stay on disk.")
        } else {
            alert.messageText = L("Uninstall LidAwake?")
            alert.informativeText = L("Restore sleep, unregister the system service and login item, remove settings and recognized legacy rules, then move LidAwake to the Trash. This affects all users of the service.")
        }
        alert.addButton(withTitle: L("Cancel"))
        alert.addButton(withTitle: L("Uninstall"))
        guard alert.runModal() == .alertSecondButtonReturn, gate.beginUninstall() else { return }
        var retained: [String] = []
        perform({ runtime in
            do { retained = try runtime.uninstallApp() } catch {
                // Keep the original error visible while restoring the previous policy.
                if runtime.sleep.enabled { try? runtime.refreshPower() }
                throw error
            }
        }, showFailure: true, completion: { [weak self] error in
            guard let self = self else { return }
            if error as? ControlError == .canceled {
                self.showError(L("Uninstall was canceled. Check the remaining settings before retrying."))
            }
            guard error == nil else {
                if self.gate.endUninstall() { self.restoreSleepThenReply(NSApp) } else { self.updateUI() }
                return
            }
            if !retained.isEmpty {
                self.showError(L("Left unchanged") + "\n" + retained.joined(separator: "\n"))
            }
            let originalPath = Bundle.main.bundleURL.standardizedFileURL.path
            if trashCleanup || Self.inTrash(self.observedBundle) ||
                Self.trackedURL(self.observedBundle)?.standardizedFileURL.path != originalPath {
                if self.gate.endUninstall(succeeded: true) { NSApp.reply(toApplicationShouldTerminate: true) }
                else { NSApp.terminate(nil) }
                return
            }
            NSWorkspace.shared.recycle([Bundle.main.bundleURL]) { _, error in
                DispatchQueue.main.async {
                    if let error = error {
                        self.showError(L("LidAwake was uninstalled, but the app could not be moved to the Trash. Move it to the Trash yourself.\n\n") + error.localizedDescription)
                    }
                    // Sleep is already restored and the daemon unregistered.
                    if self.gate.endUninstall(succeeded: true) { NSApp.reply(toApplicationShouldTerminate: true) } else { NSApp.terminate(nil) }
                }
            }
        })
    }
    @objc private func toggleLogin() { updateLogin(toggle: true) }
    @objc private func showLoginError() { showError(state.loginError ?? L("Unknown error")) }
    @objc private func showSleepError() { showError(state.error ?? L("Unknown error")) }
    private func showError(_ message: String) {
        statusItem.menu?.cancelTracking()
        let alert = NSAlert()
        alert.messageText = L("LidAwake needs attention")
        alert.informativeText = message
        alert.runModal()
    }
    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let credits = NSMutableAttributedString(string: L("Developed by ") + ProjectInfo.developer + "\n")
        credits.append(NSAttributedString(string: ProjectInfo.repository.absoluteString,
                                          attributes: [.link: ProjectInfo.repository]))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits, .applicationVersion: version])
    }
    @objc private func checkForUpdates() {
        checkingUpdates = true
        updateMenu()
        Task { @MainActor in
            defer { checkingUpdates = false; updateMenu() }
            do {
                let result = try await GitHubUpdates().check(currentVersion: version)
                let alert = NSAlert()
                switch result {
                case .available(let latest, let url):
                    alert.messageText = L("LidAwake %@ is available", latest)
                    alert.informativeText = L("You’re running %@. Open the release page to download the update.", version)
                    alert.addButton(withTitle: L("Open Release"))
                    alert.addButton(withTitle: L("Later"))
                    if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
                case .current:
                    alert.messageText = L("LidAwake is up to date")
                    alert.informativeText = L("You’re running version %@.", version)
                    alert.runModal()
                case .noReleases:
                    alert.messageText = L("No releases available yet")
                    alert.informativeText = L("There are no public releases on GitHub yet.")
                    alert.runModal()
                }
            } catch { showError(error.localizedDescription) }
        }
    }
}

@main
struct LidAwakeMain {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

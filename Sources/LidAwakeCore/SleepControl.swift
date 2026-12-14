import Foundation
import IOKit

public protocol SleepControlling {
    func isAwake() throws -> Bool
    func setAwake(_ awake: Bool) throws
    func stop() throws
}

protocol PowerSettings {
    func read() throws -> Bool
    func currentState() throws -> Bool
    func requireAutomaticControl() throws
    func write(_ awake: Bool) throws
}

extension PowerSettings {
    func currentState() throws -> Bool { try read() }
}

enum ProbeConflict: Error { case externalOverride }

final class PMSet: PowerSettings {
    let runner: CommandRunning
    private let permissionCheck: () throws -> Void
    private let apply: (Bool) throws -> Void
    private let registryState: () throws -> Bool
    private let settleTimeout: TimeInterval

    init(runner: CommandRunning, permissionCheck: @escaping () throws -> Void = {},
         apply: ((Bool) throws -> Void)? = nil,
         registryState: @escaping () throws -> Bool = PMSet.registrySleepDisabled,
         settleTimeout: TimeInterval = 2) {
        self.runner = runner
        self.permissionCheck = permissionCheck
        self.apply = apply ?? { awake in
            guard geteuid() == 0 else { throw ControlError.message("Sleep changes require the system service.") }
            _ = try runner.run("/usr/bin/pmset", ["-a", "disablesleep", awake ? "1" : "0"], timeout: 10)
        }
        self.registryState = registryState
        self.settleTimeout = settleTimeout
    }

    /// Two reads, two jobs. `read()` is the decision read: `pmset -g` is what every write is
    /// checked against, and what setAwake, stop and the probe act on. macOS 27 stopped printing
    /// `SleepDisabled` there at all, so when the key is absent the value comes from IOPMrootDomain,
    /// which still carries it. Output that does mention the key but cannot be parsed stays an
    /// error — a failed read must never be reported as sleep enabled. `currentState()` is the
    /// reporting read: the registry, with no process launched, and `pmset -g` only when the
    /// registry has no value.
    func read() throws -> Bool {
        let output = try runner.run("/usr/bin/pmset", ["-g"], timeout: 10).stdout
        do { return try Self.parse(output) }
        catch {
            guard !output.split(separator: "\n").contains(where: { $0.split(whereSeparator: { $0.isWhitespace }).first == "SleepDisabled" }) else { throw error }
            return try registryState()
        }
    }

    func currentState() throws -> Bool { try (try? registryState()) ?? read() }

    /// The live kernel value, readable without root. An absent property is an error, not a default.
    static func registrySleepDisabled() throws -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { throw ControlError.message("Could not read the current sleep setting.") }
        defer { IOObjectRelease(root) }
        let property = IORegistryEntryCreateCFProperty(root, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)
        guard let value = property?.takeRetainedValue() as? Bool else {
            throw ControlError.message("Could not read the current sleep setting.")
        }
        return value
    }

    static func parse(_ output: String) throws -> Bool {
        let matches = output.split(separator: "\n").map { $0.split(whereSeparator: { $0.isWhitespace }) }
            .filter { $0.first == "SleepDisabled" }
        guard matches.count == 1, matches[0].count == 2, ["0", "1"].contains(String(matches[0][1])) else {
            throw ControlError.message("Could not read the current sleep setting.")
        }
        return matches[0][1] == "1"
    }

    func requireAutomaticControl() throws { try permissionCheck() }

    /// configd hands the value to the kernel after `pmset` returns, so the registry can lag.
    /// Wait until it shows `awake`; with no registry value there is nothing to wait for.
    private func settle(_ awake: Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + settleTimeout
        while let state = try? registryState(), state != awake {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Self.notApplied }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private static let notApplied = ControlError.message("macOS did not apply the sleep setting. Try Repair Sleep Setup.")

    func write(_ awake: Bool) throws {
        try apply(awake)
        try settle(awake)
        guard try read() == awake else { throw Self.notApplied }
    }
}

protocol RecoveryJournal {
    func load() throws -> Bool
    func save(_ pending: Bool) throws
}

/// Sole writer for a running app. Its journal is committed before any write that can leave
/// sleep disabled (the permission probe and the enable), so even a crash during the
/// command leaves a recoverable obligation.
final class SleepSession: SleepControlling {
    private let settings: PowerSettings
    private let journal: RecoveryJournal
    private(set) var ownsOverride: Bool
    private var needsRecovery: Bool

    init(settings: PowerSettings, journal: RecoveryJournal) throws {
        self.settings = settings
        self.journal = journal
        ownsOverride = try journal.load()
        needsRecovery = ownsOverride
    }

    func recover() throws {
        if needsRecovery {
            try stop()
            needsRecovery = false
        }
    }

    func isAwake() throws -> Bool { try settings.currentState() }

    func setAwake(_ awake: Bool) throws {
        try recover()
        let current = try settings.read()
        guard awake else {
            if ownsOverride { try stop() }
            return
        }
        // A pre-existing override belongs to someone else. Never probe or journal it.
        guard !current else { return }
        if !ownsOverride {
            try journal.save(true)
            ownsOverride = true
            needsRecovery = true
            do {
                guard try !settings.read() else {
                    try journal.save(false)
                    ownsOverride = false
                    needsRecovery = false
                    return
                }
                try settings.requireAutomaticControl()
            } catch ProbeConflict.externalOverride {
                try journal.save(false)
                ownsOverride = false
                needsRecovery = false
                return
            } catch {
                if (try? settings.read()) == false, (try? journal.save(false)) != nil {
                    ownsOverride = false
                    needsRecovery = false
                }
                throw error
            }
            guard try !settings.read() else {
                throw ControlError.message("Sleep state changed during setup. Retrying recovery.")
            }
        }
        needsRecovery = true
        try settings.write(true)
        needsRecovery = false
    }

    func stop() throws {
        guard ownsOverride else { return }
        if try settings.read() { try settings.write(false) }
        try journal.save(false)
        ownsOverride = false
        needsRecovery = false
    }
}

public struct SleepPolicy: Codable, Equatable {
    public var isEnabled: Bool
    public var onAC: Bool
    public var onBattery: Bool
    public init(isEnabled: Bool = false, onAC: Bool = true, onBattery: Bool = true) {
        self.isEnabled = isEnabled
        self.onAC = onAC
        self.onBattery = onBattery
    }
    public func desired(onACPower: Bool) -> Bool { isEnabled && (onACPower ? onAC : onBattery) }
    /// The switch is ON only while a condition is checked; a state that breaks this is the fresh-install state.
    public var normalized: SleepPolicy { isEnabled && !onAC && !onBattery ? SleepPolicy() : self }
}

/// Policy preferences commit only after a successful change for the active source.
/// Disabling the last condition always checks for a pending restore.
public final class PolicyController {
    public private(set) var policy: SleepPolicy
    private let sleep: SleepControlling
    private let onACPower: () -> Bool
    private let persist: (SleepPolicy) -> Void

    public init(policy: SleepPolicy, sleep: SleepControlling, onACPower: @escaping () -> Bool,
                persist: @escaping (SleepPolicy) -> Void) {
        self.policy = policy.normalized
        self.sleep = sleep
        self.onACPower = onACPower
        self.persist = persist
    }

    public func reconcile() throws { try sleep.setAwake(policy.desired(onACPower: onACPower())) }

    public func setEnabled(_ enabled: Bool) throws {
        var candidate = policy
        candidate.isEnabled = enabled
        if enabled && !candidate.onAC && !candidate.onBattery { candidate.onAC = true; candidate.onBattery = true }
        try sleep.setAwake(candidate.desired(onACPower: onACPower()))
        policy = candidate
        persist(candidate)
    }

    public func toggle(onAC: Bool) throws {
        var candidate = policy
        if onAC { candidate.onAC.toggle() } else { candidate.onBattery.toggle() }
        let wasEnabled = candidate.isEnabled
        if !candidate.onAC && !candidate.onBattery { candidate.isEnabled = false }
        if wasEnabled && (!candidate.isEnabled || onACPower() == onAC) {
            try sleep.setAwake(candidate.desired(onACPower: onAC))
        }
        policy = candidate
        persist(candidate)
    }

    public func stop() throws { try sleep.stop() }
}

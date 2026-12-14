import XCTest
import ServiceManagement
@testable import LidAwakeCore

final class MigrationTests: XCTestCase {
    private var directory: URL!
    private var marker: URL { directory.appendingPathComponent("restore-sleep") }
    private var lock: String { directory.appendingPathComponent("lock").path }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func pending() throws {
        try FileRecoveryJournal(directory: directory).save(true)
    }

    func testAlreadyRestoredClearsOnlyMarker() throws {
        let migration = LegacyRecovery(directory: directory, lockPath: lock, read: { false }, restore: { XCTFail() })
        XCTAssertFalse(try migration.pending())
        try pending()
        try migration.resolve { XCTFail(); return .cancel }
        XCTAssertFalse(try migration.pending())
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testLiveWorkerAndCancelKeepMarker() throws {
        try pending()
        let migration = LegacyRecovery(directory: directory, lockPath: lock, read: { true }, restore: { XCTFail() })
        try withExtendedLifetime(SessionLock(path: lock)) {
            XCTAssertThrowsError(try migration.resolve { XCTFail(); return .restore })
        }
        XCTAssertThrowsError(try migration.resolve { .cancel })
        XCTAssertTrue(try migration.pending())
        try migration.resolve { .keepExternal }
        XCTAssertFalse(try migration.pending())
    }

    func testVerifyRestoreAndRetry() throws {
        try pending()
        var attempts = 0
        let migration = LegacyRecovery(directory: directory, lockPath: lock, read: { attempts < 2 }, restore: { attempts += 1 })
        XCTAssertThrowsError(try migration.resolve { .restore })
        XCTAssertTrue(try migration.pending())
        try migration.resolve { .restore }
        XCTAssertEqual(attempts, 2)
        XCTAssertFalse(try migration.pending())
    }

    func testUnsafeMarkerAndReadFailureNeverRestore() throws {
        let migration = LegacyRecovery(directory: directory, lockPath: lock, read: { throw ControlError.message("unknown") },
                                       restore: { XCTFail() })
        try pending()
        XCTAssertThrowsError(try migration.resolve { XCTFail(); return .restore })
        let original = directory.appendingPathComponent("original")
        try FileManager.default.moveItem(at: marker, to: original)
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: original)
        XCTAssertThrowsError(try migration.pending())
        XCTAssertEqual(try Data(contentsOf: original), Data([1]))
    }

    func testUnavailableServiceAlwaysWarnsForSavedOn() {
        for status in [SMAppService.Status.requiresApproval, .notRegistered, .notFound, .enabled] {
            XCTAssertEqual(SleepAvailability.warningNeeded(policy: SleepPolicy(isEnabled: true), status: status), status != .enabled)
            XCTAssertFalse(SleepAvailability.warningNeeded(policy: SleepPolicy(), status: status))
        }
    }

    func testUnknownPersonalRuleDoesNotPreventUnregister() throws {
        let runner = RecordingRunner()
        let setup = PrivilegeSetup(runner: runner, uid: 502, directory: directory.path)
        let custom = setup.rule + "# changed\n"
        try custom.write(toFile: setup.path, atomically: true, encoding: .utf8)
        runner.respond = { _ in
            try ProcessCommandRunner().run("/bin/sh", ["-c", setup.uninstallationScript], timeout: 3)
        }
        var events = [String]()
        let kept = try ServiceRemoval.run(checkRecovery: { events.append("check") }, restore: { events.append("restore") },
            rules: { events.append("rules"); return try setup.removeRecognizedRules() },
            unregister: { events.append("daemon") }, login: { events.append("login") }, data: { events.append("data") })
        XCTAssertEqual(events, ["check", "restore", "rules", "daemon", "login", "data"])
        XCTAssertEqual(kept, [setup.path])
        XCTAssertEqual(try String(contentsOfFile: setup.path, encoding: .utf8), custom)
    }

    func testRemovalStopsBeforeUnregisterOnUnconfirmedRecovery() throws {
        for step in 0...2 {
            func check(_ n: Int) throws { if n == step { throw ControlError.canceled } }
            XCTAssertThrowsError(try ServiceRemoval.run(checkRecovery: { try check(0) }, restore: { try check(1) },
                rules: { try check(2); return [] }, unregister: { XCTFail() }, login: { XCTFail() }, data: { XCTFail() }))
        }
    }

    func testLegacyLoginOnlyDeletesExactPathAndRechecks() throws {
        let runner = RecordingRunner()
        let bundle = directory.appendingPathComponent("Lid Awake.app")
        let login = LegacyLogin(runner: runner, bundle: bundle)
        var outputs = ["true", "", "false"]
        runner.respond = { args in
            XCTAssertEqual(args.last, bundle.path)
            XCTAssertTrue(args[1].contains("whose path is appPath"))
            XCTAssertFalse(args[1].contains(bundle.path))
            return CommandOutput(stdout: outputs.removeFirst())
        }
        try login.remove()
        XCTAssertTrue(outputs.isEmpty)
        runner.respond = { _ in throw ControlError.canceled }
        XCTAssertThrowsError(try login.remove())
    }

    func testLoginRegistrationFailureRestoresPriorItem() {
        let runner = RecordingRunner()
        let login = LegacyLogin(runner: runner, bundle: directory.appendingPathComponent("Example.app"))
        var outputs = ["true", "true", "", "false", "", "true"]
        runner.respond = { args in
            if outputs.count == 2 { XCTAssertTrue(args[1].contains("make new login item")) }
            return CommandOutput(stdout: outputs.removeFirst())
        }
        XCTAssertThrowsError(try login.migrate(status: { .notRegistered }, register: { throw ControlError.canceled }))
        XCTAssertTrue(outputs.isEmpty)
    }

    func testExternalChangeBeforeWriteCancelsOnlyNewClaim() throws {
        final class ChangingPower: PowerSettings {
            var reads = 0
            var failure = false
            func read() throws -> Bool {
                reads += 1
                if reads == 2 && failure { throw ControlError.message("unavailable") }
                return reads > 1
            }
            func write(_ value: Bool) throws { XCTFail("No write expected") }
        }
        for fail in [true, false] {
            let power = ChangingPower(), journal = MemoryJournal()
            power.failure = fail
            let session = try SleepSession(settings: power, journal: journal)
            if fail { XCTAssertThrowsError(try session.setAwake(true)) }
            else { try session.setAwake(true) }
            XCTAssertFalse(session.ownsOverride)
            XCTAssertFalse(journal.pending)
            try session.recover()
            try session.stop()
        }
    }
}

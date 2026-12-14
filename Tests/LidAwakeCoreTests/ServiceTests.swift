import XCTest
import ServiceManagement
@testable import LidAwakeCore

final class ServiceTests: XCTestCase {
    func testFirstRegistrationWithMissingRecordOrUnregisteredService() throws {
        for initial in [SMAppService.Status.notFound, .notRegistered] {
            var states = [initial, initial, .requiresApproval]
            var calls = 0
            let result = try ServiceClient.registerIfNeeded(status: { states.removeFirst() }, register: { calls += 1 })
            XCTAssertEqual(result, .requiresApproval)
            XCTAssertEqual(calls, 1)
        }
    }

    func testExistingServiceDoesNotRegisterAgain() throws {
        for initial in [SMAppService.Status.enabled, .requiresApproval] {
            XCTAssertEqual(try ServiceClient.registerIfNeeded(status: { initial }, register: { XCTFail() }), initial)
        }
    }

    func testRegistrationFailurePreservesSystemDiagnostic() {
        XCTAssertThrowsError(try ServiceClient.registerIfNeeded(status: { .notFound }, register: {
            throw NSError(domain: "RegistrationTest", code: 42)
        })) { XCTAssertTrue($0.localizedDescription.contains("RegistrationTest 42")) }
    }

    func testBootAndDisconnectRetryBeforeHandover() throws {
        let power = FakePower(), journal = MemoryJournal()
        power.awake = true
        journal.pending = true
        let server = try ServiceSession(SleepSession(settings: power, journal: journal))
        try server.retryIfIdle()
        XCTAssertFalse(power.awake)
        XCTAssertFalse(journal.pending)
        let first = UUID(), second = UUID()
        _ = try server.execute(.enable, client: first)
        XCTAssertThrowsError(try server.execute(.prepareRemoval, client: second))
        try server.disconnect(second)
        XCTAssertTrue(power.awake)
        power.writeError = ControlError.message("restore failed")
        XCTAssertThrowsError(try server.disconnect(first))
        XCTAssertThrowsError(try server.execute(.status, client: second))
        XCTAssertTrue(journal.pending)
        power.writeError = nil
        _ = try server.execute(.status, client: second)
        XCTAssertFalse(power.awake)
        XCTAssertFalse(journal.pending)
    }

    func testUnregisterBlocksWritesUntilDisconnect() throws {
        let power = FakePower(), journal = MemoryJournal()
        let server = try ServiceSession(SleepSession(settings: power, journal: journal))
        let first = UUID()
        _ = try server.execute(.enable, client: first)
        _ = try server.execute(.prepareRemoval, client: first)
        XCTAssertFalse(journal.pending)
        XCTAssertThrowsError(try server.execute(.enable, client: first))
        XCTAssertThrowsError(try server.execute(.enable, client: UUID()))
        try server.disconnect(first)
        _ = try server.execute(.enable, client: UUID())
        XCTAssertEqual(power.writes, [true, false, true])
    }

    func testServicePreservesExternalSetting() throws {
        let power = FakePower(), journal = MemoryJournal()
        power.awake = true
        let server = try ServiceSession(SleepSession(settings: power, journal: journal))
        let client = UUID()
        for op in [SleepOperation.status, .enable, .restore, .prepareRemoval] {
            let (state, owned) = try server.execute(op, client: client)
            XCTAssertEqual(state, 1)
            XCTAssertFalse(owned)
        }
        try server.disconnect(client)
        XCTAssertEqual(power.writes, [])
    }

    // Exercise Foundation's XPC encoding and actual invalidation, without registering
    // a system job, granting privileges or touching the host's power settings.
    func testAnonymousXPCDisconnectRestores() throws {
        let power = FakePower(), journal = MemoryJournal()
        let restored = expectation(description: "restored on invalidation")
        power.beforeWrite = { if !$0 { restored.fulfill() } }
        let session = try ServiceSession(SleepSession(settings: power, journal: journal))
        let daemon = SleepDaemon(session: session, activeUser: { $0 == getuid() })
        let listener = NSXPCListener.anonymous()
        listener.delegate = daemon
        listener.resume()
        defer { listener.invalidate(); withExtendedLifetime(daemon) {} }
        let channel = NSXPCConnection(listenerEndpoint: listener.endpoint)
        channel.remoteObjectInterface = NSXPCInterface(with: SleepProtocol.self)
        channel.resume()
        let enabled = expectation(description: "XPC command acknowledged")
        let proxy = try XCTUnwrap(channel.remoteObjectProxyWithErrorHandler { error in
            XCTFail(error.localizedDescription)
            enabled.fulfill()
        } as? SleepProtocol)
        proxy.perform(SleepOperation.enable.rawValue) { state, owned, error in
            XCTAssertEqual(state, 1)
            XCTAssertTrue(owned)
            XCTAssertNil(error)
            enabled.fulfill()
        }
        wait(for: [enabled], timeout: 4)
        channel.invalidate()
        wait(for: [restored], timeout: 4)
    }
}

extension ServiceTests {
    private func withChannel(_ power: FakePower, active: @escaping (uid_t) -> Bool = { _ in true },
                             body: (ServiceClient, ServiceSession) throws -> Void) throws {
        let session = try ServiceSession(SleepSession(settings: power, journal: MemoryJournal()))
        let daemon = SleepDaemon(session: session, activeUser: active)
        let listener = NSXPCListener.anonymous()
        listener.delegate = daemon
        listener.resume()
        defer { listener.invalidate(); withExtendedLifetime(daemon) {} }
        try body(ServiceClient(endpoint: listener.endpoint), session)
    }

    func testReadErrorKeepsXPCSessionAndOverride() throws {
        let power = FakePower()
        try withChannel(power) { client, _ in
            try client.setAwake(true)
            power.readError = ControlError.message("transient read")
            XCTAssertThrowsError(try client.setAwake(true))
            XCTAssertTrue(client.connected)
            XCTAssertTrue(client.owned)
            power.readError = nil
            try client.setAwake(true)
            XCTAssertEqual(power.writes, [true])
            try client.stop()
            XCTAssertEqual(power.writes, [true, false])
        }
    }

    func testFailedQuitDoesNotInvalidateChannel() throws {
        let power = FakePower()
        try withChannel(power) { client, _ in
            try client.setAwake(true)
            power.writeError = ControlError.message("retry")
            XCTAssertThrowsError(try client.stop())
            XCTAssertTrue(client.connected)
            XCTAssertTrue(client.owned)
            power.writeError = nil
            try client.stop()
            XCTAssertFalse(power.awake)
        }
    }

    func testBackgroundRestoreNeverReservesAnIdleSession() throws {
        let power = FakePower()
        try withChannel(power, active: { _ in false }) { client, session in
            try client.setAwake(false)
            let active = UUID()
            _ = try session.execute(.enable, client: active)
            XCTAssertThrowsError(try client.setAwake(false))
            XCTAssertTrue(power.awake)
            try session.disconnect(active)
        }
    }

    func testConsoleChangeReleasesOnlyTheFormerOwner() throws {
        let power = FakePower()
        var foreground = true
        try withChannel(power, active: { _ in foreground }) { client, session in
            try client.setAwake(true)
            foreground = false
            try client.setAwake(false)
            XCTAssertFalse(power.awake)
            _ = try session.execute(.enable, client: UUID())
            XCTAssertThrowsError(try client.setAwake(true))
            XCTAssertTrue(power.awake)
        }
    }

    func testTransportFailureAndLateResponseRemainDistinct() throws {
        let failure = ServiceResponse()
        failure.finish(.failure(ControlError.message("broken channel")))
        failure.finish(.success((1, true, nil)))
        XCTAssertThrowsError(try failure.wait(timeout: 0.1))
        let timeout = ServiceResponse()
        XCTAssertThrowsError(try timeout.wait(timeout: 0.01))
        timeout.finish(.success((0, false, nil)))
        let next = ServiceResponse()
        next.finish(.success((-1, true, "read error")))
        let result = try next.wait(timeout: 0.1)
        XCTAssertEqual(result.2, "read error")
        XCTAssertTrue(result.1)
    }

    func testDisconnectedRemoteProxyForgetsInvalidChannel() throws {
        let listener = NSXPCListener.anonymous()
        let client = ServiceClient(endpoint: listener.endpoint, timeout: 0.25)
        listener.invalidate()
        XCTAssertThrowsError(try client.isAwake())
        XCTAssertFalse(client.connected)
        XCTAssertThrowsError(try client.setAwake(true))
        XCTAssertFalse(client.connected)
    }
}

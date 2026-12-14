import XCTest
@testable import LidAwakeCore

final class ServiceTests: XCTestCase {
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

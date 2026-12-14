import Foundation
import Security
import ServiceManagement
import SystemConfiguration

// No paths, commands or user IDs cross the privilege boundary.
@objc(LidAwareSleepProtocol) protocol SleepProtocol {
    func perform(_ operation: Int, reply: @escaping (Int, Bool, String?) -> Void)
}

enum SleepOperation: Int { case status = 0, enable, restore, prepareRemoval }

enum ServiceIdentity {
    static let label = "io.github.nikkikom.lidaware.helper"
    static func requirement(for identifier: String) throws -> String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else {
            throw ControlError.message("A Developer ID signed build of LidAware is required.")
        }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
    }
}

// One coordinator on one serial queue, including boot recovery and disconnections.
final class ServiceSession {
    let sleep: SleepSession
    private var owner: UUID?
    private var removing = false
    init(_ sleep: SleepSession) { self.sleep = sleep }

    func execute(_ op: SleepOperation, client: UUID) throws -> (Int, Bool) {
        guard owner == nil || owner == client else {
            throw ControlError.message("Another LidAware session is active.")
        }
        if owner == nil { try sleep.stop(); owner = client }
        switch op {
        case .status: try sleep.recover()
        case .enable:
            guard !removing else { throw ControlError.message("Sleep service is shutting down.") }
            try sleep.setAwake(true)
        case .restore: try sleep.stop()
        case .prepareRemoval: try sleep.stop(); removing = true
        }
        return ((try? sleep.isAwake()).map { $0 ? 1 : 0 } ?? -1, sleep.ownsOverride)
    }

    // A background app may release its existing session, never reserve an idle one.
    func releaseBackground(_ client: UUID) throws {
        guard owner == nil || owner == client else {
            throw ControlError.message("Another LidAware session is active.")
        }
        try disconnect(client)
    }

    func owns(_ client: UUID) -> Bool { owner == client && sleep.ownsOverride }

    func disconnect(_ client: UUID) throws {
        guard owner == client else { return }
        owner = nil
        removing = false
        try sleep.stop()
    }

    func retryIfIdle() throws {
        if owner == nil { try sleep.stop() }
    }
}

private final class Endpoint: NSObject, SleepProtocol {
    let id = UUID()
    let server: SleepDaemon
    let uid: uid_t
    private var closed = false
    init(_ server: SleepDaemon, uid: uid_t) { self.server = server; self.uid = uid }

    func close() {
        server.queue.async {
            self.closed = true
            do { try self.server.session.disconnect(self.id) }
            catch { self.server.retry() }
        }
    }

    func perform(_ operation: Int, reply: @escaping (Int, Bool, String?) -> Void) {
        server.queue.async {
            guard !self.closed, let op = SleepOperation(rawValue: operation) else {
                reply(-1, false, "Invalid sleep request."); return
            }
            if !self.server.activeUser(self.uid) {
                do {
                    try self.server.session.releaseBackground(self.id)
                    if op == .restore { reply(-1, false, nil) }
                    else { reply(-1, false, "Only the active console user can control sleep.") }
                } catch {
                    self.server.retry()
                    reply(-1, false, error.localizedDescription)
                }
                return
            }
            do {
                let (state, owned) = try self.server.session.execute(op, client: self.id)
                reply(state, owned, nil)
            } catch { reply(-1, self.server.session.owns(self.id), error.localizedDescription) }
        }
    }
}

public final class SleepDaemon: NSObject, NSXPCListenerDelegate {
    fileprivate let queue = DispatchQueue(label: "io.github.nikkikom.lidaware.helper.control")
    fileprivate let session: ServiceSession
    private var retryScheduled = false
    fileprivate let activeUser: (uid_t) -> Bool
    init(session: ServiceSession, activeUser: @escaping (uid_t) -> Bool) {
        self.session = session
        self.activeUser = activeUser
    }

    fileprivate func retry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        queue.asyncAfter(deadline: .now() + 5) {
            self.retryScheduled = false
            do { try self.session.retryIfIdle() } catch { self.retry() }
        }
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier != 0 else { return false }
        let endpoint = Endpoint(self, uid: connection.effectiveUserIdentifier)
        connection.exportedInterface = NSXPCInterface(with: SleepProtocol.self)
        connection.exportedObject = endpoint
        connection.invalidationHandler = { endpoint.close() }
        connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
        connection.resume()
        return true
    }

    public static func run() throws -> Never {
        guard getuid() == 0, geteuid() == 0, getppid() == 1 else {
            throw ControlError.message("Start LidAwareHelper via launchd.")
        }
        let listener = NSXPCListener(machServiceName: ServiceIdentity.label)
        listener.setConnectionCodeSigningRequirement(try ServiceIdentity.requirement(for: "io.github.nikkikom.lidaware"))
        let journal = try FileRecoveryJournal(directory: URL(fileURLWithPath: "/private/var/db/io.github.nikkikom.lidaware", isDirectory: true))
        let sleep = try SleepSession(settings: PMSet(runner: ProcessCommandRunner()), journal: journal)
        let server = SleepDaemon(session: ServiceSession(sleep)) { uid in
            var active: uid_t = 0
            return SCDynamicStoreCopyConsoleUser(nil, &active, nil) != nil && uid == active
        }
        signal(SIGTERM, SIG_IGN)
        let shutdown = DispatchSource.makeSignalSource(signal: SIGTERM, queue: server.queue)
        shutdown.setEventHandler {
            do { try sleep.stop(); exit(0) } catch { exit(1) }
        }
        shutdown.resume()
        server.queue.async {
            do { try server.session.retryIfIdle() } catch { server.retry() }
        }
        listener.delegate = server
        listener.resume()
        withExtendedLifetime((server, listener, shutdown)) { dispatchMain() }
    }
}

// Reply handlers run on XPC queues. Never use a synchronous proxy with an unlimited wait.
final class ServiceResponse {
    typealias Reply = (Int, Bool, String?)
    private let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value: Result<Reply, Error>?

    func finish(_ result: Result<Reply, Error>) {
        lock.lock(); defer { lock.unlock() }
        guard value == nil else { return }
        value = result
        ready.signal()
    }

    func wait(timeout: TimeInterval) throws -> Reply {
        guard ready.wait(timeout: .now() + timeout) == .success, let value else {
            throw ControlError.message("Sleep service timed out. Check Login Items & Extensions.")
        }
        return try value.get()
    }
}

public extension SMAppService.Status {
    // macOS 27 can report notFound for a valid bundle with no background item record.
    var needsRegistration: Bool { self == .notRegistered || self == .notFound }
}

public final class ServiceClient: SleepControlling {
    private let service = SMAppService.daemon(plistName: ServiceIdentity.label + ".plist")
    private var connection: NSXPCConnection?
    public private(set) var owned = false
    private var uncertain = false
    private var reconnectAfter: TimeInterval?
    public var connected: Bool { connection != nil }
    private let testEndpoint: NSXPCListenerEndpoint?
    private let timeout: TimeInterval
    public var enabled: Bool { testEndpoint != nil || service.status == .enabled }
    public var status: SMAppService.Status { service.status }
    public var needsApproval: Bool { service.status == .requiresApproval }
    public init() { testEndpoint = nil; timeout = 55 }

    // Only the in-process test fixture supplies an anonymous listener.
    init(endpoint: NSXPCListenerEndpoint, timeout: TimeInterval = 2) {
        self.testEndpoint = endpoint
        self.timeout = timeout
    }

    public func register() throws {
        guard Bundle.main.bundleURL.deletingLastPathComponent().standardizedFileURL.path == "/Applications" else {
            throw ControlError.message("Move LidAware to /Applications and reopen it before enabling the system service.")
        }
        _ = try ServiceIdentity.requirement(for: ServiceIdentity.label)
        let result = try Self.registerIfNeeded(status: { service.status }, register: { try service.register() })
        if result == .requiresApproval {
            DispatchQueue.main.async { SMAppService.openSystemSettingsLoginItems() }
            throw ControlError.message("Approve LidAware in System Settings → General → Login Items & Extensions.")
        }
        guard result == .enabled else {
            throw ControlError.message("LidAwareHelper registration returned status \(result.rawValue). Check Login Items & Extensions and retry setup.")
        }
        _ = try request(.status)
    }

    static func registerIfNeeded(status: () -> SMAppService.Status,
                                 register: () throws -> Void) throws -> SMAppService.Status {
        var current = status()
        guard current.needsRegistration else { return current }
        do { try register() }
        catch {
            current = status()
            if current == .enabled || current == .requiresApproval { return current }
            let failure = error as NSError
            throw ControlError.message("LidAwareHelper: \(failure.localizedDescription) (\(failure.domain) \(failure.code), status \(current.rawValue))")
        }
        // Give the background item database time to publish the record. Never register twice.
        current = status()
        for _ in 0..<10 {
            guard current.needsRegistration else { break }
            Thread.sleep(forTimeInterval: 0.1)
            current = status()
        }
        return current
    }

    private func request(_ op: SleepOperation) throws -> Int {
        guard enabled else { throw ControlError.message("Enable the LidAware background service in System Settings.") }
        if let retry = reconnectAfter {
            guard ProcessInfo.processInfo.systemUptime >= retry else {
                throw ControlError.message("Waiting for the previous sleep session to close.")
            }
            // Never resend an ambiguous write without a fresh status round trip.
            if op != .status { _ = try request(.status) }
        }
        if connection == nil {
            let channel: NSXPCConnection
            if let testEndpoint {
                channel = NSXPCConnection(listenerEndpoint: testEndpoint)
            } else {
                channel = NSXPCConnection(machServiceName: ServiceIdentity.label, options: .privileged)
                channel.setCodeSigningRequirement(try ServiceIdentity.requirement(for: ServiceIdentity.label))
            }
            channel.remoteObjectInterface = NSXPCInterface(with: SleepProtocol.self)
            channel.interruptionHandler = { [weak channel] in channel?.invalidate() }
            channel.resume()
            connection = channel
        }
        let response = ServiceResponse()
        guard let proxy = connection?.remoteObjectProxyWithErrorHandler({ error in
            response.finish(.failure(error))
        }) as? SleepProtocol else {
            transportLost()
            throw ControlError.message("Cannot connect to LidAwareHelper.")
        }
        if op == .enable { uncertain = true }
        proxy.perform(op.rawValue) { state, owned, error in
            response.finish(.success((state, owned, error)))
        }
        let result: ServiceResponse.Reply
        do { result = try response.wait(timeout: timeout) }
        catch {
            // Only a transport failure makes the result unknowable. The next
            // status poll reconnects; never replay an ambiguous write here.
            transportLost()
            throw error
        }
        owned = result.1
        if let message = result.2 {
            if reconnectAfter == nil { uncertain = false }
            throw ControlError.message(message)
        }
        reconnectAfter = nil
        uncertain = false
        return result.0
    }

    private func transportLost() {
        disconnect()
        reconnectAfter = ProcessInfo.processInfo.systemUptime + 0.3
    }

    private func disconnect() { connection?.invalidate(); connection = nil }
    public func isAwake() throws -> Bool {
        if !enabled && !owned && !uncertain { return try PMSet.registrySleepDisabled() }
        let state = try request(.status)
        guard state >= 0 else { throw ControlError.message("Sleep status unavailable.") }
        return state == 1
    }
    public func setAwake(_ awake: Bool) throws {
        if !awake && !enabled && !owned && !uncertain { return }
        _ = try request(awake ? .enable : .restore)
    }
    public func stop() throws {
        if owned || uncertain { _ = try request(.restore) }
        disconnect()
    }
    public func unregister() throws {
        if enabled { _ = try request(.prepareRemoval) }
        else if owned || uncertain { throw ControlError.message("Re-enable the service to restore sleep first.") }
        defer { disconnect() }
        if enabled || needsApproval { try service.unregister() }
    }
}

// Legacy pipe harness for recovery tests only. Not included in either executable.
#if !RECOVERY_TEST
@testable import LidAwareCore
#endif
import Foundation
import Darwin

struct WorkerRequest: Codable {
    enum Operation: String, Codable { case status, set, prepareRemoval, shutdown }
    var operation: Operation
    var awake: Bool?
}
struct WorkerReply: Codable {
    var awake: Bool?
    var error: String?
    var fatal: Bool?
    var owned: Bool?
}

/// Line-oriented pipe transport. The app's pipe is the worker's lifetime: EOF
/// after a GUI crash goes through exactly the same restoration path as Quit.
public enum SleepWorker {
    static func serve(session: SleepSession, receive: () -> String?, reply: (WorkerReply) -> Void) -> Int32 {
        func respond(_ operation: () throws -> Void) -> Bool {
            do {
                try operation()
                // A reporting failure must never undo a confirmed command.
                reply(WorkerReply(awake: try? session.isAwake(), error: nil, owned: session.ownsOverride))
                return true
            } catch {
                reply(WorkerReply(awake: try? session.isAwake(), error: error.localizedDescription))
                return false
            }
        }
        _ = respond { try session.recover() }
        while let line = receive() {
            // This thread has no run loop to drain autoreleased objects (each command's
            // Process, file handles, URLs, environment copy), so every request gets its own pool.
            let stopped = autoreleasepool { () -> Bool in
                guard line.utf8.count < 1024,
                      let request = try? JSONDecoder().decode(WorkerRequest.self, from: Data(line.utf8)) else {
                    reply(WorkerReply(awake: nil, error: "Invalid sleep request."))
                    return false
                }
                switch request.operation {
                case .status:
                    _ = respond { try session.recover() }
                case .set:
                    _ = respond {
                        guard let value = request.awake else { throw ControlError.message("Missing sleep setting.") }
                        try session.setAwake(value)
                    }
                case .prepareRemoval:
                    // Keep the lock and worker alive through the admin prompt and cleanup.
                    _ = respond { try session.stop() }
                case .shutdown:
                    return respond { try session.stop() }
                }
                return false
            }
            if stopped { return 0 }
        }
        // No GUI remains to repair permissions. Try briefly, then leave the journal
        // for the next launch if the system no longer permits restoration.
        for attempt in 0..<3 {
            do { try session.stop(); return 0 } catch {
                if attempt == 2 {
                    fputs("LidAware could not restore sleep: \(error.localizedDescription)\n", stderr)
                } else { Thread.sleep(forTimeInterval: 1) }
            }
        }
        return 1
    }

    private static func send(_ reply: WorkerReply) {
        if let data = try? JSONEncoder().encode(reply) {
            try? FileHandle.standardOutput.write(contentsOf: data + Data([10]))
        }
    }
}

/// Used only from the app's serial background queue. Requests and responses stay
/// ordered; all actual power-setting writes live in the child process.
public final class SleepWorkerClient: SleepControlling {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var started = false
    private var closed = false
    private var refusedStartup = false
    public private(set) var owned = false
    public var connected: Bool { started && !closed && process.isRunning }
    public var canRestart: Bool { started && !refusedStartup && !process.isRunning }

    public func requireSessionForRepair() throws {
        guard connected else { throw ControlError.message("No active sleep session. Close other copies and retry.") }
    }

    public func requireSession() throws {
        try requireSessionForRepair()
        _ = try request(WorkerRequest(operation: .status))
    }

    public func prepareRemoval() throws {
        _ = try request(WorkerRequest(operation: .prepareRemoval))
    }
    private let executable: URL

    public init(executable: URL) { self.executable = executable }

    public func start() throws {
        guard !started else { return }
        process.executableURL = executable
        process.arguments = ["--sleep-worker"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        started = true
        try input.fileHandleForReading.close()
        try output.fileHandleForWriting.close()
        let response = try receiveOrDisconnect()
        if response.fatal == true { refusedStartup = true; disconnect() }
        if let error = response.error { throw ControlError.message(error) }
    }

    public func isAwake() throws -> Bool {
        let response = try request(WorkerRequest(operation: .status))
        guard let awake = response.awake else { throw ControlError.message("Sleep status is unavailable.") }
        return awake
    }
    public func setAwake(_ awake: Bool) throws {
        _ = try request(WorkerRequest(operation: .set, awake: awake))
    }
    public func stop() throws {
        guard started else { return }
        if !closed && process.isRunning {
            _ = try request(WorkerRequest(operation: .shutdown))
            closed = true
            try input.fileHandleForWriting.close()
        }
        // The worker holds the session lock until it exits, so a replacement
        // started right after stop() must not race that exit. A retry after a
        // timeout (or after a disconnect) waits again instead of reporting success.
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while process.isRunning {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw ControlError.message("Sleep recovery is still shutting down. Try again in a moment.")
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard refusedStartup || (process.terminationReason == .exit && process.terminationStatus == 0) else {
            throw ControlError.message("The sleep worker exited without confirming recovery. Stay open to retry.")
        }
    }

    private func request(_ request: WorkerRequest) throws -> WorkerReply {
        guard started, !closed, process.isRunning else {
            throw ControlError.message("Sleep recovery is not running. Quit and reopen LidAware.")
        }
        do { try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(request) + Data([10])) }
        catch { disconnect(); throw error }
        let response = try receiveOrDisconnect()
        if let error = response.error { throw ControlError.message(error) }
        if let value = response.owned { owned = value }
        return response
    }

    private func disconnect() {
        closed = true
        try? input.fileHandleForWriting.close()
    }

    private func receiveOrDisconnect() throws -> WorkerReply {
        do { return try readReply() }
        catch {
            // Never pair a late reply with the next request. EOF also starts recovery.
            disconnect()
            throw error
        }
    }

    private func readReply() throws -> WorkerReply {
        let deadline = ProcessInfo.processInfo.systemUptime + 65
        while true {
            if let newline = buffer.firstIndex(of: 10) {
                let line = buffer[..<newline]
                buffer.removeSubrange(...newline)
                return try JSONDecoder().decode(WorkerReply.self, from: line)
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw ControlError.message("Sleep recovery is not responding. Quit and reopen LidAware.") }
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor,
                                    events: Int16(POLLIN | POLLHUP), revents: 0)
            let result = poll(&descriptor, 1, Int32(remaining * 1000))
            if result < 0 && errno == EINTR { continue }
            guard result > 0 else { throw ControlError.message("Sleep recovery response timed out.") }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                throw ControlError.message("Sleep recovery stopped. Quit and reopen LidAware.")
            }
            buffer.append(contentsOf: bytes.prefix(count))
            guard buffer.count < 65536 else { throw ControlError.message("Invalid sleep recovery response.") }
        }
    }

    deinit {
        // Do not terminate the child: EOF lets it restore sleep, including when a
        // request failed halfway through. It owns the recovery journal and lock.
        try? input.fileHandleForWriting.close()
    }
}

final class SessionLock {
    private let descriptor: Int32
    init(path: String) throws {
        // Keep the inode: unlinking a locked file would allow a second writer.
        descriptor = open(path, O_RDONLY | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o444)
        guard descriptor >= 0 else { throw ControlError.message("Could not open the sleep session lock.") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o222 == 0, info.st_nlink == 1, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw ControlError.message("Another LidAware session is running or recovering sleep. Close it and try again.")
        }
    }
    deinit { close(descriptor) }
}

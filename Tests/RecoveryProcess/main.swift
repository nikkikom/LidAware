// Compiled only by scripts/test-recovery.sh alongside the production core.
// Power settings are files in a temporary directory; this never runs pmset/sudo.
import Foundation
import Darwin

final class FilePower: PowerSettings {
    let path: URL
    init(directory: URL) { path = directory.appendingPathComponent("awake") }
    func read() throws -> Bool { try String(contentsOf: path, encoding: .utf8) == "1" }
    func requireAutomaticControl() throws {
        // crash-during-probe: like the real 0 -> 1 -> 0 probe, whose 1 must already be journaled.
        guard ProcessInfo.processInfo.environment["LIDAWAKE_RECOVERY_PROBE"] != nil else { return }
        let marker = path.deletingLastPathComponent().appendingPathComponent("restore-sleep")
        guard let size = try? FileManager.default.attributesOfItem(atPath: marker.path)[.size] as? Int, size > 0 else {
            throw ControlError.message("Probe disabled sleep before the recovery journal was committed.")
        }
        try write(true)
        try write(false)
    }
    func write(_ awake: Bool) throws {
        try (awake ? "1" : "0").write(to: path, atomically: true, encoding: .utf8)
        if awake && ProcessInfo.processInfo.environment["LIDAWAKE_TEST_BOTH_DIE"] == "1" {
            kill(getpid(), SIGKILL)
        }
        if awake { Thread.sleep(forTimeInterval: 0.4) }
    }
}

signal(SIGPIPE, SIG_IGN)
let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIDAWAKE_RECOVERY_TEST_DIR"]!)
let mode = CommandLine.arguments[1]
if mode == "--sleep-worker" {
    let lock = try SessionLock(path: directory.appendingPathComponent("lock").path)
    let session = try SleepSession(settings: FilePower(directory: directory), journal: FileRecoveryJournal(directory: directory))
    let status = withExtendedLifetime(lock) {
        SleepWorker.serve(session: session, receive: { readLine() }, reply: { reply in
            let data = try! JSONEncoder().encode(reply) + Data([10])
            try? FileHandle.standardOutput.write(contentsOf: data)
        })
    }
    Thread.sleep(forTimeInterval: 0.5) // A slow exit: the lock is still held after the shutdown reply.
    exit(status)
}
let client = SleepWorkerClient(executable: URL(fileURLWithPath: CommandLine.arguments[0]))
try client.start()
if mode == "recover-only" {
    try client.stop()
    exit(0)
}
if mode == "both-die" {
    do { try client.setAwake(true); exit(2) } catch {
        guard try FilePower(directory: directory).read() else { exit(3) }
        kill(getpid(), SIGKILL)
    }
}
if mode == "crash-during-write" || mode == "crash-during-probe" {
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { kill(getpid(), SIGKILL) }
}
try client.setAwake(true)
if mode == "crash" { kill(getpid(), SIGKILL) }
try client.stop()
if mode == "handover" {
    // A stop→start handover must not race the old worker's exit for the session lock.
    let next = SleepWorkerClient(executable: URL(fileURLWithPath: CommandLine.arguments[0]))
    try next.start()
    try next.stop()
}

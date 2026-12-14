import Foundation
import Darwin
import ServiceManagement

/// Old workers used a per-user journal. Only this process can see its path.
/// Hold their lock while rechecking the file and resolving a pending override.
public struct LegacyRecovery {
    public enum Choice { case restore, keepExternal, cancel }
    private let directory: URL
    private let lockPath: String
    private let read: () throws -> Bool
    private let restore: () throws -> Void

    public init(directory: URL) {
        self.init(directory: directory, lockPath: "/private/tmp/local.lidawake-session.lock",
                  read: { try PMSet(runner: ProcessCommandRunner()).read() },
                  restore: {
            // One-time explicit administrator approval. No path or command from the marker.
            _ = try InProcessAppleScriptRunner().run(
                "do shell script \"/usr/bin/pmset -a disablesleep 0\" with administrator privileges")
        })
    }

    init(directory: URL, lockPath: String, read: @escaping () throws -> Bool,
         restore: @escaping () throws -> Void) {
        self.directory = directory
        self.lockPath = lockPath
        self.read = read
        self.restore = restore
    }

    private func withMarker(_ body: (Int32) throws -> Void) throws {
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else {
            if errno == ENOENT { return }
            throw ControlError.message("Cannot access the legacy recovery directory.")
        }
        defer { close(dir) }
        var info = stat()
        if fstatat(dir, "restore-sleep", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { return }
        guard fstat(dir, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw ControlError.message("Check owner and permissions of the legacy recovery directory.")
        }
        let fd = openat(dir, "restore-sleep", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return }
            throw ControlError.message("Cannot safely open the legacy recovery marker.")
        }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else {
            throw ControlError.message("Unsafe legacy recovery marker. Check ownership and links.")
        }
        if info.st_size > 0 { try body(fd) }
    }

    public func pending() throws -> Bool {
        var found = false
        try withMarker { _ in found = true }
        return found
    }

    public func resolve(choose: () -> Choice) throws {
        guard try pending() else { return }
        let lock = open(lockPath, O_RDONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o444)
        guard lock >= 0 else { throw ControlError.message("Cannot check the old sleep session.") }
        defer { close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw ControlError.message("Quit the old LidAwake worker and try again.")
        }
        try withMarker { fd in
            if try read() {
                switch choose() {
                case .cancel: throw ControlError.canceled
                case .keepExternal: break
                case .restore:
                    if try read() { try restore() }
                    guard try !read() else { throw ControlError.message("Sleep restoration could not be verified.") }
                }
            }
            guard ftruncate(fd, 0) == 0, fsync(fd) == 0 else {
                throw ControlError.message("Could not clear the legacy recovery marker.")
            }
        }
        guard try !pending() else { throw ControlError.message("The legacy journal changed. Please retry.") }
    }
}

public enum SleepAvailability {
    public static func warningNeeded(policy: SleepPolicy, status: SMAppService.Status) -> Bool {
        policy.isEnabled && status != .enabled
    }
}

/// Keep the order explicit. An unknown rule is a reported remainder, not a failed restore.
public enum ServiceRemoval {
    public static func run(checkRecovery: () throws -> Void, restore: () throws -> Void,
                           rules: () throws -> [String], unregister: () throws -> Void,
                           login: () throws -> Void, data: () throws -> Void) throws -> [String] {
        try checkRecovery()
        try restore()
        let kept = try rules()
        try unregister()
        try login()
        try data()
        return kept
    }
}

/// Only inspect a known upgrade, or when the user explicitly requests a legacy check.
/// The old login item must match the installed bundle path exactly.
public final class LegacyLogin {
    private let runner: CommandRunning
    private let path: String
    public init(runner: CommandRunning, bundle: URL) {
        self.runner = runner
        path = bundle.resolvingSymlinksInPath().path
    }

    private func run(_ body: String) throws -> String {
        guard path.hasSuffix(".app") else { throw ControlError.message("Invalid application path.") }
        let source = """
        on run argv
            set appPath to item 1 of argv
            tell application "System Events"
                \(body)
            end tell
        end run
        """
        return try runner.run("/usr/bin/osascript", ["-e", source, path], timeout: 15).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    public func present() throws -> Bool {
        switch try run("return (count of (login items whose path is appPath)) > 0") {
        case "true": return true
        case "false": return false
        default: throw ControlError.message("Could not verify the old login item.")
        }
    }
    public func migrate(status: () -> SMAppService.Status, register: () throws -> Void) throws {
        guard try present() else { return }
        try remove()
        do {
            if status() == .notRegistered { try register() }
            guard status() == .enabled || status() == .requiresApproval else {
                throw ControlError.message("Launch at Login is unavailable")
            }
        } catch {
            if status() != .enabled && status() != .requiresApproval {
                _ = try run("if (count of (login items whose path is appPath)) is 0 then make new login item at end of login items with properties {path:appPath, hidden:false}")
                guard try present() else { throw ControlError.message("Could not restore the old login item.") }
            }
            throw error
        }
    }

    public func remove() throws {
        if try present() {
            _ = try run("delete (login items whose path is appPath)")
            guard try !present() else { throw ControlError.message("The old login item is still present.") }
        }
    }
}

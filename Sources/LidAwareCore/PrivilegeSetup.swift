import Foundation
import Darwin

public final class PrivilegeSetup {
    public let path: String
    private let uid: uid_t
    let runner: AppleScriptRunning
    let legacyPath: String
    let installPrompt: String?
    private let uninstallPrompt: String?

    /// The prompts are the texts of the system's admin password dialogs; nil keeps the system's default.
    public init(runner: AppleScriptRunning, uid: uid_t = getuid(), directory: String = "/etc/sudoers.d",
                installPrompt: String? = nil, uninstallPrompt: String? = nil) {
        self.runner = runner
        self.uid = uid
        self.installPrompt = installPrompt
        self.uninstallPrompt = uninstallPrompt
        path = directory + "/lidawake-\(uid)"
        legacyPath = directory + "/lidawake"
    }

    public var rule: String {
        "#\(uid) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n"
    }

    /// This account's and the legacy rule files that still exist, symbolic links included.
    public var remainingRules: [String] {
        (try? checkedRules()) ?? [path, legacyPath]
    }

    public func checkedRules() throws -> [String] {
        try [path, legacyPath].filter { file in
            var info = stat()
            if lstat(file, &info) == 0 { return true }
            if errno == ENOENT { return false }
            throw ControlError.message("Cannot inspect " + file)
        }
    }

    /// Unknown regular files are preserved. I/O errors or unsafe types abort cleanup.
    public func removeRecognizedRules() throws -> [String] {
        let output = try runner.run(
            "do shell script \(appleScriptString(uninstallationScript))\(promptClause(uninstallPrompt)) with administrator privileges")
        let flags = Set(output.split(whereSeparator: { $0.isWhitespace }).map(String.init))
        let kept = [("kept-personal", path), ("kept-legacy", legacyPath)].compactMap { flag, file in
            flags.contains(flag) ? file : nil
        }
        let unexpected = try checkedRules().filter { !kept.contains($0) }
        guard unexpected.isEmpty else {
            throw ControlError.message("Sleep rules were not removed: " + unexpected.joined(separator: ", "))
        }
        return kept
    }

    func promptClause(_ prompt: String?) -> String {
        prompt.map { " with prompt \(appleScriptString($0))" } ?? ""
    }

    var uninstallationScript: String {
        """
        set -eu
        for rule in \(shellString(path)) \(shellString(legacyPath)); do
            if [ -L "$rule" ] || { [ -e "$rule" ] && [ ! -f "$rule" ]; }; then
                echo "Refusing to remove $rule: it is not a regular file." >&2
                exit 1
            fi
        done
        personal=remove
        if [ -e \(shellString(path)) ]; then
            /usr/bin/printf '%s' \(shellString(rule)) | /usr/bin/cmp -s - \(shellString(path)) || {
                result=$?
                [ "$result" = 1 ] || exit "$result"
                personal=keep
            }
        fi
        legacy=
        if [ -e \(shellString(legacyPath)) ]; then
            legacy=keep
            lines=$(/usr/bin/awk 'END { print NR }' \(shellString(legacyPath)))
            if [ "$lines" = 1 ]; then
                account=$(/usr/bin/awk '{ print $1 }' \(shellString(legacyPath)))
                if /usr/bin/grep -Eq -e \(shellString(Self.oldPattern)) -e \(shellString(Self.newPattern)) \(shellString(legacyPath)); then
                    if [ "$account" = \(shellString(NSUserName())) ]; then legacy=remove; fi
                else
                    result=$?
                    [ "$result" = 1 ] || exit "$result"
                fi
            fi
        fi
        if [ "$personal" = keep ]; then
            echo kept-personal
        else
            /bin/rm -f \(shellString(path))
        fi
        if [ "$legacy" = remove ]; then
            /bin/rm -f \(shellString(legacyPath))
        elif [ "$legacy" = keep ]; then
            echo kept-legacy
        fi
        """
    }

    // The two historical shapes of the legacy rule, `<username> ALL=(root) NOPASSWD: …`.
    static let oldPattern = #"^([a-zA-Z0-9._-]+) ALL=\(root\) NOPASSWD: /usr/bin/pmset -a disablesleep \*, /usr/bin/pmset -b disablesleep \*, /usr/bin/pmset -c disablesleep \*$"#
    static let newPattern = #"^[a-zA-Z0-9._-]+ ALL=\(root\) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1$"#

}

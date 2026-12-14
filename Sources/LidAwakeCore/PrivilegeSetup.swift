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
        [path, legacyPath].filter { (try? FileManager.default.attributesOfItem(atPath: $0)) != nil }
    }

    /// The worker restores its override before this call and keeps the session lock.
    @discardableResult
    public func uninstall(verifyRestored: Bool = false) throws -> Bool {
        let output = try runner.run(
            "do shell script \(appleScriptString(removalScript(verifyRestored: verifyRestored)))\(promptClause(uninstallPrompt)) with administrator privileges")
        let keptLegacy = output.trimmingCharacters(in: .whitespacesAndNewlines) == "kept-legacy"
        let remaining = remainingRules.filter { !(keptLegacy && $0 == legacyPath) }
        guard remaining.isEmpty else {
            throw ControlError.message("Sleep rules were not removed: " + remaining.joined(separator: ", "))
        }
        return keptLegacy
    }

    func promptClause(_ prompt: String?) -> String {
        prompt.map { " with prompt \(appleScriptString($0))" } ?? ""
    }

    var validatePersonalRule: String {
        """
        if [ -L \(shellString(path)) ] || { [ -e \(shellString(path)) ] && {
            [ ! -f \(shellString(path)) ] || ! /usr/bin/printf '%s' \(shellString(rule)) | /usr/bin/cmp -s - \(shellString(path))
        }; }; then
            echo "Unexpected personal sleep rule. Ask an administrator to review it." >&2
            exit 1
        fi
        """
    }

    var uninstallationScript: String { removalScript(verifyRestored: false) }

    func removalScript(verifyRestored: Bool) -> String {
        """
        set -eu
        \(validatePersonalRule)
        for rule in \(shellString(path)) \(shellString(legacyPath)); do
            if [ -L "$rule" ] || { [ -e "$rule" ] && [ ! -f "$rule" ]; }; then
                echo "Refusing to remove $rule: it is not a regular file." >&2
                exit 1
            fi
        done
        legacy=
        if [ -e \(shellString(legacyPath)) ]; then
            legacy=keep
            if [ "$(/usr/bin/awk 'END { print NR }' \(shellString(legacyPath)))" = 1 ] \\
                && { /usr/bin/grep -Eq \(shellString(Self.oldPattern)) \(shellString(legacyPath)) \\
                     || /usr/bin/grep -Eq \(shellString(Self.newPattern)) \(shellString(legacyPath)); } \\
                && [ "$(/usr/bin/awk '{ print $1 }' \(shellString(legacyPath)))" = \(shellString(NSUserName())) ]; then
                legacy=remove
            fi
        fi
        if \(verifyRestored ? "true" : "false"); then
        sleep_disabled=
        if status=$(/usr/bin/pmset -g); then
            if printf '%s\n' "$status" | /usr/bin/grep -Eq '^[[:space:]]*SleepDisabled([[:space:]]|$)'; then
                sleep_disabled=$(printf '%s\n' "$status" | /usr/bin/awk '$1 == "SleepDisabled" { n++; v = NF == 2 ? $2 : "invalid" } END { if (n == 1) print v }')
            else
                # macOS 27 leaves the line out of pmset; IOPMrootDomain still has it (Yes/No).
                sleep_disabled=$(/usr/sbin/ioreg -r -c IOPMrootDomain -d 1 | /usr/bin/awk '$2 == "=" && $1 ~ /^"SleepDisabled"$/ { print ($3 == "No") ? 0 : ($3 == "Yes") ? 1 : "" }')
            fi
        fi
        if [ "$sleep_disabled" != 0 ]; then
            echo 'Sleep could not be restored; the sleep rules were kept.' >&2
            exit 1
        fi
        fi
        /bin/rm -f \(shellString(path))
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

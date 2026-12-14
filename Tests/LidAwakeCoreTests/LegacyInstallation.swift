import Foundation
@testable import LidAwakeCore

extension PrivilegeSetup {
    // A readable exact rule detects old installations and rules for another account.
    // Every actual write still uses sudo -n -k and checks its result and live state.
    public var isInstalled: Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == 0,
              ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o022 == 0,
              (try? String(contentsOfFile: path, encoding: .utf8)) == rule else { return false }
        if FileManager.default.fileExists(atPath: legacyPath) {
            guard let legacy = try? String(contentsOfFile: legacyPath, encoding: .utf8),
                  legacy.range(of: #"^[a-zA-Z0-9._-]+ ALL=\(root\) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n?$"#,
                               options: .regularExpression) != nil else { return false }
        }
        return true
    }

    public func install() throws {
        _ = try runner.run(
            "do shell script \(appleScriptString(installationScript))\(promptClause(installPrompt)) with administrator privileges")
        guard isInstalled else { throw ControlError.message("Sleep setup could not be verified. Try Repair Sleep Setup.") }
    }

    var installationScript: String {
        // Preserve a legacy rule's account while narrowing its commands. Refuse unknown
        // content instead of replacing a file that may have been edited by an administrator.
        let oldPattern = Self.oldPattern, newPattern = Self.newPattern
        let replacement = #"\1 ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"#
        return """
        set -eu
        \(validatePersonalRule)
        work=$(/usr/bin/mktemp -d)
        trap '/bin/rm -rf "$work"' EXIT
        /bin/mkdir -p \(shellString(URL(fileURLWithPath: path).deletingLastPathComponent().path))
        if [ -L \(shellString(legacyPath)) ] || [ -L \(shellString(path)) ]; then
            echo 'Refusing a symbolic link in sleep setup.' >&2
            exit 1
        fi
        if [ -e \(shellString(legacyPath)) ]; then
            if [ "$(/usr/bin/awk 'END { print NR }' \(shellString(legacyPath)))" != 1 ]; then
                echo 'Legacy sleep rule has unexpected content; ask your administrator to review it.' >&2
                exit 1
            fi
            if /usr/bin/grep -Eq \(shellString(oldPattern)) \(shellString(legacyPath)); then
                /usr/bin/sed -E \(shellString("s|" + oldPattern + "|" + replacement + "|")) \(shellString(legacyPath)) > "$work/legacy"
            elif /usr/bin/grep -Eq \(shellString(newPattern)) \(shellString(legacyPath)); then
                /bin/cp \(shellString(legacyPath)) "$work/legacy"
            else
                echo 'Legacy sleep rule has unexpected content; ask your administrator to review it.' >&2
                exit 1
            fi
            /usr/sbin/visudo -cf "$work/legacy"
            /usr/bin/install -m 0444 -o root -g wheel "$work/legacy" \(shellString(legacyPath))
        fi
        /usr/bin/printf '%s' \(shellString(rule)) > "$work/rule"
        /usr/sbin/visudo -cf "$work/rule"
        /usr/bin/install -m 0444 -o root -g wheel "$work/rule" \(shellString(path))
        """
    }
}

// Simulate the legacy sudo transport with recording runners only.
extension PMSet {
    convenience init(runner: RecordingRunner, setup: PrivilegeSetup,
                     registryState: @escaping () throws -> Bool = PMSet.registrySleepDisabled,
                     settleTimeout: TimeInterval = 2) {
        self.init(runner: runner, permissionCheck: {
            guard setup.isInstalled else { throw ControlError.message("Missing rule") }
        }, apply: { awake in
            _ = try runner.run("/usr/bin/sudo", ["-n", "-k", "/usr/bin/pmset", "-a", "disablesleep", awake ? "1" : "0"], timeout: 10)
        }, registryState: registryState, settleTimeout: settleTimeout)
    }
    /// Never test permissions against an existing external override.
    func probeRule() throws {
        guard try !read() else { throw ProbeConflict.externalOverride }
        try sudoWrite(false)
        do { try sudoWrite(true) } catch {
            _ = try? sudoWrite(false)
            throw error
        }
        try write(false)
    }

    private func sudoWrite(_ awake: Bool) throws {
        // -k ignores cached admin authentication; recovery must work without it.
        _ = try runner.run("/usr/bin/sudo", ["-n", "-k", "/usr/bin/pmset", "-a", "disablesleep", awake ? "1" : "0"], timeout: 10)
    }

}

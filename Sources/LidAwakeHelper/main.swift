import Foundation
import LidAwakeCore

do {
    try SleepDaemon.run()
} catch {
    fputs("LidAwakeHelper: \(error.localizedDescription)\n", stderr)
    exit(1)
}

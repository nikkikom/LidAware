import Foundation
import LidAwareCore

do {
    try SleepDaemon.run()
} catch {
    fputs("LidAwareHelper: \(error.localizedDescription)\n", stderr)
    exit(1)
}

import Foundation

/// Self-check and demo switches (`OPENUSAGE_SNAPSHOT_*`, `OPENUSAGE_DEMO_TASKS`) for filming and testing.
/// They are ignored in the installed app in /Applications, so a test run can never take over the copy the user
/// clicks in the menu bar: run a copy from anywhere else (e.g. `.build/release` or a temp folder) to use them.
enum TestHooks {
    static let isInstalledCopy = Bundle.main.bundlePath.hasPrefix("/Applications/")

    static func env(_ key: String) -> String? {
        guard let value = ProcessInfo.processInfo.environment[key] else { return nil }
        guard !isInstalledCopy else {
            AppLog.warn(.lifecycle, "Ignoring \(key) in the installed app; run a copy outside /Applications to use it")
            return nil
        }
        return value
    }
}

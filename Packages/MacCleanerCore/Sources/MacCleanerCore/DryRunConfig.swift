import Foundation

public enum DryRunConfig {
    /// Detects global dry-run mode via `-dryRun YES` (standard macOS launch argument / UserDefaults)
    /// or `--dry-run` CLI flag.
    public static func isEnabled(
        arguments: [String] = CommandLine.arguments,
        userDefaults: UserDefaults = .standard
    ) -> Bool {
        if userDefaults.bool(forKey: "dryRun") {
            return true
        }
        if arguments.contains("--dry-run") {
            return true
        }
        for (index, arg) in arguments.enumerated() where arg == "-dryRun" {
            let nextIndex = index + 1
            if nextIndex < arguments.count {
                let value = arguments[nextIndex].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if value == "yes" || value == "true" || value == "1" {
                    return true
                }
            }
        }
        return false
    }
}

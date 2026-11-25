import Foundation
import MacCleanerShared

public actor ActionLogger {
    public let logFileURL: URL
    private let isDryRun: Bool
    private var lines: [String] = []
    private let isoFormatter: ISO8601DateFormatter

    public init(
        operationName: String,
        isDryRun: Bool,
        logsDirectory: URL? = nil,
        date: Date = Date()
    ) throws {
        self.isDryRun = isDryRun

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        self.isoFormatter = formatter

        let baseDir: URL
        if let logsDirectory {
            baseDir = logsDirectory
        } else {
            let homeURL = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
            baseDir = homeURL
                .appendingPathComponent("Library/Logs", isDirectory: true)
                .appendingPathComponent(AppConstants.logsDirectoryName, isDirectory: true)
        }

        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let filenameStamp = formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
        let uniqueSuffix = UUID().uuidString.prefix(6)
        self.logFileURL = baseDir.appendingPathComponent("\(filenameStamp)-\(uniqueSuffix).log")

        let modeTag = isDryRun ? "DRY-RUN" : "LIVE"
        let header = "[\(formatter.string(from: date))] === \(AppConstants.displayName) \(operationName) (\(modeTag)) ==="
        self.lines = [header]
        try (header + "\n").write(to: logFileURL, atomically: true, encoding: .utf8)
    }

    public func log(action: String, path: String, bytes: Int64 = 0, reason: String? = nil) {
        let timestamp = isoFormatter.string(from: Date())
        let prefix = isDryRun ? "[DRY-RUN] " : ""
        let sizeText = bytes > 0 ? " (\(bytes) bytes)" : ""
        let reasonText = reason.map { " — \($0)" } ?? ""
        lines.append("[\(timestamp)] \(prefix)\(action): \(path)\(sizeText)\(reasonText)")
    }

    public func logSummary(_ summary: String) throws {
        let timestamp = isoFormatter.string(from: Date())
        lines.append("[\(timestamp)] SUMMARY: \(summary)")
        try flush()
    }

    public func flush() throws {
        let content = lines.joined(separator: "\n") + "\n"
        try content.write(to: logFileURL, atomically: true, encoding: .utf8)
    }
}

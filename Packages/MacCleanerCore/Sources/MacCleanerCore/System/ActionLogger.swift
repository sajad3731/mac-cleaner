import Foundation
import MacCleanerShared

public actor ActionLogger {
    public nonisolated let logFileURL: URL
    private let isDryRun: Bool
    private let fileHandle: FileHandle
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
        try (header + "\n").write(to: logFileURL, atomically: true, encoding: .utf8)
        self.fileHandle = try FileHandle(forWritingTo: logFileURL)
        try fileHandle.seekToEnd()
    }

    deinit {
        try? fileHandle.close()
    }

    public func log(action: String, path: String, bytes: Int64 = 0, reason: String? = nil) {
        let timestamp = isoFormatter.string(from: Date())
        let prefix = isDryRun ? "[DRY-RUN] " : ""
        let sizeText = bytes > 0 ? " (\(bytes) bytes)" : ""
        let reasonText = reason.map { " — \($0)" } ?? ""
        // Written immediately so the audit trail survives a cancelled run or a crash.
        append("[\(timestamp)] \(prefix)\(action): \(path)\(sizeText)\(reasonText)")
    }

    public func logSummary(_ summary: String) throws {
        let timestamp = isoFormatter.string(from: Date())
        append("[\(timestamp)] SUMMARY: \(summary)")
        try flush()
    }

    public func flush() throws {
        try fileHandle.synchronize()
    }

    private func append(_ line: String) {
        try? fileHandle.write(contentsOf: Data((line + "\n").utf8))
    }
}

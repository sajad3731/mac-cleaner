import Foundation

/// Runs a command-line tool and collects its output.
///
/// Both pipes are drained at the same time. Reading one pipe to the end before the other
/// deadlocks as soon as the tool writes more than a pipe buffer (64 KB) to the pipe nobody
/// is reading yet, because the tool then blocks on that write and never closes the first one.
public enum ProcessRunner {
    public struct Output: Sendable {
        public let status: Int32
        public let standardOutput: Data
        public let standardError: Data

        public var standardOutputText: String {
            String(decoding: standardOutput, as: UTF8.self)
        }

        /// Standard error, trimmed of surrounding whitespace.
        public var standardErrorText: String {
            String(decoding: standardError, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// - Parameters:
    ///   - captureStandardOutput: when false, standard output goes to `/dev/null`.
    ///   - captureStandardError: when false, standard error goes to `/dev/null`.
    ///   - timeout: seconds after which the tool is killed. `Output.status` is then not 0. Nil waits forever.
    public static func run(
        _ executablePath: String,
        arguments: [String],
        captureStandardOutput: Bool = true,
        captureStandardError: Bool = true,
        timeout: TimeInterval? = nil
    ) throws -> Output {
        let process = Process()
        process.executableURL = URL(filePath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = captureStandardOutput ? Pipe() : nil
        let stderrPipe = captureStandardError ? Pipe() : nil
        process.standardOutput = stdoutPipe ?? FileHandle.nullDevice
        process.standardError = stderrPipe ?? FileHandle.nullDevice

        try process.run()

        var watchdog: DispatchWorkItem?
        if let timeout {
            let pid = process.processIdentifier
            let item = DispatchWorkItem { kill(pid, SIGKILL) }
            DispatchQueue(label: "ProcessRunner.watchdog").asyncAfter(deadline: .now() + timeout, execute: item)
            watchdog = item
        }
        defer { watchdog?.cancel() }

        let stderrBox = DataBox()
        let group = DispatchGroup()
        if let stderrPipe {
            group.enter()
            // A dedicated thread, not the shared global queue: callers block on `group.wait()`, and many
            // concurrent callers can exhaust the global pool so this reader never runs and the tool stalls.
            let reader = Thread {
                stderrBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            reader.start()
        }
        let stdoutData = stdoutPipe?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        group.wait()
        process.waitUntilExit()

        return Output(
            status: process.terminationStatus,
            standardOutput: stdoutData,
            standardError: stderrBox.data
        )
    }

    /// Written once by the reader thread, read after `DispatchGroup.wait()`, which orders the accesses.
    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }
}

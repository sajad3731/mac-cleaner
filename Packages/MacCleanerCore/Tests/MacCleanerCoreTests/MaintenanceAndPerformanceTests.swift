import Foundation
@testable import MacCleanerCore
import MacCleanerShared
import Testing

private final class RecordingCommands: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var failingExecutable: String?

    var calls: [[String]] { lock.lock(); defer { lock.unlock() }; return _calls }

    func run(_ argv: [String]) -> LaunchctlResult {
        lock.lock(); _calls.append(argv); lock.unlock()
        if argv.first == failingExecutable { return LaunchctlResult(status: 3, error: "boom") }
        return LaunchctlResult(status: 0, output: "ok \(argv.last ?? "")")
    }
}

private final class AdminRecorder: AdministratorScriptRunning, @unchecked Sendable {
    var scripts: [String] = []
    var output = ""
    var error: Error?
    func run(script: String, prompt: String) throws -> String {
        scripts.append(script)
        if let error { throw error }
        return output
    }
}

@Suite("Maintenance and Performance")
struct MaintenanceAndPerformanceTests {
    private func logs() throws -> URL {
        let url = URL(filePath: "/private/tmp").appendingPathComponent("MacCleanerMaintenance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func catalogUsesAbsoluteToolPathsAndUniqueIDs() {
        #expect(Set(MaintenanceTask.all.map(\.taskID)).count == MaintenanceTaskID.allCases.count)
        for task in MaintenanceTask.all {
            #expect(!task.commands.isEmpty)
            for argv in task.commands {
                #expect(argv.first?.hasPrefix("/") == true, "\(task.taskID) must use an absolute tool path")
            }
        }
    }

    @Test func dryRunRunsNothing() async throws {
        let dir = try logs()
        defer { try? FileManager.default.removeItem(at: dir) }
        let commands = RecordingCommands()
        let admin = AdminRecorder()
        let results = try await MaintenanceRunner(commandRunner: commands, adminRunner: admin)
            .run(Set(MaintenanceTaskID.allCases), dryRun: true, logsDirectory: dir)
        #expect(results.count == MaintenanceTaskID.allCases.count)
        #expect(results.allSatisfy { $0.succeeded && $0.isDryRun })
        #expect(commands.calls.isEmpty && admin.scripts.isEmpty)
    }

    @Test func userTasksRunInOrderAndStopAtFirstFailure() async throws {
        let dir = try logs()
        defer { try? FileManager.default.removeItem(at: dir) }
        let commands = RecordingCommands()
        commands.failingExecutable = "/usr/bin/qlmanage"
        let results = try await MaintenanceRunner(commandRunner: commands, adminRunner: AdminRecorder())
            .run([.resetQuickLook, .rebuildLaunchServices], dryRun: false, logsDirectory: dir)

        #expect(results.map(\.taskID) == [.rebuildLaunchServices, .resetQuickLook])
        #expect(results[0].succeeded)
        #expect(!results[1].succeeded && results[1].output.contains("status 3"))
        // The second qlmanage command never ran.
        #expect(commands.calls.filter { $0.first == "/usr/bin/qlmanage" }.count == 1)
    }

    @Test func adminTasksShareOneQuotedScript() async throws {
        let dir = try logs()
        defer { try? FileManager.default.removeItem(at: dir) }
        let admin = AdminRecorder()
        admin.output = "MCOUT 0 \nMCRES 0 0\nMCOUT 1 purge: failed\nMCRES 1 1\n"
        let results = try await MaintenanceRunner(commandRunner: RecordingCommands(), adminRunner: admin)
            .run([.flushDNS, .freeMemory], dryRun: false, logsDirectory: dir)

        #expect(admin.scripts.count == 1)
        let script = try #require(admin.scripts.first)
        #expect(script.contains("'/usr/bin/dscacheutil' '-flushcache' && '/usr/bin/killall' '-HUP' 'mDNSResponder'"))
        #expect(script.contains("'/usr/sbin/purge'"))
        #expect(results.first { $0.taskID == .flushDNS }?.succeeded == true)
        let purge = try #require(results.first { $0.taskID == .freeMemory })
        #expect(!purge.succeeded && purge.output.contains("purge: failed"))
    }

    @Test func cancelledPasswordPromptFailsOnlyAdminTasks() async throws {
        let dir = try logs()
        defer { try? FileManager.default.removeItem(at: dir) }
        let admin = AdminRecorder()
        admin.error = PrivilegedExecutionError.cancelled
        let commands = RecordingCommands()
        let results = try await MaintenanceRunner(commandRunner: commands, adminRunner: admin)
            .run([.flushDNS, .verifyStartupDisk], dryRun: false, logsDirectory: dir)
        #expect(results.first { $0.taskID == .flushDNS }?.succeeded == false)
        #expect(results.first { $0.taskID == .verifyStartupDisk }?.succeeded == true)
        #expect(commands.calls == [["/usr/sbin/diskutil", "verifyVolume", "/"]])
    }

    @Test func parsesMissingResultsAsFailures() {
        let parsed = MaintenanceRunner.parseAdminOutput("MCOUT 0 hello\nMCOUT 0 world\nMCRES 0 0\n", count: 2)
        #expect(parsed[0]?.succeeded == true && parsed[0]?.output == "hello\nworld")
        #expect(parsed[1] == nil)
    }

    @Test func monitorReportsSaneNumbers() async throws {
        let monitor = PerformanceMonitor()
        _ = monitor.sample()
        try await Task.sleep(for: .milliseconds(300))
        let snapshot = monitor.sample()
        #expect(snapshot.memory.totalBytes > 0)
        #expect(snapshot.memory.usedBytes <= snapshot.memory.totalBytes)
        #expect(snapshot.memory.usedBytes > 0)
        #expect((0...1).contains(snapshot.cpu.busyFraction))
        #expect(snapshot.cpu.coreCount > 0)
        #expect(!snapshot.processes.isEmpty)
        #expect(!snapshot.processes.contains { $0.pid == getpid() })
        #expect(snapshot.processes.allSatisfy { $0.cpuFraction >= 0 })
        for process in snapshot.processes where PerformanceMonitor.protectedNames.contains((process.executablePath as NSString).lastPathComponent) {
            #expect(!process.canQuit)
        }
    }
}

import AppKit
import Darwin
import Foundation
import MacCleanerShared

public struct MemoryStats: Sendable, Equatable {
    public enum Pressure: Sendable, Equatable {
        case normal
        case warning
        case critical
    }

    public let totalBytes: UInt64
    /// Activity Monitor's "Memory Used": app memory + wired + compressed.
    public let usedBytes: UInt64
    public let appBytes: UInt64
    public let wiredBytes: UInt64
    public let compressedBytes: UInt64
    /// Cached files macOS can drop at once.
    public let cachedBytes: UInt64
    public let swapUsedBytes: UInt64
    public let swapTotalBytes: UInt64
    public let pressure: Pressure

    public var usedFraction: Double {
        totalBytes == 0 ? 0 : min(1, Double(usedBytes) / Double(totalBytes))
    }
}

public struct CPUStats: Sendable, Equatable {
    /// 0...1 across all cores since the previous sample.
    public let userFraction: Double
    public let systemFraction: Double
    public let loadAverage: (Double, Double, Double)
    public let coreCount: Int

    public var busyFraction: Double { min(1, userFraction + systemFraction) }

    public static func == (lhs: CPUStats, rhs: CPUStats) -> Bool {
        lhs.userFraction == rhs.userFraction && lhs.systemFraction == rhs.systemFraction
            && lhs.loadAverage == rhs.loadAverage && lhs.coreCount == rhs.coreCount
    }
}

public struct ProcessUsage: Sendable, Identifiable, Equatable {
    public var id: pid_t { pid }
    public let pid: pid_t
    public let name: String
    public let executablePath: String
    /// The app bundle the process belongs to, for its icon.
    public let appPath: String?
    /// Share of one core since the previous sample (1.0 = one full core).
    public let cpuFraction: Double
    public let memoryBytes: UInt64
    /// A regular app with a Dock icon (quit asks it to save; force quit does not).
    public let isApp: Bool
    /// False for processes that keep the session alive or belong to macOS.
    public let canQuit: Bool
}

public struct PerformanceSnapshot: Sendable, Equatable {
    public let memory: MemoryStats
    public let cpu: CPUStats
    public let uptime: TimeInterval
    public let processes: [ProcessUsage]
}

/// Samples system load. Keep one instance and call `sample()` on a timer: CPU figures are
/// differences against the previous call, so the first sample reports zero CPU.
public final class PerformanceMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var previousCPUTicks: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?
    private var previousProcessTimes: [pid_t: UInt64] = [:]
    private var previousSampleTime: UInt64 = 0
    private let timebase: mach_timebase_info_data_t
    private let uid = getuid()
    private let ownPID = getpid()

    /// Names that keep the login session running.
    static let protectedNames: Set<String> = [
        "loginwindow", "WindowServer", "launchd", "Dock", "SystemUIServer", "ControlCenter", "Finder", "kernel_task"
    ]

    public init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        timebase = info
    }

    public func sample(appInfo: [pid_t: (name: String, path: String?, isRegular: Bool)] = [:], limit: Int = 25) -> PerformanceSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let now = mach_absolute_time()
        let elapsedNanos = previousSampleTime == 0 ? 0 : machToNanos(now - previousSampleTime)
        previousSampleTime = now
        return PerformanceSnapshot(
            memory: Self.memoryStats(),
            cpu: cpuStats(),
            uptime: ProcessInfo.processInfo.systemUptime,
            processes: processUsage(elapsedNanos: elapsedNanos, appInfo: appInfo, limit: limit)
        )
    }

    // MARK: - Memory

    public static func memoryStats() -> MemoryStats {
        let total = ProcessInfo.processInfo.physicalMemory
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let page = UInt64(pageSize)

        var app: UInt64 = 0, wired: UInt64 = 0, compressed: UInt64 = 0, cached: UInt64 = 0
        if result == KERN_SUCCESS {
            let internalPages = UInt64(stats.internal_page_count)
            let purgeable = UInt64(stats.purgeable_count)
            app = (internalPages > purgeable ? internalPages - purgeable : 0) * page
            wired = UInt64(stats.wire_count) * page
            compressed = UInt64(stats.compressor_page_count) * page
            cached = (UInt64(stats.external_page_count) + purgeable) * page
        }

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)

        var level: Int32 = 1
        var levelSize = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0)
        let pressure: MemoryStats.Pressure = level >= 4 ? .critical : (level == 2 ? .warning : .normal)

        return MemoryStats(
            totalBytes: total,
            usedBytes: min(total, app + wired + compressed),
            appBytes: app,
            wiredBytes: wired,
            compressedBytes: compressed,
            cachedBytes: cached,
            swapUsedBytes: swap.xsu_used,
            swapTotalBytes: swap.xsu_total,
            pressure: pressure
        )
    }

    // MARK: - CPU

    private func cpuStats() -> CPUStats {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &load) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        var userFraction = 0.0, systemFraction = 0.0
        if result == KERN_SUCCESS {
            let ticks = (
                user: UInt64(load.cpu_ticks.0),
                system: UInt64(load.cpu_ticks.1),
                idle: UInt64(load.cpu_ticks.2),
                nice: UInt64(load.cpu_ticks.3)
            )
            if let previous = previousCPUTicks {
                let user = Double(ticks.user &- previous.user) + Double(ticks.nice &- previous.nice)
                let system = Double(ticks.system &- previous.system)
                let idle = Double(ticks.idle &- previous.idle)
                let total = user + system + idle
                if total > 0 {
                    userFraction = user / total
                    systemFraction = system / total
                }
            }
            previousCPUTicks = ticks
        }
        var averages = [Double](repeating: 0, count: 3)
        getloadavg(&averages, 3)
        return CPUStats(
            userFraction: userFraction,
            systemFraction: systemFraction,
            loadAverage: (averages[0], averages[1], averages[2]),
            coreCount: ProcessInfo.processInfo.activeProcessorCount
        )
    }

    // MARK: - Processes

    private func processUsage(
        elapsedNanos: UInt64,
        appInfo: [pid_t: (name: String, path: String?, isRegular: Bool)],
        limit: Int
    ) -> [ProcessUsage] {
        var currentTimes: [pid_t: UInt64] = [:]
        var usage: [ProcessUsage] = []
        for process in ProcessInspector.allProcesses() where process.uid == uid {
            var info = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(process.pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard status == 0 else { continue }
            let cpuNanos = machToNanos(info.ri_user_time + info.ri_system_time)
            currentTimes[process.pid] = cpuNanos
            var fraction = 0.0
            if elapsedNanos > 0, let previous = previousProcessTimes[process.pid], cpuNanos >= previous {
                fraction = Double(cpuNanos - previous) / Double(elapsedNanos)
            }
            let known = appInfo[process.pid]
            let fileName = (process.executablePath as NSString).lastPathComponent
            let appPath = known?.path ?? BackgroundItemScanner.enclosingAppBundle(of: process.executablePath)
            let isSystem = ["/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/"].contains { process.executablePath.hasPrefix($0) }
            let isRegularApp = known?.isRegular ?? false
            usage.append(ProcessUsage(
                pid: process.pid,
                name: known?.name ?? fileName,
                executablePath: process.executablePath,
                appPath: appPath,
                cpuFraction: fraction,
                memoryBytes: info.ri_phys_footprint,
                isApp: isRegularApp,
                canQuit: process.pid != ownPID
                    && !Self.protectedNames.contains(fileName)
                    && (isRegularApp || !isSystem)
            ))
        }
        previousProcessTimes = currentTimes
        let byCPU = usage.sorted { $0.cpuFraction > $1.cpuFraction }.prefix(limit)
        let byMemory = usage.sorted { $0.memoryBytes > $1.memoryBytes }.prefix(limit)
        var seen = Set<pid_t>()
        return (Array(byCPU) + Array(byMemory)).filter { seen.insert($0.pid).inserted }
    }

    // On Intel the rusage times are already nanoseconds (timebase 1/1); on Apple silicon they are mach ticks.
    private func machToNanos(_ ticks: UInt64) -> UInt64 {
        guard timebase.denom != 0 else { return ticks }
        return ticks / UInt64(timebase.denom) * UInt64(timebase.numer)
            + (ticks % UInt64(timebase.denom)) * UInt64(timebase.numer) / UInt64(timebase.denom)
    }

    // MARK: - Quit

    /// SIGTERM (or SIGKILL when `force`) for a user-owned process that `canQuit`. Apps get
    /// `NSRunningApplication.terminate` first so they can save.
    @MainActor
    public static func quit(_ process: ProcessUsage, force: Bool) -> Bool {
        guard process.canQuit, process.pid > 1 else { return false }
        if let app = NSRunningApplication(processIdentifier: process.pid) {
            return force ? app.forceTerminate() : app.terminate()
        }
        return kill(process.pid, force ? SIGKILL : SIGTERM) == 0
    }
}

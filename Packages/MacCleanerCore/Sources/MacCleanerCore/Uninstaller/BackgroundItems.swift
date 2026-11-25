import Darwin
import Foundation
import MacCleanerShared

/// The parts of a launchd job plist the uninstaller needs.
public struct LaunchdJob: Sendable, Equatable {
    public let plistPath: String
    public let label: String?
    /// `Program`, or the first `ProgramArguments` entry when `Program` is absent.
    public let programPath: String?

    public init(plistPath: String, label: String?, programPath: String?) {
        self.plistPath = plistPath
        self.label = label
        self.programPath = programPath
    }

    public static func read(plistPath: String) -> LaunchdJob? {
        guard let data = FileManager.default.contents(atPath: plistPath),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        let label = dict["Label"] as? String
        var program = dict["Program"] as? String
        if program == nil, let args = dict["ProgramArguments"] as? [String] {
            program = args.first
        }
        let cleanProgram = program.flatMap { value -> String? in
            guard value.hasPrefix("/") else { return nil }
            return ProcessInspector.normalizedPath(value)
        }
        return LaunchdJob(plistPath: plistPath, label: label, programPath: cleanProgram)
    }
}

public struct RunningProcessInfo: Sendable, Hashable {
    public let pid: pid_t
    public let uid: uid_t
    public let executablePath: String

    public init(pid: pid_t, uid: uid_t, executablePath: String) {
        self.pid = pid
        self.uid = uid
        self.executablePath = executablePath
    }
}

public enum ProcessInspector {
    /// Every process visible to the current user, with its owner and executable path.
    /// `sysctl(KERN_PROC_ALL)` and `proc_pidpath` work for root-owned processes too.
    public static func allProcesses() -> [RunningProcessInfo] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
        size = procs.count * stride
        guard sysctl(&mib, 3, &procs, &size, nil, 0) == 0 else { return [] }
        let count = size / stride

        let ownPID = getpid()
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var result: [RunningProcessInfo] = []
        for proc in procs.prefix(count) {
            let pid = proc.kp_proc.p_pid
            guard pid > 1, pid != ownPID else { continue }
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { continue }
            let path = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            result.append(
                RunningProcessInfo(
                    pid: pid,
                    uid: proc.kp_eproc.e_ucred.cr_uid,
                    executablePath: normalizedPath(path)
                )
            )
        }
        return result
    }

    /// Processes whose executable lives inside one of `roots`, paired with that root.
    public static func processes(
        insideAnyOf roots: [String],
        from all: [RunningProcessInfo]
    ) -> [(process: RunningProcessInfo, root: String)] {
        // Compare both the spelled and the symlink-resolved forms (`/tmp` vs `/private/tmp`,
        // a symlinked home folder): `proc_pidpath` reports the real path.
        let policy = PathPolicy()
        let rootForms: [(form: String, root: String)] = roots.flatMap { root -> [(form: String, root: String)] in
            let clean = normalizedPath(root)
            guard clean != "/", !clean.isEmpty else { return [] }
            var forms = [(form: clean.lowercased(), root: clean)]
            if let resolved = policy.resolveRealPathIfPossible(clean), resolved != clean {
                forms.append((resolved.lowercased(), clean))
            }
            return forms
        }
        var matches: [(process: RunningProcessInfo, root: String)] = []
        for process in all {
            var candidates = [process.executablePath.lowercased()]
            if let resolved = policy.resolveRealPathIfPossible(process.executablePath) {
                candidates.append(resolved.lowercased())
            }
            if let hit = rootForms.first(where: { entry in candidates.contains { $0.hasPrefix(entry.form + "/") } }) {
                matches.append((process, hit.root))
            }
        }
        return matches
    }

    /// Lexically cleans a path and drops `.` components (`MonoBundle/./Tool`).
    public static func normalizedPath(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        return "/" + parts.joined(separator: "/")
    }
}

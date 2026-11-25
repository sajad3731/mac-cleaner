import Foundation
import MacCleanerShared
import Security

final class HelperService: NSObject, MacCleanerHelperProtocol, @unchecked Sendable {
    private let validator = HelperOperationValidator()
    private let encoder = JSONEncoder()

    func version(reply: @escaping @Sendable (Int) -> Void) {
        reply(AppConstants.helperProtocolVersion)
    }

    func sizeOfItems(
        paths: [String],
        reply: @escaping @Sendable (Int64, Data?, NSError?) -> Void
    ) {
        let report = validator.sizeOfItems(paths: paths)
        do {
            let data = try encoder.encode(report)
            reply(report.totalBytes, data, nil)
        } catch {
            reply(0, nil, error as NSError)
        }
    }

    func removeContents(
        ofAllowlistedDirectory path: String,
        dryRun: Bool,
        reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
        let items = validator.removeContents(ofAllowlistedDirectory: path, dryRun: dryRun)
        encodeReport(items: items, reply: reply)
    }

    func removeItems(
        paths: [String],
        dryRun: Bool,
        reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
        let items = validator.removeItems(paths: paths, dryRun: dryRun)
        encodeReport(items: items, reply: reply)
    }

    func moveToUserTrash(
        path: String,
        uid: UInt32,
        dryRun: Bool,
        reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
        // Trust the kernel-reported caller, not the argument: items only ever go
        // to the Trash of the user who owns the connecting app process.
        guard let callerUID = NSXPCConnection.current()?.effectiveUserIdentifier,
              callerUID == uid else {
            encodeReport(
                items: [
                    HelperOperationItemResult(
                        path: path,
                        status: .skipped,
                        reason: HelperValidationError.invalidUID.localizedDescription
                    )
                ],
                reply: reply
            )
            return
        }
        let items = validator.moveToUserTrash(path: path, uid: callerUID, dryRun: dryRun)
        encodeReport(items: items, reply: reply)
    }

    func bootoutLaunchDaemon(
        plistPath: String,
        dryRun: Bool,
        reply: @escaping @Sendable (NSError?) -> Void
    ) {
        do {
            let validPlist = try validator.validateBootoutLaunchDaemon(plistPath: plistPath)
            if dryRun {
                reply(nil)
                return
            }

            let process = Process()
            process.executableURL = URL(filePath: "/bin/launchctl")
            process.arguments = ["bootout", "system", validPlist]
            let stderr = Pipe()
            process.standardOutput = Pipe()
            process.standardError = stderr
            try process.run()
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            if process.terminationStatus != 0 {
                let message = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if message.localizedCaseInsensitiveContains("Could not find service")
                    || message.localizedCaseInsensitiveContains("No such process") {
                    reply(nil)
                    return
                }
                let err = HelperValidationError.processExecutionFailed(
                    message.isEmpty ? "launchctl bootout failed with status \(process.terminationStatus)" : message
                )
                reply(err as NSError)
                return
            }
            reply(nil)
        } catch {
            reply(error as NSError)
        }
    }

    func forgetPackageReceipt(
        pkgID: String,
        dryRun: Bool,
        reply: @escaping @Sendable (NSError?) -> Void
    ) {
        do {
            let validPkgID = try validator.validatePackageReceiptID(pkgID)
            if dryRun {
                reply(nil)
                return
            }

            let process = Process()
            process.executableURL = URL(filePath: "/usr/sbin/pkgutil")
            process.arguments = ["--forget", validPkgID]
            let stderr = Pipe()
            process.standardOutput = Pipe()
            process.standardError = stderr
            try process.run()
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            if process.terminationStatus != 0 {
                let message = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let err = HelperValidationError.processExecutionFailed(
                    message.isEmpty ? "pkgutil --forget failed with status \(process.terminationStatus)" : message
                )
                reply(err as NSError)
                return
            }
            reply(nil)
        } catch {
            reply(error as NSError)
        }
    }

    private func encodeReport(
        items: [HelperOperationItemResult],
        reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
        do {
            let data = try encoder.encode(HelperOperationReport(items: items))
            reply(data, nil)
        } catch {
            reply(nil, error as NSError)
        }
    }
}

final class HelperListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let service = HelperService()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        // Require a valid Apple Developer Team ID matching the helper's own signature.
        guard let teamID = Self.currentSigningTeamID() else {
            return false
        }

        let requirement = "anchor apple generic and identifier \"\(AppConstants.bundleIdentifier)\" and certificate leaf[subject.OU] = \"\(teamID)\""
        newConnection.setCodeSigningRequirement(requirement)
        newConnection.exportedInterface = NSXPCInterface(with: MacCleanerHelperProtocol.self)
        newConnection.exportedObject = service
        newConnection.resume()
        return true
    }

    private static func currentSigningTeamID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess,
              let code else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode else {
            return nil
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.isEmpty else {
            return nil
        }
        return teamID
    }
}

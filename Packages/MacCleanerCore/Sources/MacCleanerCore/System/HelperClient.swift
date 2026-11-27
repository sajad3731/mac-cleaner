import Foundation
import MacCleanerShared
import Security
import ServiceManagement

public enum HelperStatus: Equatable, Sendable {
    case installed
    case requiresApproval
    case notInstalled
    case unavailableNoSigningIdentity
}

public enum HelperClientError: Error, LocalizedError, Sendable {
    case unavailableNoSigningIdentity
    case helperRequiresApproval
    case helperNotInstalled
    case registrationFailed(String)
    case unregistrationFailed(String)
    case xpcCommunicationFailed(String)
    case protocolVersionMismatch(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .unavailableNoSigningIdentity:
            return "Privileged helper requires a signed build with an Apple Developer Team ID."
        case .helperRequiresApproval:
            return "System helper requires your approval in System Settings → Login Items."
        case .helperNotInstalled:
            return "System helper is not installed."
        case .registrationFailed(let message),
             .unregistrationFailed(let message),
             .xpcCommunicationFailed(let message):
            return message
        case .protocolVersionMismatch(let expected, let actual):
            return "System helper protocol mismatch (expected v\(expected), got v\(actual))."
        }
    }
}

public actor HelperClient {
    public init() {}

    /// Inspects the running app bundle's code signature for an Apple Team ID.
    /// Ad-hoc builds (without an Apple Developer signing identity) do not have a Team ID
    /// and cannot register `SMAppService.daemon` or enforce team-based XPC code signing requirements.
    public nonisolated static func currentSigningTeamID() -> String? {
        cachedSigningTeamID
    }

    /// The running binary's signature never changes while it runs; read it once.
    private nonisolated static let cachedSigningTeamID: String? = readSigningTeamID()

    private nonisolated static func readSigningTeamID() -> String? {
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

    public nonisolated func currentStatus() -> HelperStatus {
        guard Self.currentSigningTeamID() != nil else {
            return .unavailableNoSigningIdentity
        }
        let service = SMAppService.daemon(plistName: AppConstants.helperPlistName)
        switch service.status {
        case .enabled:
            return .installed
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered, .notFound:
            return .notInstalled
        @unknown default:
            return .notInstalled
        }
    }

    public func registerIfNeeded() throws -> HelperStatus {
        guard Self.currentSigningTeamID() != nil else {
            throw HelperClientError.unavailableNoSigningIdentity
        }
        let service = SMAppService.daemon(plistName: AppConstants.helperPlistName)
        switch service.status {
        case .enabled:
            return .installed
        case .requiresApproval:
            SMAppService.openSystemSettingsLoginItems()
            return .requiresApproval
        case .notRegistered, .notFound:
            do {
                try service.register()
            } catch {
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                    return .requiresApproval
                }
                throw HelperClientError.registrationFailed(error.localizedDescription)
            }
            if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                return .requiresApproval
            }
            return currentStatus()
        @unknown default:
            return currentStatus()
        }
    }

    public func unregister() async throws -> HelperStatus {
        guard Self.currentSigningTeamID() != nil else {
            throw HelperClientError.unavailableNoSigningIdentity
        }
        let service = SMAppService.daemon(plistName: AppConstants.helperPlistName)
        do {
            try await service.unregister()
        } catch {
            throw HelperClientError.unregistrationFailed(error.localizedDescription)
        }
        return currentStatus()
    }

    public nonisolated func openApprovalSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: - XPC Operations

    public func sizeOfItems(paths: [String]) async throws -> HelperSizeReport {
        try await withValidatedConnection { box in
            try await withCheckedThrowingContinuation { continuation in
                let guardBox = ContinuationGuard(continuation)
                let proxy = box.connection.remoteObjectProxyWithErrorHandler { error in
                    guardBox.fail(HelperClientError.xpcCommunicationFailed(error.localizedDescription))
                } as? MacCleanerHelperProtocol

                guard let proxy else {
                    guardBox.fail(HelperClientError.xpcCommunicationFailed("Invalid helper XPC proxy."))
                    return
                }

                proxy.sizeOfItems(paths: paths) { _, data, error in
                    if let error {
                        guardBox.fail(HelperClientError.xpcCommunicationFailed(error.localizedDescription))
                        return
                    }
                    guard let data,
                          let report = try? JSONDecoder().decode(HelperSizeReport.self, from: data) else {
                        guardBox.fail(HelperClientError.xpcCommunicationFailed("Malformed size report from helper."))
                        return
                    }
                    guardBox.succeed(report)
                }
            }
        }
    }

    public func removeContents(ofAllowlistedDirectory path: String, dryRun: Bool) async throws -> [HelperOperationItemResult] {
        try await withValidatedConnection { box in
            try await withCheckedThrowingContinuation { continuation in
                let guardBox = ContinuationGuard(continuation)
                let proxy = box.connection.remoteObjectProxyWithErrorHandler { error in
                    guardBox.fail(HelperClientError.xpcCommunicationFailed(error.localizedDescription))
                } as? MacCleanerHelperProtocol

                guard let proxy else {
                    guardBox.fail(HelperClientError.xpcCommunicationFailed("Invalid helper XPC proxy."))
                    return
                }

                proxy.removeContents(ofAllowlistedDirectory: path, dryRun: dryRun) { data, error in
                    Self.handleReportReply(data: data, error: error, guardBox: guardBox)
                }
            }
        }
    }

    public func removeItems(paths: [String], dryRun: Bool) async throws -> [HelperOperationItemResult] {
        try await withValidatedConnection { box in
            try await withCheckedThrowingContinuation { continuation in
                let guardBox = ContinuationGuard(continuation)
                let proxy = box.connection.remoteObjectProxyWithErrorHandler { error in
                    guardBox.fail(HelperClientError.xpcCommunicationFailed(error.localizedDescription))
                } as? MacCleanerHelperProtocol

                guard let proxy else {
                    guardBox.fail(HelperClientError.xpcCommunicationFailed("Invalid helper XPC proxy."))
                    return
                }

                proxy.removeItems(paths: paths, dryRun: dryRun) { data, error in
                    Self.handleReportReply(data: data, error: error, guardBox: guardBox)
                }
            }
        }
    }

    public func moveToUserTrash(path: String, uid: UInt32, dryRun: Bool) async throws -> [HelperOperationItemResult] {
        try await withValidatedConnection { box in
            try await withCheckedThrowingContinuation { continuation in
                let guardBox = ContinuationGuard(continuation)
                let proxy = box.connection.remoteObjectProxyWithErrorHandler { error in
                    guardBox.fail(HelperClientError.xpcCommunicationFailed(error.localizedDescription))
                } as? MacCleanerHelperProtocol

                guard let proxy else {
                    guardBox.fail(HelperClientError.xpcCommunicationFailed("Invalid helper XPC proxy."))
                    return
                }

                proxy.moveToUserTrash(path: path, uid: uid, dryRun: dryRun) { data, error in
                    Self.handleReportReply(data: data, error: error, guardBox: guardBox)
                }
            }
        }
    }

    public func bootoutLaunchDaemon(plistPath: String, dryRun: Bool) async throws {
        try await withValidatedConnection { box in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let guardBox = ContinuationGuard(continuation)
                let proxy = box.connection.remoteObjectProxyWithErrorHandler { error in
                    guardBox.fail(HelperClientError.xpcCommunicationFailed(error.localizedDescription))
                } as? MacCleanerHelperProtocol

                guard let proxy else {
                    guardBox.fail(HelperClientError.xpcCommunicationFailed("Invalid helper XPC proxy."))
                    return
                }

                proxy.bootoutLaunchDaemon(plistPath: plistPath, dryRun: dryRun) { error in
                    if let error {
                        guardBox.fail(HelperClientError.xpcCommunicationFailed(error.localizedDescription))
                    } else {
                        guardBox.succeed(())
                    }
                }
            }
        }
    }

    public func forgetPackageReceipt(pkgID: String, dryRun: Bool) async throws {
        try await withValidatedConnection { box in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let guardBox = ContinuationGuard(continuation)
                let proxy = box.connection.remoteObjectProxyWithErrorHandler { error in
                    guardBox.fail(HelperClientError.xpcCommunicationFailed(error.localizedDescription))
                } as? MacCleanerHelperProtocol

                guard let proxy else {
                    guardBox.fail(HelperClientError.xpcCommunicationFailed("Invalid helper XPC proxy."))
                    return
                }

                proxy.forgetPackageReceipt(pkgID: pkgID, dryRun: dryRun) { error in
                    if let error {
                        guardBox.fail(HelperClientError.xpcCommunicationFailed(error.localizedDescription))
                    } else {
                        guardBox.succeed(())
                    }
                }
            }
        }
    }

    // MARK: - Connection Lifecycle & Version Check

    private func withValidatedConnection<T: Sendable>(
        _ operation: @Sendable (SendableXPCConnection) async throws -> T
    ) async throws -> T {
        guard let teamID = Self.currentSigningTeamID() else {
            throw HelperClientError.unavailableNoSigningIdentity
        }
        switch currentStatus() {
        case .installed:
            break
        case .requiresApproval:
            throw HelperClientError.helperRequiresApproval
        case .notInstalled:
            throw HelperClientError.helperNotInstalled
        case .unavailableNoSigningIdentity:
            throw HelperClientError.unavailableNoSigningIdentity
        }

        let box = makeVerifiedConnection(teamID: teamID)
        do {
            let remoteVersion = try await fetchVersion(box: box)
            if remoteVersion != AppConstants.helperProtocolVersion {
                box.connection.invalidate()
                // Reinstall helper on version mismatch as specified.
                _ = try? await unregister()
                let status = try registerIfNeeded()
                guard status == .installed else {
                    throw status == .requiresApproval
                        ? HelperClientError.helperRequiresApproval
                        : HelperClientError.protocolVersionMismatch(
                            expected: AppConstants.helperProtocolVersion,
                            actual: remoteVersion
                        )
                }
                let refreshedBox = makeVerifiedConnection(teamID: teamID)
                defer { refreshedBox.connection.invalidate() }
                let verifiedVersion = try await fetchVersion(box: refreshedBox)
                guard verifiedVersion == AppConstants.helperProtocolVersion else {
                    throw HelperClientError.protocolVersionMismatch(
                        expected: AppConstants.helperProtocolVersion,
                        actual: verifiedVersion
                    )
                }
                return try await operation(refreshedBox)
            }

            defer { box.connection.invalidate() }
            return try await operation(box)
        } catch {
            box.connection.invalidate()
            throw error
        }
    }

    private func makeVerifiedConnection(teamID: String) -> SendableXPCConnection {
        let connection = NSXPCConnection(
            machServiceName: AppConstants.helperMachServiceName,
            options: .privileged
        )
        connection.remoteObjectInterface = NSXPCInterface(with: MacCleanerHelperProtocol.self)
        let requirement = "anchor apple generic and identifier \"\(AppConstants.helperBundleIdentifier)\" and certificate leaf[subject.OU] = \"\(teamID)\""
        connection.setCodeSigningRequirement(requirement)
        connection.resume()
        return SendableXPCConnection(connection)
    }

    private func fetchVersion(box: SendableXPCConnection) async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            let guardBox = ContinuationGuard(continuation)
            let proxy = box.connection.remoteObjectProxyWithErrorHandler { error in
                guardBox.fail(HelperClientError.xpcCommunicationFailed(error.localizedDescription))
            } as? MacCleanerHelperProtocol

            guard let proxy else {
                guardBox.fail(HelperClientError.xpcCommunicationFailed("Invalid helper XPC proxy."))
                return
            }

            proxy.version { version in
                guardBox.succeed(version)
            }
        }
    }

    private static func handleReportReply(
        data: Data?,
        error: NSError?,
        guardBox: ContinuationGuard<[HelperOperationItemResult]>
    ) {
        if let error {
            guardBox.fail(HelperClientError.xpcCommunicationFailed(error.localizedDescription))
            return
        }
        guard let data,
              let report = try? JSONDecoder().decode(HelperOperationReport.self, from: data) else {
            guardBox.fail(HelperClientError.xpcCommunicationFailed("Malformed operation report from helper."))
            return
        }
        guardBox.succeed(report.items)
    }
}

private struct SendableXPCConnection: @unchecked Sendable {
    let connection: NSXPCConnection
    init(_ connection: NSXPCConnection) {
        self.connection = connection
    }
}

private final class ContinuationGuard<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func succeed(_ value: T) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }

    func fail(_ error: Error) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}

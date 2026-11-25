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

    public var errorDescription: String? {
        switch self {
        case .unavailableNoSigningIdentity:
            return "Privileged helper requires a signed build with an Apple Developer Team ID."
        case .helperRequiresApproval:
            return "System helper requires your approval in System Settings → Login Items."
        case .helperNotInstalled:
            return "System helper is not installed."
        case .registrationFailed(let message), .unregistrationFailed(let message):
            return message
        }
    }
}

public actor HelperClient {
    public init() {}

    /// Inspects the running app bundle's code signature for an Apple Team ID.
    /// Ad-hoc builds (without an Apple Developer signing identity) do not have a Team ID
    /// and cannot register `SMAppService.daemon` or enforce team-based XPC code signing requirements.
    public nonisolated static func currentSigningTeamID() -> String? {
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

    public func bootoutLaunchDaemon(plistPath: String, dryRun: Bool) async throws {
        throw errorForCurrentStatus()
    }

    public func moveToUserTrash(path: String, uid: UInt32, dryRun: Bool) async throws -> [HelperOperationItemResult] {
        throw errorForCurrentStatus()
    }

    public func forgetPackageReceipt(pkgID: String, dryRun: Bool) async throws {
        throw errorForCurrentStatus()
    }

    private func errorForCurrentStatus() -> HelperClientError {
        switch currentStatus() {
        case .unavailableNoSigningIdentity:
            return .unavailableNoSigningIdentity
        case .requiresApproval:
            return .helperRequiresApproval
        case .notInstalled:
            return .helperNotInstalled
        case .installed:
            return .registrationFailed("Helper XPC connection is not active yet.")
        }
    }
}

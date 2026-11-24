import Foundation

/// Narrow, versioned XPC protocol exposed by MacCleanerHelper.
/// Never accepts arbitrary commands or unvalidated paths.
@objc(MacCleanerHelperProtocol)
public protocol MacCleanerHelperProtocol {
    func version(reply: @escaping @Sendable (Int) -> Void)

    func sizeOfItems(
        paths: [String],
        reply: @escaping @Sendable (Int64, Data?, NSError?) -> Void
    )

    func removeContents(
        ofAllowlistedDirectory path: String,
        dryRun: Bool,
        reply: @escaping @Sendable (Data?, NSError?) -> Void
    )

    func removeItems(
        paths: [String],
        dryRun: Bool,
        reply: @escaping @Sendable (Data?, NSError?) -> Void
    )

    func moveToUserTrash(
        path: String,
        uid: UInt32,
        dryRun: Bool,
        reply: @escaping @Sendable (Data?, NSError?) -> Void
    )

    func bootoutLaunchDaemon(
        plistPath: String,
        dryRun: Bool,
        reply: @escaping @Sendable (NSError?) -> Void
    )

    func forgetPackageReceipt(
        pkgID: String,
        dryRun: Bool,
        reply: @escaping @Sendable (NSError?) -> Void
    )
}

public struct HelperOperationItemResult: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        case deleted
        case trashed
        case skipped
        case dryRun
    }

    public let path: String
    public let destinationPath: String?
    public let status: Status
    public let bytesAffected: Int64
    public let reason: String?

    public init(
        path: String,
        destinationPath: String? = nil,
        status: Status,
        bytesAffected: Int64 = 0,
        reason: String? = nil
    ) {
        self.path = path
        self.destinationPath = destinationPath
        self.status = status
        self.bytesAffected = bytesAffected
        self.reason = reason
    }
}

public struct HelperOperationReport: Codable, Sendable, Equatable {
    public let items: [HelperOperationItemResult]

    public init(items: [HelperOperationItemResult]) {
        self.items = items
    }
}

public struct HelperSizeReport: Codable, Sendable, Equatable {
    public let totalBytes: Int64
    public let sizesByPath: [String: Int64]
    public let skippedReasons: [String: String]

    public init(
        totalBytes: Int64,
        sizesByPath: [String: Int64],
        skippedReasons: [String: String]
    ) {
        self.totalBytes = totalBytes
        self.sizesByPath = sizesByPath
        self.skippedReasons = skippedReasons
    }
}

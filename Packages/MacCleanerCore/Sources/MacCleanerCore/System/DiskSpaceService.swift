import Foundation

public struct DiskCapacityInfo: Sendable, Equatable {
    public let availableBytes: Int64
    public let totalBytes: Int64

    public init(availableBytes: Int64, totalBytes: Int64) {
        self.availableBytes = max(0, availableBytes)
        self.totalBytes = max(0, totalBytes)
    }

    public var usedBytes: Int64 {
        max(0, totalBytes - availableBytes)
    }

    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(usedBytes) / Double(totalBytes)))
    }
}

public enum DiskSpaceService {
    /// Queries startup disk capacity using `volumeAvailableCapacityForImportantUsageKey` as required.
    public static func startupVolumeCapacity() -> DiskCapacityInfo? {
        let rootURL = URL(filePath: "/")
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey
        ]
        guard let values = try? rootURL.resourceValues(forKeys: keys),
              let available = values.volumeAvailableCapacityForImportantUsage,
              let total = values.volumeTotalCapacity else {
            return nil
        }
        return DiskCapacityInfo(availableBytes: available, totalBytes: Int64(total))
    }
}

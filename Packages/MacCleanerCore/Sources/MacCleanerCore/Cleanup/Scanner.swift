import Foundation

public actor Scanner {
    public init() {}

    public func scan(
        categories: [CleanupCategoryID] = CleanupCategoryID.allCases,
        environment: CleanupEnvironment,
        onProgress: (@Sendable (ScanCategoryProgress) -> Void)? = nil
    ) async throws -> [CleanupCategoryResult] {
        try Task.checkCancellation()

        var resultsByID: [CleanupCategoryID: CleanupCategoryResult] = [:]

        try await withThrowingTaskGroup(of: CleanupCategoryResult.self) { group in
            for categoryID in categories {
                try Task.checkCancellation()
                onProgress?(ScanCategoryProgress(categoryID: categoryID, phase: .scanning))
                group.addTask {
                    try Task.checkCancellation()
                    let result = CleanupRuleEvaluator.evaluate(categoryID: categoryID, env: environment)
                    try Task.checkCancellation()
                    onProgress?(
                        ScanCategoryProgress(
                            categoryID: categoryID,
                            phase: .finished(bytes: result.totalBytes, locked: result.accessState.isLocked)
                        )
                    )
                    return result
                }
            }

            for try await result in group {
                resultsByID[result.id] = result
            }
        }

        try Task.checkCancellation()
        return categories.compactMap { resultsByID[$0] }
    }
}

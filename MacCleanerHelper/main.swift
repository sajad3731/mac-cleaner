import Foundation
import MacCleanerShared

@main
enum MacCleanerHelperMain {
    static func main() {
        // Privileged XPC listener implementation is wired in Milestone 4.
        _ = AppConstants.helperMachServiceName
        RunLoop.current.run()
    }
}

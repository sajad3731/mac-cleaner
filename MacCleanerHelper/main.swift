import Foundation
import MacCleanerShared

let helperDelegate = HelperListenerDelegate()
let helperListener = NSXPCListener(machServiceName: AppConstants.helperMachServiceName)
helperListener.delegate = helperDelegate
helperListener.resume()
RunLoop.current.run()

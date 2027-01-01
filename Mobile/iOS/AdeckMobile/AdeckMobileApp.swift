import AdeckMobileCloudBridge
import SwiftUI

@main
struct AdeckMobileApp: App {
    init() {
        MobileCloudExtensionBootstrap.registerIfAvailable()
        MobileImagePipeline.shared.installAsSharedDefault()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

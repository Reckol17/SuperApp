import SwiftUI

@main
struct SuperAppMain: App {
    @UIApplicationDelegateAdaptor(SuperAppDelegate.self) private var appDelegate

    init() {
        SuperAppResourceCleaner.configureZeroDiskCache()
    }

    var body: some Scene {
        WindowGroup {
            SuperAppHomeView()
                .preferredColorScheme(.dark)
        }
    }
}

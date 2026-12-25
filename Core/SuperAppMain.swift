import SwiftUI

@main
struct SuperAppMain: App {
    var body: some Scene {
        WindowGroup {
            SuperAppHomeView()
                .preferredColorScheme(.dark)
        }
    }
}

import SwiftUI

@main
struct InSyncApp: App {
    var body: some Scene {
        WindowGroup {
            InSyncAccessView()
                .preferredColorScheme(.dark)
        }
    }
}

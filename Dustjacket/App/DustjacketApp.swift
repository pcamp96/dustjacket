import SwiftUI
import SwiftData

@main
struct DustjacketApp: App {
    private let environment = AppEnvironment.shared

    var body: some Scene {
        WindowGroup {
            RootView(hardcoverService: environment.hardcoverService)
        }
        .modelContainer(environment.modelContainer)
    }
}

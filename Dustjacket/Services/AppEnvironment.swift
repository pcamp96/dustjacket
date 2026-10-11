import Foundation
import SwiftData

/// Process-wide services shared by the app UI and App Intents. An intent that runs while the app is
/// closed uses the same container, client and managers as a tap in the UI, so it goes through the same
/// offline queue.
@MainActor
final class AppEnvironment {
    static let shared = AppEnvironment()

    let modelContainer: ModelContainer
    let hardcoverService: HardcoverService

    private var managersConfigured = false

    private init() {
        do {
            modelContainer = try ModelContainer(for: Schema(AppEnvironment.schemaModels))
        } catch {
            fatalError("Could not create the model container: \(error)")
        }

        // Cover images are fetched with AsyncImage, which uses URLCache.shared. A larger cache keeps
        // library scrolling smooth without a third-party image library.
        URLCache.shared = URLCache(
            memoryCapacity: 50 * 1024 * 1024,
            diskCapacity: 200 * 1024 * 1024
        )

        let client = GraphQLClient(tokenProvider: { KeychainManager.loadToken() })
        hardcoverService = HardcoverService(client: client)
    }

    static let schemaModels: [any PersistentModel.Type] = [
        CachedBook.self,
        CachedEdition.self,
        CachedListEdition.self,
        PendingMutation.self,
        PendingEditionImportRecord.self
    ]

    /// Hands the shared service and container to every manager. Safe to call more than once.
    func configureManagers() {
        guard !managersConfigured else { return }
        managersConfigured = true

        let context = modelContainer.mainContext
        LibraryManager.shared.configure(service: hardcoverService, context: context)
        SyncManager.shared.configure(service: hardcoverService, context: context)
        GoalManager.shared.configure(service: hardcoverService)
        ActivityManager.shared.configure(service: hardcoverService)
        EditionImportManager.shared.configure(service: hardcoverService, context: context)
    }
}

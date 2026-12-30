import Foundation
import os
import SwiftData

/// Process-wide services shared by the app UI and App Intents. An intent that runs while the app is
/// closed uses the same container, client and managers as a tap in the UI, so it goes through the same
/// offline queue.
@MainActor
final class AppEnvironment {
    static let shared = AppEnvironment()

    let modelContainer: ModelContainer
    let hardcoverService: HardcoverService

    private(set) var managersConfigured = false

    private init() {
        modelContainer = Self.makeModelContainer()

        // Cover images are fetched with AsyncImage, which uses URLCache.shared. A larger cache keeps
        // library scrolling smooth without a third-party image library.
        URLCache.shared = URLCache(
            memoryCapacity: 50 * 1024 * 1024,
            diskCapacity: 200 * 1024 * 1024
        )

        // Every caller (UI, offline queue, App Intents) shares this client and `AuthSession.shared`, so
        // OAuth refresh-token rotation happens in one place.
        let client = GraphQLClient(auth: AuthSession.shared)
        hardcoverService = HardcoverService(client: client)
        Task {
            await AuthSession.shared.setSessionExpiredHandler {
                // `invalid_grant` on refresh, or a token Hardcover keeps rejecting. Not a sign-out: the queue
                // pauses with every change kept, and the app asks the user to sign in again.
                SessionReauthentication.markRequired()
            }
        }
    }

    static let schemaModels: [any PersistentModel.Type] = [
        CachedBook.self,
        CachedEdition.self,
        CachedListEdition.self,
        PendingMutation.self,
        PendingEditionImportRecord.self
    ]

    /// The SwiftData store stays in the app's own Application Support directory, where earlier versions
    /// wrote it. With the App Group entitlement, the default (`.automatic`) would move it to the group
    /// container and orphan the old store, including writes still queued offline. The widget reads a JSON
    /// snapshot, not this store, so it does not need the group container.
    private static func makeModelContainer() -> ModelContainer {
        let schema = Schema(AppEnvironment.schemaModels)
        let configuration = ModelConfiguration(schema: schema, groupContainer: .none)
        do {
            return try ModelContainer(for: schema, configurations: configuration)
        } catch {
            Logger.sync.fault("Could not open the store: \(String(describing: error), privacy: .public)")
        }
        // Last resort: an in-memory store, so the app still opens. The library reloads from Hardcover,
        // but writes queued now do not survive a relaunch.
        do {
            return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        } catch {
            fatalError("Could not create the model container: \(error)")
        }
    }

    /// Hands the shared service and container to every manager. Safe to call more than once: it
    /// configures once per signed-in session, and again after `invalidateManagers()`.
    func configureManagers() {
        guard !managersConfigured else { return }
        managersConfigured = true

        let context = modelContainer.mainContext
        LibraryManager.shared.configure(service: hardcoverService, context: context)
        SyncManager.shared.configure(service: hardcoverService, context: context)
        GoalManager.shared.configure(service: hardcoverService)
        ActivityManager.shared.configure(service: hardcoverService)
        EditionImportManager.shared.configure(service: hardcoverService, context: context)
        TasteManager.shared.configure(dataSource: hardcoverService)
        // After the queue is ready, because queued changes are laid over the saved library.
        LibraryManager.shared.loadCachedLibraryIfNeeded()
    }

    /// Called at sign-out. The managers have dropped their service and context, so the next sign-in in
    /// the same process must configure them again. Also forgets the old account's cached wishlist id.
    func invalidateManagers() {
        managersConfigured = false
        hardcoverService.resetSessionCaches()
    }
}

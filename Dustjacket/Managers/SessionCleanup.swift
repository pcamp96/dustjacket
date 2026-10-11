import Foundation
import SwiftData

@MainActor
enum SessionCleanup {
    static func signOut(context: ModelContext) {
        deleteAll(CachedBook.self, from: context)
        deleteAll(CachedEdition.self, from: context)
        deleteAll(CachedListEdition.self, from: context)
        deleteAll(PendingMutation.self, from: context)
        // Scanned ISBNs waiting for import belong to the account that scanned them.
        deleteAll(PendingEditionImportRecord.self, from: context)
        try? context.save()
        RecentSearches().save()

        LibraryManager.shared.resetState(clearConfiguration: true)
        SpotlightIndexer.removeAll()
        WidgetSnapshotPublisher.clear()
        AppRouter.shared.finishBookRequest()
        AppRouter.shared.finishScannerRequest()
        MutationQueue.shared.resetState(clearConfiguration: true)
        SyncManager.shared.resetState()
        DJListMigrationManager.shared.reset()
        GoalManager.shared.resetState(clearConfiguration: true)
        ActivityManager.shared.resetState(clearConfiguration: true)

        // The token is removed here too, so every sign-out path ends the session the same way.
        KeychainManager.deleteToken()
        UserDefaults.standard.set(false, forKey: SessionCleanup.isLoggedInKey)
    }

    /// Matches `@AppStorage("isLoggedIn")` in `RootView`.
    static let isLoggedInKey = "isLoggedIn"

    private static func deleteAll<Model: PersistentModel>(_ model: Model.Type, from context: ModelContext) {
        let descriptor = FetchDescriptor<Model>()
        guard let models = try? context.fetch(descriptor) else { return }
        for model in models {
            context.delete(model)
        }
    }
}

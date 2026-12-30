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
        AppRouter.shared.finishShelfScanRequest()
        // The taste profile is per account and on disk.
        TasteManager.shared.resetState()
        WatchListStore.shared.resetState()
        ShelfScanStore.removeAll()
        ShelfLookupCache.shared.removeAll()
        MutationQueue.shared.resetState(clearConfiguration: true)
        SyncManager.shared.resetState()
        DJListMigrationManager.shared.reset()
        GoalManager.shared.resetState(clearConfiguration: true)
        ActivityManager.shared.resetState(clearConfiguration: true)
        EditionImportManager.shared.resetState(clearConfiguration: true)
        // Without this, a sign-in in the same process would find the managers unconfigured and every
        // write would be dropped.
        onSignOut()

        // The credential is removed here too, so every sign-out path ends the session the same way.
        // (`AuthSession.signOut()` revokes first when the user signs out from Settings.)
        KeychainCredentialStore().delete()
        AuthSession.shared.noteSignedOut()
        UserDefaults.standard.set(false, forKey: SessionCleanup.isLoggedInKey)
        UserDefaults.standard.removeObject(forKey: SessionCleanup.signedInUserIdKey)
        SessionReauthentication.clearFlag()
    }

    /// Runs at the end of every sign-out. Resets `AppEnvironment` so the next sign-in configures the
    /// managers again. Replaceable in tests, which use their own container.
    static var onSignOut: @MainActor () -> Void = {
        AppEnvironment.shared.invalidateManagers()
    }

    /// A message for the sign-in screen, such as "Session expired, sign in again". Shown once.
    static let authNoticeKey = "authNotice"

    static var authNotice: String? {
        get { UserDefaults.standard.string(forKey: authNoticeKey) }
        set { UserDefaults.standard.set(newValue, forKey: authNoticeKey) }
    }

    /// Matches `@AppStorage("isLoggedIn")` in `RootView`.
    static let isLoggedInKey = "isLoggedIn"

    /// The Hardcover user id of the signed-in account. A replacement token must belong to this account,
    /// so queued writes are never sent to a different one.
    static let signedInUserIdKey = "signedInUserId"

    static var signedInUserId: Int? {
        let stored = UserDefaults.standard.integer(forKey: signedInUserIdKey)
        return stored == 0 ? nil : stored
    }

    static func recordSignedInUser(_ user: HardcoverUser) {
        UserDefaults.standard.set(user.id, forKey: signedInUserIdKey)
    }

    private static func deleteAll<Model: PersistentModel>(_ model: Model.Type, from context: ModelContext) {
        let descriptor = FetchDescriptor<Model>()
        guard let models = try? context.fetch(descriptor) else { return }
        for model in models {
            context.delete(model)
        }
    }
}

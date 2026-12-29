import CoreSpotlight
import SwiftData
import SwiftUI

// MARK: - Root View (Login Gate)

struct RootView: View {
    @AppStorage(SessionCleanup.isLoggedInKey) private var isLoggedIn = false
    @State private var currentUser: HardcoverUser?

    let hardcoverService: HardcoverServiceProtocol

    var body: some View {
        ZStack {
            if !isLoggedIn {
                signIn
                    .transition(.opacity)
            } else {
                content
                    .transition(.opacity)
            }
        }
        .motionAnimation(value: isLoggedIn)
    }

    private var signIn: some View {
        LoginView(
            hardcoverService: hardcoverService,
            onSuccess: { user in
                SessionCleanup.recordSignedInUser(user)
                currentUser = user
                isLoggedIn = true
            }
        )
    }

    private var content: some View {
        ContentView(hardcoverService: hardcoverService, currentUser: currentUser)
            .task {
                if currentUser == nil {
                    currentUser = try? await hardcoverService.validateToken()
                    // Installs from before the account id was stored learn it here.
                    if let currentUser, SessionCleanup.signedInUserId == nil {
                        SessionCleanup.recordSignedInUser(currentUser)
                    }
                }
            }
    }
}

// MARK: - Main Content (four tabs)

enum AppTab: Hashable {
    case home
    case library
    case search
    case you
}

struct ContentView: View {
    let hardcoverService: HardcoverServiceProtocol
    let currentUser: HardcoverUser?

    @ObservedObject private var libraryManager = LibraryManager.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: AppTab = .home
    @State private var showMigrationPrompt = false
    @State private var showMigrationSheet = false
    /// The account the open prompt belongs to, so "handled" is recorded for that account.
    @State private var pendingMigrationUserId: Int?
    /// Navigation requests from App Intents, Spotlight and widgets.
    private let router = AppRouter.shared

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Home", systemImage: "house", value: AppTab.home) {
                NavigationStack {
                    HomeView()
                        .syncStatusToolbar()
                }
            }

            Tab("Library", systemImage: "books.vertical", value: AppTab.library) {
                NavigationStack {
                    LibraryView()
                        .syncStatusToolbar()
                }
            }

            Tab("You", systemImage: "person.crop.circle", value: AppTab.you) {
                NavigationStack {
                    YouView(user: currentUser, hardcoverService: hardcoverService)
                        .syncStatusToolbar()
                }
            }

            // Last, as the system places it: the separate search button at the trailing edge of the tab bar.
            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search, role: .search) {
                NavigationStack {
                    SearchView(hardcoverService: hardcoverService, currentUserId: currentUser?.id)
                        .syncStatusToolbar()
                }
            }
        }
        // Selecting Search activates its field, as in the App Store and Music. On iOS 27 this is also what gives the
        // search tab its separate, prominent button (UITabBarController.prominentTabIdentifier: a search tab is
        // prominent by default only when it activates search automatically). Without it, iOS 27 shows Search inline.
        .tabViewSearchActivation(.searchTabSelection)
        .toastHost()
        // The session expired: a persistent, non-blocking prompt above every tab. Queued changes are kept.
        .safeAreaInset(edge: .top, spacing: 0) {
            SessionExpiredBanner()
        }
        .task {
            AppEnvironment.shared.configureManagers()
            // A scan was on screen when the app closed: show it again, and it carries on from where it was.
            if !router.shelfScanRequested,
               let purpose = await ShelfScanStore.shared.purposeToReopen(account: SessionCleanup.signedInUserId) {
                router.requestShelfScan(purpose: purpose)
            }
            await libraryManager.fetchLibrary()
        }
        // Keyed by the account id, so the prompt waits until the user is known. Runs again if the account changes.
        .task(id: currentUser?.id) {
            guard let userId = currentUser?.id else { return }
            await offerLegacyMigrationIfNeeded(userId: userId)
            // Copies an earlier migration matched by itself get the "Check edition" badge (once per account).
            await libraryManager.fetchLibrary()
            await DJListMigrationManager.shared.backfillGuessedCopiesIfNeeded()
        }
        // Home's "See All" links open the matching Library view.
        .onChange(of: router.libraryRoute) { _, route in
            if route != nil { selectedTab = .library }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            Task {
                await EditionImportManager.shared.refreshPendingImports()
                await SyncManager.shared.drainQueue()
                // Throttled: returning to the app reloads at most every few minutes (daily request budget).
                await libraryManager.refreshOnForeground()
            }
        }
        .alert("Move Your [DJ] Lists?", isPresented: $showMigrationPrompt) {
            Button("Review Migration") {
                markMigrationPromptHandled()
                showMigrationSheet = true
            }
            Button("Not Now", role: .cancel) {
                markMigrationPromptHandled()
            }
        } message: {
            Text("Dustjacket now uses Hardcover's own Owned list and a private wishlist. Nothing changes until you review and confirm. You can do this later in You > Migrate [DJ] Lists.")
        }
        .sheet(isPresented: $showMigrationSheet) {
            NavigationStack {
                LegacyListMigrationView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showMigrationSheet = false }
                        }
                    }
            }
            .toastHost()
        }
        .sheet(isPresented: bookRequestBinding) {
            NavigationStack {
                Group {
                    if let bookId = router.bookToOpen, let book = libraryManager.anyBook(withID: bookId) {
                        BookDetailView(book: book)
                    } else {
                        // A Spotlight or intent request can name a book that is not in the library (any more).
                        ContentUnavailableView(
                            "Book Not in Your Library",
                            systemImage: "books.vertical",
                            description: Text("This book is not in your library or lists. If it was just added, pull to refresh and try again.")
                        )
                    }
                }
                .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { router.finishBookRequest() }
                    }
                }
            }
            .toastHost()
        }
        .fullScreenCover(isPresented: scannerRequestBinding) {
            NavigationStack {
                ScannerView(hardcoverService: hardcoverService)
            }
        }
        .fullScreenCover(isPresented: shelfScanRequestBinding) {
            NavigationStack {
                ShelfScanView(purpose: router.shelfScanPurpose)
            }
            .toastHost()
        }
        // Spotlight results open the book in the app.
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                  let bookId = Int(identifier) else { return }
            router.openBook(id: bookId)
        }
        // Widgets open a book with dustjacket://book/<id>.
        .onOpenURL { url in
            // OAuth callbacks come back through the web authentication session, not here.
            guard !DustjacketDeepLink.isOAuthCallback(url) else { return }
            guard let bookId = DustjacketDeepLink.bookID(from: url) else { return }
            router.openBook(id: bookId)
        }
    }

    private var bookRequestBinding: Binding<Bool> {
        Binding(
            get: { router.bookToOpen != nil },
            set: { if !$0 { router.finishBookRequest() } }
        )
    }

    private var shelfScanRequestBinding: Binding<Bool> {
        Binding(
            get: { router.shelfScanRequested },
            set: { if !$0 { router.finishShelfScanRequest() } }
        )
    }

    private var scannerRequestBinding: Binding<Bool> {
        Binding(
            get: { router.scannerRequested },
            set: { if !$0 { router.finishScannerRequest() } }
        )
    }

    // MARK: - Setup

    /// Shows the migration prompt once per account, when old [DJ] lists are still present.
    private func offerLegacyMigrationIfNeeded(userId: Int) async {
        guard !UserDefaults.standard.bool(forKey: migrationPromptKey(userId: userId)) else { return }
        let manager = DJListMigrationManager.shared
        let sources = await manager.detectLegacyListsIfNeeded()
        guard !sources.isEmpty else {
            // Dustjacket no longer creates [DJ] lists, so an account without them never needs the prompt.
            // Recording that skips this read (every list with its books) on later launches.
            if manager.detectionError == nil {
                UserDefaults.standard.set(true, forKey: migrationPromptKey(userId: userId))
            }
            return
        }
        // Read again after the await, so a prompt already handled elsewhere is not shown twice.
        guard !UserDefaults.standard.bool(forKey: migrationPromptKey(userId: userId)) else { return }
        pendingMigrationUserId = userId
        showMigrationPrompt = true
    }

    private func markMigrationPromptHandled() {
        guard let userId = pendingMigrationUserId ?? currentUser?.id else { return }
        UserDefaults.standard.set(true, forKey: migrationPromptKey(userId: userId))
    }

    private func migrationPromptKey(userId: Int) -> String {
        "migrationPromptHandled.\(userId)"
    }
}

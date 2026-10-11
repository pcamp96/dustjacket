import CoreSpotlight
import SwiftData
import SwiftUI

// MARK: - Root View (Login Gate)

struct RootView: View {
    @AppStorage(SessionCleanup.isLoggedInKey) private var isLoggedIn = false
    @State private var currentUser: HardcoverUser?

    let hardcoverService: HardcoverServiceProtocol

    var body: some View {
        if !isLoggedIn {
            LoginView(
                hardcoverService: hardcoverService,
                onSuccess: { user in
                    currentUser = user
                    isLoggedIn = true
                }
            )
        } else {
            ContentView(hardcoverService: hardcoverService, currentUser: currentUser)
                .task {
                    if currentUser == nil {
                        currentUser = try? await hardcoverService.validateToken()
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

            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search, role: .search) {
                NavigationStack {
                    SearchView(hardcoverService: hardcoverService, currentUserId: currentUser?.id)
                        .syncStatusToolbar()
                }
            }

            Tab("You", systemImage: "person.crop.circle", value: AppTab.you) {
                NavigationStack {
                    YouView(user: currentUser, hardcoverService: hardcoverService)
                        .syncStatusToolbar()
                }
            }
        }
        .task {
            AppEnvironment.shared.configureManagers()
            await libraryManager.fetchLibrary()
            await offerLegacyMigrationIfNeeded()
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            Task {
                await EditionImportManager.shared.refreshPendingImports()
                await MutationQueue.shared.processQueue()
                await libraryManager.fetchLibrary(refresh: true)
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
        }
        .sheet(isPresented: bookRequestBinding) {
            if let bookId = router.bookToOpen, let book = libraryManager.anyBook(withID: bookId) {
                NavigationStack {
                    BookDetailView(book: book)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { router.finishBookRequest() }
                            }
                        }
                }
            }
        }
        .fullScreenCover(isPresented: scannerRequestBinding) {
            NavigationStack {
                ScannerView(hardcoverService: hardcoverService)
            }
        }
        // Spotlight results open the book in the app.
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                  let bookId = Int(identifier) else { return }
            router.openBook(id: bookId)
        }
    }

    private var bookRequestBinding: Binding<Bool> {
        Binding(
            get: { router.bookToOpen != nil },
            set: { if !$0 { router.finishBookRequest() } }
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
    private func offerLegacyMigrationIfNeeded() async {
        let sources = await DJListMigrationManager.shared.detectLegacyLists()
        guard !sources.isEmpty, !UserDefaults.standard.bool(forKey: migrationPromptKey) else { return }
        showMigrationPrompt = true
    }

    private func markMigrationPromptHandled() {
        UserDefaults.standard.set(true, forKey: migrationPromptKey)
    }

    private var migrationPromptKey: String {
        "migrationPromptHandled.\(currentUser?.id ?? 0)"
    }
}

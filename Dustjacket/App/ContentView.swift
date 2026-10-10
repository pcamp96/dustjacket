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
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: AppTab = .home
    @State private var showScanner = false
    @State private var showMigrationPrompt = false
    @State private var showMigrationSheet = false

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Home", systemImage: "house", value: AppTab.home) {
                NavigationStack {
                    HomeView()
                }
            }

            Tab("Library", systemImage: "books.vertical", value: AppTab.library) {
                NavigationStack {
                    LibraryView()
                }
            }

            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search, role: .search) {
                NavigationStack {
                    SearchView(hardcoverService: hardcoverService)
                        .navigationTitle("Search")
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button {
                                    showScanner = true
                                } label: {
                                    Label("Scan Barcode", systemImage: "barcode.viewfinder")
                                }
                            }
                        }
                }
                .sheet(isPresented: $showScanner) {
                    NavigationStack {
                        ScannerView(hardcoverService: hardcoverService)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Close") { showScanner = false }
                                }
                            }
                    }
                }
            }

            Tab("You", systemImage: "person.crop.circle", value: AppTab.you) {
                NavigationStack {
                    YouView(user: currentUser, hardcoverService: hardcoverService)
                }
            }
        }
        .task {
            configureManagers()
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
    }

    // MARK: - Setup

    private func configureManagers() {
        libraryManager.configure(service: hardcoverService, context: modelContext)
        SyncManager.shared.configure(service: hardcoverService, context: modelContext)
        GoalManager.shared.configure(service: hardcoverService)
        ActivityManager.shared.configure(service: hardcoverService)
        ProfileManager.shared.configure(service: hardcoverService)
        EditionImportManager.shared.configure(service: hardcoverService, context: modelContext)
    }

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

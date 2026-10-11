import SwiftData
import SwiftUI

/// Default privacy for new reading journal entries (Hardcover privacy ids: 1 Public, 2 Followers, 3 Private).
enum PrivacyDefaults {
    static let journalPrivacyKey = "defaultJournalPrivacyId"

    static var journalPrivacyId: Int {
        let stored = UserDefaults.standard.integer(forKey: journalPrivacyKey)
        return stored == 0 ? 1 : stored
    }
}

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var migration = DJListMigrationManager.shared
    @AppStorage(PrivacyDefaults.journalPrivacyKey) private var journalPrivacy = 1
    @ObservedObject private var syncManager = SyncManager.shared
    @State private var showSignOutConfirmation = false
    @State private var showReplaceToken = false

    var body: some View {
        List {
            SyncStatusSection()

            Section {
                NavigationLink {
                    LegacyListMigrationView()
                } label: {
                    LabeledContent {
                        if !migration.legacyLists.isEmpty {
                            Text("\(migration.legacyLists.count) found")
                        }
                    } label: {
                        Label("Migrate [DJ] Lists", systemImage: "arrow.triangle.swap")
                    }
                }
            } header: {
                Text("Migration")
            } footer: {
                Text("Moves the lists from older versions of Dustjacket to Hardcover's Owned list and a private wishlist. Nothing changes until you confirm.")
            }

            Section {
                Picker("New journal entries", selection: $journalPrivacy) {
                    Text("Public").tag(1)
                    Text("Followers").tag(2)
                    Text("Private").tag(3)
                }
            } header: {
                Text("Privacy")
            } footer: {
                Text("Used for reading journal entries you add. Change a book's privacy on its detail page.")
            }

            Section("About") {
                LabeledContent("Version", value: appVersion)

                Link(destination: URL(string: "https://dustjacketapp.com")!) {
                    Label("Dustjacket Website", systemImage: "globe")
                }

                Link(destination: URL(string: "https://hardcover.app/account/api")!) {
                    Label("Manage Your Token on Hardcover", systemImage: "key")
                }

                Button {
                    showReplaceToken = true
                } label: {
                    Label("Replace Token", systemImage: "key.horizontal")
                }

                Link(destination: URL(string: "https://hardcover.app")!) {
                    Label("Hardcover Website", systemImage: "safari")
                }
            }

            Section {
                Button(role: .destructive) {
                    showSignOutConfirmation = true
                } label: {
                    Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        }
        .navigationTitle("Settings")
        .task { await migration.detectLegacyListsIfNeeded() }
        .confirmationDialog("Sign Out?", isPresented: $showSignOutConfirmation, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) {
                Task {
                    // Revoke on Hardcover (best effort) and clear the Keychain, then clear local data.
                    await AuthSession.shared.signOut()
                    SessionCleanup.signOut(context: modelContext)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(signOutMessage)
        }
        .sheet(isPresented: $showReplaceToken) {
            ReplaceTokenView()
        }
    }

    private var signOutMessage: String {
        let unsynced = syncManager.pendingCount + syncManager.failedCount
        let base = "This signs you out of Hardcover on this device and removes your cached library."
        guard unsynced > 0 else { return base }
        let changes = unsynced == 1 ? "1 change that has not reached" : "\(unsynced) changes that have not reached"
        return base + " It also discards \(changes) Hardcover. To keep them after a token problem, use Replace Token instead."
    }

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return build.map { "\(version) (\($0))" } ?? version
    }
}

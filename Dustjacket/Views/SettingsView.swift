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
    @State private var showSignOutConfirmation = false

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
        .task { await migration.detectLegacyLists() }
        .confirmationDialog("Sign Out?", isPresented: $showSignOutConfirmation, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) {
                SessionCleanup.signOut(context: modelContext)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes your API token and cached library from this device.")
        }
    }

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return build.map { "\(version) (\($0))" } ?? version
    }
}

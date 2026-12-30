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
    @State private var isSigningOut = false
    private let guesses = GuessedCopyStore.shared

    var body: some View {
        List {
            SyncStatusSection()

            Section {
                NavigationLink {
                    LegacyListMigrationView()
                } label: {
                    LabeledContent {
                        if migration.isDetecting && migration.legacyLists.isEmpty {
                            ProgressView()
                                .controlSize(.small)
                        } else if !migration.legacyLists.isEmpty {
                            Text("\(migration.legacyLists.count) found")
                                .contentTransition(.numericText(value: Double(migration.legacyLists.count)))
                        }
                    } label: {
                        Label("Migrate [DJ] Lists", systemImage: "arrow.triangle.swap")
                    }
                }

                if guesses.count > 0 {
                    NavigationLink {
                        GuessedCopiesView()
                    } label: {
                        LabeledContent {
                            Text("\(guesses.count)")
                                .contentTransition(.numericText(value: Double(guesses.count)))
                        } label: {
                            Label("Review Matched Copies", systemImage: "questionmark.circle")
                        }
                    }
                    .transition(.opacity)
                }
            } header: {
                Text("Migration")
            } footer: {
                if guesses.count > 0 {
                    Text("\(guesses.count) \(guesses.count == 1 ? "copy was" : "copies were") matched to an edition automatically. Review them to make sure each is the copy you have or want.")
                } else {
                    Text("Moves the lists from older versions of Dustjacket to Hardcover's Owned list and a private wishlist. Nothing changes until you confirm.")
                }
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

                Link(destination: URL(string: "https://hardcover.app")!) {
                    Label("Hardcover Website", systemImage: "safari")
                }

                Link(destination: URL(string: "https://dustjacketapp.com/support")!) {
                    Label("Support", systemImage: "questionmark.circle")
                }

                Link(destination: URL(string: "https://dustjacketapp.com/privacy")!) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
            }

            Section {
                Button(role: .destructive) {
                    showSignOutConfirmation = true
                } label: {
                    HStack(spacing: 8) {
                        Label(isSigningOut ? "Signing Out…" : "Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                            .contentTransition(.opacity)
                        if isSigningOut {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(isSigningOut)
                // A two-choice destructive confirmation is an alert. Unlike a confirmation dialog, it does not anchor
                // as a popover to the view it is attached to (on iOS 26 that pointed at the wrong row).
                .alert("Sign Out?", isPresented: $showSignOutConfirmation) {
                    Button("Sign Out", role: .destructive) {
                        Task { await signOut() }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(signOutMessage)
                }
            }
        }
        .navigationTitle("Settings")
        .task { await migration.detectLegacyListsIfNeeded() }
        .motionAnimation(value: isSigningOut)
        .motionAnimation(value: migration.legacyLists.count)
        .motionAnimation(value: guesses.count)
    }

    private func signOut() async {
        isSigningOut = true
        // Revoke on Hardcover (best effort) and clear the Keychain, then clear local data.
        await AuthSession.shared.signOut()
        SessionCleanup.signOut(context: modelContext)
        isSigningOut = false
    }

    private var signOutMessage: String {
        let unsynced = syncManager.pendingCount + syncManager.failedCount
        let base = "This signs you out of Hardcover on this device and removes your cached library."
        guard unsynced > 0 else { return base }
        let changes = unsynced == 1 ? "1 change that has not reached" : "\(unsynced) changes that have not reached"
        return base + " It also discards \(changes) Hardcover. To keep them, sign in again with the same account instead."
    }

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return build.map { "\(version) (\($0))" } ?? version
    }
}

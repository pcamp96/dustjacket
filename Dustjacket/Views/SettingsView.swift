import SwiftUI
import SwiftData

struct SettingsView: View {
    let hardcoverService: HardcoverServiceProtocol
    var onSignOut: () -> Void

    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var syncManager = SyncManager.shared
    @ObservedObject private var migration = DJListMigrationManager.shared
    @State private var showSignOutConfirmation = false

    var body: some View {
        List {
            Section("Account") {
                HStack {
                    Text("Token Status")
                    Spacer()
                    if KeychainManager.loadToken() != nil {
                        Label("Active", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Label("Missing", systemImage: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }

            Section("Sync") {
                HStack {
                    Text("Pending Writes")
                    Spacer()
                    Text("\(syncManager.pendingCount)")
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("Failed Writes")
                    Spacer()
                    Text("\(syncManager.failedCount)")
                        .foregroundStyle(syncManager.failedCount == 0 ? Color.secondary : .red)
                }

                ForEach(syncManager.failedMutations) { failed in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(failed.summary)
                            .font(.subheadline.bold())
                        if let message = failed.lastError {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("Retry") {
                                Task { await syncManager.retryFailed(id: failed.id) }
                            }
                            .buttonStyle(.bordered)
                            Button("Discard", role: .destructive) {
                                syncManager.discardFailed(id: failed.id)
                            }
                            .buttonStyle(.bordered)
                        }
                        .font(.caption)
                    }
                }
            }

            Section("Library") {
                NavigationLink {
                    LegacyListMigrationView()
                } label: {
                    Label {
                        Text("Migrate [DJ] Lists")
                    } icon: {
                        Image(systemName: "arrow.triangle.swap")
                    }
                }
                if !migration.legacyLists.isEmpty {
                    Text("\(migration.legacyLists.count) old lists found on your account.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("About") {
                HStack {
                    Text("Version")
                    Spacer()
                    Text("1.0.0")
                        .foregroundStyle(.secondary)
                }

                Link(destination: URL(string: "https://dustjacketapp.com")!) {
                    Label("Dustjacket Website", systemImage: "globe")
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
        .task {
            await migration.detectLegacyLists()
        }
        .confirmationDialog("Sign Out?", isPresented: $showSignOutConfirmation) {
            Button("Sign Out", role: .destructive) {
                SessionCleanup.signOut(context: modelContext)
                onSignOut()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will remove your API token from this device.")
        }
    }
}

import SwiftUI
import SwiftData

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var syncManager = SyncManager.shared
    @State private var showSignOutConfirmation = false

    var body: some View {
        List {
            Section("Sync") {
                LabeledContent("Pending Writes", value: "\(syncManager.pendingCount)")

                LabeledContent("Failed Writes") {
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

            Section("About") {
                LabeledContent("Version", value: "1.0.0")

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
        .confirmationDialog("Sign Out?", isPresented: $showSignOutConfirmation, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) {
                SessionCleanup.signOut(context: modelContext)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes your API token and cached library from this device.")
        }
    }
}

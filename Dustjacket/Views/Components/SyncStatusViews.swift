import SwiftUI

/// Pending and failed writes, with Retry and Discard for failures. Used by Settings and the sync sheet.
struct SyncStatusSection: View {
    @ObservedObject private var syncManager = SyncManager.shared
    @State private var showReplaceToken = false

    var body: some View {
        Section {
            LabeledContent("Pending Writes") {
                Text("\(syncManager.pendingCount)")
                    .monospacedDigit()
            }

            LabeledContent("Failed Writes") {
                Text("\(syncManager.failedCount)")
                    .monospacedDigit()
                    .foregroundStyle(syncManager.failedCount == 0 ? Color.secondary : Color.red)
            }

            if syncManager.isPausedForAuthorization {
                Label {
                    Text("Hardcover rejected your token, so syncing is paused. Enter a new token for the same account to resume. Your queued changes are kept. Signing out would discard them.")
                        .font(.caption)
                } icon: {
                    Image(systemName: "lock.trianglebadge.exclamationmark")
                }
                .foregroundStyle(.red)

                Button {
                    showReplaceToken = true
                } label: {
                    Label("Replace Token", systemImage: "key")
                }
            }

            ForEach(syncManager.failedMutations) { failed in
                VStack(alignment: .leading, spacing: 6) {
                    // Only the text is combined. The buttons below stay separate elements for VoiceOver.
                    VStack(alignment: .leading, spacing: 4) {
                        Text(failed.summary)
                            .font(.subheadline.bold())
                        if let message = failed.lastError {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    HStack {
                        Button("Retry") {
                            Task { await syncManager.retryFailed(id: failed.id) }
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Retry \(failed.summary)")
                        Button("Discard", role: .destructive) {
                            syncManager.discardFailed(id: failed.id)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Discard \(failed.summary)")
                    }
                    .font(.caption)
                }
            }
        } header: {
            Text("Sync")
        } footer: {
            syncFooter
        }
        .sheet(isPresented: $showReplaceToken) {
            ReplaceTokenView()
        }
    }

    @ViewBuilder
    private var syncFooter: some View {
        Group {
            if syncManager.failedCount > 0 {
                Text("Failed changes were not saved to Hardcover. Retry them, or discard them to drop the change. Check your library before retrying a change marked as outcome unknown.")
            } else {
                Text("Changes you make offline are sent when you are back online.")
            }
        }
    }
}

/// The sheet opened from the sync toolbar item.
struct SyncStatusSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                SyncStatusSection()
            }
            .navigationTitle("Sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

/// Adds a small toolbar item while writes are pending or failed. Tapping it shows the sync sheet.
struct SyncStatusToolbarModifier: ViewModifier {
    @ObservedObject private var syncManager = SyncManager.shared
    @State private var showSheet = false

    func body(content: Content) -> some View {
        content
            .toolbar {
                if syncManager.failedCount > 0 {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showSheet = true
                        } label: {
                            Label("Sync problems", systemImage: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90")
                        }
                        .tint(.red)
                        .accessibilityLabel("Sync problems: \(syncManager.failedCount) failed")
                        .accessibilityHint("Shows failed changes with Retry and Discard")
                    }
                } else if syncManager.pendingCount > 0 {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showSheet = true
                        } label: {
                            Label("Syncing", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .accessibilityLabel("Syncing \(syncManager.pendingCount) pending changes")
                    }
                }
            }
            .sheet(isPresented: $showSheet) {
                SyncStatusSheet()
            }
    }
}

extension View {
    /// Shows pending and failed write status in this screen's toolbar.
    func syncStatusToolbar() -> some View {
        modifier(SyncStatusToolbarModifier())
    }
}

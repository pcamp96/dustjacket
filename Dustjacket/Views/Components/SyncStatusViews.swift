import SwiftUI

/// Pending and failed writes, with Retry and Discard for failures. Used by Settings and the sync sheet.
struct SyncStatusSection: View {
    @ObservedObject private var syncManager = SyncManager.shared
    @ObservedObject private var network = NetworkMonitor.shared

    var body: some View {
        Section {
            LabeledContent("Pending Writes") {
                HStack(spacing: 6) {
                    if syncManager.pendingCount > 0 && !syncManager.isPausedForAuthorization && network.isConnected {
                        ProgressView()
                            .controlSize(.mini)
                            .transition(.opacity)
                    }
                    Text("\(syncManager.pendingCount)")
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(syncManager.pendingCount)))
                }
            }

            LabeledContent("Failed Writes") {
                Text("\(syncManager.failedCount)")
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(syncManager.failedCount)))
                    .foregroundStyle(syncManager.failedCount == 0 ? Color.secondary : Color.red)
            }

            if syncManager.isPausedForAuthorization {
                Label {
                    Text(SessionReauthentication.promptMessage(pendingCount: syncManager.pendingCount)
                         + " Your changes are kept until then. Use the same Hardcover account.")
                        .font(.caption)
                } icon: {
                    Image(systemName: "lock.trianglebadge.exclamationmark")
                }
                .foregroundStyle(.red)

                SignInAgainButton(prominent: false)

            }

            ForEach(syncManager.failedMutations) { failed in
                VStack(alignment: .leading, spacing: 6) {
                    // Only the text is combined. The buttons below stay separate elements for VoiceOver.
                    VStack(alignment: .leading, spacing: 4) {
                        Text(failed.bookTitle ?? failed.summary)
                            .font(.subheadline.bold())
                        if let line = failed.changeLine {
                            Text(line)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                        if let message = failed.lastError {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    HStack {
                        AsyncButton("Retry", workingTitle: "Retrying…") {
                            await syncManager.retryFailed(id: failed.id)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Retry \(failed.spokenName)")
                        Button("Discard", role: .destructive) {
                            Motion.withMotion { syncManager.discardFailed(id: failed.id) }
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Discard \(failed.spokenName)")
                    }
                    .font(.caption)
                }
                .revealTransition()
            }
        } header: {
            Text("Sync")
        } footer: {
            syncFooter
        }
        .motionAnimation(value: syncManager.pendingCount)
        .motionAnimation(value: syncManager.failedMutations.map(\.id))
        .motionAnimation(value: syncManager.isPausedForAuthorization)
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
    @ObservedObject private var network = NetworkMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSheet = false

    func body(content: Content) -> some View {
        content
            .toolbar {
                if syncManager.isPausedForAuthorization {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showSheet = true
                        } label: {
                            Label("Sign in again", systemImage: "person.crop.circle.badge.exclamationmark")
                                .symbolEffect(.wiggle, options: .nonRepeating)
                        }
                        .tint(.orange)
                        .accessibilityLabel("Syncing paused: sign in to Hardcover again")
                        .accessibilityHint("Shows the changes waiting to sync")
                    }
                } else if syncManager.failedCount > 0 {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showSheet = true
                        } label: {
                            Label("Sync problems", systemImage: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90")
                                .symbolEffect(.bounce, value: syncManager.failedCount)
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
                            if network.isConnected {
                                // Turns while changes are being sent, so the user can see they are on their way.
                                Label("Syncing", systemImage: "arrow.triangle.2.circlepath")
                                    .symbolEffect(.rotate, options: .repeating, isActive: !reduceMotion)
                            } else {
                                Label("Waiting for a connection", systemImage: "icloud.slash")
                            }
                        }
                        .accessibilityLabel(network.isConnected
                            ? "Syncing \(syncManager.pendingCount) pending changes"
                            : "\(syncManager.pendingCount) changes waiting for a connection")
                    }
                }
            }
            .sheet(isPresented: $showSheet) {
                SyncStatusSheet()
                    .presentationDetents([.medium, .large])
            }
    }
}

extension View {
    /// Shows pending and failed write status in this screen's toolbar.
    func syncStatusToolbar() -> some View {
        modifier(SyncStatusToolbarModifier())
    }
}

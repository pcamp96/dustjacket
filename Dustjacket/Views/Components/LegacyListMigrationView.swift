import SwiftUI

/// Previews and runs the one-time move from `[DJ]` lists to native owned editions and the wishlist.
/// Deleting the old lists is a separate step with its own confirmation.
struct LegacyListMigrationView: View {
    @ObservedObject private var migration = DJListMigrationManager.shared
    @State private var showApplyConfirmation = false
    @State private var showDeleteConfirmation = false

    var body: some View {
        List {
            Section {
                Text("Your old [DJ] lists become native Hardcover owned editions and a private wishlist. Nothing changes on your account until you start the migration.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let detectionError = migration.detectionError {
                Section {
                    Text(detectionError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                    Button("Try Again") {
                        Task { await migration.detectLegacyLists() }
                    }
                }
            }

            if migration.legacyLists.isEmpty && migration.phase != .loading && migration.detectionError == nil {
                Section {
                    ContentUnavailableView(
                        "No Old Lists Found",
                        systemImage: "checkmark.circle",
                        description: Text("There are no [DJ] lists on this account.")
                    )
                }
            }

            if !migration.legacyLists.isEmpty {
                Section("Old lists") {
                    ForEach(migration.legacyLists, id: \.listId) { source in
                        LabeledContent(source.name, value: "\(source.bookIds.count) books")
                    }
                }
            }

            switch migration.phase {
            case .idle, .loading:
                EmptyView()

            case .ready, .running, .finished, .failed:
                Section("Preview") {
                    LabeledContent("Editions to mark owned", value: "\(migration.plan.ownedCount)")
                    LabeledContent("Editions to wishlist", value: "\(migration.plan.wishlistCount)")
                    LabeledContent("Books to set Want to Read", value: "\(migration.plan.wantToReadCount)")
                    LabeledContent("Already up to date", value: "\(migration.plan.alreadyDone.count)")
                    if !migration.plan.notMigrated.isEmpty {
                        LabeledContent("Cannot be migrated", value: "\(migration.plan.notMigrated.count)")
                            .foregroundStyle(.orange)
                    }
                }

                if !migration.plan.notMigrated.isEmpty {
                    Section {
                        ForEach(migration.plan.notMigrated, id: \.self) { skip in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bookTitle(skip.bookId))
                                    .font(.subheadline)
                                Text(skip.list)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    } header: {
                        Text("Cannot be migrated")
                    } footer: {
                        Text("Hardcover has no edition in this format for these books, so nothing records them natively. Mark a copy on each book's page, or keep the old lists.")
                    }
                }
            }

            if case .running = migration.phase {
                Section("Progress") {
                    ProgressView(value: Double(migration.completed), total: Double(max(migration.total, 1)))
                    Text("\(migration.completed) of \(migration.total) done")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if case .failed(let message) = migration.phase {
                Section {
                    Text(message)
                        .foregroundStyle(.red)
                }
            }

            if !migration.failures.isEmpty {
                Section("Could not apply") {
                    ForEach(migration.failures) { failure in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(failure.description)
                                .font(.subheadline)
                            Text(failure.message)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }

            if migration.phase == .finished && migration.failures.isEmpty && migration.total > 0 {
                Section {
                    Text("Migration complete. \(migration.completed) changes applied.")
                        .foregroundStyle(.green)
                }
            }

            Section {
                Button("Preview migration") {
                    Task { await migration.prepareMigration() }
                }
                .disabled(migration.phase == .loading || migration.phase == .running)

                Button("Apply \(migration.plan.actions.count) changes") {
                    showApplyConfirmation = true
                }
                .disabled(migration.phase != .ready || migration.plan.isEmpty)
            } footer: {
                Text("Applying changes adds to your Hardcover library. It does not remove anything.")
            }

            if migration.phase == .finished, migration.verified, migration.failures.isEmpty,
               !migration.plan.notMigrated.isEmpty, !migration.unmigratedAcknowledged, !migration.legacyLists.isEmpty {
                Section {
                    Button("Allow deleting the old lists anyway", role: .destructive) {
                        migration.acknowledgeUnmigrated()
                    }
                } footer: {
                    Text("The \(migration.plan.notMigrated.count) books above would lose their only record of this format.")
                }
            }

            if let notice = migration.cleanupNotice {
                Section {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            if migration.canDeleteLegacyLists {
                Section {
                    Button("Delete old [DJ] lists", role: .destructive) {
                        showDeleteConfirmation = true
                    }
                } footer: {
                    Text("Deletes the [DJ] lists from Hardcover. Your owned editions and wishlist are not affected.")
                }
            }

            if !migration.cleanupFailures.isEmpty {
                Section("Could not delete") {
                    ForEach(migration.cleanupFailures) { failure in
                        Text("\(failure.description): \(failure.message)")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .navigationTitle("Migrate [DJ] Lists")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await migration.detectLegacyLists()
        }
        .confirmationDialog(
            "Apply \(migration.plan.actions.count) changes to your Hardcover account?",
            isPresented: $showApplyConfirmation,
            titleVisibility: .visible
        ) {
            Button("Apply Changes") {
                Task { await migration.runMigration() }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Delete the old [DJ] lists?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Lists", role: .destructive) {
                Task { await migration.deleteLegacyLists(confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This cannot be undone.")
        }
    }

    private func bookTitle(_ bookId: Int) -> String {
        LibraryManager.shared.anyBook(withID: bookId)?.title ?? "Book \(bookId)"
    }
}

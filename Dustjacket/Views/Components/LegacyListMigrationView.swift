import SwiftUI

/// Previews and runs the one-time move from `[DJ]` lists to native owned editions and the wishlist.
/// Deleting the old lists is a separate step with its own confirmation.
///
/// Every step shows that it is working: the preview names what it is checking and counts the edition
/// lookups, the run counts changes and names the current book, and the result is a summary with haptics.
struct LegacyListMigrationView: View {
    @ObservedObject private var migration: DJListMigrationManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showApplyConfirmation = false
    @State private var showDeleteConfirmation = false

    init(migration: DJListMigrationManager = .shared) {
        self.migration = migration
    }

    private var isPreparing: Bool { migration.phase == .loading }
    private var isRunning: Bool { migration.phase == .running }
    private var isBusy: Bool { isPreparing || isRunning || migration.isDeleting }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                Section {
                    Text("Your old [DJ] lists become native Hardcover owned editions and a private wishlist. Nothing changes on your account until you start the migration.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                detectionSections
                workingSection
                previewSections
                resultSections
                actionSection
                cleanupSections
            }
            .navigationTitle("Migrate [DJ] Lists")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isBusy)
            .task {
                await migration.detectLegacyListsIfNeeded()
            }
            .motionAnimation(value: migration.phase)
            .motionAnimation(value: migration.isDetecting)
            .motionAnimation(value: migration.isDeleting)
            .motionAnimation(value: migration.legacyLists.count)
            .motionAnimation(value: migration.failures.count)
            .motionAnimation(value: migration.stepTotal)
            .onChange(of: migration.phase) { _, phase in
                // Bring the new state into view: the preview once it is ready, the summary once it is done.
                let target: String? = switch phase {
                case .ready: "preview"
                case .running: "progress"
                case .finished, .failed: "result"
                default: nil
                }
                guard let target else { return }
                withAnimation(Motion.animation(reduceMotion: reduceMotion)) {
                    proxy.scrollTo(target, anchor: .top)
                }
            }
            .sensoryFeedback(trigger: migration.phase) { _, phase in
                switch phase {
                case .ready: return .impact(weight: .light)
                case .finished: return migration.failures.isEmpty ? .success : .warning
                case .failed: return .error
                default: return nil
                }
            }
        }
    }

    // MARK: - Detection

    @ViewBuilder
    private var detectionSections: some View {
        if migration.isDetecting && migration.legacyLists.isEmpty && migration.phase == .idle {
            Section {
                WorkingRow(title: "Checking your [DJ] lists…")
            }
        }

        if let detectionError = migration.detectionError {
            Section {
                Label(detectionError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                AsyncButton("Try Again", workingTitle: "Checking…", isWorking: migration.isDetecting) {
                    await migration.detectLegacyLists()
                }
            }
        }

        if migration.legacyLists.isEmpty && !migration.isDetecting && !isPreparing && migration.detectionError == nil {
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
    }

    // MARK: - Working

    @ViewBuilder
    private var workingSection: some View {
        if isPreparing {
            Section {
                if migration.stepTotal > 0 && migration.statusText == "Looking up editions…" {
                    CountedProgressView(
                        title: "Looking up editions",
                        completed: migration.stepCompleted,
                        total: migration.stepTotal,
                        detail: migration.currentItem
                    )
                } else {
                    WorkingRow(title: migration.statusText ?? "Preparing preview…")
                }
            } header: {
                Text("Preparing preview")
            } footer: {
                Text("Reads your lists, library and each book's editions. Nothing is changed on Hardcover.")
            }
            .id("progress")
        }

        if isRunning {
            Section {
                if migration.statusText == "Applying changes" {
                    CountedProgressView(
                        title: "Applying changes",
                        completed: migration.completed + migration.failures.count,
                        total: migration.total,
                        detail: migration.currentItem
                    )
                } else {
                    WorkingRow(title: migration.statusText ?? "Starting…")
                }
            } header: {
                Text("Migrating")
            } footer: {
                Text("Keep Dustjacket open until this finishes.")
            }
            .id("progress")
        }
    }

    // MARK: - Preview

    @ViewBuilder
    private var previewSections: some View {
        switch migration.phase {
        case .idle, .loading:
            EmptyView()

        case .ready, .running, .finished, .failed:
            Section("Preview") {
                countRow("Editions to mark owned", migration.plan.ownedCount)
                countRow("Editions to wishlist", migration.plan.wishlistCount)
                countRow("Books to set Want to Read", migration.plan.wantToReadCount)
                countRow("Already up to date", migration.plan.alreadyDone.count)
                if !migration.plan.notMigrated.isEmpty {
                    countRow("Cannot be migrated", migration.plan.notMigrated.count)
                        .foregroundStyle(.orange)
                }
            }
            .id("preview")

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
    }

    private func countRow(_ title: String, _ value: Int) -> some View {
        LabeledContent(title) {
            Text("\(value)")
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(value)))
        }
    }

    // MARK: - Result

    @ViewBuilder
    private var resultSections: some View {
        if case .failed(let message) = migration.phase {
            Section {
                Label {
                    Text(message)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolEffect(.bounce, value: message)
                }
                .foregroundStyle(.red)
            }
            .id("result")
        }

        if !migration.failures.isEmpty {
            Section {
                ForEach(migration.failures) { failure in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(failure.description)
                            .font(.subheadline)
                        Text(failure.message)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("Could not apply")
            } footer: {
                if migration.phase == .finished {
                    Text("\(migration.completed) of \(migration.total) changes were applied. Preview again to retry the rest.")
                }
            }
            .id(migration.phase == .finished ? "result" : "failures")
        }

        if migration.phase == .finished && migration.failures.isEmpty {
            Section {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(migration.total > 0 ? "Migration complete" : "Nothing left to migrate")
                            .font(.headline)
                        Text(finishedDetail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.green)
                        .symbolEffect(.bounce, value: migration.phase)
                }
                .accessibilityElement(children: .combine)

                // The old lists recorded only formats, so some editions were chosen automatically.
                if GuessedCopyStore.shared.count > 0 {
                    NavigationLink {
                        GuessedCopiesView()
                    } label: {
                        Label(
                            "\(GuessedCopyStore.shared.count) \(GuessedCopyStore.shared.count == 1 ? "copy was" : "copies were") matched automatically. Review them",
                            systemImage: "questionmark.circle"
                        )
                    }
                }
            }
            .id("result")
        }
    }

    private var finishedDetail: String {
        if migration.total > 0 {
            return migration.completed == 1 ? "1 change applied to Hardcover." : "\(migration.completed) changes applied to Hardcover."
        }
        if migration.legacyLists.isEmpty {
            return "There are no [DJ] lists on this account."
        }
        return "Everything in your [DJ] lists is already on Hardcover."
    }

    // MARK: - Actions

    private var actionSection: some View {
        Section {
            AsyncButton(
                "Preview migration",
                workingTitle: migration.statusText ?? "Preparing preview…",
                isWorking: isPreparing
            ) {
                await migration.prepareMigration()
            }
            .disabled(isRunning || migration.isDeleting)

            AsyncButton(
                "Apply \(migration.plan.actions.count) changes",
                workingTitle: "Applying \(migration.completed) of \(migration.total)…",
                isWorking: isRunning
            ) {
                showApplyConfirmation = true
            }
            .disabled(migration.phase != .ready || migration.plan.isEmpty)
            // Anchored to the button, so on iPad and in popover contexts it points at the right control.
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
        } footer: {
            Text("Applying changes adds to your Hardcover library. It does not remove anything.")
        }
    }

    // MARK: - Cleanup

    @ViewBuilder
    private var cleanupSections: some View {
        if migration.phase == .finished, migration.verified, migration.failures.isEmpty,
           !migration.plan.notMigrated.isEmpty, !migration.unmigratedAcknowledged, !migration.legacyLists.isEmpty {
            Section {
                Button("Allow deleting the old lists anyway", role: .destructive) {
                    withAnimation(Motion.animation(reduceMotion: reduceMotion)) {
                        migration.acknowledgeUnmigrated()
                    }
                }
            } footer: {
                Text("The \(migration.plan.notMigrated.count) books above would lose their only record of this format.")
            }
        }

        if let notice = migration.cleanupNotice {
            Section {
                Label(notice, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }

        if migration.isDeleting {
            Section {
                if migration.stepTotal > 0 {
                    CountedProgressView(
                        title: "Deleting old lists",
                        completed: migration.stepCompleted,
                        total: migration.stepTotal,
                        detail: migration.currentItem
                    )
                } else {
                    WorkingRow(title: migration.statusText ?? "Checking the old lists…")
                }
            }
        }

        if migration.canDeleteLegacyLists || migration.isDeleting {
            Section {
                AsyncButton(role: .destructive, workingTitle: "Deleting…", isWorking: migration.isDeleting) {
                    showDeleteConfirmation = true
                } label: {
                    Text("Delete old [DJ] lists")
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

    private func bookTitle(_ bookId: Int) -> String {
        LibraryManager.shared.anyBook(withID: bookId)?.title ?? "Book \(bookId)"
    }
}

// MARK: - Previews

#if DEBUG
private enum MigrationPreviewData {
    static let lists = [
        LegacyDJSource(listId: 1, name: "[DJ] Owned · Hardback", ownership: .owned, format: .hardback, bookIds: Array(1...24)),
        LegacyDJSource(listId: 2, name: "[DJ] Want · eBook", ownership: .want, format: .ebook, bookIds: Array(30...42)),
    ]

    static var plan: DJListMigrationPlan {
        var plan = DJListMigrationPlan()
        plan.actions = (1...24).map { .markOwned(EditionKey(bookId: $0, editionId: $0 * 10), list: lists[0].name) }
            + (30...40).map { .addToWishlist(EditionKey(bookId: $0, editionId: $0 * 10), list: lists[1].name) }
            + [.setWantToRead(bookId: 41)]
        plan.skipped = [MigrationSkip(bookId: 42, list: lists[1].name, reason: .noEditionForFormat)]
        return plan
    }
}

#Preview("Checking lists") {
    NavigationStack {
        LegacyListMigrationView(migration: .preview(phase: .idle, isDetecting: true))
    }
}

#Preview("Preparing preview") {
    NavigationStack {
        LegacyListMigrationView(migration: .preview(
            phase: .loading,
            lists: MigrationPreviewData.lists,
            statusText: "Looking up editions…",
            currentItem: "The Left Hand of Darkness",
            step: (12, 37)
        ))
    }
}

#Preview("Preview ready") {
    NavigationStack {
        LegacyListMigrationView(migration: .preview(phase: .ready, lists: MigrationPreviewData.lists, plan: MigrationPreviewData.plan))
    }
}

#Preview("Running") {
    NavigationStack {
        LegacyListMigrationView(migration: .preview(
            phase: .running,
            lists: MigrationPreviewData.lists,
            plan: MigrationPreviewData.plan,
            statusText: "Applying changes",
            currentItem: "A Wizard of Earthsea",
            progress: (14, 36)
        ))
    }
}

#Preview("Finished") {
    NavigationStack {
        LegacyListMigrationView(migration: .preview(
            phase: .finished,
            lists: MigrationPreviewData.lists,
            plan: MigrationPreviewData.plan,
            progress: (36, 36),
            verified: true
        ))
    }
}

#Preview("Failed") {
    NavigationStack {
        LegacyListMigrationView(migration: .preview(
            phase: .failed("Couldn't load your library from Hardcover, so the preview was not built."),
            lists: MigrationPreviewData.lists
        ))
    }
}
#endif

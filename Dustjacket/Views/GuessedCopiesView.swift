import SwiftUI

/// Copies the `[DJ]` migration matched to an edition by itself. Each can be confirmed ("Looks Right") or replaced
/// ("Change…"), and opens its book. Reached from Settings > Migration.
struct GuessedCopiesView: View {
    @ObservedObject private var libraryManager = LibraryManager.shared
    private let guesses = GuessedCopyStore.shared
    @State private var copyToChange: CopySelection?
    @State private var actionTick = 0

    /// Guessed copies that are still in a list, with their book. A guess whose copy moved lists is found in the other.
    private var rows: [(selection: CopySelection, book: Book?)] {
        guesses.all.compactMap { guess in
            let owned = libraryManager.ownedEditions(for: guess.bookId).first { $0.editionId == guess.editionId }
            let wished = libraryManager.wishedEditions(for: guess.bookId).first { $0.editionId == guess.editionId }
            let candidates: [(entry: EditionListEntry?, kind: EditionListKind)] = guess.kind == .owned
                ? [(owned, .owned), (wished, .wish)]
                : [(wished, .wish), (owned, .owned)]
            guard let found = candidates.first(where: { $0.entry != nil }), let entry = found.entry else { return nil }
            return (CopySelection(entry: entry, kind: found.kind), libraryManager.anyBook(withID: guess.bookId))
        }
        .sorted { ($0.book?.title ?? "") < ($1.book?.title ?? "") }
    }

    var body: some View {
        let rows = rows
        List {
            if rows.isEmpty {
                ContentUnavailableView(
                    "All Copies Checked",
                    systemImage: "checkmark.seal",
                    description: Text("Every copy the migration matched has been confirmed or changed.")
                )
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(rows, id: \.selection.id) { row in
                        guessedRow(row.selection, book: row.book)
                    }
                } footer: {
                    Text("Your old [DJ] lists recorded only a format, so the migration picked an edition for these copies: in your language, from the publisher of the edition you read, then the most popular. Check each one is the copy you have or want.")
                }
            }
        }
        .navigationTitle("Matched Copies")
        .navigationBarTitleDisplayMode(.inline)
        .motionAnimation(value: guesses.version)
        .sensoryFeedback(.success, trigger: actionTick)
        .changeEditionFlow($copyToChange) { actionTick += 1 }
        .task {
            if libraryManager.books.isEmpty { await libraryManager.fetchLibrary() }
            pruneGone()
        }
    }

    private func guessedRow(_ selection: CopySelection, book: Book?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let book {
                // A destination link, not a value link: this screen is also pushed inside the migration sheet,
                // whose stack does not register `Book`.
                NavigationLink {
                    BookDetailView(book: book)
                } label: {
                    rowSummary(selection, title: book.title)
                }
            } else {
                rowSummary(selection, title: "Book \(selection.entry.bookId)")
            }
            GuessedEditionBar(
                onLooksRight: {
                    CopyCommands.looksRight(selection)
                    actionTick += 1
                },
                onChangeEdition: { copyToChange = selection }
            )
        }
        .revealTransition()
        .swipeActions(edge: .trailing) {
            Button("Looks Right", systemImage: "checkmark.seal") {
                CopyCommands.looksRight(selection)
                actionTick += 1
            }
            .tint(.green)
        }
    }

    private func rowSummary(_ selection: CopySelection, title: String) -> some View {
        HStack(spacing: 12) {
            BookCoverView(url: selection.entry.coverURL, width: 36, height: 54, cornerRadius: 4)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(.subheadline, design: .serif, weight: .semibold))
                    .lineLimit(2)
                Label(selection.entry.formatTitle, systemImage: selection.entry.format?.icon ?? "book")
                    .font(.caption)
                if !selection.entry.detailText.isEmpty {
                    Text(selection.entry.detailText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Text(selection.kind == .owned ? "Owned" : "Wanted")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(selection.kind == .owned ? .green : .pink)
        }
        .accessibilityElement(children: .combine)
    }

    /// Forgets guesses whose copy was removed elsewhere (another device, the website). Only after a full load,
    /// so a cache-only library never drops a guess.
    private func pruneGone() {
        guard libraryManager.lastSuccessfulLoad != nil else { return }
        guesses.prune { guess in
            libraryManager.isEditionOwned(bookId: guess.bookId, editionId: guess.editionId)
                || libraryManager.isEditionWanted(bookId: guess.bookId, editionId: guess.editionId)
        }
    }
}

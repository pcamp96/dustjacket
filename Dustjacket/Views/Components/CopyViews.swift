import SwiftUI

// MARK: - Selection

/// One copy under "Your Copies": an edition in the Owned list or the wishlist.
struct CopySelection: Identifiable, Hashable {
    let entry: EditionListEntry
    let kind: EditionListKind
    var id: String { "\(kind.rawValue)-\(entry.bookId)-\(entry.editionId)" }
}

// MARK: - Commands

/// The copy actions with their confirmations (toasts). Shared by the copy sheet, swipe actions, context menus and
/// the review list, so every entry point says the same thing. Hosts play the haptic.
@MainActor
enum CopyCommands {
    private static var library: LibraryManager { .shared }

    static func book(for selection: CopySelection) -> Book? {
        library.anyBook(withID: selection.entry.bookId)
    }

    static func ownNow(_ selection: CopySelection) {
        Motion.withMotion { CopyActions.ownNow(selection.entry, book: book(for: selection)) }
        ToastCenter.shared.confirm("Moved to your copies", systemImage: "checkmark.circle.fill")
    }

    static func moveToWishlist(_ selection: CopySelection) {
        Motion.withMotion { CopyActions.moveToWishlist(selection.entry, book: book(for: selection)) }
        ToastCenter.shared.confirm("Moved to your wishlist", systemImage: "heart.fill")
    }

    /// Own ↔ want, whichever applies.
    static func toggleKind(_ selection: CopySelection) {
        if selection.kind == .wish { ownNow(selection) } else { moveToWishlist(selection) }
    }

    static func setReadingEdition(_ selection: CopySelection) {
        guard let book = book(for: selection) else { return }
        let entry = selection.entry
        Motion.withMotion {
            BookActions.setReadingEdition(
                book,
                editionId: entry.editionId,
                coverURL: entry.coverURL,
                pageCount: entry.pageCount,
                format: entry.format,
                audioSeconds: entry.audioSeconds
            )
        }
        ToastCenter.shared.confirm("Reading edition changed", systemImage: "books.vertical.fill")
    }

    static func looksRight(_ selection: CopySelection) {
        Motion.withMotion { GuessedCopyStore.shared.clear(bookId: selection.entry.bookId, editionId: selection.entry.editionId) }
        ToastCenter.shared.confirm("Edition confirmed", systemImage: "checkmark.seal.fill")
    }

    static func remove(_ selection: CopySelection) {
        Motion.withMotion { CopyActions.remove(selection.entry, kind: selection.kind, book: book(for: selection)) }
        ToastCenter.shared.confirm(
            selection.kind == .owned ? "Removed from your copies" : "Removed from your wishlist",
            systemImage: "minus.circle.fill"
        )
    }

    /// Replaces the copy's edition, and the reading edition too when asked.
    static func changeEdition(_ selection: CopySelection, to edition: Edition, alsoReadingEdition: Bool) {
        let book = book(for: selection)
        Motion.withMotion {
            CopyActions.changeEdition(selection.entry, kind: selection.kind, to: edition, book: book)
            if alsoReadingEdition, let book {
                BookActions.setReadingEdition(
                    book,
                    editionId: edition.id,
                    coverURL: edition.coverURL,
                    pageCount: edition.pageCount,
                    format: edition.format,
                    audioSeconds: edition.audioSeconds
                )
            }
        }
        ToastCenter.shared.confirm(
            alsoReadingEdition ? "Copy and reading edition changed" : "Edition changed",
            systemImage: "arrow.triangle.2.circlepath"
        )
    }

    static func isReadingEdition(_ selection: CopySelection) -> Bool {
        book(for: selection)?.editionId == selection.entry.editionId
    }

    /// The edition's page on Hardcover, or the book's page when the slug is unknown.
    static func hardcoverURL(for selection: CopySelection) -> URL? {
        guard let slug = book(for: selection)?.slug else { return nil }
        return URL(string: "https://hardcover.app/books/\(slug)/editions/\(selection.entry.editionId)")
    }
}

// MARK: - Row

/// A copy under "Your Copies": cover, format, publisher, year and pages, with its list (Owned or Wanted).
/// A copy whose edition the migration chose shows "Check edition" with one-tap "Looks Right" and "Change…".
struct CopyRow: View {
    let entry: EditionListEntry
    let kind: EditionListKind
    var isReadingEdition = false
    var isGuessed = false
    var onOpen: () -> Void = {}
    var onLooksRight: () -> Void = {}
    var onChangeEdition: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Plain-styled buttons, so the row and the "Check edition" buttons each take their own taps in a List.
            Button(action: onOpen) { summary }
                .buttonStyle(.plain)
                .accessibilityHint("Shows actions for this copy")

            if isGuessed {
                GuessedEditionBar(onLooksRight: onLooksRight, onChangeEdition: onChangeEdition)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var summary: some View {
            HStack(spacing: 12) {
                BookCoverView(url: entry.coverURL, width: 36, height: 54, cornerRadius: 4)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Label(entry.formatTitle, systemImage: entry.format?.icon ?? "book")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)

                    if !entry.detailText.isEmpty {
                        Text(entry.detailText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 0)

                VStack(alignment: .trailing, spacing: 3) {
                    Text(kind == .owned ? "Owned" : "Wanted")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(kind == .owned ? .green : .pink)
                        .contentTransition(.opacity)
                    if isReadingEdition {
                        Label("Reading", systemImage: "book.fill")
                            .labelStyle(.titleAndIcon)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    if entry.listBookId == nil {
                        // Saved on this device, waiting for Hardcover.
                        Label("Syncing", systemImage: "arrow.triangle.2.circlepath")
                            .labelStyle(.titleAndIcon)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .transition(.opacity)
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
    }
}

/// "Check edition" with "Looks Right" and "Change…", for a copy the migration matched by itself.
struct GuessedEditionBar: View {
    var leadingInset: CGFloat = 48
    var onLooksRight: () -> Void
    var onChangeEdition: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Label("Check edition", systemImage: "questionmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
                .accessibilityLabel("Edition matched automatically. Check it is your copy.")
            Spacer(minLength: 4)
            Button("Looks Right", action: onLooksRight)
                .buttonStyle(.bordered)
                .controlSize(.mini)
            Button("Change…", action: onChangeEdition)
                .buttonStyle(.bordered)
                .controlSize(.mini)
        }
        // Each button takes its own taps inside a tappable list row.
        .buttonBorderShape(.capsule)
        .padding(.leading, leadingInset)
    }
}

/// The context-menu preview: a large cover with the copy's details.
struct CopyPreview: View {
    let entry: EditionListEntry
    let kind: EditionListKind
    let bookTitle: String

    var body: some View {
        VStack(spacing: 12) {
            BookCoverView(url: entry.coverURL, width: 160, height: 240, cornerRadius: 10)
            VStack(spacing: 4) {
                Text(bookTitle)
                    .font(.system(.headline, design: .serif))
                    .multilineTextAlignment(.center)
                Label(entry.formatTitle, systemImage: entry.format?.icon ?? "book")
                    .font(.subheadline)
                if !entry.detailText.isEmpty {
                    Text(entry.detailText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if let isbn = entry.isbn13 {
                    Text("ISBN \(isbn)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Text(kind == .owned ? "Owned" : "Wanted")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(kind == .owned ? .green : .pink)
            }
        }
        .padding(20)
        .frame(width: 280)
    }
}

// MARK: - Actions sheet

/// What tapping a copy opens: the edition, then the actions that fit it. Wanted copies lead with
/// "I Own This Now"; owned copies offer "Move to Wishlist". Removing asks first, anchored to its button.
struct CopyActionsSheet: View {
    let selection: CopySelection
    let bookTitle: String
    var isReadingEdition: Bool
    var canSetReadingEdition: Bool
    var isGuessed: Bool
    var hardcoverURL: URL?
    /// Called with the action the user chose; the host applies it and dismisses this sheet.
    var onAction: (Action) -> Void

    enum Action: Equatable {
        case ownNow
        case moveToWishlist
        case changeEdition
        case setReadingEdition
        case looksRight
        case remove
    }

    @Environment(\.dismiss) private var dismiss
    @State private var confirmRemove = false

    private var entry: EditionListEntry { selection.entry }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(alignment: .top, spacing: 14) {
                        BookCoverView(url: entry.coverURL, width: 64, height: 96, cornerRadius: 6)
                            .shadow(color: .black.opacity(0.15), radius: 3, y: 2)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(bookTitle)
                                .font(.system(.headline, design: .serif))
                                .lineLimit(2)
                            Label(entry.formatTitle, systemImage: entry.format?.icon ?? "book")
                                .font(.subheadline)
                            if !entry.detailText.isEmpty {
                                Text(entry.detailText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let isbn = entry.isbn13 {
                                Text("ISBN \(isbn)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                    .textSelection(.enabled)
                            }
                            HStack(spacing: 8) {
                                Text(selection.kind == .owned ? "Owned" : "Wanted")
                                    .foregroundStyle(selection.kind == .owned ? .green : .pink)
                                if isReadingEdition {
                                    Label("Reading edition", systemImage: "book.fill")
                                        .foregroundStyle(.orange)
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.top, 2)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .listRowBackground(Color.clear)

                    if isGuessed {
                        GuessedEditionBar(
                            leadingInset: 0,
                            onLooksRight: { finish(.looksRight) },
                            onChangeEdition: { finish(.changeEdition) }
                        )
                    }
                }

                Section {
                    if selection.kind == .wish {
                        Button {
                            finish(.ownNow)
                        } label: {
                            Label("I Own This Now", systemImage: "checkmark.circle.fill")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.glassProminent)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .accessibilityHint("Moves this edition from your wishlist to your Owned list")
                    }
                }

                Section {
                    if selection.kind == .owned {
                        Button {
                            finish(.moveToWishlist)
                        } label: {
                            Label("Move to Wishlist", systemImage: "heart")
                        }
                    }
                    Button {
                        finish(.changeEdition)
                    } label: {
                        Label("Change Edition…", systemImage: "arrow.triangle.2.circlepath")
                    }
                    if canSetReadingEdition && !isReadingEdition {
                        Button {
                            finish(.setReadingEdition)
                        } label: {
                            Label("Set as Reading Edition", systemImage: "book")
                        }
                    }
                    if let hardcoverURL {
                        Link(destination: hardcoverURL) {
                            Label("View on Hardcover", systemImage: "safari")
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        confirmRemove = true
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }
                    // Anchored to the Remove button, the control that asks for it.
                    .confirmationDialog(
                        selection.kind == .owned ? "Remove this copy?" : "Remove from your wishlist?",
                        isPresented: $confirmRemove,
                        titleVisibility: .visible
                    ) {
                        Button("Remove", role: .destructive) { finish(.remove) }
                    } message: {
                        Text(selection.kind == .owned
                             ? "This removes the edition from your Owned list on Hardcover."
                             : "This removes the edition from your wishlist on Hardcover.")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(selection.kind == .owned ? "Your Copy" : "Wanted Edition")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func finish(_ action: Action) {
        onAction(action)
    }
}

// MARK: - Change edition flow

/// Presents the edition picker for a copy, pre-filtered to the copy's format. After a pick, it asks whether the
/// reading edition should change too when the copy was the reading edition (asked after the picker closes, so the
/// alert is never lost behind a dismissing sheet).
private struct ChangeEditionFlow: ViewModifier {
    @Binding var selection: CopySelection?
    var onChanged: () -> Void

    @ObservedObject private var library = LibraryManager.shared
    @State private var picked: (selection: CopySelection, edition: Edition)?
    @State private var askAboutReadingEdition: (selection: CopySelection, edition: Edition)?

    func body(content: Content) -> some View {
        content
            .sheet(item: $selection, onDismiss: applyPick) { current in
                EditionPickerSheet(
                    bookId: current.entry.bookId,
                    bookTitle: library.anyBook(withID: current.entry.bookId)?.title ?? "Book",
                    purpose: .changeCopy(kind: current.kind, from: current.entry.editionId),
                    currentEditionId: library.anyBook(withID: current.entry.bookId)?.editionId,
                    ownedEditionIds: Set(library.ownedEditions(for: current.entry.bookId).map(\.editionId)),
                    wantedEditionIds: Set(library.wishedEditions(for: current.entry.bookId).map(\.editionId)),
                    hardcoverService: library.hardcoverService,
                    preferredFormat: current.entry.format,
                    onSelect: { edition in picked = (current, edition) }
                )
            }
            .alert(
                "Also Read This Edition?",
                isPresented: Binding(
                    get: { askAboutReadingEdition != nil },
                    set: { if !$0 { askAboutReadingEdition = nil } }
                )
            ) {
                Button("Change Both") { finishAsk(alsoReading: true) }
                Button("Copy Only") { finishAsk(alsoReading: false) }
                Button("Cancel", role: .cancel) { askAboutReadingEdition = nil }
            } message: {
                Text("The copy you are replacing is your reading edition. Progress is recorded against the reading edition.")
            }
    }

    private func applyPick() {
        guard let picked else { return }
        self.picked = nil
        let wasReading = CopyCommands.isReadingEdition(picked.selection)
        let inLibrary = CopyCommands.book(for: picked.selection).map { $0.userBookId != nil || $0.statusId != nil } ?? false
        if wasReading && inLibrary {
            askAboutReadingEdition = picked
        } else {
            CopyCommands.changeEdition(picked.selection, to: picked.edition, alsoReadingEdition: false)
            onChanged()
        }
    }

    private func finishAsk(alsoReading: Bool) {
        guard let ask = askAboutReadingEdition else { return }
        askAboutReadingEdition = nil
        CopyCommands.changeEdition(ask.selection, to: ask.edition, alsoReadingEdition: alsoReading)
        onChanged()
    }
}

extension View {
    /// Changes a copy's edition when `selection` is set (see `ChangeEditionFlow`).
    func changeEditionFlow(_ selection: Binding<CopySelection?>, onChanged: @escaping () -> Void = {}) -> some View {
        modifier(ChangeEditionFlow(selection: selection, onChanged: onChanged))
    }
}

#if DEBUG
// MARK: - Previews

private let previewWanted = EditionListEntry(
    bookId: 1, editionId: 3, listBookId: 900, format: .hardback, publisher: "Natur & Kultur",
    releaseYear: 2009, isbn13: "9789127118058"
)
private let previewOwned = EditionListEntry(
    bookId: 1, editionId: 4, listBookId: 901, format: .ebook, publisher: "Scholastic", releaseYear: 2011
)

#Preview("Copy rows") {
    List {
        Section("Your Copies") {
            CopyRow(entry: previewOwned, kind: .owned, isReadingEdition: true)
            CopyRow(entry: previewWanted, kind: .wish, isGuessed: true)
        }
    }
}

#Preview("Copy sheet: wanted") {
    Color.clear.sheet(isPresented: .constant(true)) {
        CopyActionsSheet(
            selection: CopySelection(entry: previewWanted, kind: .wish),
            bookTitle: "Mortal Engines",
            isReadingEdition: false,
            canSetReadingEdition: true,
            isGuessed: true,
            hardcoverURL: URL(string: "https://hardcover.app"),
            onAction: { _ in }
        )
    }
}

#Preview("Copy sheet: owned") {
    Color.clear.sheet(isPresented: .constant(true)) {
        CopyActionsSheet(
            selection: CopySelection(entry: previewOwned, kind: .owned),
            bookTitle: "Divergent",
            isReadingEdition: true,
            canSetReadingEdition: true,
            isGuessed: false,
            hardcoverURL: nil,
            onAction: { _ in }
        )
    }
}
#endif

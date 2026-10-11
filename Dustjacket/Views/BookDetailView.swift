import SwiftUI

/// The book screen. Library state comes from `LibraryManager`, and server-side details (review, journal,
/// reads, notes, synopsis) come from `BookDetailModel`, which loads before any editor opens.
/// A copy the user asked to remove, waiting for confirmation.
private struct PendingCopyRemoval: Identifiable {
    let entry: EditionListEntry
    let kind: EditionListKind
    var id: String { "\(kind.rawValue)-\(entry.bookId)-\(entry.editionId)" }
}

struct BookDetailView: View {
    @ObservedObject private var libraryManager = LibraryManager.shared
    /// The book as the screen was opened. Library state takes precedence once the book is in the library.
    @State private var fallbackBook: Book
    @State private var model = BookDetailModel()
    @State private var isHydrating = false
    @State private var isSynopsisExpanded = false

    @State private var showProgressSheet = false
    @State private var showReviewEditor = false
    @State private var showJournalEditor = false
    @State private var showNotesEditor = false
    @State private var showReadingEditionPicker = false
    @State private var showOwnedPicker = false
    @State private var showWantedPicker = false
    @State private var confirmRemove = false
    @State private var copyPendingRemoval: PendingCopyRemoval?
    /// A rating that would mark the book as Read, waiting for the user to confirm it.
    @State private var pendingRating: Double?

    @State private var alertTitle = "Something Went Wrong"
    @State private var alertMessage: String?
    /// Bumped on every saved change, for success haptics.
    @State private var savedTick = 0
    @State private var errorTick = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(book: Book) {
        _fallbackBook = State(initialValue: book)
    }

    private var book: Book {
        libraryManager.anyBook(withID: fallbackBook.id) ?? fallbackBook
    }

    private var service: HardcoverServiceProtocol? {
        libraryManager.hardcoverService
    }

    /// In the library, including a queued add that has not synced (it has a status but no user_book id yet).
    /// Edits for such a book are queued by book id and resolve once the add syncs.
    private var inLibrary: Bool {
        book.userBookId != nil || book.statusId != nil
    }

    private var ownedEditionIds: Set<Int> {
        Set(libraryManager.ownedEditions(for: book.id).map(\.editionId))
    }

    private var wantedEditionIds: Set<Int> {
        Set(libraryManager.wishedEditions(for: book.id).map(\.editionId))
    }

    var body: some View {
        List {
            headerSection
            statusSection

            if book.statusId == ReadLifecyclePlanner.currentlyReadingStatusId || !model.reads.isEmpty
                || (inLibrary && model.loadSucceeded) {
                readingSection
            }

            ratingSection
            copiesSection
            editionSection

            if inLibrary {
                reviewSection
                journalSection
                notesSection
            }

            synopsisSection

            if let loadError = model.loadError {
                Section {
                    Label(loadError, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    AsyncButton("Try Again", workingTitle: "Loading…", isWorking: model.isLoading) {
                        await model.load(bookId: fallbackBook.id, service: service)
                    }
                }
                .revealTransition()
            }
        }
        .listStyle(.insetGrouped)
        // Sections that depend on the server load (reading, review, journal) fade in as it arrives.
        .motionAnimation(value: model.hasLoaded)
        .motionAnimation(value: model.loadError)
        .motionAnimation(value: inLibrary)
        .motionAnimation(value: book.statusId)
        .motionAnimation(value: model.reads.count)
        .motionAnimation(value: model.journal.count)
        .motionAnimation(value: libraryManager.ownedEditions(for: book.id).count + libraryManager.wishedEditions(for: book.id).count)
        .sensoryFeedback(.success, trigger: savedTick)
        .sensoryFeedback(.error, trigger: errorTick)
        .navigationTitle(book.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let url = book.hardcoverURL {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Link(destination: url) {
                            Label("View on Hardcover", systemImage: "safari")
                        }
                        ShareLink(item: url) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
        .task(id: fallbackBook.id) {
            await hydrateBookDetailsIfNeeded()
            await model.load(bookId: fallbackBook.id, service: service)
        }
        .refreshable {
            await model.load(bookId: fallbackBook.id, service: service)
        }
        .alert(
            alertTitle,
            isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
        .sheet(isPresented: $showProgressSheet) {
            ProgressUpdateSheet(
                bookTitle: book.title,
                totalPages: book.effectivePageCount,
                totalSeconds: book.editionAudioSeconds,
                isAudiobook: book.isAudiobook,
                currentPage: book.currentProgress ?? 0,
                currentPercent: book.progressPercent ?? 0,
                currentSeconds: book.progressSeconds ?? 0,
                onSave: { updateProgress($0) },
                onMarkFinished: { setStatus(.read) }
            )
        }
        .sheet(isPresented: $showReviewEditor) {
            ReviewEditorView(
                bookTitle: book.title,
                reviewText: model.reviewText,
                hasSpoilers: model.reviewHasSpoilers,
                onSave: { text, spoilers in saveReview(text: text, hasSpoilers: spoilers) }
            )
        }
        .sheet(isPresented: $showJournalEditor) {
            JournalEditorSheet(bookTitle: book.title) { event, text in
                addJournalEntry(event: event, text: text)
            }
        }
        .sheet(isPresented: $showNotesEditor) {
            PrivateNotesSheet(bookTitle: book.title, initialText: model.privateNotes) { text in
                saveNotes(text)
            }
        }
        .sheet(isPresented: $showReadingEditionPicker) {
            if let service {
                EditionPickerSheet(
                    bookId: book.id,
                    bookTitle: book.title,
                    purpose: .readingEdition,
                    currentEditionId: book.editionId,
                    ownedEditionIds: ownedEditionIds,
                    wantedEditionIds: wantedEditionIds,
                    hardcoverService: service,
                    onSelect: { selectReadingEdition($0) }
                )
            }
        }
        .sheet(isPresented: $showOwnedPicker) {
            if let service {
                EditionPickerSheet(
                    bookId: book.id,
                    bookTitle: book.title,
                    purpose: .ownedCopy,
                    currentEditionId: book.editionId,
                    ownedEditionIds: ownedEditionIds,
                    wantedEditionIds: wantedEditionIds,
                    hardcoverService: service,
                    onSelect: { addCopy($0, owned: true) }
                )
            }
        }
        .sheet(isPresented: $showWantedPicker) {
            if let service {
                EditionPickerSheet(
                    bookId: book.id,
                    bookTitle: book.title,
                    purpose: .wantedEdition,
                    currentEditionId: book.editionId,
                    ownedEditionIds: ownedEditionIds,
                    wantedEditionIds: wantedEditionIds,
                    hardcoverService: service,
                    onSelect: { addCopy($0, owned: false) }
                )
            }
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        Section {
            VStack(spacing: 12) {
                BookCoverView(url: book.coverURL, width: 150, height: 225, cornerRadius: 10)
                    .shadow(radius: 6, y: 3)

                Text(book.title)
                    .font(.system(.title2, design: .serif, weight: .bold))
                    .multilineTextAlignment(.center)

                if !book.authorNames.isEmpty {
                    Text(book.displayAuthor)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if let rating = communityRatingText {
                    Label(rating, systemImage: "star.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(communityRatingAccessibilityText ?? rating)
                }

                if let seriesName = book.seriesName {
                    NavigationLink {
                        SeriesDetailView(name: seriesName, seriesId: book.seriesID)
                    } label: {
                        Label {
                            Text(seriesLabel(name: seriesName))
                        } icon: {
                            Image(systemName: "books.vertical")
                        }
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .clipShape(Capsule())
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .listRowBackground(Color.clear)
        }
    }

    /// "4.2 average · 1,234 ratings" from Hardcover's community rating, or nil when nobody has rated it.
    private var communityRatingText: String? {
        guard let rating = model.communityRating, rating > 0 else { return nil }
        let average = rating.formatted(.number.precision(.fractionLength(1)))
        guard let count = model.ratingsCount, count > 0 else { return "\(average) average" }
        return "\(average) average · \(count.formatted()) \(count == 1 ? "rating" : "ratings")"
    }

    private var communityRatingAccessibilityText: String? {
        guard let rating = model.communityRating, rating > 0 else { return nil }
        let average = rating.formatted(.number.precision(.fractionLength(1)))
        guard let count = model.ratingsCount, count > 0 else { return "Average rating \(average) out of 5" }
        return "Average rating \(average) out of 5, from \(count.formatted()) \(count == 1 ? "rating" : "ratings")"
    }

    private func seriesLabel(name: String) -> String {
        guard let position = book.seriesPosition else { return name }
        return "\(name) #\(position.formatted(.number.precision(.fractionLength(0...1))))"
    }

    // MARK: - Status

    private var statusSection: some View {
        Section {
            Menu {
                Picker("Status", selection: statusBinding) {
                    ForEach(ReadingStatus.allCases) { status in
                        Label(status.label, systemImage: status.icon).tag(status.rawValue)
                    }
                }

                if inLibrary {
                    Divider()
                    Button("Remove from Library", systemImage: "trash", role: .destructive) {
                        confirmRemove = true
                    }
                }
            } label: {
                LabeledContent("Status") {
                    Label {
                        Text(book.statusLabel ?? "Not in Library")
                            .contentTransition(.opacity)
                    } icon: {
                        Image(systemName: book.statusId.flatMap { ReadingStatus(rawValue: $0)?.icon } ?? "plus.circle")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .labelStyle(.titleAndIcon)
                }
            }
            .accessibilityHint("Changes the reading status")
            // Anchored to the control that asks for it, so the dialog points at the Status row.
            .confirmationDialog(
                "Remove \(book.title) from your library?",
                isPresented: $confirmRemove,
                titleVisibility: .visible
            ) {
                Button("Remove from Library", role: .destructive) {
                    removeFromLibrary()
                }
            } message: {
                Text("This deletes this book's status, reads, review and journal on Hardcover.")
            }
        }
    }

    private var statusBinding: Binding<Int> {
        Binding(
            get: { book.statusId ?? 0 },
            set: { newValue in
                if let status = ReadingStatus(rawValue: newValue) {
                    setStatus(status)
                }
            }
        )
    }

    // MARK: - Reading

    private var readingSection: some View {
        Section("Reading") {
            if book.statusId == ReadLifecyclePlanner.currentlyReadingStatusId {
                VStack(alignment: .leading, spacing: 8) {
                    if let fraction = book.progressFraction {
                        ProgressView(value: min(max(fraction, 0), 1))
                            .tint(.orange)
                            .motionAnimation(value: fraction)
                            .accessibilityLabel("Reading progress")
                            .accessibilityValue("\(Int((min(max(fraction, 0), 1) * 100).rounded())) percent")
                    }
                    Text(book.progressLabel ?? "No progress recorded")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                .padding(.vertical, 2)

                Button {
                    showProgressSheet = true
                } label: {
                    Label("Update Progress", systemImage: "book.pages")
                }
            }

            if inLibrary, !model.reads.isEmpty || model.canEditUserText {
                NavigationLink {
                    ReadHistoryView(
                        model: model,
                        book: book,
                        onReload: {
                            await model.load(bookId: book.id, service: service)
                        }
                    )
                } label: {
                    LabeledContent {
                        Text("\(model.reads.count)")
                            .contentTransition(.numericText(value: Double(model.reads.count)))
                    } label: {
                        Label("Read History", systemImage: "calendar")
                    }
                }
            }
        }
    }

    // MARK: - Rating

    private var ratingSection: some View {
        Section {
            HStack {
                HalfStarRatingView(rating: book.rating) { updateRating($0) }
                    .disabled(!inLibrary)
                Spacer()
                if let rating = book.rating, rating > 0 {
                    Text(HalfStarRating.accessibilityText(rating))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: rating))
                        .accessibilityHidden(true)
                }
            }
            .motionAnimation(Motion.quick, value: book.rating)
            // Anchored to the stars, the control that asked for it.
            .confirmationDialog(
            "Rate This Book?",
            isPresented: Binding(get: { pendingRating != nil }, set: { if !$0 { pendingRating = nil } }),
            titleVisibility: .visible,
            presenting: pendingRating
        ) { rating in
            Button("Rate") {
                pendingRating = nil
                ReadingProgressManager.shared.rate(book: book, rating: rating)
                savedTick += 1
                ToastCenter.shared.confirm("Rated and marked as Read", systemImage: "star.fill")
            }
            Button("Cancel", role: .cancel) {
                pendingRating = nil
            }
        } message: { rating in
            Text(ReadLifecyclePlanner.ratingConfirmation(rating: rating, statusId: book.statusId) ?? "")
        }
        } header: {
            Text("Rating")
        } footer: {
            if !inLibrary {
                Text("Add this book to your library to rate it.")
            }
        }
    }

    // MARK: - Copies

    private var copiesSection: some View {
        Section {
            let owned = libraryManager.ownedEditions(for: book.id)
            let wanted = libraryManager.wishedEditions(for: book.id)

            if owned.isEmpty && wanted.isEmpty {
                Text("No copies recorded")
                    .foregroundStyle(.secondary)
            }

            ForEach(owned) { entry in
                copyRow(entry, label: "Owned", tint: .green)
                    .revealTransition()
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            copyPendingRemoval = PendingCopyRemoval(entry: entry, kind: .owned)
                        } label: {
                            Label("Remove", systemImage: "minus.circle")
                        }
                    }
            }

            ForEach(wanted) { entry in
                copyRow(entry, label: "Wanted", tint: .pink)
                    .revealTransition()
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            copyPendingRemoval = PendingCopyRemoval(entry: entry, kind: .wish)
                        } label: {
                            Label("Remove", systemImage: "minus.circle")
                        }
                    }
            }

            Button {
                showOwnedPicker = true
            } label: {
                Label("Add a Copy You Own", systemImage: "plus.circle")
            }
            .disabled(service == nil)

            Button {
                showWantedPicker = true
            } label: {
                Label("Want a Specific Edition", systemImage: "heart")
            }
            .disabled(service == nil)
        } header: {
            Text("Your Copies")
        } footer: {
            Text("Owned and wanted editions are saved to your Hardcover lists, so they follow your account.")
        }
        // Removing a copy edits the user's Hardcover list, so it needs an explicit confirmation. It is started from a
        // swipe action, which has no control left to anchor a dialog to, so it is a centred alert.
        .alert(
            "Remove This Copy?",
            isPresented: Binding(
                get: { copyPendingRemoval != nil },
                set: { if !$0 { copyPendingRemoval = nil } }
            ),
            presenting: copyPendingRemoval
        ) { removal in
            Button("Remove", role: .destructive) {
                Motion.withMotion {
                    switch removal.kind {
                    case .owned:
                        libraryManager.setEditionOwned(removal.entry, owned: false)
                    case .wish:
                        libraryManager.setEditionWanted(removal.entry, wanted: false)
                    }
                }
                copyPendingRemoval = nil
                savedTick += 1
                ToastCenter.shared.confirm(
                    removal.kind == .owned ? "Removed from your copies" : "Removed from your wishlist",
                    systemImage: "minus.circle.fill"
                )
            }
            Button("Cancel", role: .cancel) {
                copyPendingRemoval = nil
            }
        } message: { removal in
            Text(removal.kind == .owned
                ? "This removes the edition from your Owned list on Hardcover."
                : "This removes the edition from your wishlist on Hardcover.")
        }
    }

    private func copyRow(_ entry: EditionListEntry, label: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            BookCoverView(url: entry.coverURL, width: 32, height: 48, cornerRadius: 4)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Label(entry.format?.rawValue ?? entry.editionFormat ?? "Edition", systemImage: entry.format?.icon ?? "book")
                    .font(.subheadline)

                let details = [entry.publisher, entry.releaseYear.map(String.init), entry.pageCount.map { "\($0) pages" }]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                if !details.isEmpty {
                    Text(details)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 0)

            VStack(alignment: .trailing, spacing: 3) {
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                if entry.listBookId == nil {
                    // Saved on this device, waiting for Hardcover.
                    Label("Syncing", systemImage: "arrow.triangle.2.circlepath")
                        .labelStyle(.titleAndIcon)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .transition(.opacity)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Edition

    private var editionSection: some View {
        Section {
            LabeledContent("Reading edition") {
                Text(readingEditionText)
                    .contentTransition(.opacity)
            }
            .motionAnimation(value: readingEditionText)

            if let pages = book.effectivePageCount, !book.isAudiobook {
                LabeledContent("Pages", value: "\(pages)")
            }
            if let seconds = book.editionAudioSeconds, book.isAudiobook {
                LabeledContent("Length", value: "\(seconds / 3600) h \((seconds % 3600) / 60) m")
            }
            if let publisher = model.currentEdition?.publisher?.name {
                LabeledContent("Publisher", value: publisher)
            }
            if let year = model.currentEdition?.release_year {
                LabeledContent("Released", value: String(year))
            }
            if let isbn = model.currentEdition?.isbn_13 ?? book.isbn13 {
                LabeledContent("ISBN-13", value: isbn)
            }

            if service != nil {
                Button {
                    showReadingEditionPicker = true
                } label: {
                    Label("Change Reading Edition", systemImage: "books.vertical")
                }
            }
        } header: {
            Text("Edition")
        }
    }

    private var readingEditionText: String {
        if let format = book.editionFormat, !format.isEmpty {
            return format
        }
        return book.editionId == nil ? "Not chosen" : "Selected"
    }

    // MARK: - Review, journal, notes

    private var reviewSection: some View {
        Section {
            if !model.hasLoaded {
                Text("A short placeholder review that is still loading from Hardcover.")
                    .redacted(reason: .placeholder)
                    .accessibilityHidden(true)
            } else if model.reviewText.isEmpty {
                Text("No review yet")
                    .foregroundStyle(.secondary)
            } else {
                if model.reviewHasSpoilers {
                    Label("Contains spoilers", systemImage: "eye.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(model.reviewText)
                    .lineLimit(8)
            }

            Button {
                showReviewEditor = true
            } label: {
                Label(model.reviewText.isEmpty ? "Write a Review" : "Edit Review", systemImage: "square.and.pencil")
            }
            // A save replaces the whole review, so it must start from a known copy (loaded, or cached on this device).
            .disabled(!model.canEditUserText)
        } header: {
            Text("Review")
        } footer: {
            if !model.hasLoaded {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Loading your existing review…")
                }
            } else if !model.canEditUserText {
                Text("Your review could not be loaded. Pull to retry before editing it.")
            }
        }
    }

    private var journalSection: some View {
        Section {
            if !model.hasLoaded {
                Label("Started reading · a placeholder entry", systemImage: "book")
                    .redacted(reason: .placeholder)
                    .accessibilityHidden(true)
            } else if model.journal.isEmpty {
                Text("No journal entries yet")
                    .foregroundStyle(.secondary)
            }

            ForEach(model.journal) { entry in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: entry.eventIcon)
                        .foregroundStyle(.secondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.eventLabel)
                            .font(.subheadline.weight(.semibold))
                        if let text = entry.entry, !text.isEmpty {
                            Text(text)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if let date = HardcoverDateFormat.isoDate(from: entry.actionAt) {
                        Text(date, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .accessibilityElement(children: .combine)
                .revealTransition()
            }

            Button {
                showJournalEditor = true
            } label: {
                Label("Add Journal Entry", systemImage: "plus")
            }
            // Adding an entry never overwrites anything, so it works offline once the screen has tried to load.
            .disabled(!model.hasLoaded)
        } header: {
            Text("Journal")
        }
    }

    private var notesSection: some View {
        Section {
            Picker("Visibility", selection: privacyBinding) {
                Text("Public").tag(1)
                Text("Followers").tag(2)
                Text("Private").tag(3)
            }
            .disabled(!model.canEditUserText)

            if !model.hasLoaded {
                Text("Private notes placeholder")
                    .redacted(reason: .placeholder)
                    .accessibilityHidden(true)
            } else if model.privateNotes.isEmpty {
                Text("No private notes")
                    .foregroundStyle(.secondary)
            } else {
                Text(model.privateNotes)
                    .font(.callout)
            }

            Button {
                showNotesEditor = true
            } label: {
                Label("Edit Private Notes", systemImage: "lock")
            }
            // A save replaces the whole note, so it must start from a known copy (loaded, or cached on this device).
            .disabled(!model.canEditUserText)
        } header: {
            Text("Private Notes")
        } footer: {
            Text("Notes are only visible to you. Visibility controls who can see this book on your profile.")
        }
    }

    private var privacyBinding: Binding<Int> {
        Binding(
            get: { model.privacySettingId },
            set: { savePrivacy($0) }
        )
    }

    // MARK: - Synopsis

    @ViewBuilder
    private var synopsisSection: some View {
        if let synopsis = model.synopsis, !synopsis.isEmpty {
            Section("About") {
                Text(synopsis)
                    .font(.body)
                    .lineLimit(isSynopsisExpanded ? nil : 5)
                Button(isSynopsisExpanded ? "Show Less" : "Read More") {
                    withAnimation(Motion.animation(.snappy, reduceMotion: reduceMotion)) { isSynopsisExpanded.toggle() }
                }
                .font(.subheadline)
            }
        }
    }

    // MARK: - Actions

    /// Starting, finishing and re-reading go through the reading lifecycle. Other statuses are set directly.
    private func setStatus(_ status: ReadingStatus) {
        guard book.statusId != status.rawValue else { return }
        Motion.withMotion { BookActions.setStatus(book, to: status) }
        savedTick += 1
        ToastCenter.shared.confirm(status.confirmation, systemImage: status.icon)
    }

    /// Removes the book from the library. An add that has not synced yet is cancelled instead.
    private func removeFromLibrary() {
        SyncManager.shared.enqueueDeleteUserBook(bookId: book.id)
        libraryManager.removeBookOptimistically(id: book.id)
        fallbackBook = fallbackBook.with(
            statusId: .some(nil),
            rating: .some(nil),
            userBookId: .some(nil),
            currentProgress: .some(nil),
            progressPercent: .some(nil),
            progressSeconds: .some(nil),
            openReadId: .some(nil)
        )
        model.markRemovedFromLibrary()
        savedTick += 1
        ToastCenter.shared.confirm("Removed from your library", systemImage: "trash.fill")
    }

    /// Sets the rating. 0 clears it. Rating a Want to Read or Currently Reading book makes Hardcover mark it
    /// Read (and finish the current read), so that asks first.
    private func updateRating(_ rating: Double) {
        guard inLibrary else { return }
        if ReadLifecyclePlanner.ratingConfirmation(rating: rating, statusId: book.statusId) != nil {
            pendingRating = rating
            return
        }
        ReadingProgressManager.shared.rate(book: book, rating: rating)
        savedTick += 1
    }

    private func selectReadingEdition(_ edition: Edition) {
        fallbackBook = fallbackBook.with(
            coverURL: edition.coverURL,
            editionId: edition.id,
            editionPageCount: edition.pageCount,
            editionFormat: .some(edition.format?.rawValue)
        )
        if inLibrary {
            SyncManager.shared.enqueueUpdateUserBook(bookId: book.id, editionId: edition.id)
            // The open read records the edition too. Move it with the book, so progress and percentages
            // are recorded against the edition the user is reading.
            if libraryManager.hasOpenRead(bookId: book.id) {
                SyncManager.shared.enqueueUpdateUserBookRead(bookId: book.id, editionId: edition.id)
            }
        }
        libraryManager.updateBookEditionOptimistically(
            bookId: book.id,
            coverURL: edition.coverURL,
            editionId: edition.id,
            editionPageCount: edition.pageCount,
            editionFormat: edition.format?.rawValue,
            editionAudioSeconds: edition.format == .audiobook ? edition.audioSeconds : nil
        )
        savedTick += 1
        ToastCenter.shared.confirm("Reading edition changed", systemImage: "books.vertical.fill")
    }

    /// Adds an edition to the Owned list or the wishlist, shown under "Your Copies".
    private func addCopy(_ edition: Edition, owned: Bool) {
        let entry = EditionListEntry(
            bookId: book.id,
            editionId: edition.id,
            format: edition.format,
            editionFormat: edition.format?.rawValue,
            pageCount: edition.pageCount,
            coverURL: edition.coverURL
        )
        Motion.withMotion {
            if owned {
                libraryManager.setEditionOwned(entry, owned: true, book: book)
            } else {
                libraryManager.setEditionWanted(entry, wanted: true, book: book)
            }
        }
        savedTick += 1
        ToastCenter.shared.confirm(
            owned ? "Added to your copies" : "Added to your wishlist",
            systemImage: owned ? "checkmark.circle.fill" : "heart.fill"
        )
    }

    /// Saves progress through the reading lifecycle. It updates the open read and never adds a second one.
    private func updateProgress(_ update: ProgressUpdate) {
        let progress: ReadProgressUpdate
        switch update {
        case .pages(let pages): progress = .pages(pages)
        case .percent(let percent): progress = .percent(percent)
        case .seconds(let seconds): progress = .seconds(seconds)
        }

        do {
            try ReadingProgressManager.shared.updateProgress(book: book, update: progress)
            savedTick += 1
            ToastCenter.shared.confirm("Progress saved", systemImage: "book.pages.fill")
        } catch {
            errorTick += 1
            alertTitle = "Cannot Save Progress"
            alertMessage = "This book has no page count or audio length, so a percentage cannot be saved. Enter pages or time instead."
        }
    }

    /// Saves the review on top of the loaded text, and keeps the screen in step before the queue runs.
    private func saveReview(text: String, hasSpoilers: Bool) {
        guard inLibrary else { return }
        SyncManager.shared.enqueueUpdateUserBookReview(bookId: book.id, reviewText: text, hasSpoilers: hasSpoilers)
        model.applyReview(text: text, hasSpoilers: hasSpoilers)
        savedTick += 1
        ToastCenter.shared.confirm("Review saved", systemImage: "square.and.pencil")
    }

    private func addJournalEntry(event: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = trimmed.isEmpty ? nil : trimmed
        SyncManager.shared.enqueueInsertReadingJournal(bookId: book.id, event: event, entry: entry, privacySettingId: PrivacyDefaults.journalPrivacyId)
        Motion.withMotion { model.refreshQueuedOverlays(bookId: book.id) }
        savedTick += 1
        ToastCenter.shared.confirm("Journal entry added", systemImage: "text.book.closed.fill")
    }

    /// Queued, so notes saved offline (or before the book's add has synced) are kept and sent later.
    private func saveNotes(_ text: String) {
        guard inLibrary else {
            errorTick += 1
            alertTitle = "Couldn’t Save Notes"
            alertMessage = "Add this book to your library first."
            return
        }
        SyncManager.shared.enqueueUpdatePrivacy(bookId: book.id, privateNotes: text)
        model.applyNotes(text, privacySettingId: nil)
        savedTick += 1
        ToastCenter.shared.confirm("Notes saved", systemImage: "lock.fill")
    }

    private func savePrivacy(_ privacySettingId: Int) {
        guard inLibrary, privacySettingId != model.privacySettingId else { return }
        SyncManager.shared.enqueueUpdatePrivacy(bookId: book.id, privacySettingId: privacySettingId)
        model.applyNotes(nil, privacySettingId: privacySettingId)
        savedTick += 1
    }

    // MARK: - Helpers

    @MainActor
    private func hydrateBookDetailsIfNeeded() async {
        if let cachedBook = libraryManager.book(withID: fallbackBook.id) {
            fallbackBook = fallbackBook.merged(with: cachedBook)
        }

        guard fallbackBook.id > 0, fallbackBook.needsDetailHydration else { return }
        guard let service else { return }
        guard !isHydrating else { return }

        isHydrating = true
        defer { isHydrating = false }

        do {
            let hydratedBook = try await service.getBookDetails(bookId: fallbackBook.id)
            guard !Task.isCancelled else { return }

            fallbackBook = fallbackBook.merged(with: hydratedBook)
            libraryManager.upsertBook(fallbackBook)
        } catch {
            // Non-fatal: the screen still renders partial book data.
        }
    }
}

// MARK: - Private notes editor

private struct PrivateNotesSheet: View {
    let bookTitle: String
    var onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(bookTitle: String, initialText: String, onSave: @escaping (String) -> Void) {
        self.bookTitle = bookTitle
        self.onSave = onSave
        _text = State(initialValue: initialText)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Notes", text: $text, axis: .vertical)
                    .lineLimit(6...20)
            }
            .navigationTitle("Private Notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(text)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

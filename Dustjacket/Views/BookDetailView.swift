import SwiftUI

/// The book screen. Library state comes from `LibraryManager`, and server-side details (review, journal,
/// reads, notes, synopsis) come from `BookDetailModel`, which loads before any editor opens.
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
    @State private var showTasteVerdict = false
    /// A copy the user asked to remove from a swipe action, waiting for confirmation.
    @State private var copyPendingRemoval: CopySelection?
    /// The copy whose actions sheet is open.
    @State private var selectedCopy: CopySelection?
    /// The copy whose edition is being changed (the edition picker is open).
    @State private var copyToChange: CopySelection?
    /// "Change Edition…" chosen in the copy sheet: the picker opens once that sheet has gone.
    @State private var changeAfterCopySheet: CopySelection?
    /// The edition last picked as the reading edition, shown until the server copy catches up.
    @State private var pickedReadingEdition: Edition?
    private let guesses = GuessedCopyStore.shared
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

            if showsTasteCheck {
                tasteSection
            }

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
        .sheet(isPresented: $showTasteVerdict) {
            NavigationStack {
                WouldILikeThisView(book: book)
            }
            .toastHost()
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
            JournalEditorSheet(bookTitle: book.title, bookPrivacy: model.knownPrivacySettingId) { event, text, privacy in
                addJournalEntry(event: event, text: text, privacy: privacy)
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
                    preferredFormat: book.format,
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
        .sheet(item: $selectedCopy, onDismiss: {
            if let next = changeAfterCopySheet {
                changeAfterCopySheet = nil
                copyToChange = next
            }
        }) { selection in
            CopyActionsSheet(
                selection: selection,
                bookTitle: book.title,
                isReadingEdition: book.editionId == selection.entry.editionId,
                canSetReadingEdition: inLibrary,
                isGuessed: guesses.isGuessed(bookId: selection.entry.bookId, editionId: selection.entry.editionId),
                hardcoverURL: CopyCommands.hardcoverURL(for: selection) ?? book.hardcoverURL,
                onAction: { perform($0, on: selection) }
            )
        }
        .changeEditionFlow($copyToChange) { savedTick += 1 }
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
            let owned = libraryManager.ownedEditions(for: book.id).map { CopySelection(entry: $0, kind: .owned) }
            let wanted = libraryManager.wishedEditions(for: book.id).map { CopySelection(entry: $0, kind: .wish) }

            if owned.isEmpty && wanted.isEmpty {
                Text("No copies recorded")
                    .foregroundStyle(.secondary)
            }

            ForEach(owned + wanted) { selection in
                copyRow(selection)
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
            Text("Tap a copy to change its edition, or to mark a wanted edition as owned. Copies are saved to your Hardcover lists, so they follow your account.")
        }
        .motionAnimation(value: guesses.version)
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
                copyPendingRemoval = nil
                CopyCommands.remove(removal)
                savedTick += 1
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

    private func copyRow(_ selection: CopySelection) -> some View {
        let isReading = book.editionId == selection.entry.editionId
        let isGuessed = guesses.isGuessed(bookId: selection.entry.bookId, editionId: selection.entry.editionId)
        return CopyRow(
            entry: selection.entry,
            kind: selection.kind,
            isReadingEdition: isReading,
            isGuessed: isGuessed,
            onOpen: { selectedCopy = selection },
            onLooksRight: { perform(.looksRight, on: selection) },
            onChangeEdition: { copyToChange = selection }
        )
        .revealTransition()
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                perform(selection.kind == .wish ? .ownNow : .moveToWishlist, on: selection)
            } label: {
                if selection.kind == .wish {
                    Label("I Own This", systemImage: "checkmark.circle")
                } else {
                    Label("Want", systemImage: "heart")
                }
            }
            .tint(selection.kind == .wish ? .green : .pink)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                copyPendingRemoval = selection
            } label: {
                Label("Remove", systemImage: "minus.circle")
            }
        }
        .contextMenu {
            copyMenu(selection, isReading: isReading, isGuessed: isGuessed)
        } preview: {
            CopyPreview(entry: selection.entry, kind: selection.kind, bookTitle: book.title)
        }
    }

    @ViewBuilder
    private func copyMenu(_ selection: CopySelection, isReading: Bool, isGuessed: Bool) -> some View {
        if selection.kind == .wish {
            Button("I Own This Now", systemImage: "checkmark.circle") { perform(.ownNow, on: selection) }
        } else {
            Button("Move to Wishlist", systemImage: "heart") { perform(.moveToWishlist, on: selection) }
        }
        Button("Change Edition…", systemImage: "arrow.triangle.2.circlepath") { copyToChange = selection }
        if isGuessed {
            Button("Edition Looks Right", systemImage: "checkmark.seal") { perform(.looksRight, on: selection) }
        }
        if inLibrary && !isReading {
            Button("Set as Reading Edition", systemImage: "book") { perform(.setReadingEdition, on: selection) }
        }
        if let url = CopyCommands.hardcoverURL(for: selection) ?? book.hardcoverURL {
            Link(destination: url) {
                Label("View on Hardcover", systemImage: "safari")
            }
        }
        Divider()
        Button("Remove", systemImage: "trash", role: .destructive) { copyPendingRemoval = selection }
    }

    /// Applies a copy action from the sheet, a swipe or a menu. The copy sheet closes first.
    private func perform(_ action: CopyActionsSheet.Action, on selection: CopySelection) {
        selectedCopy = nil
        switch action {
        case .ownNow: CopyCommands.ownNow(selection)
        case .moveToWishlist: CopyCommands.moveToWishlist(selection)
        case .setReadingEdition: CopyCommands.setReadingEdition(selection)
        case .looksRight: CopyCommands.looksRight(selection)
        case .remove: CopyCommands.remove(selection)
        case .changeEdition:
            // Only the copy sheet sends this. The picker opens once that sheet has gone (one sheet at a time).
            changeAfterCopySheet = selection
            return
        }
        savedTick += 1
    }

    // MARK: - Edition

    private var editionSection: some View {
        Section {
            HStack(spacing: 12) {
                BookCoverView(url: book.coverURL, width: 36, height: 54, cornerRadius: 4)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reading Edition")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(readingEditionSummary.title)
                        .font(.subheadline.weight(.medium))
                        .contentTransition(.opacity)
                    if let detail = readingEditionSummary.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .contentTransition(.opacity)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                if service != nil {
                    Button(book.editionId == nil ? "Choose" : "Change") {
                        showReadingEditionPicker = true
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .accessibilityLabel(book.editionId == nil ? "Choose reading edition" : "Change reading edition")
                }
            }
            .motionAnimation(value: book.editionId)

            if let pages = book.effectivePageCount, !book.isAudiobook {
                LabeledContent("Pages", value: "\(pages)")
            }
            if let seconds = book.editionAudioSeconds, book.isAudiobook {
                LabeledContent("Length", value: EditionText.duration(seconds))
            }
            if let language = readingEditionDetails?.language {
                LabeledContent("Language", value: language)
            }
            if let isbn = readingEditionDetails?.isbn ?? book.isbn13 {
                LabeledContent("ISBN-13", value: isbn)
            }
        } header: {
            Text("Edition")
        } footer: {
            Text("Progress and page counts follow the edition you read.")
        }
    }

    private struct ReadingEditionDetails {
        var publisher: String?
        var year: Int?
        var language: String?
        var isbn: String?
    }

    /// Publisher, year, language and ISBN of the reading edition, from the newest source that describes it: the
    /// edition just picked, the loaded library entry, or one of the user's copies.
    private var readingEditionDetails: ReadingEditionDetails? {
        guard let editionId = book.editionId else { return nil }
        if let picked = pickedReadingEdition, picked.id == editionId {
            return ReadingEditionDetails(publisher: picked.publisher, year: picked.releaseYear, language: picked.languageName, isbn: picked.isbn13)
        }
        if let edition = model.currentEdition, edition.id == editionId {
            return ReadingEditionDetails(
                publisher: edition.publisher?.name,
                year: edition.release_year,
                language: edition.language?.language,
                isbn: edition.isbn_13
            )
        }
        let copies = libraryManager.ownedEditions(for: book.id) + libraryManager.wishedEditions(for: book.id)
        if let copy = copies.first(where: { $0.editionId == editionId }) {
            return ReadingEditionDetails(publisher: copy.publisher, year: copy.releaseYear, language: copy.languageName, isbn: copy.isbn13)
        }
        return nil
    }

    /// "Hardback" over "Natur & Kultur · 2009", or "Not chosen".
    private var readingEditionSummary: (title: String, detail: String?) {
        guard book.editionId != nil else { return ("Not chosen", "Pick the edition you read for accurate page counts.") }
        let format = book.format?.rawValue ?? book.editionFormat.flatMap { $0.isEmpty ? nil : $0 } ?? "Edition"
        let details = readingEditionDetails
        let detail = [details?.publisher, details?.year.map(String.init)].compactMap { $0 }.joined(separator: " · ")
        return (format, detail.isEmpty ? nil : detail)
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

    // MARK: - Would I like this?

    /// Offered for books the user hasn't read, finished or given up on.
    private var showsTasteCheck: Bool {
        switch book.statusId.flatMap(ReadingStatus.init(rawValue:)) {
        case nil, .wantToRead?, .paused?, .ignored?: return true
        case .currentlyReading?, .read?, .didNotFinish?: return false
        }
    }

    private var tasteSection: some View {
        Section {
            Button {
                showTasteVerdict = true
            } label: {
                Label("Would I Like This?", systemImage: "heart.text.square")
            }
        } footer: {
            Text("Compares this book with your ratings, reviews and finished books.")
        }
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
        let current = book
        fallbackBook = fallbackBook.with(
            coverURL: edition.coverURL,
            editionId: edition.id,
            editionPageCount: edition.pageCount,
            editionFormat: .some(edition.format?.rawValue)
        )
        pickedReadingEdition = edition
        // Queued when the book is in the library; the open read moves with the edition.
        Motion.withMotion {
            BookActions.setReadingEdition(
                current,
                editionId: edition.id,
                coverURL: edition.coverURL,
                pageCount: edition.pageCount,
                format: edition.format,
                audioSeconds: edition.audioSeconds
            )
        }
        savedTick += 1
        ToastCenter.shared.confirm("Reading edition changed", systemImage: "books.vertical.fill")
    }

    /// Adds an edition to the Owned list or the wishlist, shown under "Your Copies".
    private func addCopy(_ edition: Edition, owned: Bool) {
        let entry = EditionListEntry(edition: edition, bookId: book.id)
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

    private func addJournalEntry(event: String, text: String, privacy: Int) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = trimmed.isEmpty ? nil : trimmed
        SyncManager.shared.enqueueInsertReadingJournal(bookId: book.id, event: event, entry: entry, privacySettingId: privacy)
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
            libraryManager.upsertServerBook(hydratedBook)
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
    private let savedText: String

    init(bookTitle: String, initialText: String, onSave: @escaping (String) -> Void) {
        self.bookTitle = bookTitle
        savedText = initialText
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
            .cancelKeepingTypedText(hasChanges: text != savedText)
            .toolbar {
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

import SwiftUI

/// The Search tab. Browsing shows the scan button and recent searches. Typing shows Hardcover results,
/// or the edition for an ISBN, including the missing-ISBN import flow.
struct SearchView: View {
    let hardcoverService: HardcoverServiceProtocol
    var currentUserId: Int? = nil

    @State private var query = ""
    @State private var results: [HardcoverSearchResult] = []
    @State private var editionResult: Edition?
    @State private var missingImportDraft: MissingEditionDraft?
    @State private var pendingImport: PendingEditionImportStatus?
    @State private var isSearching = false
    @State private var hasSearched = false
    @State private var searchError: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var importSheetDraft: MissingEditionDraft?
    @State private var showScanner = false
    @State private var showShelfScan = false
    @State private var showShelfAdd = false
    @State private var recents = RecentSearches.load()

    var body: some View {
        List {
            if isBrowsing {
                browseContent
            } else {
                resultsContent
            }

            if isSearching && results.isEmpty && !hasISBNLookupState {
                Section {
                    WorkingRow(title: looksLikeISBN(query) ? "Looking up ISBN…" : "Searching Hardcover…")
                }
                .transition(.opacity)
            }
        }
        .listStyle(.insetGrouped)
        .motionAnimation(value: isBrowsing)
        .motionAnimation(value: isSearching)
        .motionAnimation(value: results.map(\.id))
        .motionAnimation(value: hasISBNLookupState)
        .motionAnimation(value: recents.queries)
        .toolbar {
            // A refining search keeps the old results on screen, so the spinner moves to the navigation bar.
            if isSearching && (!results.isEmpty || hasISBNLookupState) {
                ToolbarItem(placement: .topBarLeading) {
                    ProgressView()
                        .accessibilityLabel("Searching")
                }
            }
        }
        .searchable(text: $query, prompt: "Books, authors, or ISBN")
        .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
        .navigationDestination(for: PublicListRoute.self) { route in
            ListDetailView(
                title: route.name,
                publicListID: route.id,
                hardcoverService: hardcoverService
            )
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showScanner = true
                    } label: {
                        Label("Scan Barcode", systemImage: "barcode.viewfinder")
                    }
                    Button {
                        showShelfScan = true
                    } label: {
                        Label("Scan a Shelf", systemImage: "books.vertical")
                    }
                    Button {
                        showShelfAdd = true
                    } label: {
                        Label("Add a Shelf to Your Copies", systemImage: "text.badge.plus")
                    }
                } label: {
                    Label("Scan", systemImage: "barcode.viewfinder")
                } primaryAction: {
                    showScanner = true
                }
            }
        }
        .fullScreenCover(isPresented: $showScanner) {
            NavigationStack {
                ScannerView(hardcoverService: hardcoverService)
            }
        }
        .fullScreenCover(isPresented: $showShelfScan) {
            NavigationStack {
                ShelfScanView()
            }
            .toastHost()
        }
        .fullScreenCover(isPresented: $showShelfAdd) {
            NavigationStack {
                ShelfScanView(purpose: .addToLibrary)
            }
            .toastHost()
        }
        .sheet(item: $importSheetDraft) { draft in
            EditionImportSheet(initialDraft: draft) { outcome in
                applyISBNLookupOutcome(outcome)
            }
        }
        .onChange(of: query) { _, newValue in
            startSearch(newValue, debounced: true)
        }
        .onSubmit(of: .search) {
            startSearch(query, debounced: false)
        }
    }

    private var isBrowsing: Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasISBNLookupState
    }

    // MARK: - Browsing

    @ViewBuilder
    private var browseContent: some View {
        Section {
            Button {
                showScanner = true
            } label: {
                Label("Scan a Barcode", systemImage: "barcode.viewfinder")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        } footer: {
            Text("Scan the barcode on the back of a book. You can also type an ISBN into search.")
        }

        Section {
            Button {
                showShelfScan = true
            } label: {
                Label("Scan a Shelf", systemImage: "books.vertical")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16))

            Button {
                showShelfAdd = true
            } label: {
                Label("Add a Shelf to Your Copies", systemImage: "text.badge.plus")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16))
        } footer: {
            Text("Photograph a bookstore shelf to find books from your wishlist and see which ones fit your taste, or photograph your own shelf to add its books to your copies.")
        }

        if !recents.queries.isEmpty {
            Section {
                ForEach(recents.queries, id: \.self) { recent in
                    Button {
                        query = recent
                    } label: {
                        Label(recent, systemImage: "clock.arrow.circlepath")
                            .foregroundStyle(.primary)
                    }
                }
            } header: {
                HStack {
                    Text("Recent Searches")
                    Spacer()
                    Button("Clear") {
                        Motion.withMotion {
                            recents.clear()
                            recents.save()
                        }
                    }
                    .font(.caption)
                    .textCase(nil)
                }
            }
        }

        DiscoverSections(hardcoverService: hardcoverService, currentUserId: currentUserId)
    }

    // MARK: - Results

    @ViewBuilder
    private var resultsContent: some View {
        if hasSearched && results.isEmpty && !isSearching && !hasISBNLookupState {
            VStack(spacing: 8) {
                ContentUnavailableView.search(text: query)
                if let searchError {
                    Text(searchError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal)
                }
            }
            .listRowSeparator(.hidden)
        } else {
            if let edition = editionResult {
                NavigationLink(value: Book(from: edition)) {
                    editionResultRow(edition)
                }
            }

            if let pendingImport {
                pendingImportRow(pendingImport)
            }

            if let missingImportDraft {
                missingImportRow(missingImportDraft)
            }

            Section {
                ForEach(results, id: \.id) { result in
                    NavigationLink(value: Book(searchResult: result)) {
                        searchResultRow(result)
                    }
                }
            }
        }
    }

    private func searchResultRow(_ result: HardcoverSearchResult) -> some View {
        HStack(spacing: 12) {
            BookCoverView(url: result.imageURL, width: 44, height: 66, cornerRadius: 4)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(result.title ?? "Unknown Title")
                    .font(.subheadline.bold())
                    .lineLimit(2)

                if !result.authorNames.isEmpty {
                    Text(result.authorNames.joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func editionResultRow(_ edition: Edition) -> some View {
        HStack(spacing: 12) {
            BookCoverView(url: edition.coverURL, width: 44, height: 66, cornerRadius: 4)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(edition.bookTitle ?? edition.title ?? "Unknown")
                    .font(.subheadline.bold())
                    .lineLimit(2)

                if !edition.authorNames.isEmpty {
                    Text(edition.authorNames.joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    if let format = edition.format {
                        Label(format.rawValue, systemImage: format.icon)
                    }
                    if let isbn = edition.displayISBN {
                        Text(isbn)
                    }
                    if let pages = edition.pageCount {
                        Text("\(pages)p")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }

    private func missingImportRow(_ draft: MissingEditionDraft) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("ISBN not on Hardcover yet", systemImage: "square.and.arrow.down")
                .font(.headline)

            Text("Import this edition by ISBN and keep the flow edition-linked before you add it to your library.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(draft.isbn)
                .font(.caption.monospaced())
                .foregroundStyle(.tertiary)

            Button("Import Missing Edition") {
                importSheetDraft = draft
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.vertical, 8)
        .listRowSeparator(.hidden)
    }

    private func pendingImportRow(_ pending: PendingEditionImportStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Edition import pending", systemImage: "clock.arrow.circlepath")
                .font(.headline)

            Text("Hardcover is still processing this ISBN. Dustjacket will keep checking for the edition.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(pending.isbn)
                .font(.caption.monospaced())
                .foregroundStyle(.tertiary)

            if !pending.title.isEmpty || !pending.authorNamesText.isEmpty {
                Text([pending.title, pending.authorNamesText]
                    .filter { !$0.isEmpty }
                    .joined(separator: " • "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let lastError = pending.lastError, !lastError.isEmpty {
                Text(lastError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            AsyncButton("Check Again", workingTitle: "Checking Hardcover…") {
                guard let outcome = await EditionImportManager.shared.checkPendingImport(pending.isbn) else {
                    return
                }
                applyISBNLookupOutcome(outcome)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.vertical, 8)
        .listRowSeparator(.hidden)
    }

    // MARK: - Debounced Search

    private func startSearch(_ query: String, debounced: Bool) {
        searchTask?.cancel()

        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            results = []
            editionResult = nil
            missingImportDraft = nil
            pendingImport = nil
            searchError = nil
            hasSearched = false
            isSearching = false
            return
        }

        searchTask = Task {
            if debounced {
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard !Task.isCancelled else { return }
            await performSearch(query)
        }
    }

    @MainActor
    private func performSearch(_ searchQuery: String) async {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let digitsOnly = trimmed.filter(\.isNumber)
        let looksLikeISBN = looksLikeISBN(trimmed)

        isSearching = true
        searchError = nil
        editionResult = nil
        missingImportDraft = nil
        pendingImport = nil

        if looksLikeISBN {
            do {
                let outcome = try await EditionImportManager.shared.lookupISBN(digitsOnly, source: .search)
                guard !Task.isCancelled, isCurrentQuery(trimmed) else { return }

                applyISBNLookupOutcome(outcome)
                results = []
                hasSearched = true
                isSearching = false
                recordRecentSearch(trimmed)
                return
            } catch {
                guard !Task.isCancelled, isCurrentQuery(trimmed) else { return }
                searchError = error.localizedDescription
                hasSearched = true
                results = []
                isSearching = false
                return
            }
        }

        do {
            let foundResults = try await hardcoverService.searchBooks(query: trimmed, page: 1, perPage: 20)
            guard !Task.isCancelled, isCurrentQuery(trimmed) else { return }
            results = foundResults
            hasSearched = true
            if !foundResults.isEmpty {
                recordRecentSearch(trimmed)
            }
        } catch {
            guard !Task.isCancelled, isCurrentQuery(trimmed) else { return }
            hasSearched = true
            results = []
            searchError = error.localizedDescription
        }
        isSearching = false
    }

    /// Remembers queries that found something, so the browse view can offer them again.
    private func recordRecentSearch(_ text: String) {
        recents.record(text)
        recents.save()
    }

    private func applyISBNLookupOutcome(_ outcome: ISBNLookupOutcome) {
        searchError = nil

        switch outcome {
        case .found(let edition):
            editionResult = edition
            missingImportDraft = nil
            pendingImport = nil

        case .missing(let draft):
            editionResult = nil
            missingImportDraft = draft
            pendingImport = nil

        case .pending(let pending):
            editionResult = nil
            missingImportDraft = nil
            pendingImport = pending
        }
    }

    /// True when the query is a 10 or 13 digit ISBN (hyphens and spaces allowed).
    private func looksLikeISBN(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digitsOnly = trimmed.filter(\.isNumber)
        return (digitsOnly.count == 10 || digitsOnly.count == 13)
            && digitsOnly.count == trimmed.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "").count
    }

    private func isCurrentQuery(_ expected: String) -> Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines) == expected
    }

    private var hasISBNLookupState: Bool {
        editionResult != nil || missingImportDraft != nil || pendingImport != nil
    }
}

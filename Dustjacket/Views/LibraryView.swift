import SwiftUI

struct LibraryView: View {
    @ObservedObject private var libraryManager = LibraryManager.shared

    @State private var scope: LibraryScope = .owned
    @State private var searchText = ""
    @State private var format: BookFormat?
    @State private var status: ReadingStatus?
    @State private var series: String?
    @State private var sort: LibrarySort = .dateAdded
    @AppStorage("library.layout") private var layoutRaw = LibraryLayout.grid.rawValue
    @State private var actionTick = 0
    @State private var showEditionNotice = false
    @State private var editionNoticeIsMultiple = false
    @Namespace private var zoom

    private var layout: LibraryLayout { LibraryLayout(rawValue: layoutRaw) ?? .grid }

    private let gridColumns = [GridItem(.adaptive(minimum: 110, maximum: 170), spacing: 16)]

    var body: some View {
        content
            .navigationTitle("Library")
            .searchable(text: $searchText, prompt: "Title, author or series")
            .safeAreaInset(edge: .top, spacing: 0) {
                scopePicker
            }
            .toolbar { toolbarContent }
            .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
            .bookZoomDestination(in: zoom)
            // Scope, filters, sort and layout changes re-arrange the books instead of cutting.
            .motionAnimation(value: scope)
            .motionAnimation(value: format)
            .motionAnimation(value: status)
            .motionAnimation(value: series)
            .motionAnimation(value: sort)
            .motionAnimation(value: layoutRaw)
            .motionAnimation(value: libraryManager.isLoading && libraryManager.books.isEmpty)
            .refreshable { await reload() }
            .task {
                if libraryManager.books.isEmpty {
                    await libraryManager.fetchLibrary()
                }
            }
            .alert(editionNoticeIsMultiple ? "Choose a Copy" : "Choose an Edition", isPresented: $showEditionNotice) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(editionNoticeIsMultiple
                     ? "This book has more than one copy. Open it and remove the copy you mean under Your Copies."
                     : "Open this book and pick an edition before marking it owned or adding it to your wishlist.")
            }
            .sensoryFeedback(.success, trigger: actionTick)
            .sensoryFeedback(.selection, trigger: scope)
            // A link from Home ("See All") picks the segment, status and sort.
            .onChange(of: AppRouter.shared.libraryRoute, initial: true) { _, route in
                guard let route else { return }
                Motion.withMotion {
                    scope = route.scope
                    status = route.status
                    sort = route.sort
                    format = nil
                    series = nil
                    searchText = ""
                }
                AppRouter.shared.finishLibraryRoute()
            }
    }

    // MARK: - Data

    /// Books in the chosen segment, before search, status, series and sort are applied.
    private var baseBooks: [Book] {
        switch scope {
        case .owned: return libraryManager.filteredBooks(ownership: .owned, format: format)
        case .wishlist: return libraryManager.filteredBooks(ownership: .want, format: format)
        case .all: return libraryManager.allBooks(format: format)
        }
    }

    private var query: LibraryQuery {
        LibraryQuery(
            searchText: searchText,
            // Every segment applies the format upstream, per edition, so the query does not repeat it.
            format: nil,
            status: status,
            series: series,
            sort: sort
        )
    }

    private var visibleBooks: [Book] {
        LibraryQueryEngine.apply(baseBooks, query: query, copyDates: sort == .dateAdded ? copyDates : [:])
    }

    /// When the newest copy of each book was added, from the lists the chosen segment shows.
    private var copyDates: [Int: Date] {
        var rows: [EditionListEntry] = []
        if scope != .wishlist { rows += libraryManager.ownedEditionsByBook.values.joined() }
        if scope != .owned { rows += libraryManager.wishedEditionsByBook.values.joined() }
        var dates: [Int: Date] = [:]
        for row in rows where !row.pendingRemoval {
            guard let date = HomeShelves.parseDate(row.dateAdded) else { continue }
            dates[row.bookId] = max(date, dates[row.bookId] ?? .distantPast)
        }
        return dates
    }

    private var groups: [LibraryGroup] {
        if scope == .all {
            return LibraryQueryEngine.statusGroups(visibleBooks)
        }
        return [LibraryGroup(id: "all", title: nil, books: visibleBooks)]
    }

    private var isFiltered: Bool {
        format != nil || status != nil || series != nil
    }

    private var seriesOptions: [String] {
        LibraryQueryEngine.seriesNames(libraryManager.books + Array(libraryManager.listOnlyBooks.values))
    }

    // MARK: - Layout

    @ViewBuilder
    private var content: some View {
        if libraryManager.isLoading && libraryManager.isEmpty {
            LoadingPlaceholder(title: "Loading your library…") {
                SkeletonBookGrid()
                    .padding(.horizontal)
            }
            .transition(.opacity)
        } else if let error = libraryManager.errorMessage, baseBooks.isEmpty {
            ContentUnavailableView {
                Label("Could Not Load Library", systemImage: "wifi.exclamationmark")
            } description: {
                Text(error)
            } actions: {
                AsyncButton("Try Again", workingTitle: "Loading…", isWorking: libraryManager.isLoading) {
                    await reload()
                }
                .buttonStyle(.borderedProminent)
            }
        } else if baseBooks.isEmpty {
            emptyState
        } else if visibleBooks.isEmpty {
            if searchText.isEmpty {
                ContentUnavailableView(
                    "No Matches",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text("Remove a filter to see more books.")
                )
            } else {
                ContentUnavailableView.search(text: searchText)
            }
        } else if layout == .grid {
            gridView
        } else {
            listView
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        switch scope {
        case .owned:
            ContentUnavailableView(
                "No Owned Books",
                systemImage: "checkmark.circle",
                description: Text("Editions you own appear here. Swipe a book in your library, or open it and mark the edition you own.")
            )
        case .wishlist:
            ContentUnavailableView(
                "Wishlist Is Empty",
                systemImage: "heart",
                description: Text("Editions you want appear here. Swipe a book to add it.")
            )
        case .all:
            ContentUnavailableView(
                "Your Library Is Empty",
                systemImage: "books.vertical",
                description: Text("Search Hardcover or scan a barcode to start your collection.")
            )
        }
    }

    private var gridView: some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 20, pinnedViews: [.sectionHeaders]) {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.books) { book in
                            let route = BookZoomRoute(book, in: "grid")
                            NavigationLink(value: route) {
                                BookCardView(book: book)
                                    .bookZoomSource(route, in: zoom)
                            }
                            .buttonStyle(.plain)
                            .contextMenu { bookMenu(book) }
                            .transition(.opacity)
                        }
                    } header: {
                        if let title = group.title {
                            groupHeader(title)
                        }
                    }
                }
            }
            .padding()
        }
    }

    private var listView: some View {
        List {
            ForEach(groups) { group in
                Section {
                    ForEach(group.books) { book in
                        bookRow(book)
                    }
                } header: {
                    if let title = group.title {
                        Text(title)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func groupHeader(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .background(.background)
            .accessibilityAddTraits(.isHeader)
    }

    private func bookRow(_ book: Book) -> some View {
        let route = BookZoomRoute(book, in: "list")
        return NavigationLink(value: route) {
            HStack(spacing: 12) {
                BookCoverView(url: book.coverURL, width: 44, height: 66, cornerRadius: 4, accessibilityLabel: book.title)
                    .bookZoomSource(route, in: zoom)

                VStack(alignment: .leading, spacing: 3) {
                    Text(book.title)
                        .font(DustjacketTheme.bookTitleFont)
                        .lineLimit(2)
                    if !book.authorNames.isEmpty {
                        Text(book.displayAuthor)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    let detail = detailLine(for: book)
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
        .contextMenu { bookMenu(book) }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                apply(ReadingStatus.currentlyReading.confirmation, systemImage: "book") {
                    BookActions.setStatus(book, to: .currentlyReading)
                }
            } label: {
                Label("Start Reading", systemImage: "book")
            }
            .tint(.orange)

            Button {
                apply(ReadingStatus.read.confirmation, systemImage: "checkmark.circle.fill") {
                    BookActions.setStatus(book, to: .read)
                }
            } label: {
                Label("Mark as Read", systemImage: "checkmark")
            }
            .tint(.blue)
        }
        .swipeActions(edge: .trailing) {
            let owned = BookActions.isOwnedEdition(of: book)
            Button {
                toggleOwned(book)
            } label: {
                Label(
                    owned ? "Remove Owned" : "Mark Owned",
                    systemImage: owned ? "minus.circle" : "checkmark.circle"
                )
            }
            .tint(.green)

            let wanted = BookActions.isWantedEdition(of: book)
            Button {
                toggleWanted(book)
            } label: {
                Label(
                    wanted ? "Remove from Wishlist" : "Add to Wishlist",
                    systemImage: wanted ? "heart.slash" : "heart"
                )
            }
            .tint(.pink)
        }
    }

    // MARK: - Menus and actions

    @ViewBuilder
    private func bookMenu(_ book: Book) -> some View {
        Menu("Status", systemImage: "list.bullet") {
            ForEach(ReadingStatus.allCases) { status in
                Button {
                    apply(status.confirmation, systemImage: status.icon) { BookActions.setStatus(book, to: status) }
                } label: {
                    Label(status.label, systemImage: status.icon)
                }
            }
        }

        Button {
            toggleOwned(book)
        } label: {
            Label(
                BookActions.isOwnedEdition(of: book) ? "Remove from Owned" : "Mark as Owned",
                systemImage: "checkmark.circle"
            )
        }

        Button {
            toggleWanted(book)
        } label: {
            Label(
                BookActions.isWantedEdition(of: book) ? "Remove from Wishlist" : "Add to Wishlist",
                systemImage: "heart"
            )
        }
    }

    private func toggleOwned(_ book: Book) {
        let wasOwned = BookActions.isOwnedEdition(of: book)
        let result = Motion.withMotion { BookActions.toggleOwned(book) }
        handle(result, done: wasOwned ? "Removed from your copies" : "Added to your copies",
               systemImage: wasOwned ? "minus.circle.fill" : "checkmark.circle.fill")
    }

    private func toggleWanted(_ book: Book) {
        let wasWanted = BookActions.isWantedEdition(of: book)
        let result = Motion.withMotion { BookActions.toggleWanted(book) }
        handle(result, done: wasWanted ? "Removed from your wishlist" : "Added to your wishlist",
               systemImage: wasWanted ? "heart.slash.fill" : "heart.fill")
    }

    private func handle(_ result: BookActions.ToggleResult, done message: String, systemImage: String) {
        switch result {
        case .done:
            actionTick += 1
            ToastCenter.shared.confirm(message, systemImage: systemImage)
        case .needsEdition:
            editionNoticeIsMultiple = false
            showEditionNotice = true
        case .multipleCopies:
            editionNoticeIsMultiple = true
            showEditionNotice = true
        }
    }

    private func apply(_ message: String, systemImage: String, _ action: () -> Void) {
        Motion.withMotion { action() }
        actionTick += 1
        ToastCenter.shared.confirm(message, systemImage: systemImage)
    }

    private func detailLine(for book: Book) -> String {
        [book.statusLabel, book.format?.rawValue, book.seriesName]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private func reload() async {
        // The queue runs its drain in its own task, so leaving the screen mid-refresh cannot cancel a write.
        await SyncManager.shared.drainQueue()
        await libraryManager.fetchLibrary(refresh: true)
        if !libraryManager.isEmpty { ToastCenter.shared.refreshFailed(libraryManager.errorMessage) }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            NavigationLink {
                SeriesListView()
            } label: {
                Label("Series", systemImage: "rectangle.stack")
            }
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                layoutRaw = layout == .grid ? LibraryLayout.list.rawValue : LibraryLayout.grid.rawValue
            } label: {
                Label(
                    layout == .grid ? "Show as List" : "Show as Grid",
                    systemImage: layout == .grid ? "list.bullet" : "square.grid.2x2"
                )
                .contentTransition(.symbolEffect(.replace))
            }

            filterMenu
            sortMenu
        }
    }

    private var filterMenu: some View {
        Menu {
            Picker("Format", selection: $format) {
                Text("Any Format").tag(BookFormat?.none)
                ForEach(BookFormat.allCases) { option in
                    Text(option.rawValue).tag(Optional(option))
                }
            }

            Picker("Status", selection: $status) {
                Text("Any Status").tag(ReadingStatus?.none)
                ForEach(ReadingStatus.allCases) { option in
                    Text(option.label).tag(Optional(option))
                }
            }

            if !seriesOptions.isEmpty {
                Picker("Series", selection: $series) {
                    Text("Any Series").tag(String?.none)
                    ForEach(seriesOptions, id: \.self) { name in
                        Text(name).tag(Optional(name))
                    }
                }
            }

            if isFiltered {
                Button("Clear Filters", role: .destructive) {
                    format = nil
                    status = nil
                    series = nil
                }
            }
        } label: {
            Label("Filter", systemImage: isFiltered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .contentTransition(.symbolEffect(.replace))
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort By", selection: $sort) {
                ForEach(LibrarySort.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
        }
    }

    private var scopePicker: some View {
        Picker("Collection", selection: $scope) {
            ForEach(LibraryScope.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

import SwiftUI

struct HomeView: View {
    @ObservedObject private var libraryManager = LibraryManager.shared
    @ObservedObject private var goalManager = GoalManager.shared

    @State private var progressBook: Book?
    @State private var progressError: String?
    @State private var successTick = 0
    @State private var errorTick = 0
    @Namespace private var zoom

    var body: some View {
        ScrollView {
            content
                .padding(.vertical)
        }
        .navigationTitle("Home")
        .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
        .bookZoomDestination(in: zoom)
        .motionAnimation(value: libraryManager.isLoading && libraryManager.books.isEmpty)
        .motionAnimation(value: libraryManager.books.isEmpty)
        .refreshable { await reload() }
        .task {
            if libraryManager.books.isEmpty {
                await libraryManager.fetchLibrary()
            }
            await goalManager.fetchGoals()
        }
        .sheet(item: $progressBook) { book in
            ProgressUpdateSheet(
                bookTitle: book.title,
                totalPages: book.effectivePageCount,
                totalSeconds: book.editionAudioSeconds,
                isAudiobook: book.isAudiobook,
                currentPage: book.currentProgress ?? 0,
                currentPercent: book.progressPercent ?? 0,
                currentSeconds: book.progressSeconds ?? 0,
                onSave: { save($0, for: book) },
                onMarkFinished: {
                    Motion.withMotion { ReadingProgressManager.shared.finish(book: book) }
                    successTick += 1
                    ToastCenter.shared.confirm("Marked as Read")
                }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        .alert("Progress Not Saved", isPresented: Binding(
            get: { progressError != nil },
            set: { if !$0 { progressError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(progressError ?? "")
        }
        .sensoryFeedback(.success, trigger: successTick)
        .sensoryFeedback(.error, trigger: errorTick)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if libraryManager.isLoading && libraryManager.books.isEmpty {
            loadingState
                .transition(.opacity)
        } else if libraryManager.books.isEmpty {
            emptyState
                .transition(.opacity)
        } else {
            VStack(alignment: .leading, spacing: 28) {
                readingNowSection
                carouselSection("Paused", books: books(withStatus: .paused))
                carouselSection("Recently Added", books: libraryManager.recentlyAdded(limit: 12))
                carouselSection("Want to Read", books: books(withStatus: .wantToRead))
                goalsSection
            }
            .transition(.opacity)
        }
    }

    /// First load: a status line over placeholder cards in the shape of the real screen.
    private var loadingState: some View {
        VStack(alignment: .leading, spacing: 20) {
            WorkingRow(title: "Loading your library…", detail: "Large libraries can take a moment the first time.")
                .padding(.horizontal)
            RoundedRectangle(cornerRadius: 18)
                .fill(.quaternary.opacity(0.4))
                .frame(height: 190)
                .padding(.horizontal)
            Text("Recently Added")
                .font(.title3.weight(.semibold))
                .padding(.horizontal)
                .redacted(reason: .placeholder)
            HStack(spacing: 14) {
                ForEach(0..<3, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.quaternary)
                        .frame(width: 120, height: 180)
                }
            }
            .padding(.horizontal)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var emptyState: some View {
        if let error = libraryManager.errorMessage {
            ContentUnavailableView {
                Label("Could Not Load Your Library", systemImage: "wifi.exclamationmark")
            } description: {
                Text(error)
            } actions: {
                AsyncButton("Try Again", workingTitle: "Loading…", isWorking: libraryManager.isLoading) {
                    await reload()
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(minHeight: 400)
        } else {
            ContentUnavailableView(
                "Your Library Is Empty",
                systemImage: "books.vertical",
                description: Text("Search Hardcover or scan a barcode to start your collection.")
            )
            .frame(minHeight: 400)
        }
    }

    // MARK: - Reading Now

    @ViewBuilder
    private var readingNowSection: some View {
        let reading = libraryManager.currentlyReading()
        if !reading.isEmpty {
            sectionHeader("Reading Now")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(reading) { book in
                        readingCard(book)
                            .revealTransition()
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal)
            }
            .scrollTargetBehavior(.viewAligned)
        }
    }

    private func readingCard(_ book: Book) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            let route = BookZoomRoute(book, in: "reading")
            NavigationLink(value: route) {
                HStack(alignment: .top, spacing: 14) {
                    BookCoverView(url: book.coverURL, width: 80, height: 120, cornerRadius: 8, accessibilityLabel: book.title)
                        .bookZoomSource(route, in: zoom)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(book.title)
                            .font(DustjacketTheme.heroTitleFont)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)

                        if !book.authorNames.isEmpty {
                            Text(book.displayAuthor)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        if let fraction = book.progressFraction {
                            ProgressView(value: min(max(fraction, 0), 1))
                                .motionAnimation(value: fraction)
                        }

                        Text(book.progressLabel ?? "Not started")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                            .motionAnimation(value: book.progressLabel)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                progressBook = book
            } label: {
                Label("Update progress", systemImage: "book.pages")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .accessibilityHint("Opens the progress sheet for \(book.title)")
        }
        .padding(16)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 18))
        .containerRelativeFrame(.horizontal) { width, _ in width * 0.86 }
    }

    // MARK: - Carousels

    @ViewBuilder
    private func carouselSection(_ title: String, books: [Book]) -> some View {
        if !books.isEmpty {
            sectionHeader(title)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(books) { book in
                        let route = BookZoomRoute(book, in: title)
                        NavigationLink(value: route) {
                            BookCardView(book: book)
                                .frame(width: 120)
                                .bookZoomSource(route, in: zoom)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    // MARK: - Goals

    @ViewBuilder
    private var goalsSection: some View {
        sectionHeader("Goals")
        let active = goalManager.activeGoals
        if active.isEmpty {
            NavigationLink {
                GoalsView()
            } label: {
                Label("Set a reading goal", systemImage: "target")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
        } else {
            VStack(spacing: 12) {
                ForEach(active) { goal in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(goal.metricLabel)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text("\(Int(goal.progress ?? 0)) of \(goal.target)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText(value: goal.progress ?? 0))
                        }
                        // Goal.progressPercent is already a 0–1 fraction.
                        ProgressView(value: min(max(goal.progressPercent, 0), 1))
                    }
                    .padding()
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityElement(children: .combine)
                }

                NavigationLink("All goals") { GoalsView() }
                    .font(.subheadline)
            }
            .padding(.horizontal)
        }
    }

    // MARK: - Helpers

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.title3.weight(.semibold))
            .padding(.horizontal)
            .accessibilityAddTraits(.isHeader)
    }

    private func books(withStatus status: ReadingStatus) -> [Book] {
        libraryManager.books.filter { $0.statusId == status.rawValue }
    }

    private func save(_ update: ProgressUpdate, for book: Book) {
        let mapped: ReadProgressUpdate
        switch update {
        case .pages(let pages): mapped = .pages(pages)
        case .percent(let percent): mapped = .percent(percent)
        case .seconds(let seconds): mapped = .seconds(seconds)
        }
        do {
            try Motion.withMotion { try ReadingProgressManager.shared.updateProgress(book: book, update: mapped) }
            successTick += 1
            ToastCenter.shared.confirm("Progress saved", systemImage: "book.pages.fill")
        } catch {
            errorTick += 1
            progressError = "This book has no page count or audio length, so a percentage cannot be saved. Enter pages or time instead."
        }
    }

    private func reload() async {
        // The queue runs its drain in its own task, so leaving the screen mid-refresh cannot cancel a write.
        await SyncManager.shared.drainQueue()
        await libraryManager.fetchLibrary(refresh: true)
        await goalManager.fetchGoals(force: true)
    }
}

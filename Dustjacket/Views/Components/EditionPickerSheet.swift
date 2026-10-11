import SwiftUI

/// Picks an edition of a book. The same list serves four jobs: choosing the edition you read, adding a copy you
/// own, wanting a specific edition, and changing the edition of a copy.
///
/// Editions are ordered by the format the job is about, then the user's language, then popularity
/// (`EditionRanking`). Hardcover's language labels can be wrong, so every row shows the cover and publisher
/// prominently, to spot (for example) a Swedish printing labelled English.
struct EditionPickerSheet: View {
    enum Purpose: Equatable {
        case readingEdition
        case ownedCopy
        case wantedEdition
        /// Replace the copy with edition `from` in list `kind`.
        case changeCopy(kind: EditionListKind, from: Int)

        var title: String {
            switch self {
            case .readingEdition: return "Reading Edition"
            case .ownedCopy: return "Add a Copy You Own"
            case .wantedEdition: return "Want a Specific Edition"
            case .changeCopy: return "Change Edition"
            }
        }
    }

    enum FormatFilter: Hashable {
        case all
        case format(BookFormat)
    }

    let bookId: Int
    let bookTitle: String
    let purpose: Purpose
    let currentEditionId: Int?
    let ownedEditionIds: Set<Int>
    let wantedEditionIds: Set<Int>
    let hardcoverService: HardcoverServiceProtocol?
    /// The format the list opens on (the copy's format, or the reading edition's). The user can switch it.
    var preferredFormat: BookFormat?
    var language: PreferredLanguage? = .current
    /// Editions to show without loading, for previews.
    var preloaded: [Edition]?
    var onSelect: (Edition) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var editions: [Edition] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var filter: FormatFilter = .all
    @State private var searchText = ""
    @State private var didApplyPreferredFormat = false

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    List {
                        WorkingRow(title: "Loading editions…")
                        SkeletonBookRows(count: 5)
                    }
                    .transition(.opacity)
                } else if let loadError {
                    ContentUnavailableView {
                        Label("Couldn’t Load Editions", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(loadError)
                    } actions: {
                        AsyncButton("Try Again", workingTitle: "Loading…") {
                            await loadEditions()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .transition(.opacity)
                } else if editions.isEmpty {
                    ContentUnavailableView(
                        "No Editions Found",
                        systemImage: "book.closed",
                        description: Text("Hardcover has no editions listed for this book.")
                    )
                } else if visibleGroups.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    editionList
                }
            }
            .navigationTitle(purpose.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Publisher, title or ISBN")
            .motionAnimation(value: isLoading)
            .motionAnimation(value: filter)
            .motionAnimation(value: searchText)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if availableFormats.count > 1 {
                    formatFilterBar
                }
            }
        }
        .task {
            await loadEditions()
        }
        .sensoryFeedback(.selection, trigger: filter)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - List

    private var editionList: some View {
        List {
            ForEach(visibleGroups, id: \.title) { group in
                Section {
                    ForEach(group.editions) { edition in
                        editionRow(edition)
                    }
                } header: {
                    if let title = group.title {
                        Text(title)
                    }
                } footer: {
                    if group.isLast, !searchText.isEmpty || filter != .all {
                        Text("\(visibleCount) of \(editions.count) editions")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private var formatFilterBar: some View {
        Picker("Format", selection: $filter) {
            Text("All").tag(FormatFilter.all)
            ForEach(availableFormats) { format in
                Text(format.rawValue).tag(FormatFilter.format(format))
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - Data

    private var availableFormats: [BookFormat] {
        let present = Set(editions.compactMap(\.format))
        return BookFormat.allCases.filter { present.contains($0) }
    }

    private var rankingFormat: BookFormat? {
        if case .format(let format) = filter { return format }
        return preferredFormat
    }

    private var filteredEditions: [Edition] {
        let byFormat: [Edition]
        switch filter {
        case .all: byFormat = editions
        case .format(let format): byFormat = editions.filter { $0.format == format }
        }
        let searched = byFormat.filter { EditionRanking.matches($0, search: searchText) }
        return EditionRanking.sorted(searched, preferredFormat: rankingFormat, language: language)
    }

    private struct EditionGroup {
        let title: String?
        let editions: [Edition]
        var isLast = false
    }

    /// One section per format with "All" (the preferred format first), or a single section when filtered.
    private var visibleGroups: [EditionGroup] {
        let ranked = filteredEditions
        guard !ranked.isEmpty else { return [] }
        var groups: [EditionGroup]
        if filter != .all {
            groups = [EditionGroup(title: nil, editions: ranked)]
        } else {
            var order = BookFormat.allCases.map(\.rawValue)
            if let preferredFormat {
                order.removeAll { $0 == preferredFormat.rawValue }
                order.insert(preferredFormat.rawValue, at: 0)
            }
            order.append("Other")
            let grouped = Dictionary(grouping: ranked) { $0.format?.rawValue ?? "Other" }
            groups = order.compactMap { key in
                guard let group = grouped[key], !group.isEmpty else { return nil }
                return EditionGroup(title: key, editions: group)
            }
        }
        groups[groups.count - 1].isLast = true
        return groups
    }

    private var visibleCount: Int { filteredEditions.count }

    // MARK: - Row

    private func isUnavailable(_ edition: Edition) -> Bool {
        switch purpose {
        case .readingEdition: return false
        case .ownedCopy: return ownedEditionIds.contains(edition.id)
        case .wantedEdition: return wantedEditionIds.contains(edition.id)
        case .changeCopy(let kind, let from):
            if edition.id == from { return true }
            return kind == .owned ? ownedEditionIds.contains(edition.id) : wantedEditionIds.contains(edition.id)
        }
    }

    private func editionRow(_ edition: Edition) -> some View {
        let unavailable = isUnavailable(edition)
        return Button {
            onSelect(edition)
            dismiss()
        } label: {
            EditionPickerRow(
                edition: edition,
                fallbackTitle: bookTitle,
                isOwned: ownedEditionIds.contains(edition.id),
                isWanted: wantedEditionIds.contains(edition.id),
                isReading: edition.id == currentEditionId,
                isCurrentCopy: { if case .changeCopy(_, let from) = purpose { return from == edition.id } else { return false } }(),
                languageMatches: language?.matches(edition) ?? false
            )
        }
        .buttonStyle(.plain)
        .disabled(unavailable)
        .opacity(unavailable ? 0.5 : 1)
        .accessibilityHint(unavailable ? "Already in your copies" : "Selects this edition")
    }

    private func loadEditions() async {
        if let preloaded {
            editions = preloaded
            applyPreferredFormatOnce()
            isLoading = false
            return
        }
        guard let hardcoverService else {
            loadError = "Sign in to load editions."
            isLoading = false
            return
        }
        if loadError != nil {
            loadError = nil
            isLoading = true
        }
        defer { isLoading = false }
        do {
            let hcEditions = try await hardcoverService.getEditionsByBookId(bookId)
            editions = hcEditions.map { Edition(from: $0) }
            loadError = nil
            applyPreferredFormatOnce()
        } catch {
            loadError = "Check your connection and try again."
        }
    }

    /// Opens on the copy's format when Hardcover has editions in it. The user can switch the filter afterwards.
    private func applyPreferredFormatOnce() {
        guard !didApplyPreferredFormat else { return }
        didApplyPreferredFormat = true
        if let preferredFormat, editions.contains(where: { $0.format == preferredFormat }) {
            filter = .format(preferredFormat)
        }
    }
}

// MARK: - Row

/// One edition: cover, format, publisher (prominent, to spot mislabelled printings), release date, language,
/// pages or length, ISBN-13, and whether it is already owned, wanted or read.
struct EditionPickerRow: View {
    let edition: Edition
    let fallbackTitle: String
    var isOwned = false
    var isWanted = false
    var isReading = false
    var isCurrentCopy = false
    var languageMatches = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            BookCoverView(url: edition.coverURL, width: 48, height: 72, cornerRadius: 5)
                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Label(edition.format?.rawValue ?? "Unknown format", systemImage: edition.format?.icon ?? "book")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    if let users = edition.usersCount, users > 0 {
                        Text("\(users.formatted()) \(users == 1 ? "reader" : "readers")")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }

                Text(edition.publisher ?? "Publisher unknown")
                    .font(.subheadline)
                    .foregroundStyle(edition.publisher == nil ? .secondary : .primary)
                    .lineLimit(2)

                if let title = edition.title, !title.isEmpty, title != (edition.bookTitle ?? fallbackTitle) {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                let facts = factLine
                if !facts.isEmpty {
                    Text(facts)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let isbn = edition.isbn13 ?? edition.isbn10 {
                    Text("ISBN \(isbn)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }

                if isOwned || isWanted || isReading || isCurrentCopy {
                    HStack(spacing: 8) {
                        if isCurrentCopy { tag("This Copy", systemImage: "arrow.uturn.backward.circle.fill", color: .secondary) }
                        if isOwned { tag("Owned", systemImage: "checkmark.circle.fill", color: .green) }
                        if isWanted { tag("Wanted", systemImage: "heart.fill", color: .pink) }
                        if isReading { tag("Reading", systemImage: "book.fill", color: .orange) }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// "Jun 1, 2021 · English · 357 pages".
    private var factLine: String {
        var parts: [String] = []
        if let date = HardcoverDateFormat.date(from: edition.releaseDate) {
            parts.append(date.formatted(.dateTime.year().month(.abbreviated).day()))
        } else if let year = edition.releaseYear {
            parts.append(String(year))
        }
        if let language = edition.languageName, !language.isEmpty {
            parts.append(language)
        }
        if edition.format == .audiobook, let seconds = edition.audioSeconds, seconds > 0 {
            parts.append(EditionText.duration(seconds))
        } else if let pages = edition.pageCount {
            parts.append("\(pages) pages")
        }
        return parts.joined(separator: " · ")
    }

    private func tag(_ title: String, systemImage: String, color: Color) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
    }
}

#if DEBUG
// MARK: - Previews

extension Edition {
    /// A sample edition for previews.
    static func preview(
        id: Int,
        format: BookFormat?,
        publisher: String?,
        date: String?,
        language: (String, String)? = ("en", "English"),
        pages: Int? = 357,
        users: Int = 0
    ) -> Edition {
        Edition(
            id: id, bookId: 1, title: "Mortal Engines", isbn13: "97800000000\(id)", isbn10: nil,
            format: format, pageCount: pages, releaseDate: date, coverURL: nil, bookTitle: "Mortal Engines",
            bookCoverURL: nil, bookSlug: "mortal-engines", authorNames: ["Philip Reeve"], seriesID: nil,
            seriesName: nil, seriesPosition: nil, audioSeconds: format == .audiobook ? 39_840 : nil,
            publisher: publisher, releaseYear: date.flatMap { Int($0.prefix(4)) },
            languageCode2: language?.0, languageCode3: nil, languageName: language?.1, usersCount: users
        )
    }
}

#Preview("Edition picker") {
    Color.clear.sheet(isPresented: .constant(true)) {
        EditionPickerSheet(
            bookId: 1,
            bookTitle: "Mortal Engines",
            purpose: .changeCopy(kind: .wish, from: 3),
            currentEditionId: 2,
            ownedEditionIds: [2],
            wantedEditionIds: [3],
            hardcoverService: nil,
            preferredFormat: .hardback,
            language: PreferredLanguage(code2: "en", code3: "eng", name: "English"),
            preloaded: [
                .preview(id: 1, format: .hardback, publisher: "Scholastic", date: "2001-09-01", users: 420),
                .preview(id: 2, format: .paperback, publisher: "Scholastic", date: "2002-04-01", users: 1_200),
                .preview(id: 3, format: .hardback, publisher: "Natur & Kultur", date: "2009-01-01", users: 3),
                .preview(id: 4, format: .hardback, publisher: "Bayard", date: "2003-05-12", language: ("fr", "French"), users: 80),
                .preview(id: 5, format: .audiobook, publisher: "Listening Library", date: "2018-11-06", users: 95),
            ],
            onSelect: { _ in }
        )
    }
}
#endif

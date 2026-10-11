import SwiftUI

/// Picks an edition of a book. The same list serves three jobs: choosing the edition you read,
/// adding a copy you own, and wanting a specific edition.
struct EditionPickerSheet: View {
    enum Purpose {
        case readingEdition
        case ownedCopy
        case wantedEdition

        var title: String {
            switch self {
            case .readingEdition: return "Reading Edition"
            case .ownedCopy: return "Add a Copy You Own"
            case .wantedEdition: return "Want a Specific Edition"
            }
        }
    }

    private enum FormatFilter: Hashable {
        case all
        case format(BookFormat)
    }

    let bookId: Int
    let bookTitle: String
    let purpose: Purpose
    let currentEditionId: Int?
    let ownedEditionIds: Set<Int>
    let wantedEditionIds: Set<Int>
    let hardcoverService: HardcoverServiceProtocol
    var onSelect: (Edition) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var editions: [Edition] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var filter: FormatFilter = .all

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
                } else {
                    editionList
                }
            }
            .navigationTitle(purpose.title)
            .navigationBarTitleDisplayMode(.inline)
            .motionAnimation(value: isLoading)
            .motionAnimation(value: filter)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .safeAreaInset(edge: .top) {
                if availableFormats.count > 1 {
                    formatFilterBar
                }
            }
        }
        .task {
            await loadEditions()
        }
        .presentationDetents([.medium, .large])
    }

    private var editionList: some View {
        List {
            ForEach(visibleGroups, id: \.0) { title, group in
                Section(title) {
                    ForEach(group) { edition in
                        editionRow(edition)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private var formatFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(title: "All", isSelected: filter == .all) { filter = .all }
                ForEach(availableFormats) { format in
                    filterChip(title: format.rawValue, isSelected: filter == .format(format)) {
                        filter = .format(format)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }

    private func filterChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), in: Capsule())
                .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var availableFormats: [BookFormat] {
        let present = Set(editions.compactMap(\.format))
        return BookFormat.allCases.filter { present.contains($0) }
    }

    private var filteredEditions: [Edition] {
        switch filter {
        case .all: return editions
        case .format(let format): return editions.filter { $0.format == format }
        }
    }

    private var visibleGroups: [(String, [Edition])] {
        let grouped = Dictionary(grouping: filteredEditions) { $0.format?.rawValue ?? "Other" }
        let order = BookFormat.allCases.map(\.rawValue) + ["Other"]
        return order.compactMap { key in
            guard let group = grouped[key], !group.isEmpty else { return nil }
            return (key, group)
        }
    }

    private func editionRow(_ edition: Edition) -> some View {
        let isOwned = ownedEditionIds.contains(edition.id)
        let isWanted = wantedEditionIds.contains(edition.id)
        let isDisabled = (purpose == .ownedCopy && isOwned) || (purpose == .wantedEdition && isWanted)

        return Button {
            onSelect(edition)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                BookCoverView(url: edition.coverURL, width: 36, height: 54, cornerRadius: 4)

                VStack(alignment: .leading, spacing: 3) {
                    Text(edition.title ?? edition.bookTitle ?? bookTitle)
                        .font(.subheadline)
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        if let pages = edition.pageCount {
                            Text("\(pages) pages")
                        }
                        if let year = edition.releaseDate?.prefix(4) {
                            Text(String(year))
                        }
                        if let isbn = edition.isbn13 ?? edition.isbn10 {
                            Text(isbn)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    if isOwned || isWanted || edition.id == currentEditionId {
                        HStack(spacing: 6) {
                            if isOwned { statusTag("Owned", systemImage: "checkmark.circle.fill", color: .green) }
                            if isWanted { statusTag("Wanted", systemImage: "heart.fill", color: .pink) }
                            if edition.id == currentEditionId { statusTag("Reading", systemImage: "book.fill", color: .orange) }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1)
        .accessibilityHint(isDisabled ? "Already in your collection" : "")
    }

    private func statusTag(_ title: String, systemImage: String, color: Color) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
    }

    private func loadEditions() async {
        if loadError != nil {
            loadError = nil
            isLoading = true
        }
        defer { isLoading = false }
        do {
            let hcEditions = try await hardcoverService.getEditionsByBookId(bookId)
            editions = hcEditions.map { Edition(from: $0) }
            loadError = nil
        } catch {
            loadError = "Check your connection and try again."
        }
    }
}

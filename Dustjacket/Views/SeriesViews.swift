import SwiftUI

/// Every series in the library, with how many volumes are owned and read.
struct SeriesListView: View {
    @ObservedObject private var libraryManager = LibraryManager.shared
    /// Grouped once, and again only when the library changes. Not rebuilt on every render.
    @State private var groups: [SeriesGroup] = []

    var body: some View {
        Group {
            if groups.isEmpty {
                ContentUnavailableView(
                    "No Series Yet",
                    systemImage: "rectangle.stack",
                    description: Text("Books that belong to a series are grouped here, with their owned and read volumes.")
                )
            } else {
                List(groups) { group in
                    NavigationLink {
                        SeriesDetailView(name: group.name, seriesId: group.seriesId)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(group.name)
                                .font(DustjacketTheme.bookTitleFont)
                            Text(summary(for: group))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .navigationTitle("Series")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: regroup)
        .onChange(of: libraryManager.books) { regroup() }
        .onChange(of: libraryManager.listOnlyBooks) { regroup() }
    }

    private func regroup() {
        groups = LibraryQueryEngine.seriesGroups(libraryManager.books + Array(libraryManager.listOnlyBooks.values))
    }

    private func summary(for group: SeriesGroup) -> String {
        let owned = group.books.filter { BookActions.isOwnedEdition(of: $0) }.count
        return "\(group.books.count) in library · \(owned) owned · \(group.readCount) read"
    }
}

/// The volumes of one series in order. Shows owned, read and missing volumes, using Hardcover's catalogue.
struct SeriesDetailView: View {
    let name: String
    let seriesId: Int?

    @ObservedObject private var libraryManager = LibraryManager.shared
    @State private var catalogue: [SeriesVolume]?
    @State private var catalogueError: String?

    var body: some View {
        List {
            Section {
                ForEach(volumes) { volume in
                    NavigationLink(value: volume.book) {
                        HStack(spacing: 12) {
                            Text(position(volume.position))
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 44, alignment: .leading)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(volume.book.title)
                                    .font(DustjacketTheme.bookTitleFont)
                                    .lineLimit(2)
                                Text(detail(for: volume.book))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            } header: {
                Text(summary)
            } footer: {
                if let catalogueError {
                    Text("Could not load the full series list. \(catalogueError)")
                } else if catalogue == nil && seriesId != nil {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Loading the full series list…")
                    }
                }
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .motionAnimation(value: volumes.map(\.book.id))
        .task(id: seriesId) {
            await loadCatalogue()
        }
    }

    /// Catalogue order when it has loaded. Otherwise, the library's own volumes.
    private var volumes: [SeriesVolume] {
        if let catalogue, !catalogue.isEmpty {
            return catalogue
        }
        return LibraryQueryEngine.seriesGroups(libraryBooks)
            .first { $0.name == name }?
            .books
            .map { SeriesVolume(book: $0, position: $0.seriesPosition) } ?? []
    }

    private var libraryBooks: [Book] {
        libraryManager.books + Array(libraryManager.listOnlyBooks.values)
    }

    private var summary: String {
        let total = volumes.count
        let owned = volumes.filter { BookActions.isOwnedEdition(of: $0.book) }.count
        let read = volumes.filter { $0.book.statusId == ReadingStatus.read.rawValue }.count
        let missing = volumes.filter { libraryManager.book(withID: $0.book.id) == nil }.count
        return "\(total) volumes · \(owned) owned · \(read) read · \(missing) not in library"
    }

    private func loadCatalogue() async {
        guard let seriesId else { return }
        do {
            catalogue = try await libraryManager.seriesCatalogue(seriesId: seriesId)
            catalogueError = nil
        } catch {
            catalogueError = error.localizedDescription
        }
    }

    private func position(_ value: Double?) -> String {
        guard let value else { return "–" }
        return value.rounded() == value ? "#\(Int(value))" : "#\(value)"
    }

    private func detail(for book: Book) -> String {
        var parts: [String] = []
        if BookActions.isOwnedEdition(of: book) { parts.append("Owned") }
        if BookActions.isWantedEdition(of: book) { parts.append("Wishlist") }
        if libraryManager.book(withID: book.id) != nil {
            parts.append(book.statusLabel ?? "No status")
        }
        return parts.isEmpty ? "Not in your library" : parts.joined(separator: " · ")
    }
}

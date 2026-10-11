import SwiftUI

/// Identifies a public Hardcover list for navigation.
struct PublicListRoute: Hashable {
    let id: Int
    let name: String
}

/// A list's books. Public lists load their full detail from Hardcover; the user's own lists show what was already loaded.
struct ListDetailView: View {
    let title: String
    let subtitle: String?
    let publicListID: Int?
    let hardcoverService: HardcoverServiceProtocol?
    @State private var books: [Book]
    @State private var isLoading = false
    @State private var loadFailed = false

    init(
        title: String,
        subtitle: String? = nil,
        books: [Book] = [],
        publicListID: Int? = nil,
        hardcoverService: HardcoverServiceProtocol? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.publicListID = publicListID
        self.hardcoverService = hardcoverService
        _books = State(initialValue: books)
    }

    var body: some View {
        Group {
            if isLoading && books.isEmpty {
                List {
                    WorkingRow(title: "Loading list…")
                    SkeletonBookRows()
                }
                .transition(.opacity)
            } else if books.isEmpty {
                ContentUnavailableView {
                    Label(
                        loadFailed ? "Could Not Load List" : "Empty List",
                        systemImage: loadFailed ? "exclamationmark.triangle" : "list.bullet"
                    )
                } description: {
                    Text(loadFailed ? "Check your connection and try again." : "This list has no books yet.")
                } actions: {
                    if loadFailed {
                        AsyncButton("Try Again", workingTitle: "Loading…", isWorking: isLoading) {
                            await load()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .transition(.opacity)
            } else {
                List {
                    if let subtitle {
                        Section {
                            Text(subtitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        ForEach(books) { book in
                            NavigationLink(value: book) {
                                ListBookRow(book: book)
                            }
                        }
                    } footer: {
                        Text("\(books.count) \(books.count == 1 ? "book" : "books")")
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .motionAnimation(value: isLoading)
        .motionAnimation(value: books.count)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        guard let publicListID, let hardcoverService else { return }
        isLoading = true
        loadFailed = false
        defer { isLoading = false }
        do {
            let list = try await hardcoverService.getPublicListDetail(listId: publicListID, limit: 100, offset: 0)
            books = (list?.list_books ?? []).compactMap { row in
                row.book.map { Book(from: $0) }
            }
        } catch {
            loadFailed = true
        }
    }
}

private struct ListBookRow: View {
    let book: Book

    var body: some View {
        HStack(spacing: 12) {
            BookCoverView(url: book.coverURL, width: 44, height: 66, cornerRadius: 4)
            VStack(alignment: .leading, spacing: 3) {
                Text(book.title)
                    .font(.body.weight(.semibold))
                    .lineLimit(2)
                if !book.displayAuthor.isEmpty {
                    Text(book.displayAuthor)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let status = book.statusLabel {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

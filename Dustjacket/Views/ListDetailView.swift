import SwiftUI

/// The books on one of the user's own lists.
struct ListDetailView: View {
    let title: String
    let subtitle: String?
    let books: [Book]

    var body: some View {
        Group {
            if books.isEmpty {
                ContentUnavailableView("Empty List", systemImage: "list.bullet", description: Text("This list has no books yet."))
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

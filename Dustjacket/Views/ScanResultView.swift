import SwiftUI

/// Shown as a sheet after a single scan. It names the scanned edition and records it as owned or wanted.
/// If the book is already in the library, its status and copies are shown first.
struct ScanResultView: View {
    let edition: Edition
    var onDone: () -> Void

    @ObservedObject private var libraryManager = LibraryManager.shared
    @State private var didRecord = false

    private var libraryBook: Book? {
        libraryManager.anyBook(withID: edition.bookId)
    }

    private var isOwned: Bool {
        libraryManager.isEditionOwned(bookId: edition.bookId, editionId: edition.id)
    }

    private var isWanted: Bool {
        libraryManager.isEditionWanted(bookId: edition.bookId, editionId: edition.id)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                BookCoverView(url: edition.coverURL, width: 120, height: 180, cornerRadius: 8)
                    .shadow(radius: 6, y: 3)
                    .accessibilityHidden(true)

                VStack(spacing: 6) {
                    Text(edition.bookTitle ?? edition.title ?? "Unknown Title")
                        .font(.system(.title3, design: .serif, weight: .bold))
                        .multilineTextAlignment(.center)

                    if !edition.authorNames.isEmpty {
                        Text(edition.authorNames.joined(separator: ", "))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }

                editionFacts

                libraryState

                VStack(spacing: 12) {
                    Button {
                        record(owned: true)
                    } label: {
                        Label(
                            isOwned ? "In Your Copies" : "I Own This Edition",
                            systemImage: isOwned ? "checkmark.circle.fill" : "checkmark.circle"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(isOwned || didRecord)

                    Button {
                        record(owned: false)
                    } label: {
                        Label(
                            isWanted ? "On Your Wishlist" : "Want This Edition",
                            systemImage: isWanted ? "heart.fill" : "heart"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(isWanted || isOwned || didRecord)

                    Button("Done", action: onDone)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                .padding(.horizontal)
            }
            .padding(.vertical, 24)
            .padding(.horizontal)
        }
    }

    private var editionFacts: some View {
        HStack(spacing: 14) {
            if let format = edition.format {
                Label(format.rawValue, systemImage: format.icon)
            }
            if let pages = edition.pageCount {
                Label("\(pages) pages", systemImage: "doc.text")
            }
            if let isbn = edition.displayISBN {
                Label(isbn, systemImage: "barcode")
                    .monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
    }

    @ViewBuilder
    private var libraryState: some View {
        if let libraryBook, libraryBook.userBookId != nil {
            VStack(spacing: 4) {
                Label(libraryBook.statusLabel ?? "In your library", systemImage: "books.vertical")
                    .font(.subheadline.weight(.medium))
                let copies = libraryManager.ownedEditions(for: edition.bookId).count
                Text(copies == 1 ? "1 copy in your collection" : "\(copies) copies in your collection")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        }

        if didRecord {
            Label("Saved to your Hardcover lists", systemImage: "checkmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
        }
    }

    /// Records the edition through the queue, so it works offline. Owned copies go to the Owned list, wants to the wishlist.
    private func record(owned: Bool) {
        let entry = EditionListEntry(edition: edition)
        let book = Book(from: edition)
        if owned {
            libraryManager.setEditionOwned(entry, owned: true, book: book)
        } else {
            libraryManager.setEditionWanted(entry, wanted: true, book: book)
        }
        didRecord = true
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            onDone()
        }
    }
}

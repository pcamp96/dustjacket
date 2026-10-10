import SwiftUI

/// Shows which formats of a book the user owns or wishes for, and toggles them.
/// Ownership is per edition. A format can only be added here when the book's selected edition has that format.
struct FormatCollectionView: View {
    let bookId: Int
    let book: Book?
    @ObservedObject var libraryManager: LibraryManager
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Your Collection")
                .font(.subheadline.bold())

            ForEach(OwnershipType.allCases) { ownership in
                VStack(alignment: .leading, spacing: 6) {
                    Text(ownership.rawValue)
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        ForEach(BookFormat.allCases) { format in
                            let isOn = isOn(ownership, format)

                            Button {
                                toggle(ownership, format)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: format.icon)
                                        .font(.system(size: 10))
                                    Text(format.rawValue)
                                        .font(.caption2)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(isOn
                                    ? AnyShapeStyle(formatColor(ownership).opacity(0.2))
                                    : AnyShapeStyle(.quaternary))
                                .foregroundStyle(isOn ? formatColor(ownership) : .secondary)
                                .clipShape(Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(isOn ? formatColor(ownership).opacity(0.5) : .clear, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(ownership.rawValue), \(format.rawValue)")
                            .accessibilityValue(isOn ? "On" : "Off")
                        }
                    }
                }
            }

            if let note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func entries(_ ownership: OwnershipType) -> [EditionListEntry] {
        switch ownership {
        case .owned: return libraryManager.ownedEditions(for: bookId)
        case .want: return libraryManager.wishedEditions(for: bookId)
        }
    }

    private func isOn(_ ownership: OwnershipType, _ format: BookFormat) -> Bool {
        entries(ownership).contains { $0.format == format }
    }

    private func toggle(_ ownership: OwnershipType, _ format: BookFormat) {
        let matching = entries(ownership).filter { $0.format == format }
        if !matching.isEmpty {
            for entry in matching {
                set(ownership, entry, present: false, book: nil)
            }
            note = nil
            return
        }

        // Only the book's selected edition can be added here. Other editions are chosen from book details.
        guard let book, let editionId = book.editionId,
              BookFormat.from(editionFormat: book.editionFormat) == format else {
            note = "Choose a \(format.rawValue.lowercased()) edition in book details to add it."
            return
        }
        let entry = EditionListEntry(
            bookId: bookId,
            editionId: editionId,
            format: format,
            editionFormat: book.editionFormat,
            pageCount: book.editionPageCount,
            audioSeconds: book.editionAudioSeconds,
            coverURL: book.coverURL
        )
        set(ownership, entry, present: true, book: book)
        note = nil
    }

    private func set(_ ownership: OwnershipType, _ entry: EditionListEntry, present: Bool, book: Book?) {
        switch ownership {
        case .owned:
            libraryManager.setEditionOwned(entry, owned: present, book: book)
        case .want:
            libraryManager.setEditionWanted(entry, wanted: present, book: book)
        }
    }

    private func formatColor(_ ownership: OwnershipType) -> Color {
        switch ownership {
        case .owned: return .green
        case .want: return .blue
        }
    }
}

import SwiftUI

struct ScanResultView: View {
    let edition: Edition
    let hardcoverService: HardcoverServiceProtocol
    var onDismiss: () -> Void

    @State private var isSaving = false
    @State private var saved = false
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                // Back button
                HStack {
                    Button {
                        onDismiss()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                            Text("Scan")
                        }
                        .font(.body)
                    }
                    Spacer()
                }
                .padding(.horizontal)

                // Book cover
                BookCoverView(
                    url: edition.coverURL,
                    width: 160,
                    height: 240,
                    cornerRadius: 10
                )
                .shadow(radius: 8, y: 4)

                // Book info
                VStack(spacing: 6) {
                    Text(edition.bookTitle ?? edition.title ?? "Unknown Title")
                        .font(.system(.title3, design: .serif, weight: .bold))
                        .multilineTextAlignment(.center)

                    if !edition.authorNames.isEmpty {
                        Text(edition.authorNames.joined(separator: ", "))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                // Edition details
                HStack(spacing: 16) {
                    if let format = edition.format {
                        Label(format.rawValue, systemImage: format.icon)
                            .font(.caption)
                    }
                    if let isbn = edition.isbn13 {
                        Label(isbn, systemImage: "barcode")
                            .font(.caption)
                    }
                    if let pages = edition.pageCount {
                        Label("\(pages) pages", systemImage: "doc.text")
                            .font(.caption)
                    }
                }
                .foregroundStyle(.secondary)

                // Series badge
                if let seriesName = edition.seriesName {
                    HStack(spacing: 4) {
                        Image(systemName: "books.vertical")
                        Text(seriesName)
                        if let pos = edition.seriesPosition {
                            Text("#\(pos, specifier: "%.0f")")
                                .fontWeight(.bold)
                        }
                    }
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.quaternary)
                    .clipShape(Capsule())
                }

                Divider()
                    .padding(.horizontal)

                // Ownership choice for the scanned edition
                VStack(spacing: 12) {
                    Button {
                        Task { await save(.owned) }
                    } label: {
                        Label(saved ? "Added as owned" : "I own this edition", systemImage: "checkmark.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSaving || saved)

                    Button {
                        Task { await save(.want) }
                    } label: {
                        Label("Want this edition", systemImage: "heart")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isSaving || saved)

                    Button("Cancel") {
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(.vertical)
        }
    }

    /// Records the scanned edition as owned or wanted. Queued, so it works offline.
    private func save(_ ownership: OwnershipType) async {
        isSaving = true
        errorMessage = nil

        let entry = EditionListEntry(edition: edition)
        let book = Book(from: edition)
        switch ownership {
        case .owned:
            LibraryManager.shared.setEditionOwned(entry, owned: true, book: book)
        case .want:
            LibraryManager.shared.setEditionWanted(entry, wanted: true, book: book)
        }

        saved = true
        isSaving = false

        // Auto-dismiss after a moment
        try? await Task.sleep(for: .seconds(1.5))
        onDismiss()
    }
}

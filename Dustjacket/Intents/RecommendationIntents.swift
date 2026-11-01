import AppIntents
import Foundation

/// "Would I like this?" by voice or Shortcuts: finds the book on Hardcover and answers from the user's taste.
struct WouldILikeBookIntent: AppIntent {
    static let title: LocalizedStringResource = "Would I Like This Book?"
    static let description = IntentDescription("Checks a book against your Dustjacket library, ratings and reviews.")

    @Parameter(title: "Book title", requestValueDialog: "Which book?")
    var bookTitle: String

    static var parameterSummary: some ParameterSummary {
        Summary("Would I like \(\.$bookTitle)?")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try IntentRuntime.prepare()
        let query = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw DustjacketIntentError.bookNotFound }

        let results = try await AppEnvironment.shared.hardcoverService.searchBooks(query: query, page: 1, perPage: 5)
        let best = results
            .compactMap { result -> (HardcoverSearchResult, Double)? in
                guard result.id != nil, let title = result.title else { return nil }
                return (result, TitleMatching.titleSimilarity(query, title))
            }
            .max { $0.1 < $1.1 }
        guard let best, best.1 >= 0.5, let bookId = best.0.id else { throw DustjacketIntentError.bookNotFound }

        let taste = TasteManager.shared
        let (verdict, book, _) = try await taste.verdict(forBookId: bookId)
        let explanation = await taste.explanation(for: verdict, book: book)
        let byline = book.authors.first.map { " by \($0)" } ?? ""
        let headline = verdict.relation?.message ?? "\(verdict.tier.title)."
        return .result(dialog: "\(book.title)\(byline): \(headline) \(explanation.reasoning)")
    }
}

/// Opens the shelf scan in the app.
struct ScanShelfIntent: AppIntent {
    static let title: LocalizedStringResource = "Scan a Bookshelf"
    static let description = IntentDescription("Opens Dustjacket's shelf scan to find wishlist books and good fits on a shelf.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        try IntentRuntime.prepare()
        AppRouter.shared.requestShelfScan()
        return .result()
    }
}

/// Opens the shelf scan to add the books on one of the user's own shelves to their copies.
struct AddShelfIntent: AppIntent {
    static let title: LocalizedStringResource = "Add a Bookshelf to My Copies"
    static let description = IntentDescription("Opens Dustjacket to photograph one of your bookshelves and add its books to your copies.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        try IntentRuntime.prepare()
        AppRouter.shared.requestShelfScan(purpose: .addToLibrary)
        return .result()
    }
}

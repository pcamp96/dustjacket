import AppIntents
import Foundation

/// Records how many pages the user has read, through the reading lifecycle: the book becomes Currently Reading
/// if needed (Hardcover opens the read) and the progress goes to the open read.
struct UpdateProgressIntent: AppIntent {
    static let title: LocalizedStringResource = "Update Reading Progress"
    static let description = IntentDescription("Records the page you have reached in a book in your Dustjacket library.")

    @Parameter(title: "Book")
    var book: BookEntity

    @Parameter(title: "Page", inclusiveRange: (0, 100_000))
    var page: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Update \(\.$book) to page \(\.$page)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let current = try IntentRuntime.libraryBook(id: book.id)
        // Audiobooks record listening time, not pages. A page number here would land in progress_pages
        // of the listening read and leave the listening progress unchanged.
        guard !current.isAudiobook else { throw DustjacketIntentError.audiobookNeedsTime }
        try ReadingIntentValidation.validatePages(page, totalPages: current.effectivePageCount)
        try ReadingProgressManager.shared.updateProgress(book: current, update: .pages(page))
        await IntentRuntime.drainQueue()
        return .result(dialog: "Updated \(current.title) to page \(page).\(IntentRuntime.syncNote)")
    }
}

/// Marks a library book as finished: status Read only. Hardcover finishes the open read itself.
struct MarkAsFinishedIntent: AppIntent {
    static let title: LocalizedStringResource = "Mark Book as Finished"
    static let description = IntentDescription("Marks a book in your Dustjacket library as finished today.")

    @Parameter(title: "Book")
    var book: BookEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Mark \(\.$book) as finished")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let current = try IntentRuntime.libraryBook(id: book.id)
        ReadingProgressManager.shared.finish(book: current)
        await IntentRuntime.drainQueue()
        return .result(dialog: "\(current.title) is marked as finished.\(IntentRuntime.syncNote)")
    }
}

/// Opens a book's detail page in the app.
struct OpenBookIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Book"
    static let description = IntentDescription("Opens a book from your Dustjacket library.")

    @Parameter(title: "Book")
    var target: BookEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = try IntentRuntime.libraryBook(id: target.id)
        AppRouter.shared.openBook(id: target.id)
        return .result()
    }
}

/// Opens the scanner in the app.
struct ScanBookIntent: AppIntent {
    static let title: LocalizedStringResource = "Scan a Book"
    static let description = IntentDescription("Opens the Dustjacket barcode scanner.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        try IntentRuntime.prepare()
        AppRouter.shared.requestScanner()
        return .result()
    }
}

/// Phrases for Siri and Shortcuts. The system offers these without any setup.
struct DustjacketShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: UpdateProgressIntent(),
            phrases: [
                "Update my progress on \(\.$book) in \(.applicationName)",
                "Log my reading in \(.applicationName)"
            ],
            shortTitle: "Update Progress",
            systemImageName: "book"
        )
        AppShortcut(
            intent: MarkAsFinishedIntent(),
            phrases: [
                "Mark \(\.$book) as finished in \(.applicationName)",
                "Finish \(\.$book) in \(.applicationName)"
            ],
            shortTitle: "Mark as Finished",
            systemImageName: "checkmark.circle"
        )
        AppShortcut(
            intent: ScanBookIntent(),
            phrases: [
                "Scan a book in \(.applicationName)",
                "Scan a barcode in \(.applicationName)"
            ],
            shortTitle: "Scan a Book",
            systemImageName: "barcode.viewfinder"
        )
        AppShortcut(
            intent: WouldILikeBookIntent(),
            phrases: [
                "Would I like a book in \(.applicationName)",
                "Check a book with \(.applicationName)"
            ],
            shortTitle: "Would I Like It?",
            systemImageName: "heart.text.square"
        )
        AppShortcut(
            intent: ScanShelfIntent(),
            phrases: [
                "Scan a shelf in \(.applicationName)",
                "Scan a bookshelf in \(.applicationName)"
            ],
            shortTitle: "Scan a Shelf",
            systemImageName: "books.vertical"
        )
        AppShortcut(
            intent: OpenBookIntent(),
            phrases: [
                "Open \(\.$target) in \(.applicationName)"
            ],
            shortTitle: "Open Book",
            systemImageName: "books.vertical"
        )
    }
}

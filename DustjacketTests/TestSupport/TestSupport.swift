import Foundation
import SwiftData
@testable import Dustjacket

final class RecordingGraphQLClient: GraphQLClientProtocol, @unchecked Sendable {
    var lastQuery: String?
    var lastVariables: [String: Any]?
    var lastResponseKeyPath: String?
    var nextError: Error?
    var nextResult: Any

    init(nextResult: Any) {
        self.nextResult = nextResult
    }

    func execute<T: Decodable>(
        query: String,
        variables: [String: Any]?,
        responseKeyPath: String,
        responseType: T.Type
    ) async throws -> T {
        lastQuery = query
        lastVariables = variables
        lastResponseKeyPath = responseKeyPath

        if let nextError {
            throw nextError
        }

        guard let typedResult = nextResult as? T else {
            fatalError("Unexpected result type: \(T.self)")
        }

        return typedResult
    }
}

final class TestHardcoverService: HardcoverServiceProtocol, @unchecked Sendable {
    var validateTokenResult = makeUser()
    var searchBooksResult: [HardcoverSearchResult] = []
    var editionByISBNResult: [HardcoverEdition] = []
    var userListsResults: [[HardcoverList]] = []
    var userBooksResult: [HardcoverUserBook] = []
    var allUserBooksResult: [HardcoverUserBook] = []
    var userBookDetailResult: HardcoverUserBook?
    var createdLists: [HardcoverList] = []
    var trendingResult: [HardcoverTrendingBook] = []
    var insertUserBookResult = makeUserBook()
    var updateUserBookResult = makeUserBook()
    var goalsResult: [HardcoverGoal] = []
    var insertGoalResult = 1
    var insertReadResult = 1
    var editionsByBookResult: [HardcoverEdition] = []
    var bookDetailsResult: Book?
    var upsertBookByISBNResult = ISBNImportSubmissionResult(bookId: nil, editionId: nil, edition: nil, errors: [])
    var ownedListEntriesResult: [HardcoverListBook] = []
    var wishlistEntriesResult: [HardcoverListBook] = []
    var markEditionOwnedResult = 500
    var wishlistListIdResult = 900
    var addEditionToListResult = 700
    var publicListsResult: [HardcoverPublicList] = []
    var publicListDetailResult: HardcoverPublicList?

    var addBookToListError: Error?
    var removeBookFromListError: Error?
    var insertUserBookError: Error?
    var updateUserBookError: Error?
    var deleteUserBookError: Error?
    var insertReadError: Error?
    var updateReviewError: Error?
    var insertJournalError: Error?
    var markEditionOwnedError: Error?

    var addBookToListCalls: [(bookId: Int, listId: Int)] = []
    var editionByISBNCalls: [String] = []
    var removeBookFromListCalls: [Int] = []
    var insertUserBookCalls: [(bookId: Int, statusId: Int)] = []
    var updateUserBookCalls: [(id: Int, statusId: Int?, rating: Double?, editionId: Int?)] = []
    var deleteUserBookCalls: [Int] = []
    var insertReadCalls: [(userBookId: Int, read: HardcoverReadInput)] = []
    var updateReadCalls: [(id: Int, read: HardcoverReadInput)] = []
    var deleteReadCalls: [Int] = []
    var updateReviewCalls: [(id: Int, reviewText: String, hasSpoilers: Bool)] = []
    var insertJournalCalls: [(bookId: Int, event: String, entry: String?, privacySettingId: Int)] = []
    var markEditionOwnedCalls: [Int] = []
    var addEditionToListCalls: [(bookId: Int, editionId: Int?, listId: Int)] = []

    func validateToken() async throws -> HardcoverUser {
        validateTokenResult
    }

    func searchBooks(query: String, page: Int, perPage: Int) async throws -> [HardcoverSearchResult] {
        searchBooksResult
    }

    func getEditionByISBN(_ isbn: String) async throws -> [HardcoverEdition] {
        editionByISBNCalls.append(isbn)
        return editionByISBNResult
    }

    var userListsError: Error?
    func getUserLists() async throws -> [HardcoverList] {
        if let userListsError { throw userListsError }
        if !userListsResults.isEmpty {
            return userListsResults.removeFirst()
        }
        return []
    }

    func getUserBooks(statusId: Int?, limit: Int, offset: Int) async throws -> [HardcoverUserBook] {
        userBooksResult
    }

    var fetchAllUserBooksCalls = 0
    /// Holds each library load open this long, to test loads that overlap.
    var fetchAllUserBooksDelay: Duration?
    func fetchAllUserBooks(pageSize: Int) async throws -> [HardcoverUserBook] {
        fetchAllUserBooksCalls += 1
        if let fetchAllUserBooksDelay { try? await Task.sleep(for: fetchAllUserBooksDelay) }
        return allUserBooksResult
    }

    /// Detail results by book id. Falls back to `userBookDetailResult`.
    var userBookDetailByBookId: [Int: HardcoverUserBook] = [:]
    var fetchUserBookDetailCalls: [Int] = []
    /// Makes detail reads fail, as when the device is offline.
    var fetchUserBookDetailError: Error?
    /// Detail results returned once each, in order, before the fixed results. Simulates Hardcover's read lag.
    var userBookDetailSequence: [HardcoverUserBook?] = []
    func fetchUserBookDetail(bookId: Int) async throws -> HardcoverUserBook? {
        fetchUserBookDetailCalls.append(bookId)
        if let fetchUserBookDetailError { throw fetchUserBookDetailError }
        if !userBookDetailSequence.isEmpty { return userBookDetailSequence.removeFirst() }
        return userBookDetailByBookId[bookId] ?? userBookDetailResult
    }

    func createList(name: String) async throws -> HardcoverList {
        if !createdLists.isEmpty {
            return createdLists.removeFirst()
        }
        return makeList(id: Int.random(in: 1000...9999), name: name)
    }

    func addBookToList(bookId: Int, listId: Int) async throws {
        addBookToListCalls.append((bookId, listId))
        if let addBookToListError {
            throw addBookToListError
        }
    }

    func addEditionToList(bookId: Int, editionId: Int?, listId: Int) async throws -> Int {
        addEditionToListCalls.append((bookId, editionId, listId))
        if let addBookToListError {
            throw addBookToListError
        }
        return addEditionToListResult
    }

    /// Holds each list-row removal open this long, to test changes made while it runs.
    var removeBookFromListDelay: Duration?
    func removeBookFromList(listBookId: Int) async throws {
        removeBookFromListCalls.append(listBookId)
        if let removeBookFromListDelay { try? await Task.sleep(for: removeBookFromListDelay) }
        if let removeBookFromListError {
            throw removeBookFromListError
        }
    }

    func fetchOwnedListEntries() async throws -> [HardcoverListBook] {
        ownedListEntriesResult
    }

    func fetchWishlistEntries() async throws -> [HardcoverListBook] {
        wishlistEntriesResult
    }

    func markEditionOwned(editionId: Int) async throws -> Int {
        markEditionOwnedCalls.append(editionId)
        if let markEditionOwnedError {
            throw markEditionOwnedError
        }
        return markEditionOwnedResult
    }

    func findOrCreateWishlistListId() async throws -> Int {
        wishlistListIdResult
    }

    func ownedListRowId(editionId: Int) async throws -> Int? {
        ownedListEntriesResult.first { $0.edition_id == editionId }?.id
    }

    func wishlistRowId(bookId: Int, editionId: Int) async throws -> Int? {
        wishlistEntriesResult.first { $0.book_id == bookId && $0.edition_id == editionId }?.id
    }

    var resetSessionCachesCalls = 0
    func resetSessionCaches() {
        resetSessionCachesCalls += 1
    }

    var deleteListCalls: [Int] = []
    var deleteListError: Error?
    var onDeleteList: (@MainActor () -> Void)?
    func deleteList(id: Int) async throws {
        deleteListCalls.append(id)
        await onDeleteList?()
        if let deleteListError { throw deleteListError }
    }

    func getPublicLists(featuredOnly: Bool, limit: Int, offset: Int) async throws -> [HardcoverPublicList] {
        publicListsResult
    }

    var seriesVolumesResult: [HardcoverSeriesVolume] = []

    func getSeriesVolumes(seriesId: Int, limit: Int) async throws -> [HardcoverSeriesVolume] {
        seriesVolumesResult
    }

    func getPublicListDetail(listId: Int, limit: Int, offset: Int) async throws -> HardcoverPublicList? {
        publicListDetailResult
    }

    func getTrendingBooks(from: String, to: String, limit: Int, offset: Int) async throws -> [HardcoverTrendingBook] {
        trendingResult
    }

    var finishedReadsResult: [HardcoverFinishedUserBook] = []

    func getFinishedReads(since: String) async throws -> [HardcoverFinishedUserBook] {
        finishedReadsResult
    }

    var bookDescriptionResult: String?
    var bookRatingResult: Double?
    var bookRatingsCountResult: Int?

    func getBookSynopsis(bookId: Int) async throws -> BookSynopsis {
        BookSynopsis(text: bookDescriptionResult, rating: bookRatingResult, ratingsCount: bookRatingsCountResult)
    }

    func getBookDetails(bookId: Int) async throws -> Book {
        if let bookDetailsResult {
            return bookDetailsResult
        }
        return Book(from: makeBookModel(id: bookId))
    }

    func upsertBookByISBN(_ isbn: String) async throws -> ISBNImportSubmissionResult {
        upsertBookByISBNResult
    }

    /// Holds each insert open this long, to test writes that are in flight.
    var insertUserBookDelay: Duration?
    func insertUserBook(bookId: Int, statusId: Int, editionId: Int?) async throws -> HardcoverUserBook {
        insertUserBookCalls.append((bookId, statusId))
        if let insertUserBookDelay { try? await Task.sleep(for: insertUserBookDelay) }
        if let insertUserBookError {
            throw insertUserBookError
        }
        return insertUserBookResult
    }

    func updateUserBook(id: Int, statusId: Int?, rating: Double?, editionId: Int?) async throws -> HardcoverUserBook {
        updateUserBookCalls.append((id, statusId, rating, editionId))
        if let updateUserBookError {
            throw updateUserBookError
        }
        return updateUserBookResult
    }

    var updatePrivacyCalls: [(id: Int, privacySettingId: Int?, privateNotes: String?)] = []
    var updatePrivacyError: Error?
    func updateUserBookPrivacy(id: Int, privacySettingId: Int?, privateNotes: String?) async throws {
        updatePrivacyCalls.append((id, privacySettingId, privateNotes))
        if let updatePrivacyError { throw updatePrivacyError }
    }

    func deleteUserBook(id: Int) async throws {
        deleteUserBookCalls.append(id)
        if let deleteUserBookError {
            throw deleteUserBookError
        }
    }

    var getUserGoalsCalls = 0
    func getUserGoals() async throws -> [HardcoverGoal] {
        getUserGoalsCalls += 1
        return goalsResult
    }

    var insertGoalCalls: [String] = []
    func insertGoal(metric: String, goal: Int, startDate: String, endDate: String, description: String) async throws -> Int {
        insertGoalCalls.append(metric)
        return insertGoalResult
    }

    var deleteGoalCalls: [Int] = []
    func deleteGoal(id: Int) async throws {
        deleteGoalCalls.append(id)
    }

    func insertUserBookRead(userBookId: Int, read: HardcoverReadInput) async throws -> Int {
        insertReadCalls.append((userBookId, read))
        if let insertReadError {
            throw insertReadError
        }
        return insertReadResult
    }

    func updateUserBookRead(id: Int, read: HardcoverReadInput) async throws {
        updateReadCalls.append((id, read))
        if let insertReadError {
            throw insertReadError
        }
    }

    func deleteUserBookRead(id: Int) async throws {
        deleteReadCalls.append(id)
        if let insertReadError {
            throw insertReadError
        }
    }

    func updateUserBookReview(id: Int, reviewText: String, hasSpoilers: Bool) async throws {
        updateReviewCalls.append((id, reviewText, hasSpoilers))
        if let updateReviewError {
            throw updateReviewError
        }
    }

    var insertJournalDelay: Duration?
    func insertReadingJournal(bookId: Int, event: String, entry: String?, privacySettingId: Int) async throws -> Int {
        insertJournalCalls.append((bookId, event, entry, privacySettingId))
        if let insertJournalDelay { try? await Task.sleep(for: insertJournalDelay) }
        if let insertJournalError {
            throw insertJournalError
        }
        return 1
    }

    func getEditionsByBookId(_ bookId: Int) async throws -> [HardcoverEdition] {
        editionsByBookResult
    }
}

@MainActor
func makeInMemoryModelContainer() throws -> ModelContainer {
    let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(
        for: CachedBook.self,
        CachedEdition.self,
        CachedListEdition.self,
        PendingMutation.self,
        PendingEditionImportRecord.self,
        configurations: configuration
    )
}

@MainActor
func resetSharedState() {
    LibraryManager.shared.resetState(clearConfiguration: true)
    MutationQueue.shared.resetState(clearConfiguration: true)
    // Tests decide connectivity themselves rather than depending on the simulator's network.
    MutationQueue.shared.connectivityCheck = { true }
    // Hardcover's read lag is simulated by the scripted service, so the look-ups for its read do not wait.
    MutationQueue.shared.openReadLookupDelays = [0, 0]
    SyncManager.shared.resetState()
    DJListMigrationManager.shared.reset()
    GoalManager.shared.resetState(clearConfiguration: true)
    ActivityManager.shared.resetState(clearConfiguration: true)
    // The queue reads this flag when it is configured; a test that ended the session must not pause the next.
    SessionReauthentication.clearFlag()
}

func makeUser(id: Int = 1, username: String = "reader") -> HardcoverUser {
    HardcoverUser(
        id: id,
        username: username,
        bio: nil,
        books_count: 10,
        followers_count: 2,
        followed_users_count: 3,
        cached_image: nil,
        created_at: nil
    )
}

func makeBookModel(id: Int = 1, title: String = "Book") -> HardcoverBook {
    HardcoverBook(
        id: id,
        title: title,
        slug: "book-\(id)",
        pages: 320,
        image: HardcoverImage(url: nil),
        cached_contributors: nil,
        contributions: nil,
        book_series: nil
    )
}

func makeUserBook(
    id: Int = 1,
    bookId: Int = 1,
    title: String = "Book",
    reads: [HardcoverUserBookRead]? = nil,
    status: Int = 2
) -> HardcoverUserBook {
    HardcoverUserBook(
        id: id,
        status_id: status,
        rating: nil,
        created_at: nil,
        edition_id: nil,
        edition: nil,
        user_book_reads: reads,
        book: makeBookModel(id: bookId, title: title)
    )
}

func makeRead(id: Int, finished: String?) -> HardcoverUserBookRead {
    HardcoverUserBookRead(
        id: id,
        progress: nil,
        progress_pages: nil,
        progress_seconds: nil,
        started_at: "2026-10-01",
        finished_at: finished
    )
}

/// `booksCount` is the list's own count. Without it, the count matches `listBooks`.
func makeList(id: Int, name: String, listBooks: [HardcoverListBook]? = nil, booksCount: Int?? = nil) -> HardcoverList {
    HardcoverList(
        id: id,
        name: name,
        slug: name.lowercased().replacingOccurrences(of: " ", with: "-"),
        description: nil,
        books_count: booksCount ?? listBooks?.count,
        list_books: listBooks
    )
}

func makeListBook(id: Int?, bookId: Int, title: String = "Book") -> HardcoverListBook {
    HardcoverListBook(
        id: id,
        book_id: bookId,
        book: makeBookModel(id: bookId, title: title)
    )
}

func makeEdition(
    id: Int = 10,
    bookId: Int = 1,
    title: String = "Edition",
    bookTitle: String = "Book",
    isbn13: String? = "9780306406157"
) -> HardcoverEdition {
    HardcoverEdition(
        id: id,
        title: title,
        isbn_13: isbn13,
        isbn_10: nil,
        edition_format: "Hardcover",
        pages: 320,
        release_date: nil,
        image: HardcoverImage(url: nil),
        book: HardcoverBook(
            id: bookId,
            title: bookTitle,
            slug: "book-\(bookId)",
            pages: 320,
            image: HardcoverImage(url: nil),
            cached_contributors: nil,
            contributions: nil,
            book_series: nil
        )
    )
}

/// A row of the Owned list or the wishlist, with its edition.
func makeListRow(
    id: Int? = 1000,
    bookId: Int,
    editionId: Int?,
    editionFormat: String? = "Hardcover",
    title: String = "Book"
) -> HardcoverListBook {
    HardcoverListBook(
        id: id,
        book_id: bookId,
        book: makeBookModel(id: bookId, title: title),
        edition_id: editionId,
        edition: editionId.map { editionId in
            HardcoverEdition(
                id: editionId,
                title: nil,
                isbn_13: nil,
                isbn_10: nil,
                edition_format: editionFormat,
                pages: 300,
                release_date: nil,
                image: nil,
                book: nil
            )
        }
    )
}

/// Waits until `condition` holds, or about two seconds pass.
@MainActor
func waitUntil(_ condition: () -> Bool) async {
    var attempts = 0
    while !condition() && attempts < 100 {
        attempts += 1
        try? await Task.sleep(for: .milliseconds(20))
    }
}

/// Waits for a queue run that is still in flight (it sleeps between writes), so that no run
/// outlives the container its context came from.
@MainActor
func waitForQueueToSettle() async {
    var attempts = 0
    while MutationQueue.shared.isProcessing && attempts < 500 {
        attempts += 1
        try? await Task.sleep(for: .milliseconds(20))
    }
}

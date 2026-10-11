import Foundation

// MARK: - Protocol

protocol HardcoverServiceProtocol: Sendable {
    // Account
    func validateToken() async throws -> HardcoverUser

    // Search and books
    func searchBooks(query: String, page: Int, perPage: Int) async throws -> [HardcoverSearchResult]
    func getBookDetails(bookId: Int) async throws -> Book
    /// The book's description (synopsis), or nil when Hardcover has none.
    func getBookSynopsis(bookId: Int) async throws -> BookSynopsis
    func getEditionByISBN(_ isbn: String) async throws -> [HardcoverEdition]
    func upsertBookByISBN(_ isbn: String) async throws -> ISBNImportSubmissionResult
    func getEditionsByBookId(_ bookId: Int) async throws -> [HardcoverEdition]
    func getTrendingBooks(from: String, to: String, limit: Int, offset: Int) async throws -> [HardcoverTrendingBook]
    /// The signed-in user's reads finished on or after `since` (yyyy-MM-dd), grouped by library entry.
    func getFinishedReads(since: String) async throws -> [HardcoverFinishedUserBook]

    // Library (user_books)
    func getUserBooks(statusId: Int?, limit: Int, offset: Int) async throws -> [HardcoverUserBook]
    func fetchAllUserBooks(pageSize: Int) async throws -> [HardcoverUserBook]
    /// The library and both edition lists for a full load, in as few requests as possible.
    func fetchLibrarySnapshot(pageSize: Int) async throws -> LibrarySnapshot
    func fetchUserBookDetail(bookId: Int) async throws -> HardcoverUserBook?
    func insertUserBook(bookId: Int, statusId: Int, editionId: Int?) async throws -> HardcoverUserBook
    func updateUserBook(id: Int, statusId: Int?, rating: Double?, editionId: Int?) async throws -> HardcoverUserBook
    func updateUserBookPrivacy(id: Int, privacySettingId: Int?, privateNotes: String?) async throws
    func deleteUserBook(id: Int) async throws

    // Reading lifecycle (user_book_reads)
    func insertUserBookRead(userBookId: Int, read: HardcoverReadInput) async throws -> Int
    func updateUserBookRead(id: Int, read: HardcoverReadInput) async throws
    func deleteUserBookRead(id: Int) async throws

    // Reviews and journal
    func updateUserBookReview(id: Int, reviewText: String, hasSpoilers: Bool) async throws
    func insertReadingJournal(bookId: Int, event: String, entry: String?, privacySettingId: Int) async throws -> Int

    // Ownership and wishlist
    func fetchOwnedListEntries() async throws -> [HardcoverListBook]
    func fetchWishlistEntries() async throws -> [HardcoverListBook]
    /// The Owned-list row for one edition on Hardcover, or nil.
    func ownedListRowId(editionId: Int) async throws -> Int?
    /// The wishlist row for one edition of a book on Hardcover, or nil.
    func wishlistRowId(bookId: Int, editionId: Int) async throws -> Int?
    func markEditionOwned(editionId: Int) async throws -> Int
    func removeBookFromList(listBookId: Int) async throws
    func findOrCreateWishlistListId() async throws -> Int
    func addEditionToList(bookId: Int, editionId: Int?, listId: Int) async throws -> Int
    func addBookToList(bookId: Int, listId: Int) async throws

    // Lists
    func getUserLists() async throws -> [HardcoverList]
    func createList(name: String) async throws -> HardcoverList
    func deleteList(id: Int) async throws
    func getPublicLists(featuredOnly: Bool, limit: Int, offset: Int) async throws -> [HardcoverPublicList]
    func getPublicListDetail(listId: Int, limit: Int, offset: Int) async throws -> HardcoverPublicList?

    // Series
    func getSeriesVolumes(seriesId: Int, limit: Int) async throws -> [HardcoverSeriesVolume]

    // Goals
    func getUserGoals() async throws -> [HardcoverGoal]
    func insertGoal(metric: String, goal: Int, startDate: String, endDate: String, description: String) async throws -> Int
    func deleteGoal(id: Int) async throws

    // Session
    /// Forgets anything cached for the signed-in account (the wishlist id). Called at sign-out.
    func resetSessionCaches()
}

/// The synopsis and community rating shown on the book detail screen.
struct BookSynopsis: Equatable, Sendable {
    var text: String?
    /// Hardcover's average rating, out of 5, or nil when nobody has rated the book.
    var rating: Double?
    var ratingsCount: Int?
}

// MARK: - Server checks before non-idempotent writes

extension HardcoverServiceProtocol {
    /// The Owned-list row for an edition on Hardcover, or nil. Reads the server, not local state,
    /// because `edition_owned` can toggle and local state may be stale.
    func serverOwnedListBookId(editionId: Int) async throws -> Int? {
        try await ownedListRowId(editionId: editionId)
    }

    /// The wishlist row for a specific edition on Hardcover, or nil.
    func serverWishlistRowId(bookId: Int, editionId: Int) async throws -> Int? {
        try await wishlistRowId(bookId: bookId, editionId: editionId)
    }
}

// MARK: - Shared selections

/// Field selections reused across queries, so every query asks for the same shape.
enum HardcoverSelections {
    static let book = """
    id
    title
    slug
    pages
    image { url }
    cached_contributors
    contributions { author { id name } }
    book_series { series { id name } position }
    """

    static let edition = """
    id
    title
    isbn_13
    isbn_10
    edition_format
    physical_format
    pages
    audio_seconds
    users_count
    release_year
    release_date
    reading_format_id
    reading_format { id format }
    publisher { name }
    language { code2 code3 language }
    image { url }
    """

    /// Fields for a library row, with the latest read for progress display.
    static let libraryUserBook = """
    id
    status_id
    rating
    created_at
    date_added
    edition_id
    edition { \(edition) }
    owned
    owned_copies
    privacy_setting_id
    read_count
    first_started_reading_date
    last_read_date
    user_book_reads(order_by: { id: desc }, limit: 1) {
        id
        edition_id
        progress
        progress_pages
        progress_seconds
        started_at
        finished_at
    }
    open_reads: user_book_reads(where: { finished_at: { _is_null: true } }, order_by: { id: desc }, limit: 1) {
        id
        edition_id
        progress
        progress_pages
        progress_seconds
        started_at
        finished_at
    }
    book { \(book) }
    """

    /// Book fields plus the synopsis. Used by the book detail screen only, so library pages stay small.
    static let bookWithDescription = """
    \(book)
    description
    rating
    ratings_count
    """

    /// Fields for the book detail screen: review, journal, notes, ownership and every read.
    static let userBookDetail = """
    id
    status_id
    rating
    created_at
    date_added
    edition_id
    edition { \(edition) }
    owned
    owned_copies
    privacy_setting_id
    private_notes
    review_raw
    review_has_spoilers
    reviewed_at
    review_slate
    read_count
    first_started_reading_date
    last_read_date
    user_book_reads(order_by: { id: desc }) {
        id
        edition_id
        started_at
        finished_at
        progress
        progress_pages
        progress_seconds
    }
    reading_journals(order_by: { created_at: desc }) {
        id
        event
        entry
        created_at
        privacy_setting_id
        edition_id
    }
    book { \(book) }
    """
}

// MARK: - Implementation

final class HardcoverService: HardcoverServiceProtocol, @unchecked Sendable {
    /// Name of the private list that holds specific editions the user wants but does not own.
    static let wishlistName = "Dustjacket Wishlist"
    static let wishlistPrivacySettingId = 3

    let client: GraphQLClientProtocol
    private let wishlistLock = NSLock()
    private var cachedWishlistListId: Int?
    /// A lookup or creation in flight. Concurrent callers (the queue and the migration) share it, so
    /// only one wishlist is ever created.
    private var wishlistTask: Task<Int, Error>?

    init(client: GraphQLClientProtocol) {
        self.client = client
    }

    // MARK: - Account

    func validateToken() async throws -> HardcoverUser {
        let query = """
        {
            me {
                id
                username
                bio
                books_count
                followers_count
                followed_users_count
                cached_image
                created_at
            }
        }
        """
        let users: [HardcoverUser] = try await client.execute(
            query: query,
            variables: nil,
            responseKeyPath: "me",
            responseType: [HardcoverUser].self
        )
        guard let user = users.first else {
            throw GraphQLClientError.noData
        }
        return user
    }

    // MARK: - Search

    func searchBooks(query searchQuery: String, page: Int = 1, perPage: Int = 10) async throws -> [HardcoverSearchResult] {
        let query = """
        query SearchBooks($query: String!, $page: Int, $perPage: Int) {
            search(query: $query, query_type: "books", per_page: $perPage, page: $page) {
                results
            }
        }
        """
        let response: HardcoverSearchResponse = try await client.execute(
            query: query,
            variables: [
                "query": searchQuery,
                "page": page,
                "perPage": perPage
            ],
            responseKeyPath: "search",
            responseType: HardcoverSearchResponse.self
        )
        return response.results.hits?.map { HardcoverSearchResult(from: $0.document) } ?? []
    }

    // MARK: - Books and editions

    /// The user's own copy when the book is in the library, otherwise the catalogue record. Sequential, so a
    /// library book costs one request instead of two.
    func getBookDetails(bookId: Int) async throws -> Book {
        if let existingUserBook = try await fetchUserBookDetail(bookId: bookId) {
            return Book(from: existingUserBook)
        }
        return Book(from: try await getBookById(bookId))
    }

    func getEditionByISBN(_ isbn: String) async throws -> [HardcoverEdition] {
        let query = """
        query EditionByISBN($isbn: String!) {
            editions(where: { _or: [{ isbn_13: { _eq: $isbn } }, { isbn_10: { _eq: $isbn } }] }) {
                \(HardcoverSelections.edition)
                book { \(HardcoverSelections.book) }
            }
        }
        """
        return try await client.execute(
            query: query,
            variables: ["isbn": isbn],
            responseKeyPath: "editions",
            responseType: [HardcoverEdition].self
        )
    }

    func upsertBookByISBN(_ isbn: String) async throws -> ISBNImportSubmissionResult {
        let platformId = try await getISBNPlatformId(for: isbn)
        let query = """
        mutation UpsertBookByISBN($book: CreateBookFromPlatformInput!) {
            upsert_book(book: $book) {
                id
                edition_id
                errors
                book {
                    id
                    title
                    slug
                    pages
                    image {
                        url
                    }
                    cached_contributors
                    contributions {
                        author {
                            id
                            name
                        }
                    }
                    book_series {
                        series {
                            id
                            name
                        }
                        position
                    }
                }
                edition {
                    id
                    title
                    isbn_13
                    isbn_10
                    edition_format
                    pages
                    release_date
                    image {
                        url
                    }
                    book {
                        id
                        title
                        slug
                        pages
                        image {
                            url
                        }
                        cached_contributors
                        contributions {
                            author {
                                id
                                name
                            }
                        }
                        book_series {
                            series {
                                id
                                name
                            }
                            position
                        }
                    }
                }
            }
        }
        """

        let response: HardcoverUpsertBookResponse = try await client.execute(
            query: query,
            variables: [
                "book": [
                    "external_id": isbn,
                    "platform_id": platformId
                ]
            ],
            responseKeyPath: "upsert_book",
            responseType: HardcoverUpsertBookResponse.self
        )

        return ISBNImportSubmissionResult(
            bookId: response.book?.id ?? response.id,
            editionId: response.edition_id ?? response.edition?.id,
            edition: response.edition.map(Edition.init(from:)),
            errors: response.errors ?? []
        )
    }

    func getEditionsByBookId(_ bookId: Int) async throws -> [HardcoverEdition] {
        let query = """
        query EditionsByBook($bookId: Int!) {
            editions(where: { book_id: { _eq: $bookId } }, order_by: { users_count: desc_nulls_last }) {
                \(HardcoverSelections.edition)
                book { \(HardcoverSelections.book) }
            }
        }
        """
        return try await client.execute(
            query: query,
            variables: ["bookId": bookId],
            responseKeyPath: "editions",
            responseType: [HardcoverEdition].self
        )
    }

    /// Trending books for a date range. `books_trending` returns only ids, so the books are fetched by id
    /// afterwards and kept in trending order.
    func getTrendingBooks(from: String, to: String, limit: Int = 20, offset: Int = 0) async throws -> [HardcoverTrendingBook] {
        let query = """
        query TrendingIDs($from: date!, $to: date!, $limit: Int!, $offset: Int!) {
            books_trending(from: $from, to: $to, limit: $limit, offset: $offset) {
                ids
                error
            }
        }
        """
        let response: HardcoverTrendingIDsResponse = try await client.execute(
            query: query,
            variables: ["from": from, "to": to, "limit": limit, "offset": offset],
            responseKeyPath: "books_trending",
            responseType: HardcoverTrendingIDsResponse.self
        )
        if let error = response.error, !error.isEmpty {
            throw GraphQLClientError.graphQLErrors([error])
        }
        let ids = (response.ids ?? []).compactMap { $0 }
        guard !ids.isEmpty else { return [] }

        let booksQuery = """
        query BooksByIDs($ids: [Int!]!) {
            books(where: { id: { _in: $ids } }) {
                \(HardcoverSelections.book)
            }
        }
        """
        let books: [HardcoverBook] = try await client.execute(
            query: booksQuery,
            variables: ["ids": ids],
            responseKeyPath: "books",
            responseType: [HardcoverBook].self
        )
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { id in byID[id].map { HardcoverTrendingBook(book: $0, users_count: nil) } }
    }

    // MARK: - Goals

    /// Newest first. `goals_order_by` has no `created_at` (rejected live on 2026-10-10), so goals are
    /// ordered by id, which increases with creation.
    func getUserGoals() async throws -> [HardcoverGoal] {
        let query = """
        {
            me {
                goals(order_by: { id: desc }) {
                    id
                    goal
                    metric
                    description
                    start_date
                    end_date
                    progress
                    completed_at
                    archived
                }
            }
        }
        """
        let meArray: [HardcoverMeGoals] = try await client.execute(
            query: query,
            variables: nil,
            responseKeyPath: "me",
            responseType: [HardcoverMeGoals].self
        )
        return meArray.first?.goals ?? []
    }

    func insertGoal(metric: String, goal: Int, startDate: String, endDate: String, description: String) async throws -> Int {
        // GoalInput requires `conditions` (all of its fields are optional, so an empty object is valid).
        let query = """
        mutation InsertGoal($object: GoalInput!) {
            insert_goal(object: $object) {
                id
                errors
            }
        }
        """
        let object: [String: Any] = [
            "metric": metric,
            "goal": goal,
            "start_date": startDate,
            "end_date": endDate,
            "description": description,
            "privacy_setting_id": 1,
            "conditions": [String: Any]()
        ]
        let response: HardcoverMutationResponse = try await client.execute(
            query: query,
            variables: ["object": object],
            responseKeyPath: "insert_goal",
            responseType: HardcoverMutationResponse.self
        )
        if let errors = response.errors, !errors.isEmpty {
            throw GraphQLClientError.graphQLErrors(errors)
        }
        guard let id = response.id else { throw GraphQLClientError.noData }
        return id
    }

    /// Deletes a goal with `delete_goal(id:)` (returns `GoalIdType { id errors goal }`). The schema snapshot
    /// listed only Hasura's `delete_goals_by_pk`, but the live server has no such mutation (checked by
    /// introspection on 2026-10-10). A null result means the goal is already gone, which counts as deleted.
    func deleteGoal(id: Int) async throws {
        let query = """
        mutation DeleteGoal($id: Int!) {
            delete_goal(id: $id) {
                id
                errors
            }
        }
        """
        let response: HardcoverMutationResponse? = try await client.execute(
            query: query,
            variables: ["id": id],
            responseKeyPath: "delete_goal",
            responseType: HardcoverMutationResponse?.self
        )
        if let errors = response?.errors, !errors.isEmpty {
            throw GraphQLClientError.graphQLErrors(errors)
        }
    }

    // MARK: - Reading journal

    func insertReadingJournal(bookId: Int, event: String, entry: String?, privacySettingId: Int = 1) async throws -> Int {
        let query = """
        mutation InsertReadingJournal($object: ReadingJournalCreateType!) {
            insert_reading_journal(object: $object) {
                id
                errors
            }
        }
        """
        var object: [String: Any] = [
            "book_id": bookId,
            "event": event,
            "privacy_setting_id": privacySettingId,
            // `tags` is required by the schema; Dustjacket does not tag journal entries.
            "tags": [Any]()
        ]
        if let entry, !entry.isEmpty {
            object["entry"] = entry
        }
        let response: HardcoverMutationResponse = try await client.execute(
            query: query,
            variables: ["object": object],
            responseKeyPath: "insert_reading_journal",
            responseType: HardcoverMutationResponse.self
        )
        if let errors = response.errors, !errors.isEmpty {
            throw GraphQLClientError.graphQLErrors(errors)
        }
        return response.id ?? 0
    }

    // MARK: - Wishlist

    /// The wishlist's list id. Looked up by name (a private match wins), created if missing, then cached.
    /// Concurrent callers share one lookup, so two lists are never created.
    func findOrCreateWishlistListId() async throws -> Int {
        if let cached = cachedWishlistId() {
            return cached
        }
        let task: Task<Int, Error> = wishlistLock.withLock {
            if let running = wishlistTask { return running }
            let created = Task { try await self.lookUpOrCreateWishlist() }
            wishlistTask = created
            return created
        }
        defer {
            wishlistLock.withLock {
                if wishlistTask == task { wishlistTask = nil }
            }
        }
        return try await task.value
    }

    func resetSessionCaches() {
        wishlistLock.withLock {
            cachedWishlistListId = nil
            wishlistTask?.cancel()
            wishlistTask = nil
        }
    }

    private func lookUpOrCreateWishlist() async throws -> Int {
        let lookup = """
        query WishlistLookup($name: String!) {
            me {
                lists(where: { name: { _eq: $name } }, order_by: [{ privacy_setting_id: desc }, { id: asc }], limit: 1) {
                    id
                    name
                }
            }
        }
        """
        let meArray: [HardcoverMeLists] = try await client.execute(
            query: lookup,
            variables: ["name": Self.wishlistName],
            responseKeyPath: "me",
            responseType: [HardcoverMeLists].self
        )
        if let existing = meArray.first?.lists.first {
            storeWishlistId(existing.id)
            return existing.id
        }

        let create = """
        mutation CreateWishlist($object: ListInput!) {
            insert_list(object: $object) {
                id
                errors
                list { id }
            }
        }
        """
        let object: [String: Any] = [
            "name": Self.wishlistName,
            "privacy_setting_id": Self.wishlistPrivacySettingId,
            "description": "Editions you want to buy. Managed by Dustjacket."
        ]
        let response: HardcoverListIDMutationResponse = try await client.execute(
            query: create,
            variables: ["object": object],
            responseKeyPath: "insert_list",
            responseType: HardcoverListIDMutationResponse.self
        )
        if let errors = response.errors, !errors.isEmpty {
            throw GraphQLClientError.graphQLErrors(errors)
        }
        guard let listId = response.id ?? response.list?.id else {
            throw GraphQLClientError.noData
        }
        storeWishlistId(listId)
        return listId
    }

    private func cachedWishlistId() -> Int? {
        wishlistLock.lock()
        defer { wishlistLock.unlock() }
        return cachedWishlistListId
    }

    private func storeWishlistId(_ id: Int) {
        wishlistLock.lock()
        defer { wishlistLock.unlock() }
        cachedWishlistListId = id
    }

    // MARK: - Private helpers

    func getBookSynopsis(bookId: Int) async throws -> BookSynopsis {
        let query = """
        query BookDescription($bookId: Int!) {
            books(where: { id: { _eq: $bookId } }, limit: 1) {
                \(HardcoverSelections.bookWithDescription)
            }
        }
        """
        let books: [HardcoverBook] = try await client.execute(
            query: query,
            variables: ["bookId": bookId],
            responseKeyPath: "books",
            responseType: [HardcoverBook].self
        )
        let book = books.first
        let text = book?.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        return BookSynopsis(
            text: (text?.isEmpty == false) ? text : nil,
            rating: book?.rating,
            ratingsCount: book?.ratings_count
        )
    }

    private func getBookById(_ bookId: Int) async throws -> HardcoverBook {
        let query = """
        query BookById($bookId: Int!) {
            books(where: { id: { _eq: $bookId } }, limit: 1) {
                \(HardcoverSelections.book)
            }
        }
        """

        let books: [HardcoverBook] = try await client.execute(
            query: query,
            variables: ["bookId": bookId],
            responseKeyPath: "books",
            responseType: [HardcoverBook].self
        )

        guard let book = books.first else {
            throw GraphQLClientError.noData
        }

        return book
    }

    private func getPlatforms() async throws -> [HardcoverPlatform] {
        let query = """
        query Platforms {
            platforms {
                id
                name
                url
            }
        }
        """

        return try await client.execute(
            query: query,
            variables: nil,
            responseKeyPath: "platforms",
            responseType: [HardcoverPlatform].self
        )
    }

    private func getISBNPlatformId(for isbn: String) async throws -> Int {
        let platforms = try await getPlatforms()
        let loweredNames = platforms.map { ($0, $0.name.lowercased()) }
        let preferredTokens: [String]

        if isbn.count == 10 {
            preferredTokens = ["isbn 10", "isbn10"]
        } else {
            preferredTokens = ["isbn 13", "isbn13", "ean"]
        }

        if let exact = loweredNames.first(where: { pair in
            let loweredName = pair.1
            return preferredTokens.contains(where: loweredName.contains) || loweredName == "isbn"
        })?.0 {
            return exact.id
        }

        if let generic = loweredNames.first(where: { $0.1.contains("isbn") })?.0 {
            return generic.id
        }

        throw GraphQLClientError.graphQLErrors(["Hardcover ISBN import platform is unavailable"])
    }
}

private struct HardcoverUpsertBookResponse: Codable, Sendable {
    let id: Int?
    let edition_id: Int?
    let errors: [String]?
    let book: HardcoverBook?
    let edition: HardcoverEdition?
}

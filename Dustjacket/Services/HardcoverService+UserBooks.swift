import Foundation

// MARK: - Library, reads, reviews and notes

extension HardcoverService {
    // MARK: Library pages

    /// One page of the signed-in user's library, optionally filtered by status.
    func getUserBooks(statusId: Int? = nil, limit: Int = 50, offset: Int = 0) async throws -> [HardcoverUserBook] {
        let query = """
        query UserBooksPage($where: user_books_bool_exp!, $limit: Int!, $offset: Int!) {
            me {
                user_books(where: $where, limit: $limit, offset: $offset, order_by: [{ created_at: desc }, { id: desc }]) {
                    \(HardcoverSelections.libraryUserBook)
                }
            }
        }
        """
        // An empty `where` object matches every row, so no status filter is sent when statusId is nil.
        let filter: [String: Any] = statusId.map { ["status_id": ["_eq": $0]] } ?? [:]

        let meArray: [HardcoverMeUserBooks] = try await client.execute(
            query: query,
            variables: ["where": filter, "limit": limit, "offset": offset],
            responseKeyPath: "me",
            responseType: [HardcoverMeUserBooks].self
        )
        return meArray.first?.user_books ?? []
    }

    /// The whole library, paged until the server returns a short page.
    func fetchAllUserBooks(pageSize: Int = HardcoverPagination.defaultPageSize) async throws -> [HardcoverUserBook] {
        try await HardcoverPagination.collectAll(pageSize: pageSize) { limit, offset in
            try await self.getUserBooks(statusId: nil, limit: limit, offset: offset)
        }
    }

    /// The signed-in user's record for one book, with review, journal, notes, ownership and every read.
    func fetchUserBookDetail(bookId: Int) async throws -> HardcoverUserBook? {
        let query = """
        query UserBookDetail($bookId: Int!) {
            me {
                user_books(where: { book_id: { _eq: $bookId } }, limit: 1, order_by: { created_at: desc }) {
                    \(HardcoverSelections.userBookDetail)
                }
            }
        }
        """
        let meArray: [HardcoverMeUserBooks] = try await client.execute(
            query: query,
            variables: ["bookId": bookId],
            responseKeyPath: "me",
            responseType: [HardcoverMeUserBooks].self
        )
        return meArray.first?.user_books.first
    }

    // MARK: Library mutations

    func insertUserBook(bookId: Int, statusId: Int, editionId: Int? = nil) async throws -> HardcoverUserBook {
        try await insertUserBook(bookId: bookId, statusId: statusId, editionId: editionId, privacySettingId: nil)
    }

    /// Adds a library entry. `privacySettingId` (1 Public, 2 Followers, 3 Private) sets its visibility from
    /// the start (`UserBookCreateInput.privacy_setting_id`); nil keeps the account default. With status 2,
    /// Hardcover also opens a read for the entry.
    func insertUserBook(bookId: Int, statusId: Int, editionId: Int?, privacySettingId: Int?) async throws -> HardcoverUserBook {
        let query = """
        mutation InsertUserBook($object: UserBookCreateInput!) {
            insert_user_book(object: $object) {
                id
                error
                user_book {
                    \(HardcoverSelections.libraryUserBook)
                }
            }
        }
        """
        var object: [String: Any] = ["book_id": bookId, "status_id": statusId]
        if let editionId {
            object["edition_id"] = editionId
        }
        if let privacySettingId {
            object["privacy_setting_id"] = privacySettingId
        }
        let response: HardcoverUserBookMutationResponse = try await client.execute(
            query: query,
            variables: ["object": object],
            responseKeyPath: "insert_user_book",
            responseType: HardcoverUserBookMutationResponse.self
        )
        if let error = response.error, !error.isEmpty {
            throw GraphQLClientError.graphQLErrors([error])
        }
        if let userBook = response.user_book {
            return userBook
        }
        // The insert succeeded (it returned an id) but the nested row did not come back. Read it,
        // rather than reporting a write that was applied as a failure.
        if response.id != nil, let fetched = try await fetchUserBookDetail(bookId: bookId) {
            return fetched
        }
        throw GraphQLClientError.noData
    }

    func updateUserBook(id: Int, statusId: Int? = nil, rating: Double? = nil, editionId: Int? = nil) async throws -> HardcoverUserBook {
        var object: [String: Any] = [:]
        if let statusId { object["status_id"] = statusId }
        // Ratings run from 0.5 to 5. A rating of 0 means "no rating", so it is sent as an explicit null to clear it.
        if let rating { object["rating"] = rating > 0 ? rating : NSNull() }
        if let editionId { object["edition_id"] = editionId }
        guard !object.isEmpty else { throw GraphQLClientError.noData }

        let query = """
        mutation UpdateUserBook($id: Int!, $object: UserBookUpdateInput!) {
            update_user_book(id: $id, object: $object) {
                id
                error
                user_book {
                    \(HardcoverSelections.libraryUserBook)
                }
            }
        }
        """
        let response: HardcoverUserBookMutationResponse = try await client.execute(
            query: query,
            variables: ["id": id, "object": object],
            responseKeyPath: "update_user_book",
            responseType: HardcoverUserBookMutationResponse.self
        )
        if let error = response.error, !error.isEmpty {
            throw GraphQLClientError.graphQLErrors([error])
        }
        guard let userBook = response.user_book else {
            throw GraphQLClientError.noData
        }
        return userBook
    }

    /// Changes per-book privacy (1 Public, 2 Followers, 3 Private) and private notes.
    /// A nil argument leaves that field unchanged. Pass an empty string to clear notes.
    func updateUserBookPrivacy(id: Int, privacySettingId: Int?, privateNotes: String?) async throws {
        var object: [String: Any] = [:]
        if let privacySettingId { object["privacy_setting_id"] = privacySettingId }
        if let privateNotes { object["private_notes"] = privateNotes }
        guard !object.isEmpty else { return }

        let query = """
        mutation UpdateUserBookPrivacy($id: Int!, $object: UserBookUpdateInput!) {
            update_user_book(id: $id, object: $object) {
                id
                error
            }
        }
        """
        let response: HardcoverUserBookReadMutationResponse = try await client.execute(
            query: query,
            variables: ["id": id, "object": object],
            responseKeyPath: "update_user_book",
            responseType: HardcoverUserBookReadMutationResponse.self
        )
        if let error = response.error, !error.isEmpty {
            throw GraphQLClientError.graphQLErrors([error])
        }
    }

    func deleteUserBook(id: Int) async throws {
        let query = """
        mutation DeleteUserBook($id: Int!) {
            delete_user_book(id: $id) {
                id
            }
        }
        """
        // `UserBookDeleteType.id` is nullable, and the root can be null when the row is already gone.
        // Both count as deleted, so a retried delete succeeds.
        let _: HardcoverOptionalIDResponse? = try await client.execute(
            query: query,
            variables: ["id": id],
            responseKeyPath: "delete_user_book",
            responseType: HardcoverOptionalIDResponse?.self
        )
    }

    // MARK: Reads

    func insertUserBookRead(userBookId: Int, read: HardcoverReadInput) async throws -> Int {
        let query = """
        mutation InsertUserBookRead($userBookId: Int!, $read: DatesReadInput!) {
            insert_user_book_read(user_book_id: $userBookId, user_book_read: $read) {
                id
                error
            }
        }
        """
        let response: HardcoverUserBookReadMutationResponse = try await client.execute(
            query: query,
            variables: ["userBookId": userBookId, "read": read.variables],
            responseKeyPath: "insert_user_book_read",
            responseType: HardcoverUserBookReadMutationResponse.self
        )
        if let error = response.error, !error.isEmpty {
            throw GraphQLClientError.graphQLErrors([error])
        }
        guard let id = response.id else {
            throw GraphQLClientError.noData
        }
        return id
    }

    func updateUserBookRead(id: Int, read: HardcoverReadInput) async throws {
        let query = """
        mutation UpdateUserBookRead($id: Int!, $read: DatesReadInput!) {
            update_user_book_read(id: $id, object: $read) {
                id
                error
            }
        }
        """
        let response: HardcoverUserBookReadMutationResponse = try await client.execute(
            query: query,
            variables: ["id": id, "read": read.variables],
            responseKeyPath: "update_user_book_read",
            responseType: HardcoverUserBookReadMutationResponse.self
        )
        if let error = response.error, !error.isEmpty {
            throw GraphQLClientError.graphQLErrors([error])
        }
    }

    func deleteUserBookRead(id: Int) async throws {
        let query = """
        mutation DeleteUserBookRead($id: Int!) {
            delete_user_book_read(id: $id) {
                id
                error
            }
        }
        """
        let response: HardcoverUserBookReadMutationResponse? = try await client.execute(
            query: query,
            variables: ["id": id],
            responseKeyPath: "delete_user_book_read",
            responseType: HardcoverUserBookReadMutationResponse?.self
        )
        if let error = response?.error, !error.isEmpty {
            throw GraphQLClientError.graphQLErrors([error])
        }
    }

    // MARK: Reviews

    /// Saves review text as a `review_slate` built from the text's lines.
    func updateUserBookReview(id: Int, reviewText: String, hasSpoilers: Bool) async throws {
        let query = """
        mutation UpdateUserBookReview($id: Int!, $object: UserBookUpdateInput!) {
            update_user_book(id: $id, object: $object) {
                id
                error
            }
        }
        """
        let object: [String: Any] = [
            "review_slate": ReviewSlate.document(from: reviewText),
            "review_has_spoilers": hasSpoilers
        ]
        let response: HardcoverUserBookReadMutationResponse = try await client.execute(
            query: query,
            variables: ["id": id, "object": object],
            responseKeyPath: "update_user_book",
            responseType: HardcoverUserBookReadMutationResponse.self
        )
        if let error = response.error, !error.isEmpty {
            throw GraphQLClientError.graphQLErrors([error])
        }
    }
}

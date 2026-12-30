import Foundation

// MARK: - Ownership, wishlist and lists

extension HardcoverService {
    // MARK: Owned list

    /// Every row of the user's native "Owned" list (slug `owned`). Each row carries `edition_id`
    /// and the edition's format, pages, audio length, publisher and year.
    func fetchOwnedListEntries() async throws -> [HardcoverListBook] {
        try await HardcoverPagination.collectAll { limit, offset in
            try await self.fetchOwnedListPage(limit: limit, offset: offset)
        }
    }

    func fetchOwnedListPage(limit: Int, offset: Int) async throws -> [HardcoverListBook] {
        let query = """
        query OwnedListPage($limit: Int!, $offset: Int!) {
            me {
                lists(where: { slug: { _eq: "owned" } }, order_by: { id: asc }, limit: 1) {
                    id
                    name
                    slug
                    list_books(limit: $limit, offset: $offset, order_by: { id: asc }) {
                        id
                        book_id
                        edition_id
                        date_added
                        book { \(HardcoverSelections.book) }
                        edition { \(HardcoverSelections.edition) }
                    }
                }
            }
        }
        """
        let meArray: [HardcoverMeLists] = try await client.execute(
            query: query,
            variables: ["limit": limit, "offset": offset],
            responseKeyPath: "me",
            responseType: [HardcoverMeLists].self
        )
        return meArray.first?.lists.first?.list_books ?? []
    }

    /// Every row of the "Dustjacket Wishlist", paged like the Owned list. Matched by name, so the list is still
    /// found if its privacy is changed on the website. A private list with that name wins over a public one.
    func fetchWishlistEntries() async throws -> [HardcoverListBook] {
        try await HardcoverPagination.collectAll { limit, offset in
            try await self.fetchWishlistPage(limit: limit, offset: offset)
        }
    }

    func fetchWishlistPage(limit: Int, offset: Int) async throws -> [HardcoverListBook] {
        let query = """
        query WishlistPage($name: String!, $limit: Int!, $offset: Int!) {
            me {
                lists(where: { name: { _eq: $name } }, order_by: [{ privacy_setting_id: desc }, { id: asc }], limit: 1) {
                    id
                    name
                    slug
                    list_books(limit: $limit, offset: $offset, order_by: { id: asc }) {
                        id
                        book_id
                        edition_id
                        date_added
                        book { \(HardcoverSelections.book) }
                        edition { \(HardcoverSelections.edition) }
                    }
                }
            }
        }
        """
        let meArray: [HardcoverMeLists] = try await client.execute(
            query: query,
            variables: ["name": Self.wishlistName, "limit": limit, "offset": offset],
            responseKeyPath: "me",
            responseType: [HardcoverMeLists].self
        )
        return meArray.first?.lists.first?.list_books ?? []
    }

    /// Marks an edition as owned with `edition_owned`. Callers must check local state first:
    /// the mutation can behave as a toggle. Returns the Owned-list row id.
    func markEditionOwned(editionId: Int) async throws -> Int {
        let query = """
        mutation MarkEditionOwned($id: Int!) {
            edition_owned(id: $id) {
                id
                list_book { id }
            }
        }
        """
        let response: HardcoverListBookIDResponse = try await client.execute(
            query: query,
            variables: ["id": editionId],
            responseKeyPath: "edition_owned",
            responseType: HardcoverListBookIDResponse.self
        )
        guard let listBookId = response.list_book?.id ?? response.id else {
            throw GraphQLClientError.noData
        }
        return listBookId
    }

    /// The Owned-list row for one edition, or nil. A filtered query, so a large Owned list is not paged through.
    func ownedListRowId(editionId: Int) async throws -> Int? {
        let query = """
        query OwnedListRow($editionId: Int!) {
            me {
                lists(where: { slug: { _eq: "owned" } }, order_by: { id: asc }, limit: 1) {
                    id
                    name
                    list_books(where: { edition_id: { _eq: $editionId } }, order_by: { id: asc }, limit: 1) {
                        id
                        book_id
                        edition_id
                    }
                }
            }
        }
        """
        let meArray: [HardcoverMeLists] = try await client.execute(
            query: query,
            variables: ["editionId": editionId],
            responseKeyPath: "me",
            responseType: [HardcoverMeLists].self
        )
        return meArray.first?.lists.first?.list_books?.first?.id
    }

    /// The wishlist row for one edition of a book, or nil. A filtered query on the wishlist.
    func wishlistRowId(bookId: Int, editionId: Int) async throws -> Int? {
        let query = """
        query WishlistRow($name: String!, $bookId: Int!, $editionId: Int!) {
            me {
                lists(where: { name: { _eq: $name } }, order_by: [{ privacy_setting_id: desc }, { id: asc }], limit: 1) {
                    id
                    name
                    list_books(where: { book_id: { _eq: $bookId }, edition_id: { _eq: $editionId } }, order_by: { id: asc }, limit: 1) {
                        id
                        book_id
                        edition_id
                    }
                }
            }
        }
        """
        let meArray: [HardcoverMeLists] = try await client.execute(
            query: query,
            variables: ["name": Self.wishlistName, "bookId": bookId, "editionId": editionId],
            responseKeyPath: "me",
            responseType: [HardcoverMeLists].self
        )
        return meArray.first?.lists.first?.list_books?.first?.id
    }

    /// Deletes one list row (`delete_list_book`). Used to un-own an edition (pass its Owned-list row id)
    /// and to remove a wishlist entry.
    func removeBookFromList(listBookId: Int) async throws {
        let query = """
        mutation RemoveFromList($id: Int!) {
            delete_list_book(id: $id) {
                id
            }
        }
        """
        // `ListBookDeleteType.id` is nullable. A null result means the row is already gone, which counts as removed.
        let _: HardcoverOptionalIDResponse? = try await client.execute(
            query: query,
            variables: ["id": listBookId],
            responseKeyPath: "delete_list_book",
            responseType: HardcoverOptionalIDResponse?.self
        )
    }

    // MARK: Wishlist entries

    /// Adds a book, or one specific edition when `editionId` is set, to a list. Returns the list-row id.
    func addEditionToList(bookId: Int, editionId: Int?, listId: Int) async throws -> Int {
        let query = """
        mutation AddListBook($object: ListBookInput!) {
            insert_list_book(object: $object) {
                id
                list_book { id }
            }
        }
        """
        var object: [String: Any] = ["book_id": bookId, "list_id": listId]
        if let editionId {
            object["edition_id"] = editionId
        }
        let response: HardcoverListBookIDResponse = try await client.execute(
            query: query,
            variables: ["object": object],
            responseKeyPath: "insert_list_book",
            responseType: HardcoverListBookIDResponse.self
        )
        guard let listBookId = response.id ?? response.list_book?.id else {
            throw GraphQLClientError.noData
        }
        return listBookId
    }

    func addBookToList(bookId: Int, listId: Int) async throws {
        _ = try await addEditionToList(bookId: bookId, editionId: nil, listId: listId)
    }

    // MARK: Lists

    /// All of the user's lists, including each list's books with their edition ids.
    func getUserLists() async throws -> [HardcoverList] {
        let query = """
        {
            me {
                lists(order_by: { created_at: asc }) {
                    id
                    name
                    slug
                    description
                    books_count
                    list_books {
                        id
                        book_id
                        edition_id
                        edition { id edition_format physical_format reading_format { id format } }
                        book {
                            id
                            title
                            slug
                            pages
                            image { url }
                            contributions { contribution author { id name } }
                            book_series {
                                series { id name }
                                position
                            }
                        }
                    }
                }
            }
        }
        """
        let meArray: [HardcoverMeLists] = try await client.execute(
            query: query,
            variables: nil,
            responseKeyPath: "me",
            responseType: [HardcoverMeLists].self
        )
        return meArray.first?.lists ?? []
    }

    func createList(name: String) async throws -> HardcoverList {
        let query = """
        mutation CreateList($object: ListInput!) {
            insert_list(object: $object) {
                id
                errors
                list {
                    id
                    name
                    slug
                    description
                    books_count
                }
            }
        }
        """
        let response: HardcoverInsertListResponse = try await client.execute(
            query: query,
            variables: ["object": ["name": name, "privacy_setting_id": 1]],
            responseKeyPath: "insert_list",
            responseType: HardcoverInsertListResponse.self
        )
        if let errors = response.errors, !errors.isEmpty {
            throw GraphQLClientError.graphQLErrors(errors)
        }
        guard let list = response.list else {
            throw GraphQLClientError.noData
        }
        return list
    }

    func deleteList(id: Int) async throws {
        let query = """
        mutation DeleteList($id: Int!) {
            delete_list(id: $id) {
                success
            }
        }
        """
        // `delete_list` returns `ListDeleteType { success: Boolean! }`. It has no `id` field.
        let response: HardcoverSuccessResponse = try await client.execute(
            query: query,
            variables: ["id": id],
            responseKeyPath: "delete_list",
            responseType: HardcoverSuccessResponse.self
        )
        guard response.success else {
            throw GraphQLClientError.graphQLErrors(["Hardcover did not delete the list."])
        }
    }

    // MARK: Public lists

    /// Public lists with at least one book, most-followed first. Set `featuredOnly` for Hardcover's featured lists.
    func getPublicLists(featuredOnly: Bool, limit: Int = 20, offset: Int = 0) async throws -> [HardcoverPublicList] {
        let query = """
        query PublicLists($where: lists_bool_exp!, $limit: Int!, $offset: Int!) {
            lists(where: $where, order_by: [{ followers_count: desc }, { likes_count: desc }, { id: desc }], limit: $limit, offset: $offset) {
                id
                name
                slug
                description
                books_count
                followers_count
                likes_count
                featured
                user { id username }
            }
        }
        """
        var filter: [String: Any] = [
            "public": ["_eq": true],
            "books_count": ["_gt": 0]
        ]
        if featuredOnly {
            filter["featured"] = ["_eq": true]
        }
        return try await client.execute(
            query: query,
            variables: ["where": filter, "limit": limit, "offset": offset],
            responseKeyPath: "lists",
            responseType: [HardcoverPublicList].self
        )
    }

    /// A public list's metadata, with one page of its books in position order.
    func getPublicListDetail(listId: Int, limit: Int = 50, offset: Int = 0) async throws -> HardcoverPublicList? {
        let query = """
        query PublicListDetail($where: lists_bool_exp!, $limit: Int!, $offset: Int!) {
            lists(where: $where, limit: 1) {
                id
                name
                slug
                description
                books_count
                followers_count
                likes_count
                featured
                user { id username }
                list_books(limit: $limit, offset: $offset, order_by: [{ position: asc }, { id: asc }]) {
                    id
                    book_id
                    position
                    date_added
                    book { \(HardcoverSelections.book) }
                }
            }
        }
        """
        let lists: [HardcoverPublicList] = try await client.execute(
            query: query,
            variables: [
                "where": ["id": ["_eq": listId]],
                "limit": limit,
                "offset": offset
            ],
            responseKeyPath: "lists",
            responseType: [HardcoverPublicList].self
        )
        return lists.first
    }
}

import Foundation

// MARK: - Library snapshot

/// Everything a full library load needs: the user's library rows, the Owned list's rows and the wishlist's rows.
struct LibrarySnapshot: Sendable {
    var userBooks: [HardcoverUserBook]
    var ownedRows: [HardcoverListBook]
    var wishRows: [HardcoverListBook]
}

extension HardcoverServiceProtocol {
    /// Default: three separate paged loads. `HardcoverService` overrides it with one combined first request.
    func fetchLibrarySnapshot(pageSize: Int) async throws -> LibrarySnapshot {
        let userBooks = try await fetchAllUserBooks(pageSize: pageSize)
        let ownedRows = try await fetchOwnedListEntries()
        let wishRows = try await fetchWishlistEntries()
        return LibrarySnapshot(userBooks: userBooks, ownedRows: ownedRows, wishRows: wishRows)
    }
}

/// `me` with the library page and both edition lists aliased under it.
private struct HardcoverMeSnapshot: Decodable, Sendable {
    let user_books: [HardcoverUserBook]
    let owned: [HardcoverList]
    let wishlist: [HardcoverList]
}

extension HardcoverService {
    /// Selection for an Owned-list or wishlist row.
    static let editionListRowSelection = """
    id
    book_id
    edition_id
    date_added
    book { \(HardcoverSelections.book) }
    edition { \(HardcoverSelections.edition) }
    """

    /// The first page of the library, the Owned list and the wishlist in **one** request. Hardcover charges a
    /// rate-limit token per top-level field, and all three sit under the single `me` field, so this costs one
    /// token where three separate loads cost three. Only a list that filled its first page is paged further.
    func fetchLibrarySnapshot(pageSize: Int) async throws -> LibrarySnapshot {
        let query = """
        query LibrarySnapshot($limit: Int!, $wishlistName: String!) {
            me {
                user_books(limit: $limit, offset: 0, order_by: [{ created_at: desc }, { id: desc }]) {
                    \(HardcoverSelections.libraryUserBook)
                }
                owned: lists(where: { slug: { _eq: "owned" } }, order_by: { id: asc }, limit: 1) {
                    id
                    name
                    slug
                    list_books(limit: $limit, offset: 0, order_by: { id: asc }) {
                        \(Self.editionListRowSelection)
                    }
                }
                wishlist: lists(where: { name: { _eq: $wishlistName } }, order_by: [{ privacy_setting_id: desc }, { id: asc }], limit: 1) {
                    id
                    name
                    slug
                    list_books(limit: $limit, offset: 0, order_by: { id: asc }) {
                        \(Self.editionListRowSelection)
                    }
                }
            }
        }
        """
        let meArray: [HardcoverMeSnapshot] = try await client.execute(
            query: query,
            variables: ["limit": pageSize, "wishlistName": Self.wishlistName],
            responseKeyPath: "me",
            responseType: [HardcoverMeSnapshot].self
        )
        let me = meArray.first
        var userBooks = me?.user_books ?? []
        var ownedRows = me?.owned.first?.list_books ?? []
        var wishRows = me?.wishlist.first?.list_books ?? []

        if userBooks.count >= pageSize {
            userBooks += try await Self.collectRemaining(pageSize: pageSize) { limit, offset in
                try await self.getUserBooks(statusId: nil, limit: limit, offset: offset)
            }
        }
        if ownedRows.count >= pageSize {
            ownedRows += try await Self.collectRemaining(pageSize: pageSize) { limit, offset in
                try await self.fetchOwnedListPage(limit: limit, offset: offset)
            }
        }
        if wishRows.count >= pageSize {
            wishRows += try await Self.collectRemaining(pageSize: pageSize) { limit, offset in
                try await self.fetchWishlistPage(limit: limit, offset: offset)
            }
        }
        return LibrarySnapshot(userBooks: userBooks, ownedRows: ownedRows, wishRows: wishRows)
    }

    /// Pages from the second page on, until a short page.
    private static func collectRemaining<T: Sendable>(
        pageSize: Int,
        maxPages: Int = 500,
        fetchPage: @Sendable (_ limit: Int, _ offset: Int) async throws -> [T]
    ) async throws -> [T] {
        var results: [T] = []
        var offset = pageSize
        for _ in 0..<maxPages {
            let page = try await fetchPage(pageSize, offset)
            results.append(contentsOf: page)
            if page.count < pageSize { break }
            offset += pageSize
        }
        return results
    }
}

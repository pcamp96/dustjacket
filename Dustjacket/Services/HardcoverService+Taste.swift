import Foundation

/// The Hardcover reads the taste engine and shelf scan need. Kept apart from `HardcoverServiceProtocol` so
/// the existing mocks do not change; `HardcoverService` provides both.
protocol TasteDataSource: Sendable {
    /// Every library entry with its rating, status, review, tags and description.
    func fetchTasteLibrary() async throws -> [TasteBook]
    /// Catalogue records (tags, description, series, length) for books by id. Order is not kept.
    func fetchTasteBooks(ids: [Int]) async throws -> [TasteBook]
    func searchBooks(query: String, page: Int, perPage: Int) async throws -> [HardcoverSearchResult]
}

extension HardcoverSelections {
    /// Book fields for taste: tags and description on top of the usual identity fields.
    static let tasteBook = """
    id
    title
    pages
    image { url }
    contributions { contribution author { id name } }
    cached_tags
    description
    rating
    book_series { series { id name } position }
    """
}

extension HardcoverService: TasteDataSource {
    /// Descriptions make rows large, so pages are smaller than the library load's.
    static let tastePageSize = 50
    /// `_in` lists are kept short, so one request stays well under the request size limit.
    static let tasteBatchSize = 50

    func fetchTasteLibrary() async throws -> [TasteBook] {
        let query = """
        query TasteLibrary($limit: Int!, $offset: Int!) {
            me {
                user_books(order_by: { id: asc }, limit: $limit, offset: $offset) {
                    id
                    status_id
                    rating
                    review_raw
                    book { \(HardcoverSelections.tasteBook) }
                }
            }
        }
        """
        let rows: [TasteUserBookRow] = try await HardcoverPagination.collectAll(pageSize: Self.tastePageSize) { limit, offset in
            let me: [TasteMeRows] = try await self.client.execute(
                query: query,
                variables: ["limit": limit, "offset": offset],
                responseKeyPath: "me",
                responseType: [TasteMeRows].self
            )
            return me.first?.user_books ?? []
        }
        return rows.map { row in
            var book = TasteBook(row: row.book)
            book.userBookId = row.id
            book.statusId = row.status_id
            book.rating = row.rating
            book.review = row.review_raw
            return book
        }
    }

    func fetchTasteBooks(ids: [Int]) async throws -> [TasteBook] {
        let unique = Array(Set(ids)).sorted()
        guard !unique.isEmpty else { return [] }
        let query = """
        query TasteBooks($ids: [Int!]!) {
            books(where: { id: { _in: $ids } }) {
                \(HardcoverSelections.tasteBook)
            }
        }
        """
        var results: [TasteBook] = []
        for start in stride(from: 0, to: unique.count, by: Self.tasteBatchSize) {
            let chunk = Array(unique[start..<min(start + Self.tasteBatchSize, unique.count)])
            let books: [TasteBookRow] = try await client.execute(
                query: query,
                variables: ["ids": chunk],
                responseKeyPath: "books",
                responseType: [TasteBookRow].self
            )
            results.append(contentsOf: books.map(TasteBook.init(row:)))
        }
        return results
    }
}

// MARK: - Response rows

struct TasteMeRows: Codable, Sendable {
    let user_books: [TasteUserBookRow]
}

struct TasteUserBookRow: Codable, Sendable {
    let id: Int
    let status_id: Int?
    let rating: Double?
    let review_raw: String?
    let book: TasteBookRow
}

struct TasteBookRow: Codable, Sendable {
    let id: Int
    let title: String
    let pages: Int?
    let image: HardcoverImage?
    let contributions: [HardcoverContribution]?
    let cached_tags: HardcoverJSONValue?
    let description: String?
    let rating: Double?
    let book_series: [HardcoverBookSeries]?
}

extension TasteBookRow {
    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        id = try row.decode(Int.self, forKey: .id)
        title = try row.decodeIfPresent(String.self, forKey: .title) ?? HardcoverBook.untitled
        pages = try row.decodeIfPresent(Int.self, forKey: .pages)
        image = try row.decodeIfPresent(HardcoverImage.self, forKey: .image)
        contributions = try row.decodeIfPresent([Filled<HardcoverContribution>].self, forKey: .contributions)?.compactMap(\.value)
        cached_tags = try row.decodeIfPresent(HardcoverJSONValue.self, forKey: .cached_tags)
        description = try row.decodeIfPresent(String.self, forKey: .description)
        rating = try row.decodeIfPresent(Double.self, forKey: .rating)
        book_series = try row.decodeIfPresent([Filled<HardcoverBookSeries>].self, forKey: .book_series)?.compactMap(\.value)
    }
}

extension TasteBook {
    init(row: TasteBookRow) {
        let description = row.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(
            id: row.id,
            title: row.title,
            authors: (row.contributions ?? []).authorNames,
            coverURL: row.image?.url,
            tags: BookTagsParser.parse(row.cached_tags),
            description: (description?.isEmpty == false) ? description : nil,
            seriesId: row.book_series?.first?.series.id,
            seriesName: row.book_series?.first?.series.name,
            seriesPosition: row.book_series?.first?.position,
            pageCount: row.pages,
            communityRating: row.rating
        )
    }
}

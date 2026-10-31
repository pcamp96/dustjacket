import Foundation

extension HardcoverService {
    /// Every volume Hardcover lists for a series, in position order. Includes volumes the user does not have.
    func getSeriesVolumes(seriesId: Int, limit: Int = 200) async throws -> [HardcoverSeriesVolume] {
        let query = """
        query SeriesVolumes($where: book_series_bool_exp!, $limit: Int!) {
            book_series(where: $where, order_by: [{ position: asc }, { id: asc }], limit: $limit) {
                position
                book { \(HardcoverSelections.book) }
            }
        }
        """
        return try await client.execute(
            query: query,
            variables: [
                "where": ["series_id": ["_eq": seriesId]],
                "limit": limit
            ],
            responseKeyPath: "book_series",
            responseType: [HardcoverSeriesVolume].self
        )
    }
}

// MARK: - Series search (watch list)

/// A series found by name, for attaching to a watch-list entry.
struct HardcoverSeriesSearchResult: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let booksCount: Int?
    let authorName: String?
}

/// Hardcover's search with `query_type: "Series"`. The document fields are not yet checked live, so every
/// field is optional and rows without an id or name are dropped.
private struct HardcoverSeriesSearchResponse: Decodable {
    struct Results: Decodable { let hits: [Hit]? }
    struct Hit: Decodable { let document: Document }
    struct Document: Decodable {
        let id: String?
        let name: String?
        let books_count: Int?
        let primary_books_count: Int?
        let author_name: String?
    }
    let results: Results
}

extension HardcoverService {
    func searchSeries(query searchQuery: String, perPage: Int = 15) async throws -> [HardcoverSeriesSearchResult] {
        let query = """
        query SearchSeries($query: String!, $perPage: Int) {
            search(query: $query, query_type: "Series", per_page: $perPage, page: 1) {
                results
            }
        }
        """
        let response: HardcoverSeriesSearchResponse = try await client.execute(
            query: query,
            variables: ["query": searchQuery, "perPage": perPage],
            responseKeyPath: "search",
            responseType: HardcoverSeriesSearchResponse.self
        )
        return (response.results.hits ?? []).compactMap { hit in
            let document = hit.document
            guard let id = document.id.flatMap(Int.init), let name = document.name, !name.isEmpty else { return nil }
            return HardcoverSeriesSearchResult(
                id: id,
                name: name,
                booksCount: document.primary_books_count ?? document.books_count,
                authorName: document.author_name
            )
        }
    }
}

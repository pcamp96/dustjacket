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

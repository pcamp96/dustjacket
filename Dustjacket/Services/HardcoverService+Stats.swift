import Foundation

// MARK: - Reading statistics

extension HardcoverService {
    /// The signed-in user's reads finished on or after `since` (yyyy-MM-dd). Library entries without a matching read are left out.
    func getFinishedReads(since: String) async throws -> [HardcoverFinishedUserBook] {
        let query = """
        query FinishedReads($where: user_books_bool_exp!, $since: date!) {
            me {
                user_books(where: $where) {
                    id
                    book { pages }
                    user_book_reads(where: { finished_at: { _gte: $since } }, order_by: { finished_at: desc }) {
                        id
                        finished_at
                        edition { pages }
                    }
                }
            }
        }
        """
        let filter: [String: Any] = ["user_book_reads": ["finished_at": ["_gte": since]]]
        let meArray: [HardcoverMeFinishedUserBooks] = try await client.execute(
            query: query,
            variables: ["where": filter, "since": since],
            responseKeyPath: "me",
            responseType: [HardcoverMeFinishedUserBooks].self
        )
        return meArray.first?.user_books ?? []
    }
}

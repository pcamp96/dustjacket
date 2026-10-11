import XCTest
@testable import Dustjacket

// MARK: - Configuration

/// Opt-in settings for the live Hardcover tests. See docs/LIVE_TESTING.md.
///
/// xcodebuild passes `TEST_RUNNER_<NAME>` to the test process as `<NAME>`, so
/// `TEST_RUNNER_DJ_LIVE_TOKEN_FILE=/path` arrives here as `DJ_LIVE_TOKEN_FILE`.
/// The token is never printed, logged or attached.
enum LiveConfig {
    private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    /// The bare token from `DJ_LIVE_TOKEN`, or from the file named by `DJ_LIVE_TOKEN_FILE`.
    /// A copied "Bearer " prefix and surrounding whitespace are removed.
    static let token: String? = {
        let environment = ProcessInfo.processInfo.environment
        if let raw = environment["DJ_LIVE_TOKEN"], let token = TokenInput.normalized(raw) {
            return token
        }
        if let path = environment["DJ_LIVE_TOKEN_FILE"], !path.isEmpty,
           let contents = try? String(contentsOfFile: path, encoding: .utf8) {
            return TokenInput.normalized(contents)
        }
        return nil
    }()

    /// Write tests also need `DJ_LIVE_ALLOW_WRITES=1`.
    static var allowsWrites: Bool {
        environment["DJ_LIVE_ALLOW_WRITES"] == "1"
    }

    /// The throwaway account's username. Write tests check that the token belongs to it before writing.
    static var expectedAccount: String? {
        guard let value = environment["DJ_LIVE_ACCOUNT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}

/// One client for the whole run. It uses the app's shared `HardcoverRateLimiter` (a 10-token burst refilled
/// at one token a second, one token per top-level field, synced to Hardcover's `X-RateLimit-Remaining`), and
/// reads are retried after a 429, so a full run paces itself the same way the app does.
enum LiveHardcover {
    static let client = GraphQLClient(rateLimiter: .shared, tokenProvider: { LiveConfig.token })
    static let service = HardcoverService(client: client)

    /// A service with no cached wishlist id, for checks that must look the wishlist up again.
    static func freshService() -> HardcoverService {
        HardcoverService(client: client)
    }
}

enum LiveSetupError: LocalizedError {
    case wrongAccount
    case noCandidate(String)

    var errorDescription: String? {
        switch self {
        case .wrongAccount:
            return "Refusing to write: the token does not belong to the account named in DJ_LIVE_ACCOUNT. Nothing was changed."
        case .noCandidate(let what):
            return "Could not find \(what) to test with. Nothing was changed."
        }
    }
}

// MARK: - Base classes

/// Every live test skips unless a token is configured.
@MainActor
class LiveTestCase: XCTestCase {
    var service: HardcoverService { LiveHardcover.service }

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        guard LiveConfig.token != nil else {
            throw XCTSkip("Live Hardcover tests are opt-in. Set TEST_RUNNER_DJ_LIVE_TOKEN_FILE (see docs/LIVE_TESTING.md).")
        }
    }

    /// Records an observation in the result bundle and the test log. Never pass the token.
    func record(_ name: String, _ text: String) {
        XCTContext.runActivity(named: "\(name): \(text)") { activity in
            let attachment = XCTAttachment(string: text)
            attachment.name = name
            attachment.lifetime = .keepAlways
            activity.add(attachment)
        }
    }

    var today: String { HardcoverDateFormat.string(from: .now) }

    /// Polls until `probe` returns a value, because Hardcover's reads can lag its writes by a few seconds.
    func eventually<T>(
        timeout: TimeInterval = 20,
        interval: Duration = .seconds(2),
        _ probe: () async throws -> T?
    ) async throws -> T? {
        let deadline = Date.now.addingTimeInterval(timeout)
        repeat {
            if let value = try await probe() { return value }
            try await Task.sleep(for: interval)
        } while Date.now < deadline
        return try await probe()
    }

    /// The first search hit for each query, in order.
    func searchBookIds(_ queries: [String]) async throws -> [Int] {
        var ids: [Int] = []
        for query in queries {
            if let id = try await service.searchBooks(query: query, page: 1, perPage: 5).compactMap(\.id).first {
                ids.append(id)
            }
        }
        return ids
    }
}

/// Write tests: also need `DJ_LIVE_ALLOW_WRITES=1` and `DJ_LIVE_ACCOUNT` matching the token's account.
@MainActor
class LiveWriteTestCase: LiveTestCase {
    /// Well-known books with many editions, tried in order.
    static let candidateQueries = ["Project Hail Mary", "The Hobbit", "Dune", "Pride and Prejudice", "The Martian"]

    override func setUp() async throws {
        try await super.setUp()
        guard LiveConfig.allowsWrites else {
            throw XCTSkip("Write tests change the account. Set TEST_RUNNER_DJ_LIVE_ALLOW_WRITES=1 for a throwaway account only.")
        }
        guard let expected = LiveConfig.expectedAccount else {
            throw XCTSkip("Write tests need TEST_RUNNER_DJ_LIVE_ACCOUNT set to the throwaway account's username.")
        }
        let me = try await service.validateToken()
        guard me.username.caseInsensitiveCompare(expected) == .orderedSame else {
            throw LiveSetupError.wrongAccount
        }
    }

    /// A well-known book that is not in the test account's library, so the test can add and remove it freely.
    func bookNotInLibrary() async throws -> Int {
        for bookId in try await searchBookIds(Self.candidateQueries) {
            if try await service.fetchUserBookDetail(bookId: bookId) == nil {
                return bookId
            }
        }
        throw LiveSetupError.noCandidate("a well-known book that is not in the test library")
    }

    /// An edition of the book with a page count, most popular first.
    func printEdition(of bookId: Int) async throws -> HardcoverEdition {
        let editions = try await service.getEditionsByBookId(bookId)
        if let edition = editions.first(where: { ($0.pages ?? 0) > 0 && ($0.audio_seconds ?? 0) == 0 }) ?? editions.first {
            return edition
        }
        throw LiveSetupError.noCandidate("an edition of book \(bookId)")
    }

    /// Adds the book to the library, makes the entry Private right away (so later status, rating and
    /// review writes don't show up as public activity on the account), and removes it again when the
    /// test ends, pass or fail.
    func insertTemporaryUserBook(bookId: Int, statusId: Int, editionId: Int? = nil) async throws -> HardcoverUserBook {
        let userBook = try await service.insertUserBook(bookId: bookId, statusId: statusId, editionId: editionId)
        let userBookId = userBook.id
        addTeardownBlock { @MainActor in
            try? await LiveHardcover.service.deleteUserBook(id: userBookId)
        }
        try await service.updateUserBookPrivacy(id: userBookId, privacySettingId: 3, privateNotes: nil)
        let isPrivate = try await eventually { () async throws -> Bool? in
            try await self.service.fetchUserBookDetail(bookId: bookId)?.privacy_setting_id == 3 ? true : nil
        }
        guard isPrivate == true else {
            throw LiveSetupError.noCandidate("a Private temporary library entry (privacy did not change to 3)")
        }
        return userBook
    }
}

// MARK: - Small decoding helpers for checks the app does not need

/// A list's id, name, privacy and size.
struct LiveListSummary: Decodable, Sendable {
    let id: Int
    let name: String?
    let slug: String?
    let privacy_setting_id: Int?
    let books_count: Int?
}

struct LiveMeListSummaries: Decodable, Sendable {
    let lists: [LiveListSummary]
}

extension LiveTestCase {
    /// The signed-in user's lists matching a `lists_bool_exp` filter.
    func myLists(where filter: [String: Any]) async throws -> [LiveListSummary] {
        let query = """
        query LiveMyLists($where: lists_bool_exp!) {
            me {
                lists(where: $where, order_by: { id: asc }) {
                    id
                    name
                    slug
                    privacy_setting_id
                    books_count
                }
            }
        }
        """
        let me: [LiveMeListSummaries] = try await LiveHardcover.client.execute(
            query: query,
            variables: ["where": filter],
            responseKeyPath: "me",
            responseType: [LiveMeListSummaries].self
        )
        return me.first?.lists ?? []
    }
}

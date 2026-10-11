import XCTest
import SwiftData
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
    /// A probe (one read against Hardcover) did not answer in time.
    case probeTimedOut(TimeInterval)
    /// A check the rest of the test depends on failed. The failure is already recorded.
    case stopped(String)

    var errorDescription: String? {
        switch self {
        case .wrongAccount:
            return "Refusing to write: the token does not belong to the account named in DJ_LIVE_ACCOUNT. Nothing was changed."
        case .noCandidate(let what):
            return "Could not find \(what) to test with. Nothing was changed."
        case .probeTimedOut(let seconds):
            return "A Hardcover read did not answer within \(Int(seconds)) s."
        case .stopped(let reason):
            return "Stopped: \(reason)"
        }
    }
}

// MARK: - Base classes

/// Every live test skips unless a token is configured.
///
/// Tests stop on a failed precondition by throwing (`try XCTUnwrap`, `require`), never with
/// `continueAfterFailure = false`. In an async test that has async teardown blocks, a failed assertion with
/// `continueAfterFailure = false` makes XCTest try to interrupt the test, and it then waits forever for the
/// `@MainActor` teardown block while the interrupted test still holds the main actor. That is what hung
/// `testReadLifecycleKeepsOneOpenRead` for 35+ minutes on 2026-10-11 (the session log ends with "Preparing to
/// exit process to interrupt test ... entering indefinite wait loop").
@MainActor
class LiveTestCase: XCTestCase {
    var service: HardcoverService { LiveHardcover.service }

    /// The longest one probe in `eventually` may take, so a stuck request cannot stall a test.
    static let probeTimeout: TimeInterval = 45

    override func setUp() async throws {
        try await super.setUp()
        // Keep going after a failed assertion. Checks that later steps depend on throw instead (see above).
        continueAfterFailure = true
        // Enforced only when test timeouts are on (`-test-timeouts-enabled YES`, see docs/LIVE_TESTING.md).
        executionTimeAllowance = 240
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

    /// Records a failure and stops the test (by throwing) when a check that later steps depend on fails.
    func require(
        _ condition: Bool,
        _ message: @autoclosure () -> String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        guard !condition else { return }
        let text = message()
        XCTFail(text, file: file, line: line)
        throw LiveSetupError.stopped(text)
    }

    /// Polls until `probe` returns a value, because Hardcover's reads can lag its writes by a few seconds.
    /// Returns nil once `timeout` has passed. Each probe is limited to `probeTimeout`, so the whole call ends
    /// within about `timeout + probeTimeout` even if a request never answers.
    func eventually<T: Sendable>(
        timeout: TimeInterval = 20,
        interval: Duration = .seconds(2),
        _ probe: @escaping @MainActor @Sendable () async throws -> T?
    ) async throws -> T? {
        let deadline = Date.now.addingTimeInterval(timeout)
        while true {
            if let value = try await withTimeout(Self.probeTimeout, probe) { return value }
            if Date.now >= deadline { return nil }
            try await Task.sleep(for: interval)
        }
    }

    /// Checks that `condition` holds on every probe for `duration` (a status change that must leave the reads
    /// alone). Returns the last value, or nil as soon as the condition fails.
    func stays<T: Sendable>(
        for duration: TimeInterval = 6,
        interval: Duration = .seconds(2),
        _ probe: @escaping @MainActor @Sendable () async throws -> T?
    ) async throws -> T? {
        let end = Date.now.addingTimeInterval(duration)
        var last: T?
        repeat {
            guard let value = try await withTimeout(Self.probeTimeout, probe) else { return nil }
            last = value
            try await Task.sleep(for: interval)
        } while Date.now < end
        return last
    }

    /// Runs `operation`, or throws `probeTimedOut` if it has not finished after `seconds` (and cancels it).
    func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ operation: @escaping @MainActor @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw LiveSetupError.probeTimedOut(seconds)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw LiveSetupError.probeTimedOut(seconds) }
            return first
        }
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
    /// The in-memory store behind `useAppWritePath()`. Kept alive for the whole test.
    private var appContainer: ModelContainer?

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

    /// Adds the book to the library as Private from the start (`insert_user_book` with
    /// `privacy_setting_id: 3`), so its status, rating and review writes never show up as public activity on
    /// the account, and removes it again when the test ends, pass or fail.
    func insertTemporaryUserBook(bookId: Int, statusId: Int, editionId: Int? = nil) async throws -> HardcoverUserBook {
        let userBook = try await service.insertUserBook(
            bookId: bookId,
            statusId: statusId,
            editionId: editionId,
            privacySettingId: Self.privatePrivacySettingId
        )
        let userBookId = userBook.id
        addTeardownBlock {
            try? await LiveHardcover.service.deleteUserBook(id: userBookId)
        }
        try require(
            userBook.privacy_setting_id == Self.privatePrivacySettingId,
            "insert_user_book did not create a Private entry (privacy_setting_id \(userBook.privacy_setting_id.map(String.init) ?? "nil"))"
        )
        return userBook
    }

    static let privatePrivacySettingId = 3

    // MARK: - The app's own write path

    /// Points the app's shared queue and library at the live service with an in-memory store, so a test can
    /// write through `ReadingProgressManager` and `MutationQueue` exactly as the app does. Restored in teardown.
    func useAppWritePath() throws {
        let container = try ModelContainer(
            for: Schema(AppEnvironment.schemaModels),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        appContainer = container
        Self.detachAppWritePath()
        MutationQueue.shared.connectivityCheck = { true }
        MutationQueue.shared.configure(service: LiveHardcover.service, context: container.mainContext)
        LibraryManager.shared.configure(service: LiveHardcover.service, context: container.mainContext)
        addTeardownBlock { @MainActor in
            Self.detachAppWritePath()
        }
    }

    private static func detachAppWritePath() {
        LibraryManager.shared.resetState(clearConfiguration: true)
        MutationQueue.shared.resetState(clearConfiguration: true)
        SyncManager.shared.resetState()
    }

    /// Sends whatever the app queued and waits for the queue (including its look-ups for Hardcover's read)
    /// to finish. Fails the test if rows are left or failed.
    func drainAppQueue(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await withTimeout(120) {
            await MutationQueue.shared.processQueue(userInitiated: true)
            while MutationQueue.shared.isProcessing {
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        let failed = MutationQueue.shared.failedMutations()
        try require(failed.isEmpty, "The app's queue failed: \(failed.map { "\($0.type): \($0.lastError ?? "")" })", file: file, line: line)
        try require(MutationQueue.shared.pendingCount() == 0, "The app's queue still has \(MutationQueue.shared.pendingCount()) rows", file: file, line: line)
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

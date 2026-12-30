import XCTest
@testable import Dustjacket

/// Hardcover's limits (Free plan): a 10-token burst refilled at 1 token a second, one token per top-level
/// field, 429 when the bucket is empty, 403 `request_exceeds_capacity` when one request has more fields
/// than the burst. Formats were checked live on 2026-10-10 (docs/LIVE_RESULTS.md).
final class RateLimitTests: XCTestCase {
    // MARK: - Cost counting

    func testSingleRootFieldCostsOne() {
        XCTAssertEqual(GraphQLOperationCost.topLevelFieldCount(in: "{ me { id username } }"), 1)
        XCTAssertEqual(GraphQLOperationCost.topLevelFieldCount(in: """
        query UserBooksPage($where: user_books_bool_exp!, $limit: Int!) {
            me {
                user_books(where: $where, limit: $limit, order_by: [{ created_at: desc }]) {
                    id
                    open_reads: user_book_reads(where: { finished_at: { _is_null: true } }) { id }
                    book { id title }
                }
            }
        }
        """), 1)
    }

    func testAliasesCountSeparately() {
        XCTAssertEqual(GraphQLOperationCost.topLevelFieldCount(in: "{ me { id } m2: me { id } }"), 2)
        XCTAssertEqual(GraphQLOperationCost.topLevelFieldCount(in: "{ a: me { id }, b: me { id }, c: me { id } }"), 3)
    }

    func testMutationWithSeveralRootsCostsEach() {
        let query = """
        mutation Two($id: Int!) {
            delete_list_book(id: $id) { id }
            edition_owned(id: $id) { id list_book { id } }
        }
        """
        XCTAssertEqual(GraphQLOperationCost.topLevelFieldCount(in: query), 2)
        XCTAssertTrue(GraphQLOperationCost.isMutation(query))
        XCTAssertFalse(GraphQLOperationCost.isMutation("query Q { me { id } }"))
        XCTAssertFalse(GraphQLOperationCost.isMutation("{ me { id } }"))
        XCTAssertTrue(GraphQLOperationCost.isMutation("  # comment\n mutation { delete_list_book(id: 1) { id } }"))
    }

    func testBracesInsideArgumentsStringsAndCommentsAreIgnored() {
        let query = """
        # { fake: field }
        query Q($where: lists_bool_exp = { name: { _eq: "{ not a field }" } }) {
            search(query: "{ a b c }", query_type: "books") { results }
            books(where: { id: { _in: [1, 2, 3] } }, limit: 1) @include(if: true) { id }
        }
        """
        XCTAssertEqual(GraphQLOperationCost.topLevelFieldCount(in: query), 2)
    }

    func testIntrospectionIsFreeButMinimumIsOne() {
        // Live: eight `__type` fields left the bucket at 9 of 10.
        XCTAssertEqual(GraphQLOperationCost.topLevelFieldCount(in: "{ __typename }"), 1)
        XCTAssertEqual(GraphQLOperationCost.topLevelFieldCount(in: "{ __typename me { id } }"), 1)
    }

    func testFragmentsAtTheRoot() {
        XCTAssertEqual(GraphQLOperationCost.topLevelFieldCount(in: "{ ...Root me { id } } fragment Root on query_root { books { id } }"), 2)
        XCTAssertEqual(GraphQLOperationCost.topLevelFieldCount(in: "{ ... on query_root { me { id } books { id } } }"), 2)
    }

    // MARK: - Token bucket

    func testBurstThenOneTokenPerSecond() async throws {
        let clock = FakeClock()
        let limiter = clock.limiter()
        for _ in 0..<10 { try await limiter.acquire(cost: 1) }
        XCTAssertEqual(clock.slept, 0, accuracy: 0.001, "The first 10 requests go out at once")

        try await limiter.acquire(cost: 1)
        XCTAssertEqual(clock.slept, 1, accuracy: 0.001, "The 11th waits for one token to refill")
    }

    func testCostIsChargedPerField() async throws {
        let clock = FakeClock()
        let limiter = clock.limiter()
        try await limiter.acquire(cost: 8)
        try await limiter.acquire(cost: 2)
        XCTAssertEqual(clock.slept, 0, accuracy: 0.001)
        try await limiter.acquire(cost: 3)
        XCTAssertEqual(clock.slept, 3, accuracy: 0.001)
    }

    func testBucketRefillsOverTimeUpToCapacity() async throws {
        let clock = FakeClock()
        let limiter = clock.limiter()
        try await limiter.acquire(cost: 10)
        let empty = await limiter.availableTokens
        XCTAssertEqual(empty, 0, accuracy: 0.001)
        clock.advance(4)
        let partly = await limiter.availableTokens
        XCTAssertEqual(partly, 4, accuracy: 0.001)
        clock.advance(60)
        let full = await limiter.availableTokens
        XCTAssertEqual(full, 10, accuracy: 0.001, "Never more than the burst capacity")
    }

    func testCostAboveCapacityThrowsWithoutWaiting() async {
        let clock = FakeClock()
        let limiter = clock.limiter()
        do {
            try await limiter.acquire(cost: 11)
            XCTFail("Expected requestExceedsCapacity")
        } catch GraphQLClientError.requestExceedsCapacity(let cost, let capacity) {
            XCTAssertEqual(cost, 11)
            XCTAssertEqual(capacity, 10)
        } catch {
            XCTFail("Unexpected \(error)")
        }
        XCTAssertEqual(clock.slept, 0)
    }

    func testPenaltyBlocksTheNextRequest() async throws {
        let clock = FakeClock()
        let limiter = clock.limiter()
        await limiter.penalize(for: 2)
        try await limiter.acquire(cost: 1)
        XCTAssertEqual(clock.slept, 2, accuracy: 0.001)
    }

    func testServerReportedRemainingDrainsTheLocalBucket() async throws {
        let clock = FakeClock()
        let limiter = clock.limiter()
        await limiter.observe(remaining: 2, dailyRemaining: 4000)
        try await limiter.acquire(cost: 2)
        XCTAssertEqual(clock.slept, 0, accuracy: 0.001)
        try await limiter.acquire(cost: 1)
        XCTAssertEqual(clock.slept, 1, accuracy: 0.001)
        let daily = await limiter.dailyRemaining
        XCTAssertEqual(daily, 4000)
    }

    // MARK: - Retry policy

    func testBackoffIsExponentialWithJitterAndHonorsRetryAfter() {
        let policy = RateLimitRetryPolicy(maxAttempts: 3, baseDelay: 1, maxDelay: 30, jitter: 0.25)
        XCTAssertEqual(policy.delay(attempt: 1, retryAfter: nil, random: 0.5), 1, accuracy: 0.001)
        XCTAssertEqual(policy.delay(attempt: 2, retryAfter: nil, random: 0.5), 2, accuracy: 0.001)
        XCTAssertEqual(policy.delay(attempt: 3, retryAfter: nil, random: 0), 3, accuracy: 0.001)
        XCTAssertEqual(policy.delay(attempt: 3, retryAfter: nil, random: 1), 5, accuracy: 0.001)
        XCTAssertEqual(policy.delay(attempt: 10, retryAfter: nil, random: 0.5), 30, accuracy: 0.001)
        XCTAssertEqual(policy.delay(attempt: 1, retryAfter: 7, random: 0.9), 7, accuracy: 0.001)
    }

    func testRetryAfterHeaderParsing() throws {
        let url = URL(string: "https://api.hardcover.app/v1/graphql")!
        let seconds = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "3"]))
        XCTAssertEqual(RateLimitRetryPolicy.retryAfter(from: seconds), 3)

        let now = Date(timeIntervalSince1970: 1_791_687_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let httpDate = formatter.string(from: now.addingTimeInterval(5))
        let date = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": httpDate]))
        XCTAssertEqual(try XCTUnwrap(RateLimitRetryPolicy.retryAfter(from: date, now: now)), 5, accuracy: 1)

        let none = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: [:]))
        XCTAssertNil(RateLimitRetryPolicy.retryAfter(from: none))
    }

    // MARK: - Client

    func testReadIsRetriedAfter429AndWaitsRetryAfter() async throws {
        let clock = FakeClock()
        let transport = ScriptedTransport([
            .status(429, headers: ["Retry-After": "2"], body: #"{"error":"Too Many Requests"}"#),
            .status(200, body: #"{"data":{"me":[{"id":1}]}}"#)
        ])
        let client = GraphQLClient(session: transport, rateLimiter: clock.limiter(), tokenProvider: { "t" })

        let result: [IDOnly] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [IDOnly].self)

        XCTAssertEqual(result.first?.id, 1)
        XCTAssertEqual(transport.requestCount, 2)
        XCTAssertGreaterThanOrEqual(clock.slept, 2, "The retry waits for Retry-After")
    }

    func testReadGivesUpAfterThreeAttempts() async throws {
        let clock = FakeClock()
        let transport = ScriptedTransport(Array(repeating: .status(429, headers: ["Retry-After": "1"], body: "{}"), count: 5))
        let client = GraphQLClient(session: transport, rateLimiter: clock.limiter(), tokenProvider: { "t" })
        do {
            let _: [IDOnly] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [IDOnly].self)
            XCTFail("Expected rateLimited")
        } catch GraphQLClientError.rateLimited {
            XCTAssertEqual(transport.requestCount, 3)
        }
    }

    func testMutationIsNotRetriedAfter429() async throws {
        let clock = FakeClock()
        let transport = ScriptedTransport([
            .status(429, headers: ["Retry-After": "1"], body: "{}"),
            .status(200, body: #"{"data":{"delete_list_book":{"id":1}}}"#)
        ])
        let client = GraphQLClient(session: transport, rateLimiter: clock.limiter(), tokenProvider: { "t" })
        do {
            let _: IDOnly? = try await client.execute(
                query: "mutation M($id: Int!) { delete_list_book(id: $id) { id } }",
                variables: ["id": 1], responseKeyPath: "delete_list_book", responseType: IDOnly?.self
            )
            XCTFail("Expected rateLimited")
        } catch GraphQLClientError.rateLimited(let retryAfter) {
            XCTAssertEqual(retryAfter, 1, "The queue needs to know how long to wait")
            XCTAssertEqual(transport.requestCount, 1, "The queue replays writes; the client sends a write once")
        }
    }

    func testOversizedRequestIsRejectedLocally() async {
        let transport = ScriptedTransport([])
        let client = GraphQLClient(session: transport, rateLimiter: FakeClock().limiter(), tokenProvider: { "t" })
        let query = "{ " + (0..<11).map { "m\($0): me { id }" }.joined(separator: " ") + " }"
        do {
            let _: [IDOnly] = try await client.execute(query: query, variables: nil, responseKeyPath: "m0", responseType: [IDOnly].self)
            XCTFail("Expected requestExceedsCapacity")
        } catch GraphQLClientError.requestExceedsCapacity(let cost, _) {
            XCTAssertEqual(cost, 11)
            XCTAssertEqual(transport.requestCount, 0, "Nothing is sent")
        } catch {
            XCTFail("Unexpected \(error)")
        }
    }

    func testServer403RequestExceedsCapacityIsSurfacedClearly() async {
        let body = #"{"errors": ["request_exceeds_capacity"], "message": "This request has 11 top-level fields, which exceeds your tier's burst capacity of 10. Split it into smaller requests."}"#
        let transport = ScriptedTransport([.status(403, body: body)])
        let client = GraphQLClient(session: transport, rateLimiter: FakeClock().limiter(), tokenProvider: { "t" })
        do {
            let _: [IDOnly] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [IDOnly].self)
            XCTFail("Expected requestExceedsCapacity")
        } catch let error as GraphQLClientError {
            guard case .requestExceedsCapacity = error else { return XCTFail("Unexpected \(error)") }
            XCTAssertNotNil(error.errorDescription)
        } catch {
            XCTFail("Unexpected \(error)")
        }
    }

    func testOther403StaysAnHTTPError() async {
        let transport = ScriptedTransport([.status(403, body: #"{"error":"ilike and related operations are not permitted on this server."}"#)])
        let client = GraphQLClient(session: transport, rateLimiter: FakeClock().limiter(), tokenProvider: { "t" })
        do {
            let _: [IDOnly] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [IDOnly].self)
            XCTFail("Expected httpError")
        } catch GraphQLClientError.httpError(let code) {
            XCTAssertEqual(code, 403)
        } catch {
            XCTFail("Unexpected \(error)")
        }
    }

    // MARK: - Queue classification

    func testQueueTreats429AsNotAppliedAndCapacityAsPermanent() {
        for type in ["insert_user_book_read", "mark_edition_owned", "insert_reading_journal", "update_user_book"] {
            XCTAssertEqual(MutationQueue.classify(GraphQLClientError.rateLimited(retryAfter: nil), mutationType: type), .transient, type)
            XCTAssertEqual(MutationQueue.classify(GraphQLClientError.httpError(statusCode: 429), mutationType: type), .transient, type)
            XCTAssertEqual(MutationQueue.classify(GraphQLClientError.requestExceedsCapacity(cost: 11, capacity: 10), mutationType: type), .permanent, type)
        }
        XCTAssertFalse(MutationQueue.mayHaveApplied(GraphQLClientError.rateLimited(retryAfter: nil)))
        XCTAssertFalse(MutationQueue.mayHaveApplied(GraphQLClientError.requestExceedsCapacity(cost: 11, capacity: 10)))
    }
}

// MARK: - Request fan-out

@MainActor
final class RequestFanOutTests: XCTestCase {
    private var container: Any?

    override func setUp() async throws {
        try await super.setUp()
        resetSharedState()
    }

    override func tearDown() async throws {
        await waitForQueueToSettle()
        resetSharedState()
        container = nil
        try await super.tearDown()
    }

    func testScreensShareOneLibraryLoadAndForegroundIsThrottled() async throws {
        let made = try makeInMemoryModelContainer()
        container = made
        let service = TestHardcoverService()
        service.fetchAllUserBooksDelay = .milliseconds(100)
        let manager = LibraryManager.shared
        manager.configure(service: service, context: made.mainContext)
        MutationQueue.shared.configure(service: service, context: made.mainContext)

        // Launch: the root view, Home and Library all ask for the library at once.
        async let a: Void = manager.fetchLibrary()
        async let b: Void = manager.fetchLibrary()
        async let c: Void = manager.fetchLibrary(refresh: true)
        _ = await (a, b, c)
        XCTAssertEqual(service.fetchAllUserBooksCalls, 1, "Concurrent callers join one load")

        await manager.fetchLibrary()
        XCTAssertEqual(service.fetchAllUserBooksCalls, 1, "A screen appearing later reuses the loaded library")

        await manager.refreshOnForeground()
        XCTAssertEqual(service.fetchAllUserBooksCalls, 1, "Returning to the app straight away does not reload")

        await manager.refreshOnForeground(now: Date.now.addingTimeInterval(LibraryManager.foregroundRefreshInterval + 1))
        XCTAssertEqual(service.fetchAllUserBooksCalls, 2)
    }

    func testGoalsAreNotRefetchedOnEveryAppearance() async throws {
        let service = TestHardcoverService()
        let goals = GoalManager.shared
        goals.configure(service: service)
        await goals.fetchGoals()
        await goals.fetchGoals()
        XCTAssertEqual(service.getUserGoalsCalls, 1)
        await goals.fetchGoals(force: true)
        XCTAssertEqual(service.getUserGoalsCalls, 2)
        await goals.fetchGoals(now: Date.now.addingTimeInterval(GoalManager.freshness + 1))
        XCTAssertEqual(service.getUserGoalsCalls, 3)
        goals.resetState(clearConfiguration: true)
    }
}

// MARK: - Helpers

private struct IDOnly: Decodable { let id: Int }

/// A clock whose sleeps advance time instantly, so waits can be measured without waiting.
final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 1_000
    private var totalSlept: TimeInterval = 0

    var now: TimeInterval { lock.withLock { time } }
    var slept: TimeInterval { lock.withLock { totalSlept } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { time += seconds }
    }

    func limiter(capacity: Int = 10) -> HardcoverRateLimiter {
        HardcoverRateLimiter(
            capacity: capacity,
            refillPerSecond: 1,
            now: { [self] in now },
            sleep: { [self] seconds in
                lock.withLock {
                    time += seconds
                    totalSlept += seconds
                }
            }
        )
    }
}

/// Replies with scripted responses in order.
final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
    struct Reply {
        var status: Int
        var headers: [String: String]
        var body: String

        static func status(_ status: Int, headers: [String: String] = [:], body: String) -> Reply {
            Reply(status: status, headers: headers, body: body)
        }
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) {
        self.replies = replies
    }

    var requestCount: Int { lock.withLock { requests.count } }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let reply: Reply = try lock.withLock {
            requests.append(request)
            guard !replies.isEmpty else { throw URLError(.badServerResponse) }
            return replies.removeFirst()
        }
        var headers = reply.headers
        headers["Content-Type"] = "application/json"
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: headers)!
        return (Data(reply.body.utf8), response)
    }
}

import XCTest
@testable import Dustjacket

/// Regression tests for write selections checked against `docs/reference/hardcover-schema.graphql`,
/// the GraphQL client's handling of null roots and rejected tokens, and smaller review fixes.
final class WritePathTests: XCTestCase {
    // MARK: - Selections (schema)

    func testDeleteListSelectsSuccessNotId() async throws {
        // ListDeleteType { success: Boolean! } has no `id`.
        let client = RecordingGraphQLClient(nextResult: HardcoverSuccessResponse(success: true))
        try await HardcoverService(client: client).deleteList(id: 5)

        XCTAssertEqual(client.lastResponseKeyPath, "delete_list")
        let selection = client.lastQuery?
            .components(separatedBy: "delete_list(id: $id) {").last?
            .components(separatedBy: "}").first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(selection, "success")
    }

    func testDeleteListThrowsWhenHardcoverReportsNoSuccess() async {
        let client = RecordingGraphQLClient(nextResult: HardcoverSuccessResponse(success: false))
        do {
            try await HardcoverService(client: client).deleteList(id: 5)
            XCTFail("Expected an error")
        } catch {}
    }

    func testDeleteGoalUsesLiveDeleteGoal() async throws {
        // Live introspection (2026-10-10): `delete_goal(id:)` exists; `delete_goals_by_pk` does not.
        let client = RecordingGraphQLClient(nextResult: Optional<HardcoverMutationResponse>.none as Any)
        try await HardcoverService(client: client).deleteGoal(id: 9)

        XCTAssertEqual(client.lastResponseKeyPath, "delete_goal")
        XCTAssertTrue(client.lastQuery?.contains("delete_goal(id: $id)") == true)
        XCTAssertFalse(client.lastQuery?.contains("delete_goals_by_pk") == true)
    }

    func testDeleteGoalSurfacesErrors() async {
        let client = RecordingGraphQLClient(nextResult: Optional(HardcoverMutationResponse(id: nil, errors: ["Not yours"])) as Any)
        do {
            try await HardcoverService(client: client).deleteGoal(id: 9)
            XCTFail("Expected an error")
        } catch GraphQLClientError.graphQLErrors(let messages) {
            XCTAssertEqual(messages, ["Not yours"])
        } catch {
            XCTFail("Unexpected \(error)")
        }
    }

    func testInsertGoalWithoutAnIdThrows() async {
        let client = RecordingGraphQLClient(nextResult: HardcoverMutationResponse(id: nil, errors: nil))
        do {
            _ = try await HardcoverService(client: client).insertGoal(metric: "books", goal: 1, startDate: "2026-01-01", endDate: "2026-12-31", description: "", privacySettingId: 3)
            XCTFail("Expected noData")
        } catch {}
    }

    func testDeletesAcceptANullResultAsAlreadyGone() async throws {
        let client = RecordingGraphQLClient(nextResult: Optional<HardcoverOptionalIDResponse>.none as Any)
        let service = HardcoverService(client: client)
        try await service.deleteUserBook(id: 1)
        try await service.removeBookFromList(listBookId: 2)
    }

    func testZeroRatingIsSentAsAnExplicitNull() async throws {
        let client = RecordingGraphQLClient(nextResult: HardcoverUserBookMutationResponse(id: 1, error: nil, user_book: makeUserBook()))
        _ = try await HardcoverService(client: client).updateUserBook(id: 1, statusId: nil, rating: 0, editionId: nil)

        let object = try XCTUnwrap(client.lastVariables?["object"] as? [String: Any])
        XCTAssertTrue(object["rating"] is NSNull)
    }

    func testOwnedRowLookupIsFilteredByEdition() async throws {
        let client = RecordingGraphQLClient(nextResult: [HardcoverMeLists(lists: [])])
        _ = try await HardcoverService(client: client).ownedListRowId(editionId: 70)

        XCTAssertEqual(client.lastVariables?["editionId"] as? Int, 70)
        XCTAssertTrue(client.lastQuery?.contains("edition_id: { _eq: $editionId }") == true)
        XCTAssertTrue(client.lastQuery?.contains("limit: 1") == true)
    }

    func testWishlistIsFoundByNameEvenIfItsPrivacyChanged() async throws {
        let client = RecordingGraphQLClient(nextResult: [HardcoverMeLists(lists: [makeList(id: 31, name: HardcoverService.wishlistName)])])
        let id = try await HardcoverService(client: client).findOrCreateWishlistListId()

        XCTAssertEqual(id, 31)
        XCTAssertFalse(client.lastQuery?.contains("privacy_setting_id: { _eq: 3 }") == true)
    }

    // MARK: - GraphQL client

    func testNullRootDecodesAsNilInsteadOfCrashing() async throws {
        let client = GraphQLClient(session: StubURLProtocol.session(json: #"{"data":{"delete_list_book":null}}"#), tokenProvider: { "t" })
        let result: HardcoverOptionalIDResponse? = try await client.execute(
            query: "mutation", variables: nil, responseKeyPath: "delete_list_book", responseType: HardcoverOptionalIDResponse?.self
        )
        XCTAssertNil(result)
    }

    func testNullRootForANonOptionalTypeThrows() async {
        let client = GraphQLClient(session: StubURLProtocol.session(json: #"{"data":{"edition_owned":null}}"#), tokenProvider: { "t" })
        do {
            let _: HardcoverListBookIDResponse = try await client.execute(
                query: "mutation", variables: nil, responseKeyPath: "edition_owned", responseType: HardcoverListBookIDResponse.self
            )
            XCTFail("Expected a decoding error")
        } catch {
            XCTAssertTrue(error is GraphQLClientError)
        }
    }

    func testInvalidJWTErrorIsTreatedAsUnauthorized() async {
        let body = #"{"errors":[{"message":"Could not verify JWT","extensions":{"code":"invalid-jwt"}}]}"#
        let client = GraphQLClient(session: StubURLProtocol.session(json: body), tokenProvider: { "t" })
        do {
            let _: [HardcoverUser] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [HardcoverUser].self)
            XCTFail("Expected unauthorized")
        } catch GraphQLClientError.unauthorized {
        } catch {
            XCTFail("Expected unauthorized, got \(error)")
        }
    }

    // MARK: - Smaller fixes

    func testDatesAreGregorianWhateverTheDeviceCalendar() throws {
        var components = DateComponents()
        components.year = 2026
        components.month = 10
        components.day = 10
        components.hour = 12
        let date = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: components))

        XCTAssertEqual(HardcoverDateFormat.string(from: date), "2026-10-10")
        // A Buddhist-calendar device must still send the Gregorian year.
        XCTAssertNotEqual(HardcoverDateFormat.string(from: date, calendar: Calendar(identifier: .buddhist)), "2026-10-10")
        XCTAssertEqual(HardcoverDateFormat.string(from: HardcoverDateFormat.date(from: "2026-10-10")!), "2026-10-10")
    }

    func testAudiobookProgressBarUsesListenedTime() {
        let book = Book(from: makeBookModel(id: 1)).with(
            progressPercent: .some(nil),
            progressSeconds: .some(10_800),
            editionFormat: .some("Audiobook"),
            editionAudioSeconds: .some(36_000)
        )
        XCTAssertEqual(book.progressFraction ?? 0, 0.3, accuracy: 0.0001)
    }

    func testPercentStartsFromCurrentPagesWhenThePercentIsUnknown() {
        XCTAssertEqual(ProgressUpdateSheet.initialPercent(currentPercent: 0, currentPage: 150, totalPages: 300, currentSeconds: 0, totalSeconds: nil, isAudiobook: false), 50)
        XCTAssertEqual(ProgressUpdateSheet.initialPercent(currentPercent: 0, currentPage: 0, totalPages: nil, currentSeconds: 1800, totalSeconds: 3600, isAudiobook: true), 50)
        XCTAssertEqual(ProgressUpdateSheet.initialPercent(currentPercent: 42, currentPage: 150, totalPages: 300, currentSeconds: 0, totalSeconds: nil, isAudiobook: false), 42)
    }

    func testReadEditsOfferTheMatchingStatus() {
        // Finishing the open read while Currently Reading offers Read.
        XCTAssertEqual(ReadHistoryView.statusSuggestionIsMarkRead(wasOpen: true, nowFinished: true, isLatestRead: true, statusId: 2), true)
        // Reopening the latest read while Read offers Currently Reading.
        XCTAssertEqual(ReadHistoryView.statusSuggestionIsMarkRead(wasOpen: false, nowFinished: false, isLatestRead: true, statusId: 3), false)
        // A date fix on an old read changes nothing.
        XCTAssertNil(ReadHistoryView.statusSuggestionIsMarkRead(wasOpen: false, nowFinished: true, isLatestRead: false, statusId: 3))
    }

    @MainActor
    func testReplacementTokenMustBelongToTheSameAccount() {
        let user = makeUser(id: 7, username: "reader")
        XCTAssertEqual(TokenReplacement.decision(for: user, signedInUserId: 7), .sameAccount)
        XCTAssertEqual(TokenReplacement.decision(for: user, signedInUserId: 8), .differentAccount(username: "reader"))
        XCTAssertEqual(TokenReplacement.decision(for: user, signedInUserId: nil), .unknownAccount(username: "reader"))
    }

    @MainActor
    func testSignOutResetsTheManagerConfiguration() throws {
        var called = false
        let original = SessionCleanup.onSignOut
        SessionCleanup.onSignOut = { called = true }
        defer { SessionCleanup.onSignOut = original }

        let container = try makeInMemoryModelContainer()
        SessionCleanup.signOut(context: container.mainContext)

        XCTAssertTrue(called, "Sign-out must let the next sign-in configure the managers again")
        resetSharedState()
    }

    @MainActor
    func testInvalidatingManagersAllowsConfiguringAgain() {
        AppEnvironment.shared.invalidateManagers()
        XCTAssertFalse(AppEnvironment.shared.managersConfigured)
    }
}

// MARK: - Planner (existing copies and unmigrated books)

final class MigrationPlannerRegressionTests: XCTestCase {
    private func source(_ name: String, bookIds: [Int]) -> LegacyDJSource {
        let parsed = LegacyDJList.parse(name)!
        return LegacyDJSource(listId: 1, name: name, ownership: parsed.ownership, format: parsed.format, bookIds: bookIds)
    }

    func testOwnedFormatAlreadyOwnedInAnotherEditionIsSkipped() {
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Owned · Hardback", bookIds: [1])],
            books: [1: MigrationBook(bookId: 1, inLibrary: true, userBookEditionId: nil, userBookEditionFormat: nil)],
            editions: [1: [MigrationEdition(editionId: 222, bookId: 1, format: .hardback, usersCount: 900)]],
            owned: [EditionKey(bookId: 1, editionId: 111)],
            wanted: [],
            ownedFormats: [BookFormatKey(bookId: 1, format: .hardback)]
        )
        XCTAssertTrue(plan.actions.isEmpty, "The user's own hardback is already owned; a second one must not be added")
        XCTAssertEqual(plan.alreadyDone.map(\.reason), [.alreadyOwned])
    }

    func testWantFormatAlreadyWishedOrOwnedIsSkipped() {
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Want · eBook", bookIds: [1])],
            books: [1: MigrationBook(bookId: 1, inLibrary: true, userBookEditionId: nil, userBookEditionFormat: nil)],
            editions: [1: [MigrationEdition(editionId: 30, bookId: 1, format: .ebook, usersCount: 10)]],
            owned: [],
            wanted: [],
            wantedFormats: [BookFormatKey(bookId: 1, format: .ebook)]
        )
        XCTAssertTrue(plan.actions.isEmpty)
    }

    func testBooksWithNoEditionInTheFormatAreReportedAsNotMigrated() {
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Owned · Audiobook", bookIds: [1])],
            books: [:],
            editions: [1: [MigrationEdition(editionId: 10, bookId: 1, format: .hardback, usersCount: 5)]],
            owned: [],
            wanted: []
        )
        XCTAssertTrue(plan.isEmpty)
        XCTAssertTrue(plan.alreadyDone.isEmpty, "An unmapped book is not 'already up to date'")
        XCTAssertEqual(plan.notMigrated.count, 1)
    }

    func testWantWithoutAnEditionStillSetsWantToRead() {
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Want · eBook", bookIds: [1])],
            books: [:],
            editions: [1: []],
            owned: [],
            wanted: []
        )
        XCTAssertEqual(plan.actions, [.setWantToRead(bookId: 1)])
        XCTAssertEqual(plan.notMigrated.count, 1)
    }
}

// MARK: - URL stub

/// Serves one fixed JSON body with HTTP 200 for every request.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var body = Data()

    static func session(json: String) -> URLSession {
        body = Data(json.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

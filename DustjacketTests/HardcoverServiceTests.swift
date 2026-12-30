import XCTest
@testable import Dustjacket

final class HardcoverServiceTests: XCTestCase {
    func testAuthorNamesLeaveOutNarratorsAndTranslators() throws {
        func names(_ credits: String) throws -> [String] {
            let book = #"{"id":10,"title":"T","contributions":[\#(credits)]}"#
            let model = try JSONDecoder().decode(HardcoverBook.self, from: Data(book.utf8))
            let row = try JSONDecoder().decode(TasteBookRow.self, from: Data(book.utf8))
            let edition = try JSONDecoder().decode(HardcoverEdition.self, from: Data(#"{"id":1,"book":\#(book)}"#.utf8))
            let found = Book(from: model).authorNames
            XCTAssertEqual(TasteBook(row: row).authors, found, "Taste and the library agree")
            XCTAssertEqual(Edition(from: edition).authorNames, found, "Editions and the library agree")
            return found
        }
        func credit(_ role: String?, _ name: String) -> String {
            #"{"contribution":\#(role.map { "\"\($0)\"" } ?? "null"),"author":{"id":1,"name":"\#(name)"}}"#
        }

        XCTAssertEqual(try names([credit("Narrator", "Reader"), credit(nil, "Ann"), credit("", "Bo")].joined(separator: ",")), ["Ann", "Bo"])
        XCTAssertEqual(try names([credit("author", "Ann"), credit("Translator", "Tom")].joined(separator: ",")), ["Ann"])
        XCTAssertEqual(try names(credit("Translator", "Tom")), ["Tom"], "Better than no name")
        XCTAssertEqual(try names([credit(nil, "Ann"), credit("Author", "Ann"), credit(nil, "Bo")].joined(separator: ",")), ["Ann", "Bo"])
        XCTAssertEqual(try names(#"{"contribution":null,"author":null},{"author":{"id":2,"name":null}},"# + credit(nil, "Ann")), ["Ann"])
        XCTAssertEqual(try names(""), [])
    }

    func testAnIncompleteBookDoesNotStopTheLibraryFromLoading() throws {
        let json = """
        [{"id":1,"status_id":1,"book":{"id":10,"title":null,"contributions":[{"author":null},{"author":{"id":5,"name":"Ann"}}],
          "book_series":[{"series":null,"position":1},{"series":{"id":7,"name":"Seven"},"position":2}]}},
         {"id":2,"status_id":3,"book":{"id":11,"title":"Whole"}}]
        """
        let rows = try JSONDecoder().decode([HardcoverUserBook].self, from: Data(json.utf8))
        let books = rows.map { Book(from: $0) }
        XCTAssertEqual(books.map(\.title), ["Untitled", "Whole"])
        XCTAssertEqual(books.first?.authorNames, ["Ann"])
        XCTAssertEqual(books.first?.seriesName, "Seven")

        let taste = try JSONDecoder().decode(TasteBookRow.self, from: Data(#"{"id":10,"title":null,"book_series":[{"series":null}]}"#.utf8))
        XCTAssertEqual(TasteBook(row: taste).title, "Untitled")
    }

    // MARK: - Request building (variables, not string-escaped GraphQL)

    func testSearchBooksSendsQueryAsVariable() async throws {
        let client = RecordingGraphQLClient(
            nextResult: HardcoverSearchResponse(
                results: HardcoverTypesenseResults(hits: nil, found: 0)
            )
        )
        let service = HardcoverService(client: client)
        let raw = "slash\\line\n\"quote\""

        _ = try await service.searchBooks(query: raw, page: 1, perPage: 20)

        XCTAssertEqual(client.lastResponseKeyPath, "search")
        XCTAssertEqual(client.lastVariables?["query"] as? String, raw)
        XCTAssertFalse(client.lastQuery?.contains(raw) == true)
    }

    func testInsertReadingJournalSendsObjectVariableWithRequiredTags() async throws {
        let client = RecordingGraphQLClient(
            nextResult: HardcoverMutationResponse(id: 1, errors: nil)
        )
        let service = HardcoverService(client: client)

        _ = try await service.insertReadingJournal(
            bookId: 7,
            event: "finished\"\nentry",
            entry: "note\\line",
            privacySettingId: 2
        )

        XCTAssertEqual(client.lastResponseKeyPath, "insert_reading_journal")
        let object = client.lastVariables?["object"] as? [String: Any]
        XCTAssertEqual(object?["event"] as? String, "finished\"\nentry")
        XCTAssertEqual(object?["entry"] as? String, "note\\line")
        XCTAssertEqual(object?["book_id"] as? Int, 7)
        XCTAssertEqual((object?["tags"] as? [Any])?.count, 0)
    }

    func testUpdateUserBookReviewSendsSlateVariable() async throws {
        let client = RecordingGraphQLClient(
            nextResult: HardcoverUserBookReadMutationResponse(id: 9, error: nil)
        )
        let service = HardcoverService(client: client)

        try await service.updateUserBookReview(id: 9, reviewText: "Loved it\n\n\"quoted\"", hasSpoilers: true)

        XCTAssertEqual(client.lastResponseKeyPath, "update_user_book")
        XCTAssertFalse(client.lastQuery?.contains("paragraph") == true)
        let object = client.lastVariables?["object"] as? [String: Any]
        XCTAssertEqual(object?["review_has_spoilers"] as? Bool, true)
        let slate = object?["review_slate"] as? [[String: Any]]
        XCTAssertEqual(slate?.count, 2)
        XCTAssertEqual(slate?.first?["type"] as? String, "paragraph")
    }

    func testGetUserBooksSendsEmptyWhereWhenUnfiltered() async throws {
        let client = RecordingGraphQLClient(nextResult: [HardcoverMeUserBooks(user_books: [])])
        let service = HardcoverService(client: client)

        _ = try await service.getUserBooks(statusId: nil, limit: 100, offset: 200)

        XCTAssertEqual((client.lastVariables?["where"] as? [String: Any])?.isEmpty, true)
        XCTAssertEqual(client.lastVariables?["limit"] as? Int, 100)
        XCTAssertEqual(client.lastVariables?["offset"] as? Int, 200)
    }

    func testGetUserBooksFiltersByStatusWhenRequested() async throws {
        let client = RecordingGraphQLClient(nextResult: [HardcoverMeUserBooks(user_books: [])])
        let service = HardcoverService(client: client)

        _ = try await service.getUserBooks(statusId: 2, limit: 50, offset: 0)

        let filter = client.lastVariables?["where"] as? [String: Any]
        let statusFilter = filter?["status_id"] as? [String: Any]
        XCTAssertEqual(statusFilter?["_eq"] as? Int, 2)
    }

    func testInsertUserBookReadSendsDatesReadInputWithoutPercentField() async throws {
        let client = RecordingGraphQLClient(
            nextResult: HardcoverUserBookReadMutationResponse(id: 42, error: nil)
        )
        let service = HardcoverService(client: client)
        let read = HardcoverReadInput(
            editionId: 70,
            startedAt: "2026-10-01",
            progressPages: 120
        )

        let id = try await service.insertUserBookRead(userBookId: 5, read: read)

        XCTAssertEqual(id, 42)
        XCTAssertEqual(client.lastResponseKeyPath, "insert_user_book_read")
        XCTAssertTrue(client.lastQuery?.contains("DatesReadInput") == true)
        let sent = client.lastVariables?["read"] as? [String: Any]
        XCTAssertEqual(sent?["edition_id"] as? Int, 70)
        XCTAssertEqual(sent?["started_at"] as? String, "2026-10-01")
        XCTAssertEqual(sent?["progress_pages"] as? Int, 120)
        XCTAssertNil(sent?["progress"])
        XCTAssertNil(sent?["finished_at"])
        XCTAssertNil(sent?["reading_format_id"], "Live DatesReadInput has no reading_format_id")
    }

    func testUpdateUserBookReadSendsExplicitNullForClearedFields() async throws {
        let client = RecordingGraphQLClient(
            nextResult: HardcoverUserBookReadMutationResponse(id: 3, error: nil)
        )
        let service = HardcoverService(client: client)

        try await service.updateUserBookRead(
            id: 3,
            read: HardcoverReadInput(progressSeconds: 900, clearing: [.finishedAt])
        )

        XCTAssertEqual(client.lastResponseKeyPath, "update_user_book_read")
        let sent = client.lastVariables?["read"] as? [String: Any]
        XCTAssertEqual(sent?["progress_seconds"] as? Int, 900)
        XCTAssertTrue(sent?["finished_at"] is NSNull)
    }

    func testMarkEditionOwnedPassesEditionIdAndReturnsListRowId() async throws {
        let client = RecordingGraphQLClient(
            nextResult: HardcoverListBookIDResponse(
                id: nil,
                list_book: HardcoverOptionalIDResponse(id: 77)
            )
        )
        let service = HardcoverService(client: client)

        let listBookId = try await service.markEditionOwned(editionId: 5)

        XCTAssertEqual(listBookId, 77)
        XCTAssertEqual(client.lastResponseKeyPath, "edition_owned")
        XCTAssertEqual(client.lastVariables?["id"] as? Int, 5)
    }

    func testAddEditionToListSendsEditionIdInListBookInput() async throws {
        let client = RecordingGraphQLClient(
            nextResult: HardcoverListBookIDResponse(id: 88, list_book: nil)
        )
        let service = HardcoverService(client: client)

        let listBookId = try await service.addEditionToList(bookId: 7, editionId: 70, listId: 3)

        XCTAssertEqual(listBookId, 88)
        let object = client.lastVariables?["object"] as? [String: Any]
        XCTAssertEqual(object?["book_id"] as? Int, 7)
        XCTAssertEqual(object?["edition_id"] as? Int, 70)
        XCTAssertEqual(object?["list_id"] as? Int, 3)
    }

    func testInsertGoalSendsConditionsRequiredBySchema() async throws {
        let client = RecordingGraphQLClient(
            nextResult: HardcoverMutationResponse(id: 4, errors: nil)
        )
        let service = HardcoverService(client: client)

        _ = try await service.insertGoal(
            metric: "books",
            goal: 12,
            startDate: "2026-01-01",
            endDate: "2026-12-31",
            description: "Read \"more\"",
            privacySettingId: 3
        )

        let object = client.lastVariables?["object"] as? [String: Any]
        XCTAssertNotNil(object?["conditions"] as? [String: Any])
        XCTAssertEqual(object?["privacy_setting_id"] as? Int, 3)
        XCTAssertEqual(object?["description"] as? String, "Read \"more\"")
    }

    // MARK: - Decoding

    func testOwnedListResponseDecodesEditionDetails() throws {
        let json = """
        [{"lists":[{"id":5,"name":"Owned","slug":"owned","list_books":[{
            "id":101,"book_id":7,"edition_id":70,"date_added":"2026-01-02T00:00:00Z",
            "book":{"id":7,"title":"Dune","slug":"dune","pages":412,"image":{"url":"https://img/x.jpg"},
                    "contributions":[{"author":{"id":3,"name":"Frank Herbert"}}],
                    "book_series":[]},
            "edition":{"id":70,"title":"Dune","isbn_13":null,"isbn_10":null,"edition_format":"Audiobook",
                       "physical_format":null,"pages":null,"audio_seconds":77400,"users_count":12,
                       "release_year":1965,"release_date":"1965-08-01","reading_format_id":2,
                       "reading_format":{"id":2,"format":"audio"},"publisher":{"name":"Ace"},
                       "image":{"url":"https://img/e.jpg"}}
        }]}]}]
        """.data(using: .utf8)!

        let lists = try JSONDecoder().decode([HardcoverMeLists].self, from: json)
        let row = try XCTUnwrap(lists.first?.lists.first?.list_books?.first)

        XCTAssertEqual(row.id, 101)
        XCTAssertEqual(row.edition_id, 70)
        XCTAssertEqual(row.book?.title, "Dune")
        XCTAssertEqual(row.edition?.audio_seconds, 77400)
        XCTAssertEqual(row.edition?.reading_format?.format, "audio")
        XCTAssertEqual(row.edition?.publisher?.name, "Ace")
        XCTAssertEqual(row.edition?.release_year, 1965)
        XCTAssertEqual(row.edition?.users_count, 12)
    }

    func testUserBookDetailDecodesReviewAndJournal() throws {
        let json = """
        [{"user_books":[{
            "id":9,"status_id":2,"rating":4.5,"created_at":null,"date_added":"2026-01-01","edition_id":70,
            "edition":null,"owned":true,"owned_copies":2,"privacy_setting_id":3,"private_notes":"keep",
            "review_raw":"Great book","review_has_spoilers":false,"reviewed_at":null,
            "review_slate":[{"type":"paragraph","children":[{"text":"Great book"}]}],
            "user_book_reads":[{"id":1,"progress":null,"progress_pages":120,"progress_seconds":null,
                                "started_at":"2026-01-02","finished_at":null,"edition_id":70}],
            "reading_journals":[{"id":3,"event":"progress","entry":null,"created_at":"2026-01-03",
                                 "privacy_setting_id":1,"edition_id":70}],
            "book":{"id":7,"title":"Dune","slug":"dune","pages":412,"image":null,
                    "contributions":null,"book_series":null}
        }]}]
        """.data(using: .utf8)!

        let users = try JSONDecoder().decode([HardcoverMeUserBooks].self, from: json)
        let userBook = try XCTUnwrap(users.first?.user_books.first)

        XCTAssertEqual(userBook.owned, true)
        XCTAssertEqual(userBook.owned_copies, 2)
        XCTAssertEqual(userBook.privacy_setting_id, 3)
        XCTAssertEqual(userBook.private_notes, "keep")
        XCTAssertEqual(userBook.reading_journals?.first?.event, "progress")
        XCTAssertEqual(userBook.user_book_reads?.first?.progress_pages, 120)
        XCTAssertEqual(
            ReviewSlate.reviewText(raw: userBook.review_raw, slate: userBook.review_slate),
            "Great book"
        )
    }

    func testUserBookIdResponseDecodesWhenEmbeddedUserBookIsPartial() throws {
        let json = """
        {"id":12,"error":null,"user_book":{"id":12}}
        """.data(using: .utf8)!

        let response = try JSONDecoder().decode(HardcoverUserBookIDMutationResponse.self, from: json)

        XCTAssertEqual(response.id, 12)
        XCTAssertEqual(response.user_book?.id, 12)
    }

    /// Live: `field 'created_at' not found in type: 'goals_order_by'`. Goals are ordered by id instead.
    func testGoalsQueryOrdersByAFieldGoalsOrderByHas() async throws {
        let client = RecordingGraphQLClient(nextResult: [HardcoverMeGoals(goals: [])])
        _ = try await HardcoverService(client: client).getUserGoals()
        let query = try XCTUnwrap(client.lastQuery)
        XCTAssertTrue(query.contains("goals(order_by: { id: desc })"))
        XCTAssertFalse(query.contains("created_at"))
    }

    /// Live: `field 'reading_format_id' not found in type: 'user_books'` (the schema snapshot still lists it).
    /// The detail query must not select it; the reading format comes from the edition.
    func testUserBookDetailDoesNotSelectUserBookReadingFormat() {
        let detail = HardcoverSelections.userBookDetail
        let withoutEdition = detail.replacingOccurrences(of: HardcoverSelections.edition, with: "")
        XCTAssertFalse(withoutEdition.contains("reading_format_id"))
    }
}

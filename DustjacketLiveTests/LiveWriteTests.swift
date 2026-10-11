import XCTest
@testable import Dustjacket

/// Write checks against the real Hardcover API, for a throwaway test account only.
///
/// Each test adds what it needs to a well-known book that is not in the test library, and removes it
/// again in its teardown blocks, which run even when the test fails. Observations that the app's design
/// depends on (for example whether `edition_owned` toggles) are recorded as attachments.
@MainActor
final class LiveWriteTests: LiveWriteTestCase {
    // MARK: - Library entry, status, rating and review

    /// insert_user_book, every status, a rating set and cleared, and a review_slate round trip.
    /// Verified behaviour (docs/LIVE_RESULTS.md): rating a Want to Read book makes it Read (3), clearing the
    /// rating keeps 3, and `review_raw` joins slate paragraphs with a blank line.
    func testUserBookStatusRatingAndReviewRoundTrip() async throws {
        let bookId = try await bookNotInLibrary()
        let inserted = try await insertTemporaryUserBook(bookId: bookId, statusId: 1)
        XCTAssertEqual(inserted.status_id, 1)
        XCTAssertEqual(inserted.book.id, bookId)

        for status in [2, 3, 4, 5, 6, 1] {
            let updated = try await service.updateUserBook(id: inserted.id, statusId: status, rating: nil, editionId: nil)
            XCTAssertEqual(updated.status_id, status, "update_user_book did not return status \(status)")
        }

        // Rating a Want to Read (1) book: Hardcover makes it Read (3), already in the mutation's reply.
        let rated = try await service.updateUserBook(id: inserted.id, statusId: nil, rating: 3.5, editionId: nil)
        XCTAssertEqual(rated.rating, 3.5)
        XCTAssertEqual(rated.status_id, ReadLifecyclePlanner.statusAfterRating(3.5, statusId: 1),
                       "Rating a Want to Read book should make it Read (3)")
        let ratedOnServer = try await eventually { () async throws -> Int? in
            let status = try await self.service.fetchUserBookDetail(bookId: bookId)?.status_id
            return status == 3 ? status : nil
        }
        XCTAssertEqual(ratedOnServer, 3, "The stored status did not become 3 after rating a Want to Read book")
        let cleared = try await service.updateUserBook(id: inserted.id, statusId: nil, rating: 0, editionId: nil)
        XCTAssertNil(cleared.rating, "rating: null should clear the rating")
        XCTAssertEqual(cleared.status_id, 3, "Clearing the rating should not change the status back")
        record(
            "Rating on Want to Read",
            "status 1 + rating 3.5 -> status \(rated.status_id.map(String.init) ?? "nil"), rating \(rated.rating.map { String($0) } ?? "nil"); "
                + "cleared with null -> status \(cleared.status_id.map(String.init) ?? "nil"), rating \(cleared.rating.map { String($0) } ?? "nil")"
        )

        // Review: one paragraph with a line break, then a second paragraph. Compared with the app's own read-back,
        // which maps blank-line-separated blocks to slate paragraphs.
        let review = "Dustjacket live test review.\nSame paragraph, second line.\n\nSecond paragraph."
        try await service.updateUserBookReview(id: inserted.id, reviewText: review, hasSpoilers: false)
        let detail = try await eventually { () async throws -> HardcoverUserBook? in
            let detail = try await self.service.fetchUserBookDetail(bookId: bookId)
            return (detail?.review_raw?.isEmpty == false) ? detail : nil
        }
        let raw = detail?.review_raw
        record("review_raw after a review_slate save", raw.map { "present (\($0.count) characters): \($0.debugDescription)" } ?? "still empty after 20 s")
        XCTAssertNotNil(raw, "Hardcover did not fill review_raw from review_slate")
        XCTAssertTrue(raw?.contains("Dustjacket live test review.") == true, "review_raw does not contain the saved text")
        let expected = ReviewSlate.normalized(review)
        let readBack = ReviewSlate.reviewText(raw: detail?.review_raw, slate: detail?.review_slate)
        XCTAssertEqual(readBack, expected, "The app does not read back the review it saved (slate preferred)")
        XCTAssertEqual(ReviewSlate.reviewText(raw: raw, slate: nil), expected, "review_raw alone reads back differently")
        XCTAssertEqual(detail?.status_id, 3, "Saving a review changed the status")

        // Saving the read-back text again must not grow it.
        try await service.updateUserBookReview(id: inserted.id, reviewText: readBack ?? review, hasSpoilers: false)
        let resaved = try await eventually { () async throws -> String? in
            let detail = try await self.service.fetchUserBookDetail(bookId: bookId)
            return ReviewSlate.reviewText(raw: detail?.review_raw, slate: detail?.review_slate)
        }
        XCTAssertEqual(resaved, expected, "Re-saving an unchanged review changed it")

        let final = try await service.fetchUserBookDetail(bookId: bookId)
        XCTAssertEqual(final?.status_id, 3, "Rating made the book Read; nothing after it should change that")
        XCTAssertNil(final?.rating)
    }

    /// Rating a Currently Reading book (rating alone, as Hardcover receives it from anywhere): status 3, and the
    /// open read is finished today with the full page count. No second read.
    func testRatingACurrentlyReadingBookFinishesTheOpenRead() async throws {
        let bookId = try await bookNotInLibrary()
        let edition = try await printEdition(of: bookId)
        let userBook = try await insertTemporaryUserBook(bookId: bookId, statusId: 1, editionId: edition.id)

        _ = try await service.updateUserBook(id: userBook.id, statusId: 2, rating: nil, editionId: nil)
        let opened = try await eventually(timeout: 25) { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.count == 1 && reads[0].finished_at == nil ? reads : nil
        }
        let read = try XCTUnwrap(opened?.first, "1 -> 2 did not open exactly one read")

        let rated = try await service.updateUserBook(id: userBook.id, statusId: nil, rating: 4, editionId: nil)
        XCTAssertEqual(rated.status_id, 3, "Rating a Currently Reading book should make it Read")
        let finished = try await eventually { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.first { $0.id == read.id }?.finished_at != nil ? reads : nil
        }
        let after = try XCTUnwrap(finished, "Rating did not finish the open read \(read.id)")
        record("Rating on Currently Reading", "reads \(describe(after)), status \(rated.status_id.map(String.init) ?? "nil") (today \(today), edition pages \(edition.pages.map(String.init) ?? "nil"))")
        XCTAssertEqual(after.count, 1, "Rating must not add a read")
        XCTAssertEqual(after.first?.finished_at, today)
        if let pages = edition.pages, pages > 0 {
            XCTAssertEqual(after.first?.progress_pages, pages, "The finished read should carry the full page count")
        }
    }

    /// The app's own rating path on a Currently Reading book: `ReadingProgressManager.rate` sends the rating with
    /// status 3 in one write (the status Hardcover would set). Exactly one read, finished; the app no longer
    /// treats it as open.
    func testAppRatingOfACurrentlyReadingBookFinishesTheOneRead() async throws {
        let bookId = try await bookNotInLibrary()
        let edition = try await printEdition(of: bookId)
        let userBook = try await insertTemporaryUserBook(bookId: bookId, statusId: 1, editionId: edition.id)
        try useAppWritePath()
        let library = LibraryManager.shared
        library.upsertBook(Book(from: userBook))
        func current() throws -> Book { try XCTUnwrap(library.book(withID: bookId), "The book left the app's library") }

        ReadingProgressManager.shared.start(book: try current())
        try await drainAppQueue()
        let opened = try await eventually(timeout: 25) { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.count == 1 && reads[0].finished_at == nil ? reads : nil
        }
        let read = try XCTUnwrap(opened?.first, "Start did not open exactly one read")

        ReadingProgressManager.shared.rate(book: try current(), rating: 4.5)
        XCTAssertEqual(try current().statusId, 3, "The app shows Read at once")
        XCTAssertFalse(library.hasOpenRead(bookId: bookId))
        try await drainAppQueue()

        let finished = try await eventually { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.first { $0.id == read.id }?.finished_at != nil ? reads : nil
        }
        let after = try XCTUnwrap(finished, "The app's rating did not finish read \(read.id)")
        record("App rating on Currently Reading", describe(after))
        XCTAssertEqual(after.count, 1, "Rating with status 3 must not add a second read")
        XCTAssertTrue(after.allSatisfy { $0.finished_at != nil })
        let detail = try await service.fetchUserBookDetail(bookId: bookId)
        XCTAssertEqual(detail?.status_id, 3)
        XCTAssertEqual(detail?.rating, 4.5)
        XCTAssertNil(library.openReadId(for: bookId))
        XCTAssertFalse(library.isUsableOpenRead(read.id), "The server-finished read must not be adopted as open")
    }

    // MARK: - Read lifecycle

    /// The book's reads on Hardcover, newest first.
    private func reads(of bookId: Int) async throws -> [HardcoverUserBookRead] {
        try await service.fetchUserBookDetail(bookId: bookId)?.user_book_reads ?? []
    }

    private func describe(_ reads: [HardcoverUserBookRead]) -> String {
        reads.map { "#\($0.id) \($0.started_at ?? "-")..\($0.finished_at ?? "open") p\($0.progress_pages.map(String.init) ?? "-")" }
            .joined(separator: ", ")
    }

    /// The app's contract with Hardcover's own read handling (docs/LIVE_RESULTS.md): status changes go through
    /// `ReadingProgressManager` and the queue, Hardcover opens and finishes the reads, and the app's progress
    /// goes to the read Hardcover opened. Start, progress twice, finish, re-read: one read at a time, never a
    /// duplicate, and no read written by the app.
    func testReadLifecycleKeepsOneOpenRead() async throws {
        let bookId = try await bookNotInLibrary()
        let edition = try await printEdition(of: bookId)
        let userBook = try await insertTemporaryUserBook(bookId: bookId, statusId: 1, editionId: edition.id)
        try useAppWritePath()
        let library = LibraryManager.shared
        library.upsertBook(Book(from: userBook))
        func current() throws -> Book { try XCTUnwrap(library.book(withID: bookId), "The book left the app's library") }

        let none = try await stays(for: 4) { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.isEmpty ? reads : nil
        }
        try require(none != nil, "A Want to Read entry already has a read")

        // Start: the app sends status 2 only. Hardcover opens one read, and the app adopts it.
        ReadingProgressManager.shared.start(book: try current())
        try await drainAppQueue()
        let opened = try await eventually(timeout: 25) { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.isEmpty ? nil : reads
        }
        let afterStart = try XCTUnwrap(opened, "Hardcover did not open a read when the status became Currently Reading")
        record("Reads after start", describe(afterStart))
        try require(afterStart.count == 1 && afterStart[0].finished_at == nil, "Expected exactly one open read, got \(describe(afterStart))")
        let readId = afterStart[0].id
        XCTAssertEqual(library.openReadId(for: bookId), readId, "The app did not adopt the read Hardcover opened")

        // Progress through the app: updates that read, never opens another.
        try ReadingProgressManager.shared.updateProgress(book: try current(), update: .pages(10))
        try await drainAppQueue()
        try ReadingProgressManager.shared.updateProgress(book: try current(), update: .pages(20))
        try await drainAppQueue()
        let progressed = try await eventually { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.first { $0.id == readId }?.progress_pages == 20 ? reads : nil
        }
        let afterProgress = try XCTUnwrap(progressed, "Progress 20 never reached read \(readId)")
        record("Reads after progress", describe(afterProgress))
        XCTAssertEqual(afterProgress.count, 1, "Progress must not add a read")
        XCTAssertEqual(afterProgress.filter { $0.finished_at == nil }.map(\.id), [readId])
        // The app sends only progress. A partial update must keep what Hardcover set when it opened the read.
        XCTAssertEqual(afterProgress.first?.started_at, afterStart[0].started_at, "A progress-only update changed started_at")
        // The library query's open-read alias finds the same read.
        let page = try await service.getUserBooks(statusId: 2, limit: 100, offset: 0)
        XCTAssertEqual(page.first { $0.id == userBook.id }?.open_reads?.first?.id, readId)

        // Finish through the app: status 3 only. Hardcover finishes that read.
        ReadingProgressManager.shared.finish(book: try current())
        try await drainAppQueue()
        let finished = try await eventually { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.first { $0.id == readId }?.finished_at != nil ? reads : nil
        }
        let afterFinish = try XCTUnwrap(finished, "Hardcover did not finish read \(readId) when the status became Read")
        record("Reads after finish", describe(afterFinish) + " (today \(today), edition pages \(edition.pages.map(String.init) ?? "nil"))")
        XCTAssertEqual(afterFinish.count, 1, "Finishing must not add a second read")
        XCTAssertTrue(afterFinish.allSatisfy { $0.finished_at != nil }, "No read may stay open after finishing")
        XCTAssertNil(library.openReadId(for: bookId))
        XCTAssertFalse(library.hasOpenRead(bookId: bookId))

        // Re-read through the app: status 2 again. Hardcover opens a new read and keeps the finished one.
        ReadingProgressManager.shared.start(book: try current())
        try await drainAppQueue()
        let reopened = try await eventually(timeout: 25) { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.contains { $0.finished_at == nil } ? reads : nil
        }
        let afterReread = try XCTUnwrap(reopened, "Hardcover did not open a new read for the re-read")
        record("Reads after re-read", describe(afterReread))
        let openNow = afterReread.filter { $0.finished_at == nil }
        XCTAssertEqual(openNow.count, 1, "A re-read must leave exactly one open read")
        XCTAssertNotEqual(openNow.first?.id, readId, "The re-read must open a new read")
        XCTAssertEqual(afterReread.count, 2, "The finished read is kept")
        XCTAssertEqual(library.openReadId(for: bookId), openNow.first?.id, "The app did not adopt the re-read's read")
    }

    /// The status-change table in docs/LIVE_RESULTS.md, with `update_user_book(status_id:)` alone.
    func testStatusChangesManageReadsOnTheServer() async throws {
        let bookId = try await bookNotInLibrary()
        let userBook = try await insertTemporaryUserBook(bookId: bookId, statusId: 1)
        var log: [String] = []

        func setStatus(_ statusId: Int) async throws {
            let updated = try await service.updateUserBook(id: userBook.id, statusId: statusId, rating: nil, editionId: nil)
            try require(updated.status_id == statusId, "update_user_book did not return status \(statusId)")
        }

        let start = try await stays(for: 4) { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.isEmpty ? reads : nil
        }
        try require(start != nil, "Insert with status 1 created a read")
        log.append("insert 1: none")

        // 1 -> 2 opens a read.
        try await setStatus(2)
        let opened = try await eventually(timeout: 25) { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.count == 1 && reads[0].finished_at == nil ? reads : nil
        }
        let first = try XCTUnwrap(opened?.first, "1 -> 2 did not open exactly one read")
        log.append("1->2: \(describe(opened ?? []))")

        // 2 -> 3 finishes it, with progress set.
        try await setStatus(3)
        let finished = try await eventually { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.count == 1 && reads[0].id == first.id && reads[0].finished_at != nil ? reads : nil
        }
        XCTAssertNotNil(finished, "2 -> 3 did not finish the open read")
        log.append("2->3: \(describe(finished ?? []))")

        // 3 -> 2 opens a new read and keeps the finished one.
        try await setStatus(2)
        let reread = try await eventually(timeout: 25) { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.reads(of: bookId)
            return reads.count == 2 && reads.contains(where: { $0.finished_at == nil && $0.id != first.id }) ? reads : nil
        }
        let second = try XCTUnwrap(reread?.first { $0.finished_at == nil }, "3 -> 2 did not open a new read")
        log.append("3->2: \(describe(reread ?? []))")

        /// Exactly the finished first read and the open second read.
        let unchanged: @MainActor @Sendable () async throws -> [HardcoverUserBookRead]? = {
            let reads = try await self.reads(of: bookId)
            let open = reads.filter { $0.finished_at == nil }
            return reads.count == 2 && open.map(\.id) == [second.id] ? reads : nil
        }
        for (statusId, label) in [(4, "2->4"), (2, "4->2"), (5, "2->5"), (1, "5->1")] {
            try await setStatus(statusId)
            let after = try await stays(for: 6, unchanged)
            XCTAssertNotNil(after, "\(label) changed the reads (expected read \(second.id) to stay the only open one)")
            log.append("\(label): \(after.map(describe) ?? "changed")")
        }
        record("Status changes and reads", log.joined(separator: " | "))
    }

    // MARK: - edition_owned

    /// Records whether calling `edition_owned` twice toggles the edition or is idempotent, then restores it.
    func testEditionOwnedCalledTwiceIsRecorded() async throws {
        let bookId = try await bookNotInLibrary()
        var editionId: Int?
        for edition in try await service.getEditionsByBookId(bookId).prefix(5) {
            if try await service.ownedListRowId(editionId: edition.id) == nil {
                editionId = edition.id
                break
            }
        }
        let edition = try XCTUnwrap(editionId, "Every candidate edition is already owned on the test account")
        addTeardownBlock { @MainActor in
            // Leave the edition not owned, whatever happened above.
            for _ in 0..<3 {
                guard let row = try? await LiveHardcover.service.ownedListRowId(editionId: edition) else { break }
                try? await LiveHardcover.service.removeBookFromList(listBookId: row)
                try? await Task.sleep(for: .seconds(2))
            }
        }

        let firstRow = try await service.markEditionOwned(editionId: edition)
        let afterFirst = try await eventually { try await self.service.ownedListRowId(editionId: edition) }
        XCTAssertNotNil(afterFirst, "The first edition_owned call did not add the edition to the Owned list")
        let listed = try await service.fetchOwnedListEntries().contains { $0.edition_id == edition }
        XCTAssertTrue(listed, "The Owned list query does not show the owned edition")

        let secondRow = try await service.markEditionOwned(editionId: edition)
        // A toggle removes the row; reads can lag, so look several times before deciding.
        var presentChecks = 0
        var absentChecks = 0
        for _ in 0..<5 {
            try await Task.sleep(for: .seconds(2))
            if try await service.ownedListRowId(editionId: edition) == nil { absentChecks += 1 } else { presentChecks += 1 }
        }
        let behaviour = absentChecks >= 3 ? "TOGGLES (second call un-owned the edition)" : "IDEMPOTENT (edition still owned after the second call)"
        record(
            "edition_owned called twice",
            "\(behaviour). First call returned list_book \(firstRow), second \(secondRow); owned in \(presentChecks) of 5 checks."
        )

        // Restore: not owned.
        if let row = try await service.ownedListRowId(editionId: edition) {
            try await service.removeBookFromList(listBookId: row)
        }
        let removed = try await eventually { () async throws -> Bool? in
            try await self.service.ownedListRowId(editionId: edition) == nil ? true : nil
        }
        XCTAssertEqual(removed, true, "delete_list_book did not un-own the edition")
    }

    // MARK: - Wishlist

    /// Creates (or finds) the private "Dustjacket Wishlist", adds a specific edition, finds it, then removes it.
    func testWishlistCreateFindInsertAndDelete() async throws {
        let existing = try await myLists(where: ["name": ["_eq": HardcoverService.wishlistName]])
        let lookup = LiveHardcover.freshService()
        let listId = try await lookup.findOrCreateWishlistListId()
        if !existing.contains(where: { $0.id == listId }) {
            // Created by this test: delete it at the end.
            addTeardownBlock { @MainActor in
                try? await LiveHardcover.service.deleteList(id: listId)
                LiveHardcover.service.resetSessionCaches()
            }
        }
        let summary = try await eventually { try await self.myLists(where: ["id": ["_eq": listId]]).first }
        XCTAssertEqual(summary?.privacy_setting_id, HardcoverService.wishlistPrivacySettingId, "The wishlist must be private")
        record("Wishlist", existing.isEmpty ? "Created list \(listId)" : "Found existing list \(listId)")

        // Found again by name, without creating a second list.
        let again = try await LiveHardcover.freshService().findOrCreateWishlistListId()
        XCTAssertEqual(again, listId)

        let bookId = try await bookNotInLibrary()
        let edition = try await printEdition(of: bookId)
        let alreadyWished = try await service.wishlistRowId(bookId: bookId, editionId: edition.id)
        XCTAssertNil(alreadyWished)
        let rowId = try await service.addEditionToList(bookId: bookId, editionId: edition.id, listId: listId)
        addTeardownBlock { @MainActor in
            try? await LiveHardcover.service.removeBookFromList(listBookId: rowId)
        }

        let found = try await eventually { try await self.service.wishlistRowId(bookId: bookId, editionId: edition.id) }
        XCTAssertEqual(found, rowId)
        let entries = try await service.fetchWishlistEntries()
        XCTAssertEqual(entries.first { $0.id == rowId }?.edition_id, edition.id, "The wishlist row lost its edition_id")

        try await service.removeBookFromList(listBookId: rowId)
        let removed = try await eventually { () async throws -> Bool? in
            try await self.service.wishlistRowId(bookId: bookId, editionId: edition.id) == nil ? true : nil
        }
        XCTAssertEqual(removed, true)
        // Removing again: a null result counts as already removed.
        try await service.removeBookFromList(listBookId: rowId)
    }

    // MARK: - Private notes and privacy

    /// Saves private notes with a privacy change, checks that saving notes alone keeps the privacy, clears
    /// the notes, then restores Private. The entry is Private from creation, so it moves to Followers (2)
    /// here: never Public.
    func testPrivateNotesAndPrivacyUpdate() async throws {
        let bookId = try await bookNotInLibrary()
        let userBook = try await insertTemporaryUserBook(bookId: bookId, statusId: 1)
        let original = try await eventually { try await self.service.fetchUserBookDetail(bookId: bookId) }
        XCTAssertEqual(original?.privacy_setting_id, Self.privatePrivacySettingId, "The temporary entry is not Private")

        let note = "Dustjacket live test note"
        let followers = 2
        try await service.updateUserBookPrivacy(id: userBook.id, privacySettingId: followers, privateNotes: note)
        let saved = try await eventually { () async throws -> HardcoverUserBook? in
            let detail = try await self.service.fetchUserBookDetail(bookId: bookId)
            return detail?.private_notes == note && detail?.privacy_setting_id == followers ? detail : nil
        }
        XCTAssertEqual(saved?.private_notes, note)
        XCTAssertEqual(saved?.privacy_setting_id, followers, "privacy_setting_id was not changed with the notes")

        // Only the notes change: privacy must stay as it is.
        try await service.updateUserBookPrivacy(id: userBook.id, privacySettingId: nil, privateNotes: "")
        let clearedNotes = try await eventually { () async throws -> HardcoverUserBook? in
            let detail = try await self.service.fetchUserBookDetail(bookId: bookId)
            return (detail?.private_notes ?? "").isEmpty ? detail : nil
        }
        XCTAssertNotNil(clearedNotes, "An empty string did not clear private_notes")
        XCTAssertEqual(clearedNotes?.privacy_setting_id, followers, "Saving notes alone changed the privacy")
        record("Cleared notes", "private_notes is \(clearedNotes?.private_notes == nil ? "null" : "an empty string") after saving \"\"")

        try await service.updateUserBookPrivacy(id: userBook.id, privacySettingId: Self.privatePrivacySettingId, privateNotes: nil)
        let restored = try await eventually { () async throws -> HardcoverUserBook? in
            let detail = try await self.service.fetchUserBookDetail(bookId: bookId)
            return detail?.privacy_setting_id == Self.privatePrivacySettingId ? detail : nil
        }
        XCTAssertNotNil(restored, "Privacy was not restored to Private")
    }
}

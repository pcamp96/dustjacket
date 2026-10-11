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
    func testUserBookStatusRatingAndReviewRoundTrip() async throws {
        let bookId = try await bookNotInLibrary()
        let inserted = try await insertTemporaryUserBook(bookId: bookId, statusId: 1)
        XCTAssertEqual(inserted.status_id, 1)
        XCTAssertEqual(inserted.book.id, bookId)

        for status in [2, 3, 4, 5, 6, 1] {
            let updated = try await service.updateUserBook(id: inserted.id, statusId: status, rating: nil, editionId: nil)
            XCTAssertEqual(updated.status_id, status, "update_user_book did not return status \(status)")
        }

        let rated = try await service.updateUserBook(id: inserted.id, statusId: nil, rating: 3.5, editionId: nil)
        XCTAssertEqual(rated.rating, 3.5)
        let cleared = try await service.updateUserBook(id: inserted.id, statusId: nil, rating: 0, editionId: nil)
        XCTAssertNil(cleared.rating, "rating: null should clear the rating")
        record("Rating", "Set 3.5 -> \(rated.rating.map { String($0) } ?? "nil"); cleared with null -> \(cleared.rating.map { String($0) } ?? "nil")")

        let review = "Dustjacket live test review.\nSecond paragraph."
        try await service.updateUserBookReview(id: inserted.id, reviewText: review, hasSpoilers: false)
        let detail = try await eventually { () async throws -> HardcoverUserBook? in
            let detail = try await self.service.fetchUserBookDetail(bookId: bookId)
            return (detail?.review_raw?.isEmpty == false) ? detail : nil
        }
        let raw = detail?.review_raw
        record("review_raw after a review_slate save", raw.map { "present (\($0.count) characters)" } ?? "still empty after 20 s")
        XCTAssertNotNil(raw, "Hardcover did not fill review_raw from review_slate")
        XCTAssertTrue(raw?.contains("Dustjacket live test review.") == true, "review_raw does not contain the saved text")
        XCTAssertEqual(
            ReviewSlate.reviewText(raw: detail?.review_raw, slate: detail?.review_slate)?.trimmingCharacters(in: .whitespacesAndNewlines),
            review,
            "The app does not read back the review it saved"
        )

        let final = try await service.fetchUserBookDetail(bookId: bookId)
        XCTAssertEqual(final?.status_id, 1)
        XCTAssertNil(final?.rating)
    }

    // MARK: - Read lifecycle

    /// Start a read, update progress twice (still one open read), finish it, then delete it.
    func testReadLifecycleKeepsOneOpenRead() async throws {
        let bookId = try await bookNotInLibrary()
        let edition = try await printEdition(of: bookId)
        let userBook = try await insertTemporaryUserBook(bookId: bookId, statusId: 2, editionId: edition.id)
        let started = today

        let readId = try await service.insertUserBookRead(
            userBookId: userBook.id,
            read: HardcoverReadInput(editionId: edition.id, startedAt: started)
        )
        try await service.updateUserBookRead(id: readId, read: HardcoverReadInput(progressPages: 10))
        try await service.updateUserBookRead(id: readId, read: HardcoverReadInput(progressPages: 20))

        let open = try await eventually { () async throws -> [HardcoverUserBookRead]? in
            let reads = try await self.service.fetchUserBookDetail(bookId: bookId)?.user_book_reads ?? []
            let open = reads.filter { $0.finished_at == nil }
            return open.first?.progress_pages == 20 ? open : nil
        }
        let openReads = try XCTUnwrap(open, "The second progress update never showed")
        XCTAssertEqual(openReads.count, 1, "Progress updates must not open a second read")
        XCTAssertEqual(openReads.first?.id, readId)
        // The app sends only the changed fields. If Hardcover replaced the whole read, these would be lost.
        record(
            "Partial update_user_book_read",
            "started_at \(openReads.first?.started_at ?? "nil") (sent \(started)), edition_id \(openReads.first?.edition_id.map(String.init) ?? "nil") (sent \(edition.id))"
        )
        XCTAssertEqual(openReads.first?.started_at, started, "A progress-only update cleared started_at")
        XCTAssertEqual(openReads.first?.edition_id, edition.id, "A progress-only update cleared edition_id")

        // The library query's open-read alias finds the same read.
        let page = try await service.getUserBooks(statusId: 2, limit: 100, offset: 0)
        XCTAssertEqual(page.first { $0.id == userBook.id }?.open_reads?.first?.id, readId)

        try await service.updateUserBookRead(id: readId, read: HardcoverReadInput(finishedAt: today))
        let finished = try await eventually { () async throws -> HardcoverUserBookRead? in
            let reads = try await self.service.fetchUserBookDetail(bookId: bookId)?.user_book_reads ?? []
            return reads.first { $0.id == readId && $0.finished_at != nil }
        }
        XCTAssertEqual(finished?.finished_at, today)
        XCTAssertEqual(finished?.started_at, started, "Finishing cleared started_at")
        XCTAssertEqual(finished?.progress_pages, 20, "Finishing cleared progress_pages")

        try await service.deleteUserBookRead(id: readId)
        let gone = try await eventually { () async throws -> Bool? in
            let reads = try await self.service.fetchUserBookDetail(bookId: bookId)?.user_book_reads ?? []
            return reads.contains { $0.id == readId } ? nil : true
        }
        XCTAssertEqual(gone, true, "delete_user_book_read did not remove the read")
        // Deleting again: the app treats a null result as already deleted.
        try await service.deleteUserBookRead(id: readId)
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

    /// Saves private notes and per-book privacy, reads them back, then clears the notes.
    func testPrivateNotesAndPrivacyUpdate() async throws {
        let bookId = try await bookNotInLibrary()
        let userBook = try await insertTemporaryUserBook(bookId: bookId, statusId: 1)
        let original = try await service.fetchUserBookDetail(bookId: bookId)
        let originalPrivacy = original?.privacy_setting_id ?? 1

        let note = "Dustjacket live test note"
        try await service.updateUserBookPrivacy(id: userBook.id, privacySettingId: 3, privateNotes: note)
        let saved = try await eventually { () async throws -> HardcoverUserBook? in
            let detail = try await self.service.fetchUserBookDetail(bookId: bookId)
            return detail?.private_notes == note ? detail : nil
        }
        XCTAssertEqual(saved?.private_notes, note)
        XCTAssertEqual(saved?.privacy_setting_id, 3)

        // Only the notes change: privacy must stay as it is.
        try await service.updateUserBookPrivacy(id: userBook.id, privacySettingId: nil, privateNotes: "")
        let clearedNotes = try await eventually { () async throws -> HardcoverUserBook? in
            let detail = try await self.service.fetchUserBookDetail(bookId: bookId)
            return (detail?.private_notes ?? "").isEmpty ? detail : nil
        }
        XCTAssertNotNil(clearedNotes, "An empty string did not clear private_notes")
        XCTAssertEqual(clearedNotes?.privacy_setting_id, 3, "Saving notes alone changed the privacy")
        record("Cleared notes", "private_notes is \(clearedNotes?.private_notes == nil ? "null" : "an empty string") after saving \"\"")

        try await service.updateUserBookPrivacy(id: userBook.id, privacySettingId: originalPrivacy, privateNotes: nil)
        let restored = try await eventually { () async throws -> HardcoverUserBook? in
            let detail = try await self.service.fetchUserBookDetail(bookId: bookId)
            return detail?.privacy_setting_id == originalPrivacy ? detail : nil
        }
        XCTAssertNotNil(restored, "Privacy was not restored to \(originalPrivacy)")
    }
}

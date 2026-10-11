import Foundation
import Testing
@testable import Dustjacket

@MainActor
struct IntentSupportTests {
    private func makeBook(id: Int, title: String, authors: [String], pages: Int?) -> Book {
        Book(
            id: id, title: title, authorNames: authors, coverURL: nil, slug: nil,
            pageCount: pages, isbn13: nil, seriesID: nil, seriesName: nil, seriesPosition: nil,
            statusId: 2, rating: nil, userBookId: id, currentProgress: nil,
            progressPercent: nil, progressSeconds: nil, editionId: nil, editionPageCount: nil,
            editionFormat: nil, editionAudioSeconds: nil, openReadId: nil, lastReadAt: nil
        )
    }

    @Test func pageValidationRejectsNegativeAndOverTotal() {
        #expect(throws: DustjacketIntentError.pagesOutOfRange(total: 300)) {
            try ReadingIntentValidation.validatePages(-1, totalPages: 300)
        }
        #expect(throws: DustjacketIntentError.pagesOutOfRange(total: 300)) {
            try ReadingIntentValidation.validatePages(301, totalPages: 300)
        }
    }

    @Test func pageValidationAcceptsValuesInRangeOrWithUnknownTotal() throws {
        try ReadingIntentValidation.validatePages(0, totalPages: 300)
        try ReadingIntentValidation.validatePages(300, totalPages: 300)
        try ReadingIntentValidation.validatePages(120, totalPages: nil)
        try ReadingIntentValidation.validatePages(120, totalPages: 0)
    }

    @Test func bookSearchMatchesTitleAndAuthorIgnoringCase() {
        let books = [
            makeBook(id: 1, title: "The Hobbit", authors: ["J. R. R. Tolkien"], pages: 300),
            makeBook(id: 2, title: "Dune", authors: ["Frank Herbert"], pages: 500)
        ]
        #expect(BookSearch.matches("hobbit", in: books).map(\.id) == [1])
        #expect(BookSearch.matches("HERBERT", in: books).map(\.id) == [2])
        #expect(BookSearch.matches("   ", in: books).count == 2)
        #expect(BookSearch.matches("nothing here", in: books).isEmpty)
    }

    @Test func bookEntityKeepsIdentityAndDisplayText() {
        let entity = BookEntity(book: makeBook(id: 7, title: "Dune", authors: ["Frank Herbert", "Brian Herbert"], pages: 500))
        #expect(entity.id == 7)
        #expect(entity.title == "Dune")
        #expect(entity.author == "Frank Herbert, Brian Herbert")
    }

    @Test func intentErrorsHaveReadableMessages() {
        #expect(DustjacketIntentError.notSignedIn.errorDescription == "Sign in to Dustjacket first.")
        #expect(DustjacketIntentError.pagesOutOfRange(total: 300).errorDescription == "This edition has 300 pages.")
    }
}

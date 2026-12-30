import Foundation
import Testing
@testable import Dustjacket

/// Picking the edition on a user's shelf from what the spine shows.
@MainActor
struct ShelfEditionChooserTests {
    private let english = PreferredLanguage(code2: "en", code3: "eng", name: "English")

    private func edition(_ id: Int, _ format: BookFormat?, publisher: String?, users: Int, language: String? = "en") -> Edition {
        var edition = Edition(from: HardcoverEdition(
            id: id, title: nil, isbn_13: nil, isbn_10: nil, edition_format: format?.rawValue, pages: 300,
            release_date: nil, image: nil, book: makeBookModel(id: 3)
        ))
        edition.publisher = publisher
        edition.usersCount = users
        edition.languageCode2 = language
        return edition
    }

    private func spine(publisher: String? = nil, format: SpineGuess.FormatHint = .unknown) -> SpineGuess {
        SpineGuess(title: "Mistborn", author: "Brandon Sanderson", publisher: publisher, format: format, shelfRow: 1, position: 1)
    }

    @Test func publisherOnTheSpineBeatsAMorePopularEdition() throws {
        let editions = [
            edition(1, .paperback, publisher: "Gollancz", users: 900),
            edition(2, .paperback, publisher: "Tor Books", users: 40),
        ]
        let choice = try #require(ShelfEditionChooser.choose(from: editions, for: spine(publisher: "TOR"), language: english))
        #expect(choice.edition.id == 2)
        #expect(choice.confidence == .matchesSpine)
    }

    @Test func formatFromTheSpineBreaksATieBetweenPublishers() throws {
        let editions = [
            edition(1, .paperback, publisher: "Tor Books", users: 300),
            edition(2, .hardback, publisher: "Tor Books", users: 100),
        ]
        let choice = try #require(ShelfEditionChooser.choose(from: editions, for: spine(publisher: "Tor", format: .hardcover), language: english))
        #expect(choice.edition.id == 2)
    }

    @Test func withoutCluesItPicksThePopularPrintEditionInTheReadersLanguage() throws {
        let editions = [
            edition(1, .ebook, publisher: "Tor", users: 5_000),
            edition(2, .audiobook, publisher: "Macmillan Audio", users: 4_000),
            edition(3, .paperback, publisher: "Planeta", users: 2_000, language: "es"),
            edition(4, .paperback, publisher: "Tor", users: 800),
        ]
        let choice = try #require(ShelfEditionChooser.choose(from: editions, for: spine(), language: english))
        #expect(choice.edition.id == 4)
        #expect(choice.confidence == .bestGuess)
    }

    @Test func genericPublisherWordsDoNotMatch() {
        #expect(EditionLikelihood.publishersMatch("Ace Books", "Tor Books") == false)
        #expect(EditionLikelihood.publishersMatch("DAW", "DAW Books, Inc.") == true)
        #expect(EditionLikelihood.publishersMatch("Press", "Penguin Press") == false)
        #expect(EditionLikelihood.publishersMatch("Oxford University Press", "Cambridge University Press") == false)
        #expect(EditionLikelihood.publishersMatch("Oxford", "Oxford University Press") == true)
        #expect(EditionLikelihood.publishersMatch("Random House", "Random House Books for Young Readers") == true)
    }

    @Test func noEditionsMeansNoChoice() {
        #expect(ShelfEditionChooser.choose(from: [], for: spine(), language: english) == nil)
    }

    @Test func onlyDigitalEditionsAreStillOffered() throws {
        let choice = try #require(ShelfEditionChooser.choose(from: [edition(1, .ebook, publisher: nil, users: 3)], for: spine(), language: english))
        #expect(choice.edition.id == 1)
    }
}

import Foundation

// MARK: - User

struct HardcoverUser: Codable, Sendable {
    let id: Int
    let username: String
    let bio: String?
    let books_count: Int?
    let followers_count: Int?
    let followed_users_count: Int?
    let cached_image: HardcoverImage?
    let created_at: String?
}

// MARK: - Image

struct HardcoverImage: Codable, Sendable {
    let url: String?

    // cached_image can come as JSON object with "url" or as a raw string
    init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: CodingKeys.self) {
            url = try container.decodeIfPresent(String.self, forKey: .url)
        } else if let singleValue = try? decoder.singleValueContainer(),
                  let stringValue = try? singleValue.decode(String.self) {
            url = stringValue
        } else {
            url = nil
        }
    }

    init(url: String?) {
        self.url = url
    }

    private enum CodingKeys: String, CodingKey {
        case url
    }
}

// MARK: - Book

struct HardcoverBook: Codable, Sendable {
    let id: Int
    let title: String
    let slug: String?
    let pages: Int?
    let image: HardcoverImage?
    let contributions: [HardcoverContribution]?
    let book_series: [HardcoverBookSeries]?
    /// Synopsis. Only requested by `HardcoverSelections.bookWithDescription`, so it is nil elsewhere.
    var description: String? = nil
    /// Hardcover's community rating (average) and how many ratings it is based on. Detail screen only.
    var rating: Double? = nil
    var ratings_count: Int? = nil
}

/// Hardcover's schema allows a book with no title, and an author or series entry with nothing in it. One such row must
/// not stop the whole library from loading.
extension HardcoverBook {
    static let untitled = "Untitled"

    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        id = try row.decode(Int.self, forKey: .id)
        title = try row.decodeIfPresent(String.self, forKey: .title) ?? Self.untitled
        slug = try row.decodeIfPresent(String.self, forKey: .slug)
        pages = try row.decodeIfPresent(Int.self, forKey: .pages)
        image = try row.decodeIfPresent(HardcoverImage.self, forKey: .image)
        contributions = try row.decodeIfPresent([Filled<HardcoverContribution>].self, forKey: .contributions)?.compactMap(\.value)
        book_series = try row.decodeIfPresent([Filled<HardcoverBookSeries>].self, forKey: .book_series)?.compactMap(\.value)
        description = try row.decodeIfPresent(String.self, forKey: .description)
        rating = try row.decodeIfPresent(Double.self, forKey: .rating)
        ratings_count = try row.decodeIfPresent(Int.self, forKey: .ratings_count)
    }
}

/// An array element that is nil when Hardcover left out something it needs.
struct Filled<Value: Decodable & Sendable>: Decodable, Sendable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

/// One credit on a book. `contribution` is the role, such as "Narrator". Hardcover often leaves it empty for authors.
struct HardcoverContribution: Codable, Sendable {
    let contribution: String?
    let author: HardcoverAuthor?
}

struct HardcoverAuthor: Codable, Sendable {
    let id: Int
    let name: String?
}

extension [HardcoverContribution] {
    /// The authors, without narrators, translators and so on. Everyone credited when no one is an author.
    /// Each name once, in Hardcover's order.
    var authorNames: [String] {
        func names(_ credits: [HardcoverContribution]) -> [String] {
            var seen = Set<String>()
            return credits.compactMap { $0.author?.name?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
        }
        let authors = names(filter { credit in
            let role = credit.contribution?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return role.isEmpty || role == "author"
        })
        return authors.isEmpty ? names(self) : authors
    }
}

/// One volume of a series in Hardcover's catalogue (`book_series`), whether or not the user has it.
struct HardcoverSeriesVolume: Codable, Sendable {
    let position: Double?
    let book: HardcoverBook?
}

struct HardcoverBookSeries: Codable, Sendable {
    let series: HardcoverSeries
    let position: Double?
}

struct HardcoverSeries: Codable, Sendable {
    let id: Int
    let name: String
}

// MARK: - Edition

struct HardcoverEdition: Codable, Sendable {
    let id: Int
    let title: String?
    let isbn_13: String?
    let isbn_10: String?
    let edition_format: String?
    let pages: Int?
    let release_date: String?
    let image: HardcoverImage?
    let book: HardcoverBook?
    var audio_seconds: Int? = nil
    var users_count: Int? = nil
    var physical_format: String? = nil
    var reading_format_id: Int? = nil
    var reading_format: HardcoverReadingFormat? = nil
    var publisher: HardcoverPublisher? = nil
    var release_year: Int? = nil
    var language: HardcoverLanguage? = nil
}

/// `languages` (schema and live, 2026-10-11): `code2` is ISO 639-1 ("en"), `code3` ISO 639-2 ("eng"),
/// `language` the English name ("English"). Hardcover's labels can be wrong, so the UI also shows the publisher.
struct HardcoverLanguage: Codable, Sendable, Hashable {
    var code2: String? = nil
    var code3: String? = nil
    var language: String? = nil
}

struct HardcoverReadingFormat: Codable, Sendable {
    let id: Int?
    let format: String?
}

struct HardcoverPublisher: Codable, Sendable {
    let name: String?
}

struct HardcoverPlatform: Codable, Sendable {
    let id: Int
    let name: String
    let url: String?
}

// MARK: - User Books

struct HardcoverUserBook: Codable, Sendable {
    let id: Int
    let status_id: Int?
    let rating: Double?
    let created_at: String?
    let edition_id: Int?
    let edition: HardcoverEdition?
    let user_book_reads: [HardcoverUserBookRead]?
    /// The newest unfinished read, selected directly by the library query. Nil when not fetched.
    var open_reads: [HardcoverUserBookRead]? = nil
    let book: HardcoverBook
    var date_added: String? = nil
    var owned: Bool? = nil
    var owned_copies: Int? = nil
    var privacy_setting_id: Int? = nil
    var private_notes: String? = nil
    var review_raw: String? = nil
    var review_has_spoilers: Bool? = nil
    var review_slate: HardcoverJSONValue? = nil
    var reviewed_at: String? = nil
    var read_count: Int? = nil
    var first_started_reading_date: String? = nil
    var last_read_date: String? = nil
    var reading_journals: [HardcoverReadingJournal]? = nil
}

struct HardcoverUserBookRead: Codable, Sendable {
    let id: Int
    let progress: Double?
    let progress_pages: Int?
    let progress_seconds: Int?
    let started_at: String?
    let finished_at: String?
    var edition_id: Int? = nil
}

struct HardcoverReadingJournal: Codable, Sendable {
    let id: Int
    let event: String?
    let entry: String?
    let created_at: String?
    let privacy_setting_id: Int?
    let edition_id: Int?
}

struct HardcoverMeUserBooks: Codable, Sendable {
    let user_books: [HardcoverUserBook]
}

// MARK: - Lists

struct HardcoverList: Codable, Sendable {
    let id: Int
    let name: String
    let slug: String?
    let description: String?
    let books_count: Int?
    let list_books: [HardcoverListBook]?
}

struct HardcoverListBook: Codable, Sendable {
    let id: Int?
    let book_id: Int
    let book: HardcoverBook?
    var edition_id: Int? = nil
    var edition: HardcoverEdition? = nil
    var position: Int? = nil
    var date_added: String? = nil
}

struct HardcoverMeLists: Codable, Sendable {
    let lists: [HardcoverList]
}

struct HardcoverListOwner: Codable, Sendable {
    let id: Int
    let username: String?
}

/// A public (or featured) list, as returned by the public `lists` query.
struct HardcoverPublicList: Codable, Sendable, Identifiable {
    let id: Int
    let name: String
    let slug: String?
    let description: String?
    let books_count: Int?
    let followers_count: Int?
    let likes_count: Int?
    let featured: Bool?
    let user: HardcoverListOwner?
    let list_books: [HardcoverListBook]?
}

struct HardcoverInsertListResponse: Codable, Sendable {
    let id: Int?
    let errors: [String]?
    let list: HardcoverList?
}

// MARK: - Search

// The search results come as a Typesense response: { hits: [{ document: {...} }], found: N, ... }
struct HardcoverSearchResponse: Codable, Sendable {
    let results: HardcoverTypesenseResults
}

struct HardcoverTypesenseResults: Codable, Sendable {
    let hits: [HardcoverTypesenseHit]?
    let found: Int?
}

struct HardcoverTypesenseHit: Codable, Sendable {
    let document: HardcoverSearchDocument
}

struct HardcoverSearchDocument: Codable, Sendable {
    let id: String?
    let title: String?
    let slug: String?
    let image: HardcoverImage?
    let author_names: [String]?
    let pages: Int?
    let release_year: Int?
    let rating: Double?
    let users_count: Int?
}

// Flattened result for the UI layer
struct HardcoverSearchResult: Sendable {
    let id: Int?
    let title: String?
    let slug: String?
    let imageURL: String?
    let authorNames: [String]

    init(id: Int?, title: String?, slug: String?, imageURL: String?, authorNames: [String]) {
        self.id = id
        self.title = title
        self.slug = slug
        self.imageURL = imageURL
        self.authorNames = authorNames
    }

    init(from doc: HardcoverSearchDocument) {
        self.id = doc.id.flatMap { Int($0) }
        self.title = doc.title
        self.slug = doc.slug
        self.imageURL = doc.image?.url
        self.authorNames = doc.author_names ?? []
    }
}

// MARK: - Trending

struct HardcoverTrendingBook: Codable, Sendable {
    let book: HardcoverBook
    let users_count: Int?
}

/// The `books_trending` payload: book ids in trending order, or an error message.
struct HardcoverTrendingIDsResponse: Codable, Sendable {
    let ids: [Int?]?
    let error: String?
}

// MARK: - Goals

struct HardcoverGoal: Codable, Sendable {
    let id: Int
    let goal: Int
    let metric: String?
    let description: String?
    let start_date: String?
    let end_date: String?
    let progress: Double?
    let completed_at: String?
    let archived: Bool?
}

struct HardcoverMeGoals: Codable, Sendable {
    let goals: [HardcoverGoal]
}

// MARK: - User Book Mutation Response

struct HardcoverUserBookMutationResponse: Codable, Sendable {
    let id: Int?
    let error: String?
    let user_book: HardcoverUserBook?
}

// MARK: - Generic Response Types

struct HardcoverIDResponse: Codable, Sendable {
    let id: Int
}

struct HardcoverAffectedRows: Codable, Sendable {
    let affected_rows: Int
}

/// Generic response for mutations that return {id, errors}
struct HardcoverMutationResponse: Codable, Sendable {
    let id: Int?
    let errors: [String]?
}

// MARK: - Mutation Response Helpers

/// `{ id }` selection on a nested object. Used where the schema marks a field nullable.
struct HardcoverOptionalIDResponse: Codable, Sendable {
    let id: Int?
}

/// `insert_user_book` / `update_user_book` (UserBookIdType).
struct HardcoverUserBookIDMutationResponse: Codable, Sendable {
    let id: Int?
    let error: String?
    let user_book: HardcoverOptionalIDResponse?
}

/// `insert_user_book_read` / `update_user_book_read` / `delete_user_book_read` (UserBookReadIdType).
struct HardcoverUserBookReadMutationResponse: Codable, Sendable {
    let id: Int?
    let error: String?
}

/// `edition_owned` / `insert_list_book` (ListBookIdType).
struct HardcoverListBookIDResponse: Codable, Sendable {
    let id: Int?
    let list_book: HardcoverOptionalIDResponse?
}

/// `delete_list` (ListDeleteType). The schema has no `id` on this type.
struct HardcoverSuccessResponse: Codable, Sendable {
    let success: Bool
}

/// `insert_list` (ListIdType).
struct HardcoverListIDMutationResponse: Codable, Sendable {
    let id: Int?
    let errors: [String]?
    let list: HardcoverOptionalIDResponse?
}


// MARK: - Finished reads (stats)

/// A `{ pages }` reference, used for an edition or a book.
struct HardcoverPagesRef: Codable, Sendable {
    let pages: Int?
}

struct HardcoverFinishedRead: Codable, Sendable {
    let id: Int
    let finished_at: String?
    let edition: HardcoverPagesRef?
}

/// A library entry with the reads that finished in the requested window.
struct HardcoverFinishedUserBook: Codable, Sendable {
    let id: Int
    let book: HardcoverPagesRef?
    let user_book_reads: [HardcoverFinishedRead]?
}

struct HardcoverMeFinishedUserBooks: Codable, Sendable {
    let user_books: [HardcoverFinishedUserBook]
}

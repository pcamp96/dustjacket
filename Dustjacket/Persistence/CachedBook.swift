import Foundation
import SwiftData

@Model
final class CachedBook {
    @Attribute(.unique) var hardcoverID: Int
    var title: String
    var authorNames: [String]
    var coverURL: String?
    var isbn13: String?
    var pageCount: Int?
    var slug: String?
    var seriesID: Int?
    var seriesName: String?
    var seriesPosition: Double?
    var hardcoverStatusId: Int?
    var rating: Double?
    var userBookId: Int?
    var editionId: Int?
    var currentProgress: Int?
    var progressPercent: Double?
    var progressSeconds: Int?
    var editionPageCount: Int?
    var editionFormat: String?
    var editionAudioSeconds: Int?
    var openReadId: Int?
    /// Date of the latest read activity, so the Currently Reading order survives a cache-only load.
    var lastReadAt: String?
    /// When the book was added to the library, for Home's Recently Added after a cache-only load.
    var addedAt: String?
    /// The user's own text from the last detail load, so notes, visibility and the review can be edited
    /// offline from a known copy instead of an empty one.
    var privateNotes: String?
    var privacySettingId: Int?
    var reviewText: String?
    var reviewHasSpoilers: Bool?
    /// The book's reads (JSON `[HardcoverUserBookRead]`), so read history can be seen and edited offline.
    var readsData: Data?
    var detailCachedAt: Date?
    var lastSynced: Date

    init(
        hardcoverID: Int,
        title: String,
        authorNames: [String] = [],
        coverURL: String? = nil,
        isbn13: String? = nil,
        pageCount: Int? = nil,
        slug: String? = nil,
        seriesID: Int? = nil,
        seriesName: String? = nil,
        seriesPosition: Double? = nil,
        hardcoverStatusId: Int? = nil,
        rating: Double? = nil,
        userBookId: Int? = nil,
        editionId: Int? = nil,
        currentProgress: Int? = nil,
        progressPercent: Double? = nil,
        progressSeconds: Int? = nil,
        editionPageCount: Int? = nil,
        editionFormat: String? = nil,
        editionAudioSeconds: Int? = nil,
        openReadId: Int? = nil,
        lastSynced: Date = .now
    ) {
        self.hardcoverID = hardcoverID
        self.title = title
        self.authorNames = authorNames
        self.coverURL = coverURL
        self.isbn13 = isbn13
        self.pageCount = pageCount
        self.slug = slug
        self.seriesID = seriesID
        self.seriesName = seriesName
        self.seriesPosition = seriesPosition
        self.hardcoverStatusId = hardcoverStatusId
        self.rating = rating
        self.userBookId = userBookId
        self.editionId = editionId
        self.currentProgress = currentProgress
        self.progressPercent = progressPercent
        self.progressSeconds = progressSeconds
        self.editionPageCount = editionPageCount
        self.editionFormat = editionFormat
        self.editionAudioSeconds = editionAudioSeconds
        self.openReadId = openReadId
        self.lastSynced = lastSynced
    }
}

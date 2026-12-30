import Foundation
import Observation
import os

/// The user's taste profile and "Would I like this?" verdicts.
///
/// The profile is built from the Hardcover library (ratings, statuses, reviews, tags, descriptions), cached on
/// disk per account, and rebuilt at most once a day or on request. Scores are computed in code
/// (`TasteScorer`); Apple Foundation Models only mine reviews and write the prose.
@MainActor
@Observable
final class TasteManager {
    static let shared = TasteManager()

    /// Rebuilt from Hardcover after this long. A manual refresh always rebuilds.
    static let maxProfileAge: TimeInterval = 24 * 60 * 60
    /// A shelf scan uses a profile up to this old, and refreshes it when it's done.
    static let maxScanProfileAge: TimeInterval = 30 * 24 * 60 * 60

    enum BuildStep: Equatable {
        case loadingLibrary
        case readingReviews(done: Int, total: Int)
        case summarizing
        case finishing

        var title: String {
            switch self {
            case .loadingLibrary: return "Reading your library…"
            case .readingReviews: return "Reading your reviews…"
            case .summarizing: return "Summing up your taste…"
            case .finishing: return "Finishing up…"
            }
        }
    }

    private(set) var profile: TasteProfile?
    private(set) var buildStep: BuildStep?
    private(set) var lastError: String?
    var isBuilding: Bool { buildStep != nil }

    @ObservationIgnored private var dataSource: TasteDataSource?
    @ObservationIgnored private var embeddings: [Int: [Float]] = [:]
    @ObservationIgnored private var buildTask: Task<TasteProfile?, Never>?
    @ObservationIgnored private let embedder = SentenceEmbedder()
    @ObservationIgnored private var userId: Int?

    private init() {}

    func configure(dataSource: TasteDataSource) {
        self.dataSource = dataSource
    }

    /// Called at sign-out. Deletes every cached profile, including one that wasn't read in this session, so
    /// nothing about the account's books and reviews stays on the device.
    func resetState() {
        buildTask?.cancel()
        buildTask = nil
        Self.removeStoredProfiles()
        profile = nil
        embeddings = [:]
        buildStep = nil
        lastError = nil
        userId = nil
        dataSource = nil
    }

    // MARK: - Profile

    /// The profile, from memory or disk when fresh enough, otherwise rebuilt from Hardcover. Concurrent callers
    /// share one build.
    @discardableResult
    func prepareProfile(forceRebuild: Bool = false) async -> TasteProfile? {
        let currentUser = SessionCleanup.signedInUserId
        if currentUser != userId {
            profile = nil
            embeddings = [:]
            userId = currentUser
        }
        if !forceRebuild, let profile, Date.now.timeIntervalSince(profile.builtAt) < Self.maxProfileAge {
            return profile
        }
        if !forceRebuild, profile == nil, let stored = loadFromDisk(), Date.now.timeIntervalSince(stored.builtAt) < Self.maxProfileAge {
            profile = stored
            return stored
        }
        if let buildTask { return await buildTask.value }
        let task = Task { await self.build() }
        buildTask = task
        let result = await task.value
        buildTask = nil
        return result
    }

    /// The profile to scan a shelf with: the last one, even when it's due for a refresh, because rebuilding can take
    /// minutes. Builds one only when there is none, or it's very old. Call `prepareProfile()` afterwards.
    func prepareProfileForScan() async {
        let currentUser = SessionCleanup.signedInUserId
        if currentUser != userId {
            profile = nil
            embeddings = [:]
            userId = currentUser
        }
        if let known = profile ?? loadFromDisk(), Date.now.timeIntervalSince(known.builtAt) < Self.maxScanProfileAge {
            if profile == nil { profile = known }
            if embeddings.isEmpty { embeddings = loadEmbeddings() ?? [:] }
            return
        }
        await prepareProfile()
    }

    private func build() async -> TasteProfile? {
        guard let dataSource else {
            lastError = "Sign in to Dustjacket first."
            return profile
        }
        lastError = nil
        buildStep = .loadingLibrary
        defer { buildStep = nil }
        do {
            let library = try await dataSource.fetchTasteLibrary()
            // Signed out meanwhile: this is the previous account's library.
            guard !Task.isCancelled else { return nil }
            let previous = profile ?? loadFromDisk()
            var built = TasteProfileBuilder.build(library: library, previousTraits: previous?.reviewTraits ?? [:], userId: userId)
            // An older version is rebuilt from scratch, except for what the person wrote.
            built.userSummary = previous?.userSummary ?? storedUserSummary()

            // Review traits: on the device, one review at a time.
            if IntelligenceStatus.shared.onDeviceAvailable {
                let traits = await ReviewTraitMiner.mineMissing(in: library, existing: built.reviewTraits) { [weak self] done, total in
                    self?.buildStep = .readingReviews(done: done, total: total)
                }
                built.reviewTraits = traits
            }

            buildStep = .summarizing
            built.generatedSummary = await summary(for: built, previous: previous)

            guard !Task.isCancelled else { return nil }
            // The user may have reworded their taste while this ran.
            if let profile { built.userSummary = profile.userSummary }
            buildStep = .finishing
            profile = built
            save(built)
            await refreshEmbeddings(for: built)
            return built
        } catch {
            guard !Task.isCancelled else { return nil }
            Logger.sync.error("Taste profile build failed: \(String(describing: error), privacy: .public)")
            lastError = "Couldn't read your library from Hardcover. \(error.localizedDescription)"
            return profile
        }
    }

    /// A new summary only when the inputs changed enough; otherwise the previous one, which saves quota.
    private func summary(for profile: TasteProfile, previous: TasteProfile?) async -> String? {
        let previousTags = Set(previous?.topTags(positive: true, limit: 8).map(\.name) ?? [])
        let currentTags = Set(profile.topTags(positive: true, limit: 8).map(\.name))
        if let existing = previous?.generatedSummary, previousTags == currentTags {
            return existing
        }
        guard profile.hasUsefulSignal else { return TasteSummaryWriter.fallback(for: profile) }
        if IntelligenceStatus.shared.anyAvailable, let written = try? await TasteSummaryWriter.write(for: profile) {
            return written
        }
        return TasteSummaryWriter.fallback(for: profile)
    }

    /// Rewrites the summary now (uses the model, so it costs quota on Private Cloud Compute).
    func regenerateSummary() async {
        guard let asked = profile else { return }
        buildStep = .summarizing
        defer { buildStep = nil }
        do {
            let written = try await TasteSummaryWriter.write(for: asked)
            // Nil after a sign-out. Otherwise it may hold newer wording from the user.
            guard var current = profile else { return }
            current.generatedSummary = written
            profile = current
            save(current)
        } catch {
            lastError = (error as? AIError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// The user's own wording for their taste. Empty text goes back to the generated summary.
    func setUserSummary(_ text: String) {
        guard var current = profile else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        current.userSummary = trimmed.isEmpty ? nil : trimmed
        profile = current
        save(current)
    }

    // MARK: - Verdicts

    /// The book's taste data: from the profile when it is a library book, otherwise from Hardcover.
    func tasteBook(for bookId: Int) async throws -> TasteBook {
        if let known = profile?.signalBooks.first(where: { $0.book.id == bookId })?.book {
            return known
        }
        guard let dataSource else { throw AIError.unavailable("Sign in to Dustjacket first.") }
        guard let book = try await dataSource.fetchTasteBooks(ids: [bookId]).first else {
            throw AIError.failed("Hardcover doesn't have details for this book.")
        }
        return book
    }

    /// "Would I like this?" for one book: the verdict and the book data it was based on.
    func verdict(forBookId bookId: Int) async throws -> (verdict: TasteVerdict, book: TasteBook, profile: TasteProfile) {
        guard let profile = await prepareProfile() else {
            throw AIError.failed(lastError ?? "Couldn't build your taste profile.")
        }
        let book = try await tasteBook(for: bookId)
        guard let verdict = await verdicts(for: [book])[bookId] else {
            throw AIError.failed("Couldn't build your taste profile.")
        }
        return (verdict, book, profile)
    }

    /// Scores books already fetched (a shelf scan). Needs a prepared profile. The work is done away from the main
    /// thread, because each book is compared with every book the user has an opinion on.
    func verdicts(for books: [TasteBook]) async -> [Int: TasteVerdict] {
        guard let profile, !books.isEmpty else { return [:] }
        let known = embeddings, embedder = embedder, account = userId
        let relations = Dictionary(books.map { ($0.id, Self.relation(for: $0.id)) }, uniquingKeysWith: { first, _ in first })
        let work = Task.detached(priority: .userInitiated) {
            var vectors: [Int: [Float]] = [:]
            for book in books where known[book.id] == nil {
                if Task.isCancelled { break }
                if let description = book.description, let vector = embedder.vector(for: description) { vectors[book.id] = vector }
            }
            let scorer = TasteScorer(profile: profile, embeddings: known.merging(vectors) { old, _ in old })
            var result: [Int: TasteVerdict] = [:]
            for book in books {
                if Task.isCancelled { break }
                result[book.id] = scorer.verdict(for: book, relation: relations[book.id] ?? nil)
            }
            return (result, vectors)
        }
        let (result, vectors) = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        // Signed out meanwhile: nothing about the previous account's books is kept.
        guard userId == account else { return [:] }
        embeddings.merge(vectors) { old, _ in old }
        return result
    }

    /// The prose for a verdict: the model when available, otherwise sentences built in code.
    func explanation(for verdict: TasteVerdict, book: TasteBook) async -> VerdictExplanation {
        guard let profile, IntelligenceStatus.shared.anyAvailable else {
            return VerdictExplainer.fallback(for: verdict)
        }
        do {
            return try await VerdictExplainer.explain(verdict: verdict, candidate: book, profile: profile)
        } catch {
            Logger.sync.notice("Verdict explanation fell back: \(String(describing: error), privacy: .public)")
            return VerdictExplainer.fallback(for: verdict)
        }
    }

    /// The user's existing relationship with a book, from the live library (not the cached profile).
    static func relation(for bookId: Int) -> LibraryRelation? {
        let library = LibraryManager.shared
        if let status = library.anyBook(withID: bookId)?.statusId.flatMap(ReadingStatus.init(rawValue:)) {
            switch status {
            case .read: return .read
            case .didNotFinish: return .didNotFinish
            case .currentlyReading: return .currentlyReading
            case .ignored: return .ignored
            case .wantToRead, .paused: break
            }
        }
        if library.isBookOwned(bookId) { return .owned }
        if library.anyBook(withID: bookId)?.statusId == ReadingStatus.wantToRead.rawValue { return .wantToRead }
        return nil
    }

    // MARK: - Embeddings

    private func refreshEmbeddings(for profile: TasteProfile) async {
        guard embedder.isAvailable else { return }
        var known = embeddings.isEmpty ? (loadEmbeddings() ?? [:]) : embeddings
        let missing = profile.signalBooks.map(\.book).filter { known[$0.id] == nil && $0.description != nil }
        guard !missing.isEmpty else {
            embeddings = known
            return
        }
        let embedder = self.embedder
        let computed = await Task.detached(priority: .utility) {
            var vectors: [Int: [Float]] = [:]
            for book in missing {
                if Task.isCancelled { break }
                if let description = book.description, let vector = embedder.vector(for: description) {
                    vectors[book.id] = vector
                }
            }
            return vectors
        }.value
        guard !Task.isCancelled else { return }
        known.merge(computed) { _, new in new }
        embeddings = known
        saveEmbeddings(known)
    }

    // MARK: - Storage

    private static func directory() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let directory = base.appendingPathComponent("Taste", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// The folder also holds the watch list, which stays for the account that made it.
    private static func removeStoredProfiles() {
        guard let directory = directory(),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.lastPathComponent.hasPrefix("profile-") || file.lastPathComponent.hasPrefix("embeddings-") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func profileURL(userId: Int?) -> URL? {
        directory()?.appendingPathComponent("profile-\(userId.map(String.init) ?? "anonymous").json")
    }

    private static func embeddingsURL(userId: Int?) -> URL? {
        directory()?.appendingPathComponent("embeddings-\(userId.map(String.init) ?? "anonymous").json")
    }

    private func loadFromDisk() -> TasteProfile? {
        guard let url = Self.profileURL(userId: userId), let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(TasteProfile.self, from: data),
              stored.version == TasteProfile.currentVersion, stored.userId == userId else { return nil }
        return stored
    }

    /// The person's own wording, from a profile saved by any version.
    private func storedUserSummary() -> String? {
        struct Stored: Decodable {
            let userId: Int?
            let userSummary: String?
        }
        guard let url = Self.profileURL(userId: userId), let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.userId == userId else { return nil }
        return stored.userSummary
    }

    private func save(_ profile: TasteProfile) {
        guard let url = Self.profileURL(userId: userId), let data = try? JSONEncoder().encode(profile) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    private func loadEmbeddings() -> [Int: [Float]]? {
        guard let url = Self.embeddingsURL(userId: userId), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([Int: [Float]].self, from: data)
    }

    private func saveEmbeddings(_ vectors: [Int: [Float]]) {
        guard let url = Self.embeddingsURL(userId: userId), let data = try? JSONEncoder().encode(vectors) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
    }
}

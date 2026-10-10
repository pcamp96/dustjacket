import Foundation
import os
import SwiftData

/// Runs queued Hardcover writes one at a time, in the order they were made.
///
/// Dependent writes store `bookId`, not server ids. Ids are looked up when the write runs, so a
/// mutation queued before its parent insert has synced still resolves. Successful inserts write
/// their server ids back to `LibraryManager` before the next write runs.
@MainActor
final class MutationQueue: ObservableObject {
    static let shared = MutationQueue()

    /// Transient failures stop the queue (to keep order) and are retried this many times in total.
    static let maxTransientAttempts = 5

    @Published var isProcessing = false

    private let minimumDelay: Duration = .milliseconds(300)
    private var hardcoverService: HardcoverServiceProtocol?
    private var modelContext: ModelContext?

    private init() {}

    func configure(service: HardcoverServiceProtocol, context: ModelContext) {
        self.hardcoverService = service
        self.modelContext = context
        recoverInterruptedMutations()
        purgeStaleDeleteListBookMutations()
    }

    func resetState(clearConfiguration: Bool = false) {
        isProcessing = false

        if clearConfiguration {
            hardcoverService = nil
            modelContext = nil
        }
    }

    // MARK: - Enqueue

    /// Adds a mutation. A progress update that directly follows another for the same book is merged into it.
    func enqueue(mutationType: String, payload: MutationPayload) {
        guard let context = modelContext else { return }

        if mutationType == "update_user_book_read",
           let bookId = payload.bookId,
           let last = fetchPending(context: context).last,
           last.status == "pending",
           last.mutationType == "update_user_book_read",
           let previous = try? JSONDecoder().decode(MutationPayload.self, from: last.payload),
           previous.bookId == bookId {
            var merged = previous
            merged.progressPages = payload.progressPages ?? previous.progressPages
            merged.progressSeconds = payload.progressSeconds ?? previous.progressSeconds
            merged.startedAt = payload.startedAt ?? previous.startedAt
            merged.finishedAt = payload.finishedAt ?? previous.finishedAt
            last.payload = (try? JSONEncoder().encode(merged)) ?? last.payload
            try? context.save()
            Task { await processQueue() }
            return
        }

        let data = (try? JSONEncoder().encode(payload)) ?? Data()
        context.insert(PendingMutation(mutationType: mutationType, payload: data))
        try? context.save()

        Task { await processQueue() }
    }

    // MARK: - Queue inspection

    /// Pending or running mutations of `type` whose payload matches. Failed mutations are not counted.
    func hasPending(type: String, matching predicate: (MutationPayload) -> Bool = { _ in true }) -> Bool {
        pendingRows().contains { $0.mutationType == type && matches($0, predicate) }
    }

    /// Removes pending (not yet started) mutations of `type` whose payload matches. Returns how many were removed.
    @discardableResult
    func cancelPending(type: String, matching predicate: (MutationPayload) -> Bool = { _ in true }) -> Int {
        guard let context = modelContext else { return 0 }
        var cancelled = 0
        for row in pendingRows() where row.status == "pending" && row.mutationType == type && matches(row, predicate) {
            context.delete(row)
            cancelled += 1
        }
        if cancelled > 0 {
            try? context.save()
            SyncManager.shared.refreshStateFromQueue()
        }
        return cancelled
    }

    /// Cancels an add that has not synced yet, together with every queued user_book write for the book.
    /// Returns false, and changes nothing, when the insert is already running or has already synced.
    @discardableResult
    func cancelUnsyncedUserBook(bookId: Int) -> Bool {
        guard let context = modelContext else { return false }
        let rows = pendingRows()
        guard rows.contains(where: { $0.status == "pending" && $0.mutationType == "insert_user_book" && decode($0)?.bookId == bookId }) else {
            return false
        }
        let types: Set<String> = [
            "insert_user_book", "update_user_book", "delete_user_book",
            "insert_user_book_read", "update_user_book_read", "update_user_book_review"
        ]
        for row in rows where row.status == "pending" && types.contains(row.mutationType) && decode(row)?.bookId == bookId {
            context.delete(row)
        }
        try? context.save()
        return true
    }

    /// Book ids that have an insert_user_book queued and not yet run.
    func pendingUserBookIds() -> Set<Int> {
        var ids = Set<Int>()
        for row in pendingRows() where row.mutationType == "insert_user_book" {
            if let bookId = decode(row)?.bookId { ids.insert(bookId) }
        }
        return ids
    }

    /// True when any read write (insert or update) is queued for the book.
    func hasPendingReadMutations(bookId: Int) -> Bool {
        hasPending(type: "insert_user_book_read") { $0.bookId == bookId }
            || hasPending(type: "update_user_book_read") { $0.bookId == bookId }
    }

    func pendingCount() -> Int {
        pendingRows().count
    }

    func failedCount() -> Int {
        failedMutations().count
    }

    /// Mutations that failed permanently or ran out of retries. They stay until retried or discarded.
    func failedMutations() -> [FailedMutation] {
        guard let context = modelContext else { return [] }
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.status == "failed" },
            sortBy: [SortDescriptor(\.createdAt, order: .forward)]
        )
        let rows = (try? context.fetch(descriptor)) ?? []
        return rows.map { row in
            FailedMutation(
                id: row.id,
                type: row.mutationType,
                summary: Self.summary(for: row.mutationType),
                lastError: row.lastError,
                attempts: row.retryCount,
                createdAt: row.createdAt
            )
        }
    }

    /// Puts a failed mutation back in the queue with its retry count reset, then runs the queue.
    func retryFailedMutation(id: UUID) async {
        guard let context = modelContext, let row = failedRow(id: id) else { return }
        row.status = "pending"
        row.retryCount = 0
        row.lastError = nil
        try? context.save()
        SyncManager.shared.refreshStateFromQueue()
        await processQueue()
    }

    /// Removes a failed mutation without running it.
    func discardFailedMutation(id: UUID) {
        guard let context = modelContext, let row = failedRow(id: id) else { return }
        context.delete(row)
        try? context.save()
        SyncManager.shared.refreshStateFromQueue()
    }

    private func failedRow(id: UUID) -> PendingMutation? {
        guard let context = modelContext else { return nil }
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.id == id && $0.status == "failed" }
        )
        return try? context.fetch(descriptor).first
    }

    // MARK: - Process queue

    func processQueue() async {
        guard !isProcessing else { return }
        guard let context = modelContext, hardcoverService != nil else { return }

        isProcessing = true
        defer { isProcessing = false }

        var didProcessAny = false

        queue: while let mutation = fetchPending(context: context).first {
            mutation.status = "processing"
            try? context.save()

            do {
                try await executeMutation(mutation)
                context.delete(mutation)
                try? context.save()
                didProcessAny = true
                try await Task.sleep(for: minimumDelay)
            } catch {
                mutation.lastError = error.localizedDescription
                switch Self.classify(error) {
                case .permanent:
                    Logger.sync.error(
                        "Mutation \(mutation.mutationType, privacy: .public) failed permanently: \(error.localizedDescription, privacy: .public)"
                    )
                    mutation.status = "failed"
                    try? context.save()
                    try? await Task.sleep(for: minimumDelay)

                case .transient:
                    mutation.retryCount += 1
                    mutation.status = mutation.retryCount >= Self.maxTransientAttempts ? "failed" : "pending"
                    try? context.save()
                    Logger.sync.error(
                        "Mutation \(mutation.mutationType, privacy: .public) hit a transient error (attempt \(mutation.retryCount)): \(error.localizedDescription, privacy: .public)"
                    )
                    // Stop here so later writes do not run before this one.
                    break queue
                }
            }
        }

        if didProcessAny {
            await LibraryManager.shared.refreshAll()
        }
        SyncManager.shared.refreshStateFromQueue()
    }

    // MARK: - Classification

    enum FailureKind: Equatable {
        case transient
        case permanent
    }

    /// Transient: network failures, rate limits, 5xx and 408. Everything else is permanent, including
    /// GraphQL validation errors and responses with no data, so ambiguous writes are never run twice.
    nonisolated static func classify(_ error: Error) -> FailureKind {
        if error is MutationError { return .permanent }
        if let clientError = error as? GraphQLClientError {
            switch clientError {
            case .rateLimited:
                return .transient
            case .httpError(let code):
                return (code == 408 || code == 429 || code >= 500) ? .transient : .permanent
            case .noToken, .graphQLErrors, .noData, .decodingFailed:
                return .permanent
            }
        }
        if error is URLError || (error as NSError).domain == NSURLErrorDomain {
            return .transient
        }
        return .permanent
    }

    // MARK: - Execute

    private func executeMutation(_ mutation: PendingMutation) async throws {
        guard let service = hardcoverService else {
            throw MutationError.noService
        }
        guard let payload = decode(mutation) else {
            throw MutationError.invalidPayload
        }
        let library = LibraryManager.shared

        switch mutation.mutationType {
        case "insert_user_book":
            guard let bookId = payload.bookId, let statusId = payload.statusId else {
                throw MutationError.missingFields
            }
            // Already in the library (for example, after a reload): nothing to insert.
            guard library.userBookId(for: bookId) == nil else { return }
            let userBook = try await service.insertUserBook(bookId: bookId, statusId: statusId, editionId: payload.editionId)
            library.applyUserBookInserted(bookId: bookId, userBook: userBook)

        case "update_user_book":
            let userBookId = try resolveUserBookId(payload)
            _ = try await service.updateUserBook(
                id: userBookId,
                statusId: payload.statusId,
                rating: payload.rating,
                editionId: payload.editionId
            )

        case "delete_user_book":
            // Nothing on the server to delete: the book was never inserted.
            guard let userBookId = payload.userBookId ?? payload.bookId.flatMap({ library.userBookId(for: $0) }) else {
                return
            }
            try await service.deleteUserBook(id: userBookId)

        case "insert_user_book_read":
            let userBookId = try resolveUserBookId(payload)
            let read = HardcoverReadInput(
                editionId: payload.editionId,
                startedAt: payload.startedAt,
                finishedAt: payload.finishedAt,
                progressPages: payload.progressPages,
                progressSeconds: payload.progressSeconds
            )
            guard payload.startedAt != nil || payload.finishedAt != nil
                || payload.progressPages != nil || payload.progressSeconds != nil else {
                throw MutationError.missingFields
            }
            let readId = try await service.insertUserBookRead(userBookId: userBookId, read: read)
            if let bookId = payload.bookId {
                library.applyReadInserted(bookId: bookId, readId: readId, isOpen: payload.finishedAt == nil)
            }

        case "update_user_book_read":
            guard let bookId = payload.bookId else { throw MutationError.missingFields }
            guard let readId = library.openReadId(for: bookId) else {
                throw MutationError.unresolved("open read for book \(bookId)")
            }
            let read = HardcoverReadInput(
                startedAt: payload.startedAt,
                finishedAt: payload.finishedAt,
                progressPages: payload.progressPages,
                progressSeconds: payload.progressSeconds
            )
            try await service.updateUserBookRead(id: readId, read: read)
            if payload.finishedAt != nil {
                library.applyOpenReadClosed(bookId: bookId)
            }

        case "update_user_book_review":
            let userBookId = try resolveUserBookId(payload)
            guard let reviewText = payload.reviewText, let hasSpoilers = payload.hasSpoilers else {
                throw MutationError.missingFields
            }
            try await service.updateUserBookReview(id: userBookId, reviewText: reviewText, hasSpoilers: hasSpoilers)

        case "insert_reading_journal":
            guard let bookId = payload.bookId, let event = payload.journalEvent else {
                throw MutationError.missingFields
            }
            _ = try await service.insertReadingJournal(
                bookId: bookId,
                event: event,
                entry: payload.journalEntry,
                privacySettingId: payload.privacySettingId ?? 1
            )

        case "mark_edition_owned":
            guard let bookId = payload.bookId, let editionId = payload.editionId else {
                throw MutationError.missingFields
            }
            // Hardcover's edition_owned can act as a toggle. Never call it for an edition that is already owned.
            if let known = library.listBookId(kind: .owned, bookId: bookId, editionId: editionId) {
                library.applyEditionListRowAdded(kind: .owned, bookId: bookId, editionId: editionId, listBookId: known)
                return
            }
            let listBookId = try await service.markEditionOwned(editionId: editionId)
            library.applyEditionListRowAdded(kind: .owned, bookId: bookId, editionId: editionId, listBookId: listBookId)

        case "insert_wish_edition":
            guard let bookId = payload.bookId, let editionId = payload.editionId else {
                throw MutationError.missingFields
            }
            if let known = library.listBookId(kind: .wish, bookId: bookId, editionId: editionId) {
                library.applyEditionListRowAdded(kind: .wish, bookId: bookId, editionId: editionId, listBookId: known)
                return
            }
            let listId = try await service.findOrCreateWishlistListId()
            let listBookId = try await service.addEditionToList(bookId: bookId, editionId: editionId, listId: listId)
            library.applyEditionListRowAdded(kind: .wish, bookId: bookId, editionId: editionId, listBookId: listBookId)

        case "delete_list_book":
            if let kindRaw = payload.listKind, let kind = EditionListKind(rawValue: kindRaw),
               let bookId = payload.bookId, let editionId = payload.editionId {
                // Resolved here, not at enqueue time, so a removal queued behind an add still finds the row.
                guard let listBookId = payload.listBookId ?? library.listBookId(kind: kind, bookId: bookId, editionId: editionId) else {
                    library.applyListRowRemoved(kind: kind, bookId: bookId, editionId: editionId)
                    return
                }
                try await service.removeBookFromList(listBookId: listBookId)
                library.applyListRowRemoved(kind: kind, bookId: bookId, editionId: editionId)
            } else {
                // Legacy form: a plain list-row id.
                guard let listBookId = payload.listBookId else { throw MutationError.missingFields }
                try await service.removeBookFromList(listBookId: listBookId)
            }

        case "insert_list_book":
            // Legacy form, from the old [DJ] lists. Kept so queued items still run.
            guard let bookId = payload.bookId, let listId = payload.listId else {
                throw MutationError.missingFields
            }
            try await service.addBookToList(bookId: bookId, listId: listId)

        default:
            throw MutationError.unknownType(mutation.mutationType)
        }
    }

    /// The user_book id for a write. Uses an id stored in the payload (older queues) or the id resolved from bookId.
    private func resolveUserBookId(_ payload: MutationPayload) throws -> Int {
        if let userBookId = payload.userBookId { return userBookId }
        guard let bookId = payload.bookId else { throw MutationError.missingFields }
        guard let userBookId = LibraryManager.shared.userBookId(for: bookId) else {
            throw MutationError.unresolved("user book for book \(bookId)")
        }
        return userBookId
    }

    // MARK: - Helpers

    private func fetchPending(context: ModelContext) -> [PendingMutation] {
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.status == "pending" || $0.status == "processing" },
            sortBy: [SortDescriptor(\.createdAt, order: .forward)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    private func pendingRows() -> [PendingMutation] {
        guard let context = modelContext else { return [] }
        return fetchPending(context: context)
    }

    private func decode(_ row: PendingMutation) -> MutationPayload? {
        try? JSONDecoder().decode(MutationPayload.self, from: row.payload)
    }

    private func matches(_ row: PendingMutation, _ predicate: (MutationPayload) -> Bool) -> Bool {
        guard let payload = decode(row) else { return false }
        return predicate(payload)
    }

    /// Anything left as "processing" when the app quit is put back to pending.
    private func recoverInterruptedMutations() {
        guard let context = modelContext else { return }
        let descriptor = FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.status == "processing" })
        for row in (try? context.fetch(descriptor)) ?? [] {
            row.status = "pending"
        }
        try? context.save()
    }

    /// Removes stuck delete_list_book mutations that used the old bookId+listId format.
    private func purgeStaleDeleteListBookMutations() {
        guard let context = modelContext else { return }
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.mutationType == "delete_list_book" }
        )
        guard let stale = try? context.fetch(descriptor) else { return }
        for mutation in stale {
            if let payload = try? JSONDecoder().decode(MutationPayload.self, from: mutation.payload),
               payload.listBookId == nil, payload.bookId != nil, payload.listKind == nil {
                context.delete(mutation)
            }
        }
        try? context.save()
    }

    private static func summary(for type: String) -> String {
        switch type {
        case "insert_user_book", "update_user_book": return "Library status"
        case "delete_user_book": return "Remove from library"
        case "insert_user_book_read", "update_user_book_read": return "Reading progress"
        case "update_user_book_review": return "Review"
        case "insert_reading_journal": return "Journal entry"
        case "mark_edition_owned": return "Mark edition owned"
        case "insert_wish_edition": return "Add to wishlist"
        case "delete_list_book", "insert_list_book": return "List change"
        default: return "Sync change"
        }
    }
}

/// A queued write that failed and needs the user's attention.
struct FailedMutation: Identifiable, Equatable {
    let id: UUID
    let type: String
    let summary: String
    let lastError: String?
    let attempts: Int
    let createdAt: Date
}

// MARK: - Mutation Payload

struct MutationPayload: Codable, Sendable {
    var bookId: Int?
    var listId: Int?
    var statusId: Int?
    var userBookId: Int?
    var rating: Double?
    var editionId: Int?
    var listBookId: Int?
    /// "owned" or "wish". Set on removals of edition-list rows.
    var listKind: String?
    var progressPages: Int?
    var progressSeconds: Int?
    var startedAt: String?
    var finishedAt: String?
    var reviewText: String?
    var hasSpoilers: Bool?
    var journalEvent: String?
    var journalEntry: String?
    var privacySettingId: Int?
}

// MARK: - Errors

enum MutationError: LocalizedError {
    case noService
    case invalidPayload
    case missingFields
    case unknownType(String)
    case unresolved(String)

    var errorDescription: String? {
        switch self {
        case .noService: return "Service not configured"
        case .invalidPayload: return "Invalid mutation payload"
        case .missingFields: return "Missing required fields"
        case .unknownType(let type): return "Unknown mutation type: \(type)"
        case .unresolved(let what): return "Could not find \(what)"
        }
    }
}

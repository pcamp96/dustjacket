import Foundation
import os
import SwiftData

/// Runs queued Hardcover writes one at a time, in the order they were made.
///
/// Dependent writes store `bookId`, not server ids. Ids are looked up when the write runs (locally first,
/// then on Hardcover), so a mutation queued before its parent insert has synced still resolves. Successful
/// inserts write their server ids back to `LibraryManager` before the next write runs.
///
/// The drain runs in a task the queue owns, so a caller whose task is cancelled (a pull-to-refresh that
/// ends, a view that goes away) cannot interrupt a write half way.
@MainActor
final class MutationQueue: ObservableObject {
    static let shared = MutationQueue()

    /// After this many counted failures (5xx or a timeout, on writes that are safe to repeat), a write for another
    /// book is tried. If that one works, the fault is this row's and it fails. If not, Hardcover is down and
    /// both stay queued. Offline attempts and rate limits are not counted.
    static let maxTransientAttempts = 5
    /// A row fails after this many even when no other write could show whose fault it is.
    static let maxOutageAttempts = 20
    /// The longest wait after a rate limit before trying again, even when Hardcover asks for more.
    nonisolated static let maxRateLimitWait: TimeInterval = 3600

    @Published private(set) var isProcessing = false
    /// Set when Hardcover rejected the token. The queue stops and keeps its rows until a valid token is saved.
    @Published private(set) var isPausedForAuthorization = false

    /// Whether the device is online. Replaced in tests.
    var connectivityCheck: @MainActor () -> Bool = { NetworkMonitor.shared.isConnected }

    private let minimumDelay: Duration = .milliseconds(300)
    private var hardcoverService: HardcoverServiceProtocol?
    private var modelContext: ModelContext?

    /// The drain in progress. Callers that ask for a drain while one runs wait for it.
    private var drainTask: Task<Void, Never>?
    /// Set when a drain was asked for while one was running, so rows added meanwhile are not stranded.
    private var rerunRequested = false
    /// Bumped at sign-out. A drain from an older session stops at its next check and touches nothing.
    private var generation = 0
    /// While set (during the `[DJ]` migration), the queue does not start writes.
    private(set) var isSuspended = false
    /// Backoff after a counted transient failure. Automatic triggers wait for it; user actions do not.
    private var nextAttemptAt: Date?
    /// The current run ended because the connection dropped. When it's back before the run has wound up, run again.
    private var stoppedOffline = false
    private var retryTask: Task<Void, Never>?
    /// Set after a write that checks Hardcover before writing failed in a way that may have applied it.
    /// Hardcover's reads lag its writes by several seconds (docs/LIVE_RESULTS.md), so the replay waits until
    /// its check can see the earlier attempt. Unlike `nextAttemptAt`, user actions do not skip it.
    private var replayHoldUntil: Date?
    /// Rate limits in a row, for the wait when Hardcover doesn't name one.
    private var rateLimitStreak = 0

    /// The least wait before replaying a write whose check reads Hardcover. Replaced in tests.
    var readLagRetryDelay: TimeInterval = 15
    /// How long to wait before trying again when a write could not reach Hardcover although the device
    /// reports a connection (captive portal, DNS outage). Replaced in tests.
    var unreachableRetryDelay: TimeInterval = 30
    /// Waits between looks for the read Hardcover opens when a book becomes Currently Reading. Its reads lag
    /// its writes by a few seconds (docs/LIVE_RESULTS.md), so a read that is not listed yet may still exist.
    /// The first look is immediate. Replaced in tests.
    var openReadLookupDelays: [TimeInterval] = [1, 2, 3, 4, 5]

    private init() {}

    func configure(service: HardcoverServiceProtocol, context: ModelContext) {
        self.hardcoverService = service
        self.modelContext = context
        // A session that ended (and was not signed in again) before a relaunch stays paused.
        isPausedForAuthorization = SessionReauthentication.isRequired
        recoverInterruptedMutations()
        purgeStaleDeleteListBookMutations()
    }

    func resetState(clearConfiguration: Bool = false) {
        generation += 1
        // A drain from the old session may still be waiting on the network. It exits at its next
        // generation check, so a new drain can start straight away.
        drainTask = nil
        isProcessing = false
        rerunRequested = false
        isPausedForAuthorization = false
        isSuspended = false
        nextAttemptAt = nil
        replayHoldUntil = nil
        rateLimitStreak = 0
        retryTask?.cancel()
        retryTask = nil

        if clearConfiguration {
            hardcoverService = nil
            modelContext = nil
        }
    }

    /// Stops sending writes until the user signs in again. Rows stay pending.
    func pauseForAuthorization() {
        isPausedForAuthorization = true
    }

    /// Clears the authorization pause after a valid session for the same account was saved, then drains.
    func resumeAfterReauthorization() async {
        SessionReauthentication.clearFlag()
        isPausedForAuthorization = false
        SyncManager.shared.refreshStateFromQueue()
        await processQueue(userInitiated: true)
    }

    // MARK: - Suspension

    /// Stops new writes and waits for the current drain. Used while the `[DJ]` migration writes directly.
    func suspend() async {
        isSuspended = true
        if let running = drainTask {
            await running.value
        }
    }

    func resume() async {
        isSuspended = false
        await processQueue()
    }

    // MARK: - Enqueue

    /// Adds a mutation. Some writes are merged with a queued write for the same target (see `coalesce`).
    func enqueue(mutationType: String, payload: MutationPayload) {
        guard let context = modelContext else {
            // Only possible before sign-in or after sign-out. Logged as a fault so it shows in diagnostics.
            Logger.sync.fault("Dropped a \(mutationType, privacy: .public) write: the queue is not configured.")
            return
        }

        if supersedeFailed(mutationType: mutationType, payload: payload, context: context)
            || coalesce(mutationType: mutationType, payload: payload, context: context) {
            try? context.save()
            Task { await processQueue() }
            return
        }

        let data = (try? JSONEncoder().encode(payload)) ?? Data()
        context.insert(PendingMutation(mutationType: mutationType, payload: data))
        try? context.save()

        Task { await processQueue() }
    }

    /// A newer change replaces an older failed one to the same thing, so a later Retry can't bring the old value
    /// back. Returns true when the failed row itself was put back in the queue with the new values.
    private func supersedeFailed(mutationType: String, payload: MutationPayload, context: ModelContext) -> Bool {
        let failed = failedRows().compactMap { row in decode(row).map { (row: row, payload: $0) } }
        guard !failed.isEmpty else { return false }
        func sameBook(_ other: MutationPayload) -> Bool { payload.bookId != nil && other.bookId == payload.bookId }
        func sameEdition(_ other: MutationPayload) -> Bool { sameBook(other) && other.editionId == payload.editionId }
        func discard(_ matches: (String, MutationPayload) -> Bool) {
            for item in failed where matches(item.row.mutationType, item.payload) { context.delete(item.row) }
        }
        /// Back in its old place in line, because a later write may be waiting for this one.
        func revive(_ row: PendingMutation, with payload: MutationPayload) -> Bool {
            row.payload = (try? JSONEncoder().encode(payload)) ?? row.payload
            row.status = "pending"
            row.retryCount = 0
            row.lastError = nil
            return true
        }

        switch mutationType {
        case "insert_user_book":
            discard { $0 == "delete_user_book" && sameBook($1) }
            if let old = failed.first(where: { $0.row.mutationType == mutationType && sameBook($0.payload) }) {
                return revive(old.row, with: payload)
            }
        case "delete_user_book":
            let types = Self.userBookChainTypes.union(["insert_user_book"])
            discard { types.contains($0) && sameBook($1) }
        case "mark_edition_owned", "insert_wish_edition":
            let kind = mutationType == "mark_edition_owned" ? EditionListKind.owned.rawValue : EditionListKind.wish.rawValue
            discard { $0 == "delete_list_book" && $1.listKind == kind && sameEdition($1) }
            if let old = failed.first(where: { $0.row.mutationType == mutationType && sameEdition($0.payload) }) {
                return revive(old.row, with: payload)
            }
        case "delete_list_book":
            let addType = payload.listKind == EditionListKind.wish.rawValue ? "insert_wish_edition" : "mark_edition_owned"
            discard { type, old in
                sameEdition(old) && (type == addType || (type == mutationType && old.listKind == payload.listKind))
            }
        case "update_user_book", "update_user_book_review", "update_user_book_privacy", "update_user_book_read",
             "update_user_book_read_by_id":
            // Only the values that were changed again. The rest of the older change still waits for the user.
            let newer = Self.changedFields(payload)
            for item in failed where item.row.mutationType == mutationType && sameBook(item.payload) && item.payload.readId == payload.readId {
                let left = Self.removing(newer, from: item.payload)
                if Self.changedFields(left).isEmpty {
                    context.delete(item.row)
                } else {
                    item.row.payload = (try? JSONEncoder().encode(left)) ?? item.row.payload
                }
            }
        default:
            break
        }
        return false
    }

    private enum ChangedField: Hashable {
        case status, rating, edition, review, notes, privacy, pages, seconds, started, finished
    }

    /// The values an update sets or clears.
    private nonisolated static func changedFields(_ payload: MutationPayload) -> Set<ChangedField> {
        let cleared = Set(payload.clearFields ?? [])
        func has<T>(_ value: T?, _ field: HardcoverReadInput.Field) -> Bool { value != nil || cleared.contains(field.rawValue) }
        var fields = Set<ChangedField>()
        if payload.statusId != nil { fields.insert(.status) }
        if payload.rating != nil { fields.insert(.rating) }
        if payload.editionId != nil { fields.insert(.edition) }
        if payload.reviewText != nil { fields.insert(.review) }
        if payload.privateNotes != nil { fields.insert(.notes) }
        if payload.privacySettingId != nil { fields.insert(.privacy) }
        if has(payload.progressPages, .progressPages) { fields.insert(.pages) }
        if has(payload.progressSeconds, .progressSeconds) { fields.insert(.seconds) }
        if has(payload.startedAt, .startedAt) { fields.insert(.started) }
        if has(payload.finishedAt, .finishedAt) { fields.insert(.finished) }
        return fields
    }

    private nonisolated static func removing(_ fields: Set<ChangedField>, from payload: MutationPayload) -> MutationPayload {
        var left = payload
        var cleared = Set(payload.clearFields ?? [])
        if fields.contains(.status) { left.statusId = nil }
        if fields.contains(.rating) { left.rating = nil }
        if fields.contains(.edition) { left.editionId = nil }
        if fields.contains(.review) { left.reviewText = nil; left.hasSpoilers = nil }
        if fields.contains(.notes) { left.privateNotes = nil }
        if fields.contains(.privacy) { left.privacySettingId = nil }
        if fields.contains(.pages) { left.progressPages = nil; cleared.remove(HardcoverReadInput.Field.progressPages.rawValue) }
        if fields.contains(.seconds) { left.progressSeconds = nil; cleared.remove(HardcoverReadInput.Field.progressSeconds.rawValue) }
        if fields.contains(.started) { left.startedAt = nil; cleared.remove(HardcoverReadInput.Field.startedAt.rawValue) }
        if fields.contains(.finished) { left.finishedAt = nil; cleared.remove(HardcoverReadInput.Field.finishedAt.rawValue) }
        left.clearFields = cleared.isEmpty ? nil : cleared.sorted()
        return left
    }

    /// Merges a write into a queued one that has not started. Returns true when merged.
    private func coalesce(mutationType: String, payload: MutationPayload, context: ModelContext) -> Bool {
        let rows = fetchPending(context: context)
        switch mutationType {
        case "update_user_book_read":
            // Only a directly preceding progress update is merged, so it never jumps another write.
            guard let bookId = payload.bookId,
                  let last = rows.last, last.status == "pending",
                  last.mutationType == "update_user_book_read",
                  var merged = decode(last), merged.bookId == bookId else { return false }
            merged.progressPages = payload.progressPages ?? merged.progressPages
            merged.progressSeconds = payload.progressSeconds ?? merged.progressSeconds
            merged.startedAt = payload.startedAt ?? merged.startedAt
            merged.finishedAt = payload.finishedAt ?? merged.finishedAt
            merged.editionId = payload.editionId ?? merged.editionId
            last.payload = (try? JSONEncoder().encode(merged)) ?? last.payload
            return true

        case "update_user_book_review", "update_user_book_privacy":
            // Last write wins for these fields, and no other write touches them, so a queued row for the
            // same book can take the new values wherever it sits.
            guard let bookId = payload.bookId,
                  let row = rows.last(where: { $0.status == "pending" && $0.mutationType == mutationType && decode($0)?.bookId == bookId }),
                  var merged = decode(row) else { return false }
            if mutationType == "update_user_book_review" {
                merged.reviewText = payload.reviewText
                merged.hasSpoilers = payload.hasSpoilers
            } else {
                merged.privateNotes = payload.privateNotes ?? merged.privateNotes
                merged.privacySettingId = payload.privacySettingId ?? merged.privacySettingId
            }
            row.payload = (try? JSONEncoder().encode(merged)) ?? row.payload
            return true

        case "update_user_book_read_by_id":
            guard let readId = payload.readId,
                  let row = rows.last(where: { $0.status == "pending" && $0.mutationType == mutationType && decode($0)?.readId == readId }),
                  let previous = decode(row) else { return false }
            row.payload = (try? JSONEncoder().encode(Self.mergeReadEdit(previous, payload))) ?? row.payload
            return true

        default:
            return false
        }
    }

    /// Combines two edits of the same read. Values in `next` win, and a field `next` clears is cleared.
    nonisolated static func mergeReadEdit(_ previous: MutationPayload, _ next: MutationPayload) -> MutationPayload {
        var merged = previous
        let nextClears = Set(next.clearFields ?? [])
        var clears = Set(previous.clearFields ?? []).union(nextClears)

        func pick<T>(_ newValue: T?, _ oldValue: T?, field: HardcoverReadInput.Field) -> T? {
            if let newValue {
                clears.remove(field.rawValue)
                return newValue
            }
            if nextClears.contains(field.rawValue) { return nil }
            return oldValue
        }
        merged.startedAt = pick(next.startedAt, previous.startedAt, field: .startedAt)
        merged.finishedAt = pick(next.finishedAt, previous.finishedAt, field: .finishedAt)
        merged.progressPages = pick(next.progressPages, previous.progressPages, field: .progressPages)
        merged.progressSeconds = pick(next.progressSeconds, previous.progressSeconds, field: .progressSeconds)
        merged.clearFields = clears.isEmpty ? nil : clears.sorted()
        return merged
    }

    // MARK: - Queue inspection

    /// Pending or running mutations of `type` whose payload matches. Failed mutations are not counted.
    func hasPending(type: String, matching predicate: (MutationPayload) -> Bool = { _ in true }) -> Bool {
        pendingRows().contains { $0.mutationType == type && matches($0, predicate) }
    }

    /// Removes pending (not yet started) mutations of `type` whose payload matches. Returns how many were removed.
    /// With `onlyUnsent`, a write that may already have reached Hardcover stays, because dropping it would not undo it.
    @discardableResult
    func cancelPending(type: String, onlyUnsent: Bool = false, matching predicate: (MutationPayload) -> Bool = { _ in true }) -> Int {
        cancelPending(types: [type], onlyUnsent: onlyUnsent, matching: predicate)
    }

    @discardableResult
    func cancelPending(types: Set<String>, onlyUnsent: Bool = false, matching predicate: (MutationPayload) -> Bool = { _ in true }) -> Int {
        guard let context = modelContext else { return 0 }
        var cancelled = 0
        for row in pendingRows() where row.status == "pending" && types.contains(row.mutationType)
            && !(onlyUnsent && row.mayHaveBeenSent) && matches(row, predicate) {
            context.delete(row)
            cancelled += 1
        }
        if cancelled > 0 {
            try? context.save()
            SyncManager.shared.refreshStateFromQueue()
        }
        return cancelled
    }

    /// Writes that need the book's user_book, so they depend on its insert.
    nonisolated static let userBookChainTypes: Set<String> = [
        "update_user_book", "delete_user_book",
        "insert_user_book_read", "update_user_book_read", "update_user_book_review",
        "update_user_book_privacy", "update_user_book_read_by_id", "delete_user_book_read"
    ]

    /// Cancels an add that has not synced yet, together with every queued user_book write for the book.
    /// Returns false, and changes nothing, when the insert is running, has synced, or may have reached Hardcover.
    @discardableResult
    func cancelUnsyncedUserBook(bookId: Int) -> Bool {
        guard let context = modelContext else { return false }
        let rows = pendingRows()
        guard rows.contains(where: {
            $0.status == "pending" && !$0.mayHaveBeenSent && $0.mutationType == "insert_user_book" && decode($0)?.bookId == bookId
        }) else {
            return false
        }
        let types = Self.userBookChainTypes.union(["insert_user_book"])
        for row in rows where row.status == "pending" && types.contains(row.mutationType) && decode(row)?.bookId == bookId {
            context.delete(row)
        }
        try? context.save()
        return true
    }

    /// Book ids whose latest queued library write is a removal: a delete_user_book with no insert_user_book
    /// queued after it. A book removed and then added again is not in this set.
    func bookIdsPendingRemoval() -> Set<Int> {
        var latest: [Int: String] = [:]
        for row in pendingRows() where row.mutationType == "insert_user_book" || row.mutationType == "delete_user_book" {
            if let bookId = decode(row)?.bookId { latest[bookId] = row.mutationType }
        }
        return Set(latest.filter { $0.value == "delete_user_book" }.keys)
    }

    /// Book ids that have an insert_user_book queued and not yet run.
    func pendingUserBookIds() -> Set<Int> {
        pendingBookIds(ofTypes: ["insert_user_book"])
    }

    /// Book ids with a queued write of one of `types`. Used to keep local edits that have not synced yet.
    func pendingBookIds(ofTypes types: Set<String>) -> Set<Int> {
        var ids = Set<Int>()
        for row in pendingRows() where types.contains(row.mutationType) {
            if let bookId = decode(row)?.bookId { ids.insert(bookId) }
        }
        return ids
    }

    /// The newest queued payload of `type` for a book that has not synced yet, or nil.
    func latestPendingPayload(type: String, bookId: Int) -> MutationPayload? {
        pendingPayloads(type: type, bookId: bookId).last
    }

    /// Every queued payload of `type` for a book, oldest first.
    func pendingPayloads(type: String, bookId: Int) -> [MutationPayload] {
        pendingRows()
            .filter { $0.mutationType == type }
            .compactMap { decode($0) }
            .filter { $0.bookId == bookId }
    }

    /// Queued writes that change a book's reads, oldest first, with their type: read writes, removing the
    /// book, and status changes to Currently Reading or Read (Hardcover opens or finishes a read for those).
    func pendingReadWrites(bookId: Int) -> [(type: String, payload: MutationPayload)] {
        pendingRows().compactMap { row in
            guard let payload = decode(row), payload.bookId == bookId,
                  Self.affectsReads(row.mutationType, payload: payload) else { return nil }
            return (row.mutationType, payload)
        }
    }

    /// True for writes that change the book's reads on Hardcover.
    nonisolated static func affectsReads(_ mutationType: String, payload: MutationPayload) -> Bool {
        if readTypes.contains(mutationType) || mutationType == "delete_user_book" { return true }
        if mutationType == "insert_user_book" || mutationType == "update_user_book" {
            return payload.statusId.map(statusChangesReads) ?? false
        }
        return false
    }

    /// Statuses for which Hardcover opens (Currently Reading) or finishes (Read) a read.
    nonisolated static func statusChangesReads(_ statusId: Int) -> Bool {
        statusId == ReadLifecyclePlanner.currentlyReadingStatusId || statusId == ReadLifecyclePlanner.readStatusId
    }

    nonisolated static let readTypes: Set<String> = [
        "insert_user_book_read", "update_user_book_read", "update_user_book_read_by_id", "delete_user_book_read"
    ]

    /// True when any write that changes the book's reads is queued (see `pendingReadWrites`).
    func hasPendingReadMutations(bookId: Int) -> Bool {
        !pendingReadWrites(bookId: bookId).isEmpty
    }

    /// Book ids with a queued write that changes their reads.
    func bookIdsWithPendingReadWrites() -> Set<Int> {
        var ids = Set<Int>()
        for row in pendingRows() {
            if let payload = decode(row), let bookId = payload.bookId, Self.affectsReads(row.mutationType, payload: payload) {
                ids.insert(bookId)
            }
        }
        return ids
    }

    /// Whether the book will have an open read once the queue has run, judged from queued read writes only.
    /// Nil when nothing queued changes it. Survives a relaunch, unlike in-memory flags.
    func queuedOpenReadState(bookId: Int, serverOpenReadId: Int?) -> Bool? {
        var state: Bool?
        for write in pendingReadWrites(bookId: bookId) {
            let payload = write.payload
            switch write.type {
            case "insert_user_book", "update_user_book":
                // Hardcover opens (or keeps) a read for Currently Reading and finishes it for Read.
                if payload.statusId == ReadLifecyclePlanner.currentlyReadingStatusId {
                    state = true
                } else if payload.statusId == ReadLifecyclePlanner.readStatusId {
                    state = false
                }
            case "insert_user_book_read":
                // Past reads are finished. Older builds also queued open and finished inserts.
                guard payload.isPastRead != true else { continue }
                state = payload.finishedAt == nil
            case "update_user_book_read":
                if payload.finishedAt != nil { state = false }
            case "update_user_book_read_by_id":
                if payload.clearFields?.contains(HardcoverReadInput.Field.finishedAt.rawValue) == true {
                    state = true
                } else if payload.finishedAt != nil, payload.readId == serverOpenReadId {
                    state = false
                }
            case "delete_user_book_read":
                if payload.readId == serverOpenReadId { state = false }
            case "delete_user_book":
                state = false
            default:
                break
            }
        }
        return state
    }

    /// Queued goal writes of `type`, oldest first.
    func pendingGoalPayloads(type: String) -> [MutationPayload] {
        pendingRows().filter { $0.mutationType == type }.compactMap { decode($0) }
    }

    func hasPendingGoalWrites() -> Bool {
        pendingRows().contains { $0.mutationType == "insert_goal" || $0.mutationType == "delete_goal" }
    }

    func pendingCount() -> Int {
        pendingRows().count
    }

    func failedCount() -> Int {
        failedMutations().count
    }

    /// Mutations that failed permanently or ran out of retries. They stay until retried or discarded.
    func failedMutations() -> [FailedMutation] {
        failedRows().map { row in
            let payload = decode(row)
            return FailedMutation(
                id: row.id,
                type: row.mutationType,
                summary: Self.summary(for: row.mutationType),
                bookTitle: payload?.bookId.flatMap { LibraryManager.shared.anyBook(withID: $0)?.title },
                detail: payload.flatMap { Self.detail(for: row.mutationType, payload: $0) },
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
        await processQueue(userInitiated: true)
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

    private func failedRows() -> [PendingMutation] {
        guard let context = modelContext else { return [] }
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.status == "failed" },
            sortBy: [SortDescriptor(\.createdAt, order: .forward)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    // MARK: - Process queue

    /// Sends queued writes. Does nothing offline, while paused for authorization, or while suspended.
    /// `userInitiated` (pull to refresh, Retry, reconnect) skips the backoff wait after a counted failure.
    func processQueue(userInitiated: Bool = false) async {
        if userInitiated {
            nextAttemptAt = nil
        }
        if let running = drainTask {
            rerunRequested = true
            await running.value
            return
        }
        guard modelContext != nil, hardcoverService != nil else { return }
        guard !isSuspended, !isPausedForAuthorization, connectivityCheck() else {
            SyncManager.shared.refreshStateFromQueue()
            return
        }
        if let nextAttemptAt, nextAttemptAt > .now { return }
        // A scheduled retry runs the queue once the hold ends.
        if let replayHoldUntil, replayHoldUntil > .now { return }

        let currentGeneration = generation
        let task = Task { await self.drainLoop(generation: currentGeneration) }
        drainTask = task
        isProcessing = true
        await task.value
    }

    private enum DrainOutcome {
        /// Ran out of rows it could send.
        case finished
        /// Stopped early (offline, transient failure, paused, signed out). Rerunning now would not help.
        case stopped
    }

    private func drainLoop(generation currentGeneration: Int) async {
        defer {
            if currentGeneration == generation {
                drainTask = nil
                isProcessing = false
            }
        }
        var outcome: DrainOutcome
        repeat {
            rerunRequested = false
            stoppedOffline = false
            outcome = await drainOnce(generation: currentGeneration)
        } while (outcome == .finished || (stoppedOffline && connectivityCheck())) && rerunRequested && currentGeneration == generation
    }

    private func drainOnce(generation currentGeneration: Int) async -> DrainOutcome {
        guard let context = modelContext else { return .stopped }
        var didProcessAny = false
        var skipped = Set<UUID>()
        var outcome = DrainOutcome.finished
        // Rows that used up `maxTransientAttempts` in this run and wait for another write to show whether
        // Hardcover is down. Still pending, and later writes for the same books wait behind them.
        var suspects: [PendingMutation] = []
        var suspectBookIds = Set<Int>()

        queue: while true {
            guard currentGeneration == generation else { return .stopped }
            guard !isSuspended, !isPausedForAuthorization, connectivityCheck() else {
                stoppedOffline = !connectivityCheck()
                outcome = .stopped
                break queue
            }
            guard let mutation = fetchPending(context: context).first(where: { !skipped.contains($0.id) }) else { break queue }
            let payload = decode(mutation)

            // A write whose parent failed waits (still pending) until the parent is retried or discarded,
            // instead of failing with an unresolved id.
            if isBlockedByFailedParent(mutation, payload: payload) {
                skipped.insert(mutation.id)
                continue
            }
            if let bookId = payload?.bookId, suspectBookIds.contains(bookId) {
                skipped.insert(mutation.id)
                continue
            }

            let hadBeenSent = mutation.mayHaveBeenSent
            mutation.status = "processing"
            mutation.mayHaveBeenSent = true
            try? context.save()
            // Read before the row can be deleted below.
            let mutationType = mutation.mutationType

            do {
                try await executeMutation(mutation, payload: payload, generation: currentGeneration)
                guard currentGeneration == generation else { return .stopped }
                context.delete(mutation)
                try? context.save()
                didProcessAny = true
                rateLimitStreak = 0
                if !suspects.isEmpty {
                    // Hardcover is answering, so the fault is in those rows. The user decides about them.
                    for row in suspects { row.status = "failed" }
                    try? context.save()
                    suspects = []
                    suspectBookIds = []
                    // Writes that waited behind them can run now.
                    skipped = []
                }
                // Hardcover's reads can lag behind a write, so the reload below keeps the local result for a while.
                if let bookId = payload?.bookId,
                   mutationType == "insert_user_book" || Self.userBookChainTypes.subtracting(["delete_user_book"]).contains(mutationType) {
                    LibraryManager.shared.noteUserBookWriteSynced(bookId: bookId)
                }
                nextAttemptAt = nil
                // Spacing between writes. Never throws into the catch below, which would touch the deleted row.
                try? await Task.sleep(for: minimumDelay)
            } catch {
                // Signed out while this write was in flight: the row and the library belong to the old session.
                guard currentGeneration == generation else { return .stopped }
                let kind = Self.classify(error, mutationType: mutation.mutationType, payload: payload)
                mutation.lastError = error.localizedDescription
                if kind == .notSent || kind == .unauthorized || !Self.mayHaveApplied(error) {
                    mutation.mayHaveBeenSent = hadBeenSent
                }
                switch kind {
                case .notSent:
                    // The request never reached Hardcover (offline, or cancelled before sending). Not an attempt.
                    mutation.status = "pending"
                    mutation.lastError = nil
                    try? context.save()
                    stoppedOffline = true
                    // Reconnecting triggers a drain. When the device still reports a connection (Hardcover or
                    // DNS unreachable, a captive portal), nothing would, so try again after a while.
                    if connectivityCheck() {
                        scheduleRetry(afterSeconds: unreachableRetryDelay, backoff: false)
                    }
                    outcome = .stopped
                    break queue

                case .permanent:
                    Logger.sync.error(
                        "Mutation \(mutation.mutationType, privacy: .public) failed permanently: \(error.localizedDescription, privacy: .public)"
                    )
                    mutation.status = "failed"
                    try? context.save()
                    try? await Task.sleep(for: minimumDelay)

                case .ambiguous:
                    // The write may have reached Hardcover, so it is never retried automatically.
                    // The user checks the library and retries or discards it. Its dependents wait.
                    Logger.sync.error(
                        "Mutation \(mutation.mutationType, privacy: .public) outcome unknown: \(error.localizedDescription, privacy: .public)"
                    )
                    mutation.status = "failed"
                    mutation.lastError = Self.ambiguousMessage + " (" + error.localizedDescription + ")"
                    try? context.save()
                    try? await Task.sleep(for: minimumDelay)

                case .transient where Self.isRateLimit(error):
                    // Hardcover is holding back every write, which says nothing about this one. Not counted.
                    mutation.status = "pending"
                    mutation.lastError = nil
                    try? context.save()
                    rateLimitStreak += 1
                    let delay = Self.rateLimitWait(after: error, streak: rateLimitStreak)
                    Logger.sync.notice("Sync is waiting \(delay, privacy: .public)s for Hardcover's rate limit.")
                    scheduleRetry(afterSeconds: delay, backoff: true)
                    outcome = .stopped
                    break queue

                case .transient:
                    mutation.retryCount += 1
                    mutation.status = "pending"
                    try? context.save()
                    Logger.sync.error(
                        "Mutation \(mutation.mutationType, privacy: .public) hit a transient error (attempt \(mutation.retryCount)): \(error.localizedDescription, privacy: .public)"
                    )
                    if suspects.isEmpty, mutation.retryCount >= Self.maxTransientAttempts {
                        suspects.append(mutation)
                        skipped.insert(mutation.id)
                        if let bookId = payload?.bookId { suspectBookIds.insert(bookId) }
                        if Self.checksServerBeforeWriting(mutation.mutationType, payload: payload), Self.mayHaveApplied(error) {
                            replayHoldUntil = Date.now.addingTimeInterval(readLagRetryDelay)
                        }
                        continue queue
                    }
                    // A second write failed too, so Hardcover is down. That is not this row's fault.
                    if !suspects.isEmpty { mutation.retryCount -= 1 }
                    var delay = min(120.0, pow(2.0, Double(mutation.retryCount)))
                    if Self.checksServerBeforeWriting(mutation.mutationType, payload: payload),
                       Self.mayHaveApplied(error) {
                        // The first attempt may have applied. Replay only once Hardcover's reads can show it.
                        delay = max(delay, readLagRetryDelay)
                        replayHoldUntil = Date.now.addingTimeInterval(delay)
                    }
                    scheduleRetry(afterSeconds: delay, backoff: true)
                    // Stop here so later writes do not run before this one.
                    outcome = .stopped
                    break queue

                case .unauthorized:
                    // Keep the row pending. Nothing is lost, and it runs once a valid token is saved.
                    mutation.status = "pending"
                    try? context.save()
                    isPausedForAuthorization = true
                    Logger.sync.error("Sync paused: Hardcover rejected the token.")
                    // Shows the sign-in-again prompt (and keeps the pause across a relaunch).
                    SessionReauthentication.markRequired()
                    outcome = .stopped
                    break queue
                }
            }
        }

        guard currentGeneration == generation else { return .stopped }
        if !suspects.isEmpty {
            // Nothing got through, so Hardcover looks down: keep the rows and try again later.
            for row in suspects where row.retryCount >= Self.maxOutageAttempts { row.status = "failed" }
            try? context.save()
            if outcome == .finished {
                scheduleRetry(afterSeconds: 120, backoff: true)
                outcome = .stopped
            }
        }
        if didProcessAny {
            await LibraryManager.shared.refreshAll()
            await GoalManager.shared.refreshAfterQueueDrain()
        }
        SyncManager.shared.refreshStateFromQueue()
        return outcome
    }

    /// Waits, then tries again. Counted failures back off 2, 4, 8 ... seconds, capped at two minutes, and
    /// automatic triggers wait for it (`backoff`). An uncounted retry leaves other triggers free to run sooner.
    private func scheduleRetry(afterSeconds seconds: TimeInterval, backoff: Bool) {
        if backoff {
            nextAttemptAt = Date.now.addingTimeInterval(seconds)
        }
        retryTask?.cancel()
        let currentGeneration = generation
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.generation == currentGeneration else { return }
            self.nextAttemptAt = nil
            self.replayHoldUntil = nil
            await self.processQueue()
        }
    }

    /// Writes whose executor reads Hardcover to decide what to write (adopt an existing row, reuse the open
    /// read, skip a read already gone). A replay straight after a write that applied could miss it.
    nonisolated static func checksServerBeforeWriting(_ mutationType: String, payload: MutationPayload?) -> Bool {
        if reconcilingTypes.contains(mutationType) || mutationType == "delete_user_book_read" { return true }
        // Progress looks for the open read first and opens one only when Hardcover has none.
        if mutationType == "update_user_book_read" { return true }
        if mutationType == "insert_user_book_read" {
            return payload?.isPastRead != true
        }
        return false
    }

    nonisolated static func isRateLimit(_ error: Error) -> Bool {
        switch error as? GraphQLClientError {
        case .rateLimited, .httpError(statusCode: 429): return true
        default: return false
        }
    }

    /// The wait Hardcover asked for, or 15, 30, 60 ... seconds when it didn't say.
    nonisolated static func rateLimitWait(after error: Error, streak: Int) -> TimeInterval {
        let fallback = min(900, 15 * pow(2, Double(max(streak, 1) - 1)))
        guard case .rateLimited(let retryAfter?) = error as? GraphQLClientError else { return fallback }
        return min(max(retryAfter, fallback), maxRateLimitWait)
    }

    /// False for failures that prove the write was not applied (rate limits).
    nonisolated static func mayHaveApplied(_ error: Error) -> Bool {
        if error is AuthSession.AuthError { return false }
        if let clientError = error as? GraphQLClientError {
            switch clientError {
            case .rateLimited, .requestExceedsCapacity: return false
            case .httpError(let code): return code != 429
            default: return true
            }
        }
        return true
    }

    /// True when an earlier write that this one depends on has failed and is waiting for the user.
    private func isBlockedByFailedParent(_ row: PendingMutation, payload: MutationPayload?) -> Bool {
        guard let payload else { return false }
        let failed = failedRows().filter { $0.createdAt <= row.createdAt && $0.id != row.id }
        guard !failed.isEmpty else { return false }

        func failedParent(_ type: String, _ predicate: (MutationPayload) -> Bool) -> Bool {
            failed.contains { $0.mutationType == type && (decode($0).map(predicate) ?? false) }
        }

        // A failed add or start no longer matters once the entry or its open read is known to exist.
        let library = LibraryManager.shared
        if Self.userBookChainTypes.contains(row.mutationType), payload.userBookId == nil, let bookId = payload.bookId,
           library.knownUserBookId(for: bookId) == nil,
           failedParent("insert_user_book", { $0.bookId == bookId }) {
            return true
        }
        if row.mutationType == "update_user_book_read", let bookId = payload.bookId,
           library.openReadId(for: bookId).map({ library.isUsableOpenRead($0) }) != true {
            // Progress needs the read Hardcover opens when the book becomes Currently Reading.
            let startFailed = failedParent("update_user_book", {
                $0.bookId == bookId && $0.statusId == ReadLifecyclePlanner.currentlyReadingStatusId
            })
            // Older builds opened the read themselves.
            let legacyOpenFailed = failedParent("insert_user_book_read", { $0.bookId == bookId && $0.isPastRead != true })
            if startFailed || legacyOpenFailed { return true }
        }
        if row.mutationType == "delete_list_book", payload.listBookId == nil,
           let bookId = payload.bookId, let editionId = payload.editionId {
            let addType = payload.listKind == EditionListKind.wish.rawValue ? "insert_wish_edition" : "mark_edition_owned"
            if failedParent(addType, { $0.bookId == bookId && $0.editionId == editionId }) { return true }
        }
        if row.mutationType == "delete_list_book", let bookId = payload.bookId,
           let afterKind = payload.afterListKind, let afterEditionId = payload.afterEditionId {
            let addType = afterKind == EditionListKind.wish.rawValue ? "insert_wish_edition" : "mark_edition_owned"
            if failedParent(addType, { $0.bookId == bookId && $0.editionId == afterEditionId }) { return true }
        }
        if row.mutationType == "delete_goal", payload.goalId == nil, let localId = payload.localGoalId,
           failedParent("insert_goal", { $0.localGoalId == localId }) {
            return true
        }
        return false
    }

    // MARK: - Classification

    enum FailureKind: Equatable {
        /// The request never reached Hardcover (offline, or cancelled before it was sent). Not counted as an attempt.
        case notSent
        /// The write was not applied, so it is safe to retry later. Counted against `maxTransientAttempts`.
        case transient
        /// The write may have been applied (for example, a timeout after sending). Not retried automatically.
        case ambiguous
        /// Rejected. The row fails once and waits for the user.
        case permanent
        /// The token was rejected. The queue pauses and keeps the row.
        case unauthorized
    }

    /// Shown in front of the error for writes whose outcome is unknown.
    static let ambiguousMessage = "Outcome unknown. Check your Hardcover library before retrying."

    /// Writes that can be sent again without changing the result.
    nonisolated static let idempotentTypes: Set<String> = [
        "update_user_book", "update_user_book_read", "update_user_book_review",
        "delete_user_book", "delete_list_book",
        "update_user_book_privacy", "update_user_book_read_by_id", "delete_user_book_read",
        "delete_goal"
    ]

    /// Writes whose executor checks Hardcover first and adopts what is already there, so running them
    /// again after an unknown outcome cannot duplicate or toggle anything.
    nonisolated static let reconcilingTypes: Set<String> = [
        "insert_user_book", "mark_edition_owned", "insert_wish_edition"
    ]

    /// Errors raised before a connection was opened. The request cannot have reached Hardcover.
    private nonisolated static let notSentURLErrors: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost,
        .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff
    ]

    nonisolated static func isIdempotent(_ mutationType: String) -> Bool {
        idempotentTypes.contains(mutationType)
    }

    /// True when running the write again cannot change the result: idempotent writes, writes that
    /// reconcile with the server first, and opening a read (the executor reuses an open read).
    nonisolated static func isReplaySafe(_ mutationType: String, payload: MutationPayload?) -> Bool {
        if idempotentTypes.contains(mutationType) || reconcilingTypes.contains(mutationType) { return true }
        if mutationType == "insert_user_book_read", let payload {
            return payload.finishedAt == nil && payload.isPastRead != true && payload.bookId != nil
        }
        return false
    }

    nonisolated static func classify(_ error: Error, mutationType: String) -> FailureKind {
        classify(error, mutationType: mutationType, payload: nil)
    }

    /// Classifies a failed write. A failure after the request may have been sent is ambiguous for any
    /// write that is not replay-safe, so it is never run twice. Rate limits are retried; offline is not an attempt.
    nonisolated static func classify(_ error: Error, mutationType: String, payload: MutationPayload?) -> FailureKind {
        let replaySafe = isReplaySafe(mutationType, payload: payload)
        if error is CancellationError { return .notSent }
        if error is MutationError { return .permanent }
        if let authError = error as? AuthSession.AuthError {
            switch authError {
            case .sessionExpired: return .unauthorized
            // The token could not be renewed or read yet, so the write was never sent.
            case .refreshUnavailable, .credentialUnreadable: return .notSent
            }
        }
        if let clientError = error as? GraphQLClientError {
            switch clientError {
            case .noToken, .unauthorized:
                return .unauthorized
            case .rateLimited:
                // HTTP 429 is rejected before the write runs, so it was not applied and is safe to replay.
                return .transient
            case .requestExceedsCapacity:
                // Rejected before it ran, and waiting will not help: the request itself is too large.
                return .permanent
            case .httpError(let code):
                if code == 429 { return .transient }
                if code == 408 || code >= 500 {
                    return replaySafe ? .transient : .ambiguous
                }
                return .permanent
            case .graphQLErrors:
                // The server replied with a rejection, so the write was not applied.
                return .permanent
            case .noData, .decodingFailed:
                // The server processed the request but its reply could not be read. The write may have applied.
                return replaySafe ? .permanent : .ambiguous
            }
        }
        if let code = urlErrorCode(error) {
            if notSentURLErrors.contains(code) { return .notSent }
            return replaySafe ? .transient : .ambiguous
        }
        return .permanent
    }

    private nonisolated static func urlErrorCode(_ error: Error) -> URLError.Code? {
        if let urlError = error as? URLError { return urlError.code }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return nil }
        return URLError.Code(rawValue: nsError.code)
    }

    // MARK: - Execute

    private func executeMutation(_ mutation: PendingMutation, payload: MutationPayload?, generation currentGeneration: Int) async throws {
        guard let service = hardcoverService else {
            throw MutationError.noService
        }
        guard let payload else {
            throw MutationError.invalidPayload
        }
        let library = LibraryManager.shared

        /// Called after each network await, before any local write-back.
        func ensureCurrent() throws {
            guard currentGeneration == generation else { throw MutationError.sessionEnded }
        }

        switch mutation.mutationType {
        case "insert_user_book":
            guard let bookId = payload.bookId, let statusId = payload.statusId else {
                throw MutationError.missingFields
            }
            // Already in the library (a reload found it, or a replay after an interrupted insert): nothing to
            // insert, but the status the user chose still has to reach Hardcover. Updating is idempotent.
            if let knownId = library.knownUserBookId(for: bookId) {
                let synced = try await service.updateUserBook(id: knownId, statusId: statusId, rating: nil, editionId: nil)
                try ensureCurrent()
                try await adoptServerReads(bookId: bookId, statusId: statusId, response: synced, service: service, generation: currentGeneration)
                return
            }
            // The library entry may already exist on Hardcover (an earlier attempt, or another device).
            // Adopt it and apply the status, instead of inserting a duplicate or failing.
            // A user_book this session deleted moments ago can still be returned while Hardcover's reads lag.
            // It is gone, so it is never adopted.
            if let existing = try await service.fetchUserBookDetail(bookId: bookId),
               !library.wasRecentlyDeleted(userBookId: existing.id) {
                let synced: HardcoverUserBook
                if existing.status_id == statusId {
                    synced = existing
                } else {
                    synced = try await service.updateUserBook(id: existing.id, statusId: statusId, rating: nil, editionId: payload.editionId)
                }
                try ensureCurrent()
                library.applyUserBookInserted(bookId: bookId, userBook: synced)
                try await adoptServerReads(bookId: bookId, statusId: statusId, response: synced, service: service, generation: currentGeneration)
                return
            }
            // Inserting with Currently Reading makes Hardcover open a read too. It is adopted below.
            let userBook = try await service.insertUserBook(bookId: bookId, statusId: statusId, editionId: payload.editionId)
            try ensureCurrent()
            library.applyUserBookInserted(bookId: bookId, userBook: userBook)
            try await adoptServerReads(bookId: bookId, statusId: statusId, response: userBook, service: service, generation: currentGeneration)

        case "update_user_book":
            let userBookId = try await resolveUserBookId(payload, service: service)
            let synced = try await service.updateUserBook(
                id: userBookId,
                statusId: payload.statusId,
                rating: payload.rating,
                editionId: payload.editionId
            )
            try ensureCurrent()
            if let bookId = payload.bookId, let statusId = payload.statusId {
                try await adoptServerReads(bookId: bookId, statusId: statusId, response: synced, service: service, generation: currentGeneration)
            } else if let bookId = payload.bookId, let rating = payload.rating, rating > 0,
                      synced.status_id == ReadLifecyclePlanner.readStatusId {
                // A rating queued by an older build (no status in the payload) on a Want to Read or Currently
                // Reading book: Hardcover made it Read and finished the open read. That read is closed now and
                // must never be adopted as the open read.
                library.applyOpenReadClosed(bookId: bookId)
            }

        case "update_user_book_privacy":
            let userBookId = try await resolveUserBookId(payload, service: service)
            try await service.updateUserBookPrivacy(
                id: userBookId,
                privacySettingId: payload.privacySettingId,
                privateNotes: payload.privateNotes
            )
            try ensureCurrent()
            library.noteDetailWriteSynced(type: mutation.mutationType, payload: payload)

        case "delete_user_book":
            // The id is captured when the delete is queued. Otherwise it is looked up locally, then on Hardcover.
            var userBookId = payload.userBookId ?? payload.bookId.flatMap { library.knownUserBookId(for: $0) }
            if userBookId == nil, let bookId = payload.bookId {
                if let fetchedId = try await service.fetchUserBookDetail(bookId: bookId)?.id,
                   !library.wasRecentlyDeleted(userBookId: fetchedId) {
                    userBookId = fetchedId
                }
            }
            // Nothing on the server to delete: the book was never inserted.
            guard let userBookId else { return }
            try await service.deleteUserBook(id: userBookId)
            try ensureCurrent()
            if let bookId = payload.bookId {
                library.applyUserBookDeleted(bookId: bookId, userBookId: userBookId)
            }

        case "insert_user_book_read":
            guard payload.startedAt != nil || payload.finishedAt != nil
                || payload.progressPages != nil || payload.progressSeconds != nil else {
                throw MutationError.missingFields
            }
            if payload.isPastRead != true, let bookId = payload.bookId {
                // Written by older builds, which opened and finished reads themselves. Hardcover does both
                // when the status changes, so a finish is already done and an open becomes a progress write.
                guard payload.finishedAt == nil else { return }
                try await writeProgressToOpenRead(
                    bookId: bookId, payload: payload, opensReadWithoutProgress: true,
                    service: service, generation: currentGeneration
                )
                return
            }
            // A past read from read history (or a very old row with only a user_book id): inserted as given,
            // never merged with the open read.
            let userBookId = try await resolveUserBookId(payload, service: service)
            let read = HardcoverReadInput(
                editionId: payload.editionId,
                startedAt: payload.startedAt,
                finishedAt: payload.finishedAt,
                progressPages: payload.progressPages,
                progressSeconds: payload.progressSeconds
            )
            let readId = try await service.insertUserBookRead(userBookId: userBookId, read: read)
            try ensureCurrent()
            var synced = payload
            synced.readId = readId
            library.noteDetailWriteSynced(type: mutation.mutationType, payload: synced)

        case "update_user_book_read":
            guard let bookId = payload.bookId else { throw MutationError.missingFields }
            try await writeProgressToOpenRead(
                bookId: bookId, payload: payload, opensReadWithoutProgress: false,
                service: service, generation: currentGeneration
            )

        case "update_user_book_read_by_id":
            guard let readId = payload.readId else { throw MutationError.missingFields }
            let clearing = Set((payload.clearFields ?? []).compactMap(HardcoverReadInput.Field.init(rawValue:)))
            let read = HardcoverReadInput(
                startedAt: payload.startedAt,
                finishedAt: payload.finishedAt,
                progressPages: payload.progressPages,
                progressSeconds: payload.progressSeconds,
                clearing: clearing
            )
            try await service.updateUserBookRead(id: readId, read: read)
            try ensureCurrent()
            library.noteDetailWriteSynced(type: mutation.mutationType, payload: payload)
            if let bookId = payload.bookId {
                library.applyReadEdited(bookId: bookId, readId: readId, finished: payload.finishedAt != nil, reopened: clearing.contains(.finishedAt))
            }

        case "delete_user_book_read":
            guard let readId = payload.readId else { throw MutationError.missingFields }
            // A retry after an unknown outcome finds the read already gone. That counts as deleted.
            // A retry is held back until Hardcover's reads can show the earlier attempt (`replayHoldUntil`).
            var alreadyGone = library.wasRecentlyDeleted(readId: readId)
            if !alreadyGone, let bookId = payload.bookId, let detail = try await service.fetchUserBookDetail(bookId: bookId) {
                alreadyGone = !(detail.user_book_reads ?? []).contains { $0.id == readId }
            }
            if !alreadyGone {
                try await service.deleteUserBookRead(id: readId)
            }
            try ensureCurrent()
            library.noteDetailWriteSynced(type: mutation.mutationType, payload: payload)
            if let bookId = payload.bookId {
                library.applyReadDeleted(bookId: bookId, readId: readId)
            }

        case "update_user_book_review":
            let userBookId = try await resolveUserBookId(payload, service: service)
            guard let reviewText = payload.reviewText, let hasSpoilers = payload.hasSpoilers else {
                throw MutationError.missingFields
            }
            try await service.updateUserBookReview(id: userBookId, reviewText: reviewText, hasSpoilers: hasSpoilers)
            try ensureCurrent()
            library.noteDetailWriteSynced(type: mutation.mutationType, payload: payload)

        case "insert_reading_journal":
            guard let bookId = payload.bookId, let event = payload.journalEvent else {
                throw MutationError.missingFields
            }
            let journalId = try await service.insertReadingJournal(
                bookId: bookId,
                event: event,
                entry: payload.journalEntry,
                privacySettingId: payload.privacySettingId ?? PrivacyDefaults.privateId
            )
            try ensureCurrent()
            var synced = payload
            // Hardcover may leave the id out. Entries still need one each, to be told apart on screen.
            synced.journalId = journalId > 0 ? journalId : -Int(Date.now.timeIntervalSince1970 * 1000)
            library.noteDetailWriteSynced(type: mutation.mutationType, payload: synced)

        case "mark_edition_owned":
            guard let bookId = payload.bookId, let editionId = payload.editionId else {
                throw MutationError.missingFields
            }
            // edition_owned is a toggle. Check the server's Owned list first, because local state can be stale
            // (cache-only load, another device, or a failed refresh). Never toggle an edition that is already owned.
            // A row this session removed moments ago may still be listed while Hardcover's reads lag.
            if let existing = try await service.serverOwnedListBookId(editionId: editionId),
               !library.wasRecentlyRemoved(listBookId: existing) {
                try ensureCurrent()
                library.applyEditionListRowAdded(kind: .owned, bookId: bookId, editionId: editionId, listBookId: existing)
                return
            }
            let listBookId = try await service.markEditionOwned(editionId: editionId)
            try ensureCurrent()
            library.applyEditionListRowAdded(kind: .owned, bookId: bookId, editionId: editionId, listBookId: listBookId)

        case "insert_wish_edition":
            guard let bookId = payload.bookId, let editionId = payload.editionId else {
                throw MutationError.missingFields
            }
            if let known = library.listBookId(kind: .wish, bookId: bookId, editionId: editionId) {
                library.applyEditionListRowAdded(kind: .wish, bookId: bookId, editionId: editionId, listBookId: known)
                return
            }
            // An earlier attempt may have added the row before its outcome was known.
            if let existing = try await service.serverWishlistRowId(bookId: bookId, editionId: editionId),
               !library.wasRecentlyRemoved(listBookId: existing) {
                try ensureCurrent()
                library.applyEditionListRowAdded(kind: .wish, bookId: bookId, editionId: editionId, listBookId: existing)
                return
            }
            let listId = try await service.findOrCreateWishlistListId()
            let listBookId = try await service.addEditionToList(bookId: bookId, editionId: editionId, listId: listId)
            try ensureCurrent()
            library.applyEditionListRowAdded(kind: .wish, bookId: bookId, editionId: editionId, listBookId: listBookId)

        case "delete_list_book":
            if let kindRaw = payload.listKind, let kind = EditionListKind(rawValue: kindRaw),
               let bookId = payload.bookId, let editionId = payload.editionId {
                // Resolved here, not at enqueue time, so a removal queued behind an add still finds the row.
                var known = payload.listBookId ?? library.listBookId(kind: kind, bookId: bookId, editionId: editionId)
                if known == nil {
                    // Its add may have reached Hardcover without the app hearing back.
                    known = kind == .owned
                        ? try await service.serverOwnedListBookId(editionId: editionId)
                        : try await service.serverWishlistRowId(bookId: bookId, editionId: editionId)
                    try ensureCurrent()
                    if let found = known, library.wasRecentlyRemoved(listBookId: found) { known = nil }
                }
                guard let listBookId = known else {
                    library.applyListRowRemoved(kind: kind, bookId: bookId, editionId: editionId)
                    return
                }
                try await service.removeBookFromList(listBookId: listBookId)
                try ensureCurrent()
                library.applyListRowRemoved(kind: kind, bookId: bookId, editionId: editionId, listBookId: listBookId)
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

        case "insert_goal":
            guard let metric = payload.goalMetric, let target = payload.goalTarget,
                  let startDate = payload.goalStartDate, let endDate = payload.goalEndDate else {
                throw MutationError.missingFields
            }
            let goalId = try await service.insertGoal(
                metric: metric,
                goal: target,
                startDate: startDate,
                endDate: endDate,
                description: payload.goalDescription ?? "",
                // Missing on a goal queued by an older version, which never said it would be public.
                privacySettingId: payload.goalPrivacySettingId ?? PrivacyDefaults.privateId
            )
            try ensureCurrent()
            if let localId = payload.localGoalId {
                GoalManager.shared.applyGoalInserted(localId: localId, serverId: goalId)
            }

        case "delete_goal":
            let goalId = payload.goalId ?? payload.localGoalId.flatMap { GoalManager.shared.serverGoalId(forLocalId: $0) }
            // The goal was never created on Hardcover.
            guard let goalId else { return }
            try await service.deleteGoal(id: goalId)
            try ensureCurrent()
            GoalManager.shared.applyGoalDeleted(id: goalId)

        default:
            throw MutationError.unknownType(mutation.mutationType)
        }
    }

    // MARK: - Reads Hardcover manages

    /// After a status change synced: Hardcover opens a read for Currently Reading (or keeps the open one) and
    /// finishes the open read for Read (docs/LIVE_RESULTS.md). Adopts the opened read's id, so queued progress
    /// updates target it, or records the finished read as closed. A failed look-up does not fail the status
    /// write, which has already applied; progress looks again when it runs.
    private func adoptServerReads(
        bookId: Int,
        statusId: Int,
        response: HardcoverUserBook?,
        service: HardcoverServiceProtocol,
        generation currentGeneration: Int
    ) async throws {
        let library = LibraryManager.shared
        switch statusId {
        case ReadLifecyclePlanner.readStatusId:
            library.applyOpenReadClosed(bookId: bookId)
        case ReadLifecyclePlanner.currentlyReadingStatusId:
            // Resumed from Paused or Did Not Finish: the same read stays open.
            if let known = library.openReadId(for: bookId), library.isUsableOpenRead(known) {
                library.applyOpenReadAdopted(bookId: bookId, readId: known)
                return
            }
            // The mutation's reply may already list the read Hardcover opened.
            if let open = response?.open_reads?.first(where: { $0.finished_at == nil && library.isUsableOpenRead($0.id) }) {
                library.applyOpenReadAdopted(bookId: bookId, readId: open.id)
                return
            }
            do {
                if let readId = try await findOpenRead(bookId: bookId, service: service, generation: currentGeneration).readId {
                    library.applyOpenReadAdopted(bookId: bookId, readId: readId)
                }
            } catch MutationError.sessionEnded {
                throw MutationError.sessionEnded
            } catch {
                Logger.sync.notice("Could not look up the read Hardcover opened yet: \(error.localizedDescription, privacy: .public)")
            }
        default:
            break
        }
    }

    /// Looks for the book's open read on Hardcover, again after each of `openReadLookupDelays`, because a read
    /// Hardcover opened moments ago may not be listed yet. Reads this session deleted or saw finished are
    /// skipped. Also returns the status the last look saw.
    private func findOpenRead(
        bookId: Int,
        service: HardcoverServiceProtocol,
        generation currentGeneration: Int
    ) async throws -> (readId: Int?, statusId: Int?) {
        let library = LibraryManager.shared
        var lastStatus: Int?
        for delay in [0] + openReadLookupDelays {
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard currentGeneration == generation else { throw MutationError.sessionEnded }
            let detail = try await service.fetchUserBookDetail(bookId: bookId)
            guard currentGeneration == generation else { throw MutationError.sessionEnded }
            if let detail, library.wasRecentlyDeleted(userBookId: detail.id) { continue }
            lastStatus = detail?.status_id
            // The newest, so a re-read's new read wins over an older one that still lags as open.
            if let open = detail?.user_book_reads?
                .filter({ $0.finished_at == nil && library.isUsableOpenRead($0.id) })
                .max(by: { $0.id < $1.id }) {
                return (open.id, lastStatus)
            }
        }
        return (nil, lastStatus)
    }

    /// Writes progress (or a reading edition) to the open read: the id known locally, else the read Hardcover
    /// opened when the status changed. Only when the book is Currently Reading on Hardcover and still has no
    /// open read after the whole look-up (for example its read was deleted in read history) is a read opened
    /// here. A replay after an unknown outcome looks first too (`checksServerBeforeWriting`), so it finds that
    /// read instead of opening a second one.
    private func writeProgressToOpenRead(
        bookId: Int,
        payload: MutationPayload,
        opensReadWithoutProgress: Bool,
        service: HardcoverServiceProtocol,
        generation currentGeneration: Int
    ) async throws {
        let library = LibraryManager.shared
        func ensureCurrent() throws {
            guard currentGeneration == generation else { throw MutationError.sessionEnded }
        }
        var readId = library.openReadId(for: bookId).flatMap { library.isUsableOpenRead($0) ? $0 : nil }
        if readId == nil {
            let found = try await findOpenRead(bookId: bookId, service: service, generation: currentGeneration)
            try ensureCurrent()
            if let foundId = found.readId {
                library.applyOpenReadAdopted(bookId: bookId, readId: foundId)
                readId = foundId
            } else {
                let hasProgress = payload.progressPages != nil || payload.progressSeconds != nil
                // A finish from an older build: Hardcover finished the read when the status became Read.
                // An edition change with no open read has nothing to move.
                if payload.finishedAt != nil || !(hasProgress || opensReadWithoutProgress) { return }
                guard found.statusId == ReadLifecyclePlanner.currentlyReadingStatusId else {
                    throw MutationError.unresolved("open read for book \(bookId)")
                }
                let userBookId = try await resolveUserBookId(payload, service: service)
                let opened = HardcoverReadInput(
                    editionId: payload.editionId ?? library.anyBook(withID: bookId)?.editionId,
                    startedAt: payload.startedAt ?? HardcoverDateFormat.string(from: .now),
                    progressPages: payload.progressPages,
                    progressSeconds: payload.progressSeconds
                )
                let newId = try await service.insertUserBookRead(userBookId: userBookId, read: opened)
                try ensureCurrent()
                library.applyOpenReadAdopted(bookId: bookId, readId: newId)
                return
            }
        }
        guard let readId else { return }
        try await service.updateUserBookRead(id: readId, read: HardcoverReadInput(
            editionId: payload.editionId,
            startedAt: payload.startedAt,
            finishedAt: payload.finishedAt,
            progressPages: payload.progressPages,
            progressSeconds: payload.progressSeconds
        ))
        try ensureCurrent()
        if payload.finishedAt != nil {
            library.applyOpenReadClosed(bookId: bookId)
        }
    }

    /// The user_book id for a write: the id stored in the payload (older queues), the id known locally,
    /// or, when local state has lost it, the id on Hardcover.
    private func resolveUserBookId(_ payload: MutationPayload, service: HardcoverServiceProtocol) async throws -> Int {
        if let userBookId = payload.userBookId { return userBookId }
        guard let bookId = payload.bookId else { throw MutationError.missingFields }
        if let userBookId = LibraryManager.shared.knownUserBookId(for: bookId) {
            return userBookId
        }
        if let fetched = try await service.fetchUserBookDetail(bookId: bookId),
           !LibraryManager.shared.wasRecentlyDeleted(userBookId: fetched.id) {
            return fetched.id
        }
        throw MutationError.unresolved("user book for book \(bookId)")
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

    /// Rows left as "processing" when the app quit. Replay-safe writes go back to pending. Any other write
    /// may already have reached Hardcover, so it is marked failed for the user to check.
    private func recoverInterruptedMutations() {
        guard let context = modelContext, !isProcessing else { return }
        let descriptor = FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.status == "processing" })
        for row in (try? context.fetch(descriptor)) ?? [] {
            if Self.isReplaySafe(row.mutationType, payload: decode(row)) {
                row.status = "pending"
            } else {
                row.status = "failed"
                row.lastError = Self.ambiguousMessage + " (The app closed before Hardcover confirmed the change.)"
            }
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

    /// The value a write carries, as the user would recognise it.
    nonisolated static func detail(for type: String, payload: MutationPayload) -> String? {
        let text: String?
        switch type {
        case "insert_user_book", "update_user_book":
            let status = payload.statusId.flatMap { ReadingStatus(rawValue: $0)?.label }
            let rating = payload.rating.map { $0 == 0 ? "No rating" : "\($0.formatted()) out of 5" }
            text = [status, rating].compactMap { $0 }.joined(separator: ", ")
        case "update_user_book_review": text = payload.reviewText
        case "update_user_book_privacy": text = payload.privateNotes
        case "insert_reading_journal": text = payload.journalEntry
        case "insert_goal": text = payload.goalDescription
        default: text = nil
        }
        return text.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func summary(for type: String) -> String {
        switch type {
        case "insert_user_book", "update_user_book": return "Library status"
        case "delete_user_book": return "Remove from library"
        case "insert_user_book_read", "update_user_book_read": return "Reading progress"
        case "update_user_book_read_by_id": return "Edit read"
        case "delete_user_book_read": return "Delete read"
        case "update_user_book_review": return "Review"
        case "update_user_book_privacy": return "Private notes and visibility"
        case "insert_reading_journal": return "Journal entry"
        case "mark_edition_owned": return "Mark edition owned"
        case "insert_wish_edition": return "Add to wishlist"
        case "delete_list_book", "insert_list_book": return "List change"
        case "insert_goal": return "New goal"
        case "delete_goal": return "Delete goal"
        default: return "Sync change"
        }
    }
}

/// A queued write that failed and needs the user's attention.
struct FailedMutation: Identifiable, Equatable {
    let id: UUID
    let type: String
    let summary: String
    /// Nil when the write isn't about a book, or the book isn't on this device.
    let bookTitle: String?
    /// What the user chose or wrote, so nothing is discarded unseen.
    let detail: String?
    let lastError: String?
    let attempts: Int
    let createdAt: Date

    /// Shown under the title: "Library status: Read", or only the value when the summary is the title.
    var changeLine: String? {
        guard bookTitle != nil else { return detail }
        return detail.map { "\(summary): \($0)" } ?? summary
    }

    /// For the Retry and Discard buttons in VoiceOver.
    var spokenName: String {
        bookTitle.map { "\(summary), \($0)" } ?? summary
    }
}

// MARK: - Mutation Payload

struct MutationPayload: Codable, Sendable, Equatable {
    var bookId: Int?
    var listId: Int?
    var statusId: Int?
    var userBookId: Int?
    /// 0.5 to 5. 0 clears the rating.
    var rating: Double?
    var editionId: Int?
    var listBookId: Int?
    /// "owned" or "wish". Set on removals of edition-list rows.
    var listKind: String?
    /// A removal that is the second half of a move ("I Own This Now", "Move to Wishlist", "Change Edition"):
    /// the add it follows, by list kind and edition. While that add has failed, the removal waits, so the
    /// user never loses the old row without getting the new one.
    var afterListKind: String?
    var afterEditionId: Int?
    var progressPages: Int?
    var progressSeconds: Int?
    var startedAt: String?
    var finishedAt: String?
    var reviewText: String?
    var hasSpoilers: Bool?
    var journalEvent: String?
    var journalEntry: String?
    /// The id Hardcover gave a synced journal entry.
    var journalId: Int?
    /// Journal entry privacy, or the book's privacy for `update_user_book_privacy`.
    var privacySettingId: Int?
    /// Private notes for `update_user_book_privacy`. An empty string clears them.
    var privateNotes: String?
    /// A specific read (read-history edits and deletes).
    var readId: Int?
    /// `DatesReadInput` fields to send as explicit nulls (raw values of `HardcoverReadInput.Field`).
    var clearFields: [String]?
    /// A read added from read history. It is inserted as given and never merged with the open read.
    var isPastRead: Bool?
    var goalId: Int?
    /// A negative id for a goal created on this device that has not synced.
    var localGoalId: Int?
    var goalMetric: String?
    var goalTarget: Int?
    var goalStartDate: String?
    var goalEndDate: String?
    var goalDescription: String?
    var goalPrivacySettingId: Int?
}

// MARK: - Errors

enum MutationError: LocalizedError {
    case noService
    case invalidPayload
    case missingFields
    case unknownType(String)
    case unresolved(String)
    /// The account signed out while the write was in flight.
    case sessionEnded

    var errorDescription: String? {
        switch self {
        case .noService: return "Service not configured"
        case .invalidPayload: return "Invalid mutation payload"
        case .missingFields: return "Missing required fields"
        case .unknownType(let type): return "Unknown mutation type: \(type)"
        case .unresolved(let what): return "Could not find \(what)"
        case .sessionEnded: return "Signed out before the change finished"
        }
    }
}

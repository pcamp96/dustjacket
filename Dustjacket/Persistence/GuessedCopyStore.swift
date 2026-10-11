import Foundation
import Observation

/// Copies whose edition the `[DJ]` migration chose by itself (the old lists recorded only a format).
/// They show a "Check edition" badge until the user confirms them ("Looks Right") or picks another edition.
///
/// Stored in `UserDefaults`, keyed by the Hardcover account id, so another account on the same device never sees
/// them. A copy is matched by book and edition, so moving it between the Owned list and the wishlist keeps the
/// badge (the edition is still a guess). The list-row id is kept for reference.
@MainActor
@Observable
final class GuessedCopyStore {
    static let shared = GuessedCopyStore()

    struct Entry: Codable, Hashable, Sendable {
        let kind: EditionListKind
        let bookId: Int
        let editionId: Int
        var listBookId: Int?
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let accountProvider: () -> Int?
    /// Entries for `loadedAccount`. Reloaded when the signed-in account changes. Not observed directly: reading
    /// loads lazily, and a view must not mutate observed state while it renders. `version` is observed instead.
    @ObservationIgnored private var entries: [Entry] = []
    @ObservationIgnored private var loadedAccount: Int?
    @ObservationIgnored private var hasLoaded = false
    /// Bumped on every change, so views showing badges update.
    private(set) var version = 0

    init(defaults: UserDefaults = .standard, accountProvider: @escaping () -> Int? = { SessionCleanup.signedInUserId }) {
        self.defaults = defaults
        self.accountProvider = accountProvider
    }

    // MARK: Queries

    /// Every guessed copy for the signed-in account, in the order they were recorded.
    var all: [Entry] {
        _ = version
        loadIfNeeded()
        return entries
    }

    var count: Int { all.count }

    func isGuessed(bookId: Int, editionId: Int) -> Bool {
        all.contains { $0.bookId == bookId && $0.editionId == editionId }
    }

    // MARK: Changes

    /// Records copies the migration created with an edition it chose. Already-recorded copies are updated.
    func record(_ newEntries: [Entry]) {
        guard !newEntries.isEmpty, accountProvider() != nil else { return }
        loadIfNeeded()
        for entry in newEntries {
            if let index = entries.firstIndex(where: { $0.bookId == entry.bookId && $0.editionId == entry.editionId }) {
                entries[index] = entry
            } else {
                entries.append(entry)
            }
        }
        save()
    }

    /// "Looks Right", a changed edition or a removed copy: the badge goes.
    func clear(bookId: Int, editionId: Int) {
        loadIfNeeded()
        let before = entries.count
        entries.removeAll { $0.bookId == bookId && $0.editionId == editionId }
        if entries.count != before { save() }
    }

    /// Drops entries whose copy is no longer in either list (removed on another device or the website).
    func prune(keeping isPresent: (Entry) -> Bool) {
        loadIfNeeded()
        let kept = entries.filter(isPresent)
        if kept.count != entries.count {
            entries = kept
            save()
        }
    }

    /// True once the one-time look for copies an earlier migration guessed has run for this account.
    var hasBackfilled: Bool {
        guard let account = accountProvider() else { return true }
        return defaults.bool(forKey: Self.backfillKey(account))
    }

    func markBackfilled() {
        guard let account = accountProvider() else { return }
        defaults.set(true, forKey: Self.backfillKey(account))
    }

    // MARK: Storage

    static func storageKey(_ account: Int) -> String { "guessedCopies.v1.\(account)" }
    static func backfillKey(_ account: Int) -> String { "guessedCopies.backfill.v1.\(account)" }

    private func loadIfNeeded() {
        let account = accountProvider()
        guard !hasLoaded || account != loadedAccount else { return }
        hasLoaded = true
        loadedAccount = account
        guard let account, let data = defaults.data(forKey: Self.storageKey(account)),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data) else {
            entries = []
            return
        }
        entries = decoded
    }

    private func save() {
        version += 1
        guard let account = loadedAccount ?? accountProvider() else { return }
        if entries.isEmpty {
            defaults.removeObject(forKey: Self.storageKey(account))
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Self.storageKey(account))
        }
    }
}

// MARK: - Backfill

/// Finds copies that an earlier run of the migration (before guesses were recorded) probably chose by itself:
/// a native row of the same kind and format as a `[DJ]` list the book is still in, whose edition is not the
/// book's reading edition (the migration used the reading edition when its format matched). Pure.
enum GuessedCopyBackfill {
    static func candidates(
        sources: [LegacyDJSource],
        owned: [Int: [EditionListEntry]],
        wished: [Int: [EditionListEntry]],
        readingEditionIds: [Int: Int]
    ) -> [GuessedCopyStore.Entry] {
        var result: [GuessedCopyStore.Entry] = []
        var seen = Set<EditionKey>()
        for source in sources {
            let kind: EditionListKind = source.ownership == .owned ? .owned : .wish
            let rows = kind == .owned ? owned : wished
            for bookId in source.bookIds {
                for row in rows[bookId] ?? [] where !row.pendingRemoval && row.format == source.format {
                    if kind == .owned, readingEditionIds[bookId] == row.editionId { continue }
                    let key = EditionKey(bookId: bookId, editionId: row.editionId)
                    guard seen.insert(key).inserted else { continue }
                    result.append(.init(kind: kind, bookId: bookId, editionId: row.editionId, listBookId: row.listBookId))
                }
            }
        }
        return result
    }
}

import Foundation
import os
import UIKit

/// Saves the last shelf scan of each kind (a store shelf, and a shelf to add) with its photo, in the app's own
/// folder on this device, per account. Not backed up, and removed at sign-out.
actor ShelfScanStore {
    static let shared = ShelfScanStore(root: defaultRoot)

    /// A scan left on screen this long ago is still opened again at launch.
    static let reopenLimit: TimeInterval = 12 * 60 * 60

    static var defaultRoot: URL { URL.applicationSupportDirectory.appending(path: "ShelfScans", directoryHint: .isDirectory) }

    private let root: URL

    init(root: URL) {
        self.root = root
    }

    /// Starts a scan's folder with its photo, replacing the last scan of this kind.
    func begin(_ record: ShelfScanRecord, purpose: ShelfScanManager.Purpose, photo: UIImage) {
        guard let data = photo.jpegData(compressionQuality: 0.9) else { return }
        let folder = folder(purpose, account: record.accountId)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var root = self.root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? root.setResourceValues(values)
            // The photo goes first: a record without one can't be carried on.
            try data.write(to: photoURL(record.id, in: folder), options: .atomic)
            write(record, in: folder)
            for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            where file.pathExtension == "jpg" && file.lastPathComponent != photoURL(record.id, in: folder).lastPathComponent {
                try? FileManager.default.removeItem(at: file)
            }
        } catch {
            Logger.shelf.error("Couldn't save the shelf photo: \(String(describing: error), privacy: .public)")
        }
    }

    /// Saves progress. Skipped when the scan was replaced or removed, so a late save can't bring it back.
    func save(_ record: ShelfScanRecord, purpose: ShelfScanManager.Purpose) {
        let folder = folder(purpose, account: record.accountId)
        guard FileManager.default.fileExists(atPath: photoURL(record.id, in: folder).path) else { return }
        write(record, in: folder)
    }

    /// Forgets a scan with nothing in it, unless another has replaced it.
    func remove(_ id: UUID, purpose: ShelfScanManager.Purpose, account: Int?) {
        let folder = folder(purpose, account: account)
        guard FileManager.default.fileExists(atPath: photoURL(id, in: folder).path) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    func record(purpose: ShelfScanManager.Purpose, account: Int?) -> ShelfScanRecord? {
        let folder = folder(purpose, account: account)
        guard let data = try? Data(contentsOf: recordURL(in: folder)),
              let record = try? JSONDecoder().decode(ShelfScanRecord.self, from: data),
              record.version == ShelfScanRecord.currentVersion,
              FileManager.default.fileExists(atPath: photoURL(record.id, in: folder).path) else { return nil }
        return record
    }

    func photo(of record: ShelfScanRecord, purpose: ShelfScanManager.Purpose) -> UIImage? {
        UIImage(contentsOfFile: photoURL(record.id, in: folder(purpose, account: record.accountId)).path)
    }

    /// The scan that was on screen when the app was last closed, if it was recent.
    func purposeToReopen(account: Int?, now: Date = .now) -> ShelfScanManager.Purpose? {
        [ShelfScanManager.Purpose.discover, .addToLibrary]
            .compactMap { purpose in record(purpose: purpose, account: account).map { (purpose, $0) } }
            .filter { $0.1.reopensByItself(now: now) }
            .max { $0.1.updatedAt < $1.1.updatedAt }?.0
    }

    /// Removes every saved scan. Runs at once, so nothing is left when sign-out returns.
    nonisolated static func removeAll(root: URL = defaultRoot) {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ record: ShelfScanRecord, in folder: URL) {
        do {
            // The default protection (readable after the first unlock) lets a scan save with the screen locked.
            try JSONEncoder().encode(record).write(to: recordURL(in: folder), options: .atomic)
        } catch {
            Logger.shelf.error("Couldn't save the shelf scan: \(String(describing: error), privacy: .public)")
        }
    }

    private func folder(_ purpose: ShelfScanManager.Purpose, account: Int?) -> URL {
        root.appending(path: account.map(String.init) ?? "anonymous", directoryHint: .isDirectory)
            .appending(path: purpose.rawValue, directoryHint: .isDirectory)
    }

    private func recordURL(in folder: URL) -> URL { folder.appending(path: "scan.json") }
    private func photoURL(_ id: UUID, in folder: URL) -> URL { folder.appending(path: "\(id.uuidString).jpg") }
}

/// Hardcover search answers for spines, kept on the device, so another photo of the same shelf (or a scan carried
/// on later) doesn't spend a second per book looking the same titles up again.
@MainActor
final class ShelfLookupCache {
    static let shared = ShelfLookupCache(file: URL.cachesDirectory.appending(path: "shelf-lookups.json"))

    struct Entry: Codable {
        struct Hit: Codable {
            var id: Int?
            var title: String?
            var imageURL: String?
            var authors: [String]
        }
        var hits: [Hit]
        var date: Date
    }

    static let maxAge: TimeInterval = 30 * 24 * 60 * 60
    /// A title Hardcover doesn't have today may be added soon.
    static let maxEmptyAge: TimeInterval = 24 * 60 * 60
    static let maxEntries = 2_000

    private let file: URL
    private var entries: [String: Entry]?
    private var saveTask: Task<Void, Never>?

    init(file: URL) {
        self.file = file
    }

    func results(for query: String, now: Date = .now) -> [HardcoverSearchResult]? {
        load()
        guard let entry = entries?[Self.key(query)],
              now.timeIntervalSince(entry.date) < (entry.hits.isEmpty ? Self.maxEmptyAge : Self.maxAge) else { return nil }
        return entry.hits.map { HardcoverSearchResult(id: $0.id, title: $0.title, slug: nil, imageURL: $0.imageURL, authorNames: $0.authors) }
    }

    func store(_ results: [HardcoverSearchResult], for query: String, now: Date = .now) {
        load()
        entries?[Self.key(query)] = Entry(
            hits: results.map { .init(id: $0.id, title: $0.title, imageURL: $0.imageURL, authors: $0.authorNames) },
            date: now
        )
        if let count = entries?.count, count > Self.maxEntries {
            let oldest = (entries ?? [:]).sorted { $0.value.date < $1.value.date }.prefix(count - Self.maxEntries + 200)
            for (key, _) in oldest { entries?[key] = nil }
        }
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.save()
        }
    }

    func save() {
        saveTask?.cancel()
        saveTask = nil
        guard let entries, let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: file, options: .atomic)
    }

    func removeAll() {
        saveTask?.cancel()
        saveTask = nil
        entries = [:]
        try? FileManager.default.removeItem(at: file)
    }

    private func load() {
        guard entries == nil else { return }
        entries = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    private static func key(_ query: String) -> String { TitleMatching.normalized(query) }
}

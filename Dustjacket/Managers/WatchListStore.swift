import Foundation
import Observation
import os

/// The shelf watch list: series, brands and authors the user wants spotted on any shelf ("American Girl",
/// "Star Trek"). Kept on the device per account; nothing is written to Hardcover.
@MainActor
@Observable
final class WatchListStore {
    static let shared = WatchListStore()

    private(set) var watches: [WatchTarget] = []
    /// A series being attached, for a progress row.
    private(set) var attachingSeriesId: Int?
    private(set) var lastError: String?

    @ObservationIgnored private var loadedUserId: Int?
    @ObservationIgnored private var loaded = false

    private init() {}

    /// Lines for the shelf-reading prompt's LOOK FOR list.
    var promptNames: [String] {
        watches.map { watch in
            switch watch.kind {
            case .series:
                let also = watch.aliases.isEmpty ? "" : " (also printed as \(watch.aliases.joined(separator: ", ")))"
                return watch.name + also
            case .author:
                return "Books by \(watch.name)"
            }
        }
    }

    func loadIfNeeded() {
        let userId = SessionCleanup.signedInUserId
        guard !loaded || userId != loadedUserId else { return }
        loaded = true
        loadedUserId = userId
        guard let url = Self.fileURL(userId: userId), let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([WatchTarget].self, from: data) else {
            watches = []
            return
        }
        watches = stored
    }

    func add(name: String, kind: WatchTarget.Kind, aliases: [String] = []) {
        loadIfNeeded()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !watches.contains(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return }
        watches.append(WatchTarget(name: trimmed, kind: kind, aliases: aliases.filter { !$0.isEmpty }))
        save()
    }

    func update(_ watch: WatchTarget) {
        guard let index = watches.firstIndex(where: { $0.id == watch.id }) else { return }
        watches[index] = watch
        save()
    }

    func remove(atOffsets offsets: IndexSet) {
        watches.remove(atOffsets: offsets)
        save()
    }

    /// Adds a Hardcover series to a watch and pulls its titles, so its books match on the device.
    func attach(_ series: HardcoverSeriesSearchResult, to watchId: UUID) async {
        guard let index = watches.firstIndex(where: { $0.id == watchId }) else { return }
        guard !watches[index].hardcoverSeries.contains(where: { $0.id == series.id }) else { return }
        attachingSeriesId = series.id
        lastError = nil
        defer { attachingSeriesId = nil }
        do {
            let volumes = try await AppEnvironment.shared.hardcoverService.getSeriesVolumes(seriesId: series.id, limit: 500)
            let titles = volumes.compactMap { $0.book?.title }
            guard let current = watches.firstIndex(where: { $0.id == watchId }) else { return }
            watches[current].hardcoverSeries.append(.init(id: series.id, name: series.name))
            var known = watches[current].knownTitles
            for title in titles where !known.contains(title) { known.append(title) }
            watches[current].knownTitles = known
            save()
        } catch {
            Logger.sync.error("Attaching a series failed: \(String(describing: error), privacy: .public)")
            lastError = "Couldn't load that series from Hardcover. \(error.localizedDescription)"
        }
    }

    /// Removes an attached series and the titles that came only from it. Titles are reloaded for the rest.
    func detach(seriesId: Int, from watchId: UUID) async {
        guard let index = watches.firstIndex(where: { $0.id == watchId }) else { return }
        let remaining = watches[index].hardcoverSeries.filter { $0.id != seriesId }
        watches[index].hardcoverSeries = []
        watches[index].knownTitles = []
        save()
        for series in remaining {
            await attach(HardcoverSeriesSearchResult(id: series.id, name: series.name, booksCount: nil, authorName: nil), to: watchId)
        }
    }

    /// Called at sign-out. The list belongs to the account that made it, so it stays on disk for that account.
    func resetState() {
        watches = []
        loaded = false
        loadedUserId = nil
        lastError = nil
    }

    // MARK: - Storage

    private func save() {
        guard let url = Self.fileURL(userId: loadedUserId), let data = try? JSONEncoder().encode(watches) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    private static func fileURL(userId: Int?) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let directory = base.appendingPathComponent("Taste", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("watchlist-\(userId.map(String.init) ?? "anonymous").json")
    }
}

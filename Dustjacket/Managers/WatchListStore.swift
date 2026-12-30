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
    /// The titles in a Hardcover series. Replaced in tests.
    @ObservationIgnored var loadTitles: (Int) async throws -> [String] = { seriesId in
        try await AppEnvironment.shared.hardcoverService.getSeriesVolumes(seriesId: seriesId, limit: 500).compactMap { $0.book?.title }
    }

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
            let titles = try await loadTitles(series.id)
            guard let current = watches.firstIndex(where: { $0.id == watchId }) else { return }
            watches[current].hardcoverSeries.append(.init(id: series.id, name: series.name, titles: titles))
            var known = watches[current].knownTitles
            for title in titles where !known.contains(title) { known.append(title) }
            watches[current].knownTitles = known
            save()
        } catch {
            Logger.sync.error("Attaching a series failed: \(String(describing: error), privacy: .public)")
            lastError = "Couldn't load that series from Hardcover. \(error.localizedDescription)"
        }
    }

    /// Removes an attached series and the titles that came only from it. Works offline: the other series stay.
    func detach(seriesId: Int, from watchId: UUID) async {
        guard let index = watches.firstIndex(where: { $0.id == watchId }) else { return }
        watches[index].hardcoverSeries.removeAll { $0.id == seriesId }
        updateTitles(at: index)
        save()

        // Lists saved by older versions don't say which title came from which series. Load that when possible;
        // until then a few titles of the removed series may stay.
        for series in watches[index].hardcoverSeries where series.titles == nil {
            guard let titles = try? await loadTitles(series.id) else { return }
            guard let watch = watches.firstIndex(where: { $0.id == watchId }),
                  let place = watches[watch].hardcoverSeries.firstIndex(where: { $0.id == series.id }) else { continue }
            watches[watch].hardcoverSeries[place].titles = titles
            updateTitles(at: watch)
            save()
        }
    }

    /// Rebuilds the titles from the attached series, once every one of them has its own.
    private func updateTitles(at index: Int) {
        let series = watches[index].hardcoverSeries
        guard series.allSatisfy({ $0.titles != nil }) else { return }
        var seen = Set<String>()
        watches[index].knownTitles = series.flatMap { $0.titles ?? [] }.filter { seen.insert($0).inserted }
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

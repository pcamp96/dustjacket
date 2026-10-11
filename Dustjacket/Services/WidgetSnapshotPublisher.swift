import Foundation
import os
import WidgetKit

/// Writes the widget snapshot to the App Group and reloads widget timelines, but only when the content changed.
/// Encoding and file I/O run off the main actor. A serial queue keeps the writes in order, so the newest snapshot wins.
@MainActor
enum WidgetSnapshotPublisher {
    private static var lastPublished: WidgetSnapshot?
    private static let writeQueue = DispatchQueue(label: "com.campanale.dustjacket.widget-snapshot", qos: .utility)

    static func publish(books: [Book]) {
        let snapshot = WidgetSnapshot.make(from: books)
        guard snapshot != lastPublished else { return }
        lastPublished = snapshot

        writeQueue.async {
            do {
                try snapshot.write()
            } catch {
                Logger.library.error("Widget snapshot write failed: \(error.localizedDescription, privacy: .public)")
                return
            }
            Task { @MainActor in
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }

    /// Clears the snapshot at sign-out, so widgets stop showing the last user's books.
    static func clear() {
        lastPublished = nil
        publish(books: [])
    }
}

extension WidgetSnapshot {
    /// Builds the snapshot from the library. Currently Reading books, most recently read first.
    static func make(from books: [Book], limit: Int = maxReadingEntries) -> WidgetSnapshot {
        let reading = books
            .filter { $0.statusId == ReadLifecyclePlanner.currentlyReadingStatusId }
            .sorted { ($0.lastReadAt ?? "") > ($1.lastReadAt ?? "") }
            .prefix(limit)
            .map { book in
                Reading(
                    id: book.id,
                    title: book.title,
                    author: book.displayAuthor,
                    progressFraction: book.progressFraction.map { min(max($0, 0), 1) },
                    progressLabel: book.progressLabel
                )
            }
        return WidgetSnapshot(currentlyReading: Array(reading))
    }
}

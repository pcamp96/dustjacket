import Foundation

/// A progress value as the user entered it. Percentages are converted to pages or seconds before they are stored.
enum ReadProgressUpdate: Equatable, Sendable {
    case pages(Int)
    case percent(Double)
    case seconds(Int)
}

/// The facts the lifecycle needs about one book at the moment the user acts.
struct ReadLifecycleState: Equatable, Sendable {
    var statusId: Int?
    /// True when an unfinished read exists, or one is expected once queued writes sync.
    var hasOpenRead: Bool
    var pageCount: Int?
    var audioSeconds: Int?
    var isAudiobook: Bool
}

/// One change to make. The executor resolves the user_book and open-read ids at run time.
///
/// Hardcover manages reads itself when the status changes (docs/LIVE_RESULTS.md, "Hardcover manages reads
/// itself"): Currently Reading opens a read (or reuses the open one), Read finishes the open read with the
/// full page count, and Paused or Did Not Finish leave it open. So the lifecycle only ever sends the status
/// and progress on the open read. It never inserts a read and never writes `finished_at`.
enum ReadMutation: Equatable, Sendable {
    case setStatus(Int)
    /// Progress on the open read. The queue adopts the read Hardcover opened when the status changed.
    case updateOpenRead(progressPages: Int?, progressSeconds: Int?)
}

enum ReadLifecycleError: Error, Equatable, Sendable {
    /// Percent progress needs the edition's page count (or audio length for audiobooks).
    case unknownTotal
}

/// Pure rules for the reading lifecycle. Every plan puts the status change first, so Hardcover has opened
/// the read before any progress is written to it.
///
/// - start: status becomes Currently Reading. Hardcover opens a read (a new one after finishing).
/// - progress: updates the open read, setting Currently Reading first when needed.
/// - finish: status becomes Read. Hardcover finishes the open read.
enum ReadLifecyclePlanner {
    static let wantToReadStatusId = 1
    static let currentlyReadingStatusId = 2
    static let readStatusId = 3

    static func start(state: ReadLifecycleState) -> [ReadMutation] {
        state.statusId == currentlyReadingStatusId ? [] : [.setStatus(currentlyReadingStatusId)]
    }

    static func updateProgress(_ update: ReadProgressUpdate, state: ReadLifecycleState) throws -> [ReadMutation] {
        let fields = try progressFields(for: update, state: state)
        var plan: [ReadMutation] = []
        if state.statusId != currentlyReadingStatusId {
            plan.append(.setStatus(currentlyReadingStatusId))
        }
        plan.append(.updateOpenRead(progressPages: fields.pages, progressSeconds: fields.seconds))
        return plan
    }

    /// Already Read: nothing to send. Repeated "Read" taps must not touch the reads (Hardcover would not
    /// finish anything either, since the status does not change).
    static func finish(state: ReadLifecycleState) -> [ReadMutation] {
        state.statusId == readStatusId ? [] : [.setStatus(readStatusId)]
    }

    /// What Hardcover does to the reads when the status changes from `from` to `to`, mirrored locally so the
    /// screen matches the server before the queue runs.
    enum ServerReadEffect: Equatable, Sendable {
        case none
        /// A new open read, with no progress yet.
        case opensRead
        /// The open read is finished, with progress set to the full page count.
        case finishesOpenRead
    }

    static func serverReadEffect(from: Int?, to: Int, hasOpenRead: Bool) -> ServerReadEffect {
        guard from != to else { return .none }
        switch to {
        case currentlyReadingStatusId:
            // Paused, Did Not Finish (or any status that left the read open) resume the same read.
            return hasOpenRead ? .none : .opensRead
        case readStatusId:
            return hasOpenRead ? .finishesOpenRead : .none
        default:
            return .none
        }
    }

    // MARK: Rating

    /// The status Hardcover moves a book to when it is rated (docs/LIVE_RESULTS.md, "A rating changes the
    /// status"): rating a Want to Read or Currently Reading book makes it Read, and for Currently Reading also
    /// finishes the open read. Paused, Did Not Finish, Read and Ignored are unchanged, and clearing a rating
    /// (0) never changes the status back. Nil when the status does not change.
    static func statusAfterRating(_ rating: Double, statusId: Int?) -> Int? {
        guard rating > 0 else { return nil }
        switch statusId {
        case wantToReadStatusId, currentlyReadingStatusId:
            return readStatusId
        default:
            return nil
        }
    }

    /// What to tell the user before a rating changes the status, or nil when it changes nothing else.
    static func ratingConfirmation(rating: Double, statusId: Int?) -> String? {
        guard statusAfterRating(rating, statusId: statusId) != nil else { return nil }
        return statusId == currentlyReadingStatusId
            ? "Rating marks this book as Read and finishes your current read."
            : "Rating marks this book as Read."
    }

    /// Converts a user-entered value into the unit Hardcover stores: pages for print and ebooks, seconds for audiobooks.
    static func progressFields(
        for update: ReadProgressUpdate,
        state: ReadLifecycleState
    ) throws -> (pages: Int?, seconds: Int?) {
        switch update {
        case .pages(let pages):
            return (pages, nil)
        case .seconds(let seconds):
            return (nil, seconds)
        case .percent(let percent):
            if state.isAudiobook {
                guard let total = state.audioSeconds, total > 0 else { throw ReadLifecycleError.unknownTotal }
                return (nil, ReadProgress.seconds(forPercent: percent, totalSeconds: total))
            }
            guard let total = state.pageCount, total > 0 else { throw ReadLifecycleError.unknownTotal }
            return (ReadProgress.pages(forPercent: percent, totalPages: total), nil)
        }
    }
}

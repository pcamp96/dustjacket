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
    /// True when an unfinished read exists, or one is queued.
    var hasOpenRead: Bool
    var editionId: Int?
    var pageCount: Int?
    var audioSeconds: Int?
    var isAudiobook: Bool
}

/// One change to make. The executor resolves the user_book and open-read ids at run time.
enum ReadMutation: Equatable, Sendable {
    case setStatus(Int)
    case insertRead(editionId: Int?, startedAt: String?, finishedAt: String?, progressPages: Int?, progressSeconds: Int?)
    case updateOpenRead(startedAt: String?, finishedAt: String?, progressPages: Int?, progressSeconds: Int?)
}

enum ReadLifecycleError: Error, Equatable, Sendable {
    /// Percent progress needs the edition's page count (or audio length for audiobooks).
    case unknownTotal
}

/// Pure rules for the reading lifecycle. Every plan puts the status change first, so a user_book exists
/// before any read is written against it.
///
/// - start: status becomes Currently Reading, and a read opens if none is open (a re-read after finishing opens a new one).
/// - progress: updates the open read. It never inserts a second read while one is open.
/// - finish: sets finished_at on the open read (or records a finished read if none was open), then status Read.
enum ReadLifecyclePlanner {
    static let wantToReadStatusId = 1
    static let currentlyReadingStatusId = 2
    static let readStatusId = 3

    static func start(state: ReadLifecycleState, today: String) -> [ReadMutation] {
        var plan: [ReadMutation] = []
        if state.statusId != currentlyReadingStatusId {
            plan.append(.setStatus(currentlyReadingStatusId))
        }
        if !state.hasOpenRead {
            plan.append(.insertRead(editionId: state.editionId, startedAt: today, finishedAt: nil, progressPages: nil, progressSeconds: nil))
        }
        return plan
    }

    static func updateProgress(_ update: ReadProgressUpdate, state: ReadLifecycleState, today: String) throws -> [ReadMutation] {
        let fields = try progressFields(for: update, state: state)
        var plan: [ReadMutation] = []
        if state.statusId != currentlyReadingStatusId {
            plan.append(.setStatus(currentlyReadingStatusId))
        }
        if state.hasOpenRead {
            plan.append(.updateOpenRead(startedAt: nil, finishedAt: nil, progressPages: fields.pages, progressSeconds: fields.seconds))
        } else {
            plan.append(.insertRead(editionId: state.editionId, startedAt: today, finishedAt: nil, progressPages: fields.pages, progressSeconds: fields.seconds))
        }
        return plan
    }

    static func finish(state: ReadLifecycleState, today: String) -> [ReadMutation] {
        // Already marked Read with nothing open: there is no read to close, and recording one would
        // fabricate a finished read (inflating the counts and the stats).
        if state.statusId == readStatusId && !state.hasOpenRead {
            return []
        }
        var plan: [ReadMutation] = []
        if state.statusId != readStatusId {
            plan.append(.setStatus(readStatusId))
        }
        if state.hasOpenRead {
            plan.append(.updateOpenRead(startedAt: nil, finishedAt: today, progressPages: nil, progressSeconds: nil))
        } else {
            // The start date is unknown (for example, a book read before it was added), so none is invented.
            plan.append(.insertRead(editionId: state.editionId, startedAt: nil, finishedAt: today, progressPages: nil, progressSeconds: nil))
        }
        return plan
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

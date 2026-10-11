import Foundation

@MainActor
final class ActivityManager: ObservableObject {
    static let shared = ActivityManager()

    @Published var activities: [ActivityItem] = []
    @Published var isLoading = false
    @Published var errorMessage: String?

    private var hardcoverService: HardcoverServiceProtocol?
    /// Bumped at sign-out, so a fetch from the old session cannot publish its rows.
    private var generation = 0

    private init() {}

    func configure(service: HardcoverServiceProtocol) {
        self.hardcoverService = service
    }

    func resetState(clearConfiguration: Bool = false) {
        generation += 1
        activities = []
        isLoading = false
        errorMessage = nil

        if clearConfiguration {
            hardcoverService = nil
        }
    }

    func fetchActivities() async {
        guard let service = hardcoverService else { return }
        let currentGeneration = generation
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        // Recent library changes, newest first. Hardcover has no separate activity feed for this view.
        do {
            let userBooks = try await service.getUserBooks(statusId: nil, limit: 20, offset: 0)
            guard currentGeneration == generation else { return }
            activities = userBooks.map { ub in
                let statusLabel: String
                switch ub.status_id {
                case 1: statusLabel = "Added to Want to Read"
                case 2: statusLabel = "Started reading"
                case 3: statusLabel = "Finished reading"
                case 4: statusLabel = "Paused"
                case 5: statusLabel = "Did not finish"
                case 6: statusLabel = "Ignored"
                default: statusLabel = "Added to library"
                }

                return ActivityItem(
                    id: ub.id,
                    event: statusLabel,
                    bookTitle: ub.book.title,
                    bookCoverURL: ub.book.image?.url,
                    username: nil,
                    createdAt: ub.created_at ?? ""
                )
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct ActivityItem: Identifiable, Sendable {
    let id: Int
    let event: String
    let bookTitle: String?
    let bookCoverURL: String?
    let username: String?
    let createdAt: String
}

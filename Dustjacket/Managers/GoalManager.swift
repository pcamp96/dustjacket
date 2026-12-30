import Foundation

/// Reading goals. Creating and deleting a goal go through the offline queue, so they work offline:
/// a new goal shows straight away with a negative local id until Hardcover returns its real id.
@MainActor
final class GoalManager: ObservableObject {
    static let shared = GoalManager()

    @Published var goals: [Goal] = []
    @Published var isLoading = false
    @Published var errorMessage: String?

    private var hardcoverService: HardcoverServiceProtocol?
    /// Bumped at sign-out, so a fetch from the old session cannot publish its goals.
    private var generation = 0
    /// Server ids of goals created on this device, by their local id. A delete queued before the
    /// insert synced resolves its id here.
    private var serverIdsByLocalId: [Int: Int] = [:]
    /// Goals created or deleted moments ago. Hardcover's reads can lag its writes, so a fetch in this
    /// window keeps the local result (see `LibraryManager.settleWindow`).
    private var recentlyInserted: [Int: (goal: Goal, at: Date)] = [:]
    private var recentlyDeleted: [Int: Date] = [:]
    /// When goals last loaded. Screens that appear within `freshness` of it reuse the result.
    private var lastFetched: Date?
    static let freshness: TimeInterval = 120

    private init() {}

    func configure(service: HardcoverServiceProtocol) {
        self.hardcoverService = service
    }

    func resetState(clearConfiguration: Bool = false) {
        generation += 1
        goals = []
        isLoading = false
        errorMessage = nil
        serverIdsByLocalId = [:]
        recentlyInserted = [:]
        recentlyDeleted = [:]
        lastFetched = nil

        if clearConfiguration {
            hardcoverService = nil
        }
    }

    var activeGoals: [Goal] {
        goals.filter(\.isActive)
    }

    var completedGoals: [Goal] {
        goals.filter(\.isCompleted)
    }

    /// Loads goals. Without `force`, a load is skipped when goals loaded in the last `freshness` seconds,
    /// so switching tabs does not spend rate-limit tokens. Pull to refresh and queue drains force it.
    func fetchGoals(force: Bool = false, now: Date = .now) async {
        guard let service = hardcoverService else { return }
        if !force, let lastFetched, now.timeIntervalSince(lastFetched) < Self.freshness { return }
        let currentGeneration = generation
        isLoading = true
        errorMessage = nil

        do {
            let hcGoals = try await service.getUserGoals()
            guard currentGeneration == generation else { return }
            goals = overlaySettling(on: Self.overlayQueued(on: hcGoals.map { Goal(from: $0) }))
            lastFetched = .now
        } catch {
            guard currentGeneration == generation else { return }
            errorMessage = error.localizedDescription
        }

        isLoading = false
    }

    /// Server goals, with queued creates added and queued deletes hidden.
    private static func overlayQueued(on server: [Goal]) -> [Goal] {
        let queue = MutationQueue.shared
        var result = server
        let pendingDeleteIds = Set(queue.pendingGoalPayloads(type: "delete_goal").compactMap(\.goalId))
        result.removeAll { pendingDeleteIds.contains($0.id) }
        let pendingDeleteLocal = Set(queue.pendingGoalPayloads(type: "delete_goal").compactMap(\.localGoalId))
        for payload in queue.pendingGoalPayloads(type: "insert_goal").reversed() {
            guard let localId = payload.localGoalId, !pendingDeleteLocal.contains(localId) else { continue }
            result.insert(Goal(
                id: localId, target: payload.goalTarget ?? 0, metric: payload.goalMetric ?? "books",
                description: payload.goalDescription, startDate: payload.goalStartDate,
                endDate: payload.goalEndDate, progress: 0,
                completedAt: nil, archived: false
            ), at: 0)
        }
        return result
    }

    private func overlaySettling(on fetched: [Goal], now: Date = .now) -> [Goal] {
        let window = LibraryManager.settleWindow
        recentlyInserted = recentlyInserted.filter { now.timeIntervalSince($0.value.at) < window }
        recentlyDeleted = recentlyDeleted.filter { now.timeIntervalSince($0.value) < window }
        var result = fetched.filter { recentlyDeleted[$0.id] == nil }
        let ids = Set(result.map(\.id))
        for (id, entry) in recentlyInserted where !ids.contains(id) {
            result.insert(entry.goal, at: 0)
        }
        return result
    }

    /// Creates a goal. It shows at once and is queued, so it works offline.
    func createGoal(metric: String, target: Int, startDate: String, endDate: String, description: String, privacySettingId: Int) async {
        let localId = nextLocalId()
        goals.insert(Goal(
            id: localId, target: target, metric: metric,
            description: description, startDate: startDate,
            endDate: endDate, progress: 0,
            completedAt: nil, archived: false
        ), at: 0)
        SyncManager.shared.enqueueInsertGoal(
            localId: localId, metric: metric, target: target,
            startDate: startDate, endDate: endDate, description: description,
            privacySettingId: privacySettingId
        )
    }

    /// Deletes a goal. It disappears at once; the delete is queued (or the queued create is cancelled).
    func deleteGoal(id: Int) async {
        goals.removeAll { $0.id == id }
        if id < 0, let serverId = serverIdsByLocalId[id] {
            SyncManager.shared.enqueueDeleteGoal(id: serverId)
        } else {
            SyncManager.shared.enqueueDeleteGoal(id: id)
        }
    }

    // MARK: - Write-back from the queue

    func applyGoalInserted(localId: Int, serverId: Int) {
        serverIdsByLocalId[localId] = serverId
        if let index = goals.firstIndex(where: { $0.id == localId }) {
            let local = goals[index]
            let synced = Goal(
                id: serverId, target: local.target, metric: local.metric,
                description: local.description, startDate: local.startDate,
                endDate: local.endDate, progress: local.progress,
                completedAt: local.completedAt, archived: local.archived
            )
            goals[index] = synced
            recentlyInserted[serverId] = (synced, .now)
        }
    }

    func applyGoalDeleted(id: Int) {
        recentlyDeleted[id] = .now
        recentlyInserted.removeValue(forKey: id)
    }

    func serverGoalId(forLocalId localId: Int) -> Int? {
        serverIdsByLocalId[localId]
    }

    /// Reloads goals after the queue sent writes, only when goals were loaded before.
    func refreshAfterQueueDrain() async {
        guard !goals.isEmpty || MutationQueue.shared.hasPendingGoalWrites() else { return }
        await fetchGoals(force: true)
    }

    /// Local ids are negative and unique across launches (queued creates keep theirs in the queue).
    private func nextLocalId() -> Int {
        let queue = MutationQueue.shared
        let queuedIds = (queue.pendingGoalPayloads(type: "insert_goal") + queue.pendingGoalPayloads(type: "delete_goal"))
            .compactMap(\.localGoalId)
        let used = Set(goals.map(\.id)).union(queuedIds).union(serverIdsByLocalId.keys)
        var candidate = -1
        while used.contains(candidate) { candidate -= 1 }
        return candidate
    }
}

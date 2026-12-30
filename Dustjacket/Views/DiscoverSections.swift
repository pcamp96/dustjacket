import Observation
import SwiftUI

/// Loads this week's trending books. Nothing here comes from other people's profiles, lists or reviews.
@MainActor
@Observable
final class DiscoverModel {
    /// Shared, so leaving and re-entering Search's browse state reuses what was loaded.
    static let shared = DiscoverModel()

    /// Trending changes slowly. It loads at most this often unless the user retries.
    static let freshness: TimeInterval = 900

    private(set) var trending: [Book] = []
    private(set) var isLoading = false
    private(set) var loadFailed = false
    private(set) var hasLoaded = false
    private var lastLoaded: Date?

    /// Loads unless a successful load is less than `freshness` old.
    func loadIfNeeded(service: HardcoverServiceProtocol, now: Date = .now) async {
        if !loadFailed, let lastLoaded, now.timeIntervalSince(lastLoaded) < Self.freshness { return }
        guard !isLoading else { return }
        await load(service: service)
    }

    func load(service: HardcoverServiceProtocol) async {
        isLoading = true
        defer {
            isLoading = false
            hasLoaded = true
        }
        let range = Self.lastSevenDays()
        do {
            trending = try await service.getTrendingBooks(from: range.from, to: range.to, limit: 15, offset: 0).map { Book(from: $0.book) }
            loadFailed = false
            lastLoaded = .now
        } catch {
            loadFailed = true
        }
    }

    private static func lastSevenDays() -> (from: String, to: String) {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let now = Date()
        let start = Calendar.current.date(byAdding: .day, value: -7, to: now) ?? now
        return (formatter.string(from: start), formatter.string(from: now))
    }
}

/// This week's trending books, for the Search browse state.
struct DiscoverSections: View {
    let hardcoverService: HardcoverServiceProtocol

    private let model = DiscoverModel.shared

    var body: some View {
        Group {
            if !model.trending.isEmpty {
                Section("Trending This Week") {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(model.trending) { book in
                                NavigationLink(value: book) {
                                    BookCardView(book: book)
                                        .frame(width: 110)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .scrollIndicators(.hidden)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }
            } else if model.isLoading || !model.hasLoaded {
                // Also before the load starts: `.task` below needs a row to be attached to.
                Section("Trending This Week") {
                    WorkingRow(title: "Loading trending books…")
                    ScrollView(.horizontal) {
                        HStack(spacing: 14) {
                            ForEach(0..<4, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(.quaternary)
                                    .frame(width: 110, height: 165)
                            }
                        }
                    }
                    .scrollDisabled(true)
                    .accessibilityHidden(true)
                }
            } else if model.loadFailed {
                Section("Trending This Week") {
                    Label("Could not load trending books.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    AsyncButton("Try Again", workingTitle: "Loading…", isWorking: model.isLoading) {
                        await model.load(service: hardcoverService)
                    }
                }
            }
        }
        .motionAnimation(value: model.hasLoaded)
        .motionAnimation(value: model.isLoading)
        .task { await model.loadIfNeeded(service: hardcoverService) }
    }
}

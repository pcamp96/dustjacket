import Observation
import SwiftUI

/// Loads Hardcover's featured and popular public lists and this week's trending books.
/// The user's own lists are excluded, so they never appear as "Popular".
@MainActor
@Observable
final class DiscoverModel {
    /// Shared, so leaving and re-entering Search's browse state reuses what was loaded.
    static let shared = DiscoverModel()

    /// Discover is public data that changes slowly. It loads at most this often unless the user retries.
    static let freshness: TimeInterval = 900

    private(set) var featured: [HardcoverPublicList] = []
    private(set) var popular: [HardcoverPublicList] = []
    private(set) var trending: [Book] = []
    private(set) var isLoading = false
    private(set) var loadFailed = false
    private(set) var hasLoaded = false
    private var lastLoaded: Date?
    private var loadedForUserId: Int?

    /// Loads unless a successful load for this account is less than `freshness` old.
    func loadIfNeeded(service: HardcoverServiceProtocol, currentUserId: Int?, now: Date = .now) async {
        if !isLoading, !loadFailed, let lastLoaded, loadedForUserId == currentUserId,
           now.timeIntervalSince(lastLoaded) < Self.freshness {
            return
        }
        guard !isLoading else { return }
        await load(service: service, currentUserId: currentUserId)
    }

    func load(service: HardcoverServiceProtocol, currentUserId: Int?) async {
        isLoading = true
        defer {
            isLoading = false
            hasLoaded = true
        }

        let range = Self.lastSevenDays()
        async let featuredResult = Self.attempt { try await service.getPublicLists(featuredOnly: true, limit: 10, offset: 0) }
        async let popularResult = Self.attempt { try await service.getPublicLists(featuredOnly: false, limit: 30, offset: 0) }
        async let trendingResult = Self.attempt {
            try await service.getTrendingBooks(from: range.from, to: range.to, limit: 15, offset: 0)
        }
        let (featuredLists, popularLists, trendingBooks) = await (featuredResult, popularResult, trendingResult)

        let featuredIDs = Set((featuredLists ?? []).map(\.id))
        featured = (featuredLists ?? []).filter { $0.user?.id != currentUserId }
        popular = (popularLists ?? [])
            .filter { $0.user?.id != currentUserId && !featuredIDs.contains($0.id) && ($0.books_count ?? 0) > 0 }
            .prefix(10)
            .map { $0 }
        trending = (trendingBooks ?? []).map { Book(from: $0.book) }

        loadFailed = featuredLists == nil && popularLists == nil && trendingBooks == nil
        if !loadFailed {
            lastLoaded = .now
            loadedForUserId = currentUserId
        }
    }

    private static func attempt<T>(_ work: () async throws -> T) async -> T? {
        try? await work()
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

/// Discover rows for the Search browse state. Public lists and trending books are tappable.
struct DiscoverSections: View {
    let hardcoverService: HardcoverServiceProtocol
    let currentUserId: Int?

    private let model = DiscoverModel.shared

    var body: some View {
        Group {
            if !model.hasLoaded && model.isLoading {
                Section("Trending This Week") {
                    WorkingRow(title: "Loading Discover…")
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
            } else if model.loadFailed && model.trending.isEmpty && model.featured.isEmpty && model.popular.isEmpty {
                Section("Discover") {
                    Label("Could not load Discover.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    AsyncButton("Try Again", workingTitle: "Loading…", isWorking: model.isLoading) {
                        await reload()
                    }
                }
            }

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
            }

            if !model.featured.isEmpty {
                Section("Featured Lists") {
                    ForEach(model.featured) { list in
                        listLink(list)
                    }
                }
            }

            if !model.popular.isEmpty {
                Section("Popular Lists") {
                    ForEach(model.popular) { list in
                        listLink(list)
                    }
                }
            }
        }
        .motionAnimation(value: model.hasLoaded)
        .motionAnimation(value: model.isLoading)
        .task { await model.loadIfNeeded(service: hardcoverService, currentUserId: currentUserId) }
    }

    private func reload() async {
        await model.load(service: hardcoverService, currentUserId: currentUserId)
    }

    private func listLink(_ list: HardcoverPublicList) -> some View {
        NavigationLink(value: PublicListRoute(id: list.id, name: list.name)) {
            VStack(alignment: .leading, spacing: 4) {
                Text(list.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(2)
                HStack(spacing: 8) {
                    if let count = list.books_count {
                        Label("\(count) \(count == 1 ? "book" : "books")", systemImage: "book.closed")
                    }
                    if let owner = list.user?.username {
                        Text("by @\(owner)")
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
    }
}

import SwiftUI

/// The You tab: the account header, reading stats and goals, the user's lists and activity, and Settings.
struct YouView: View {
    let user: HardcoverUser?
    let hardcoverService: HardcoverServiceProtocol

    @ObservedObject private var migration = DJListMigrationManager.shared

    var body: some View {
        List {
            Section {
                profileHeader
            }

            Section("Reading") {
                NavigationLink {
                    StatsView(hardcoverService: hardcoverService)
                } label: {
                    Label("Stats", systemImage: "chart.bar")
                }

                NavigationLink {
                    GoalsView()
                } label: {
                    Label("Goals", systemImage: "target")
                }

                NavigationLink {
                    ActivityView()
                } label: {
                    Label("Activity", systemImage: "clock.arrow.circlepath")
                }

                NavigationLink {
                    TasteProfileView()
                } label: {
                    Label("Your Taste", systemImage: "heart.text.square")
                }

                NavigationLink {
                    WatchListView()
                } label: {
                    Label("Series and Authors to Spot", systemImage: "binoculars")
                }
            }

            Section("Collection") {
                NavigationLink {
                    AllListsView(hardcoverService: hardcoverService)
                } label: {
                    Label("Lists", systemImage: "list.bullet")
                }

                if !migration.legacyLists.isEmpty {
                    NavigationLink {
                        LegacyListMigrationView()
                    } label: {
                        LabeledContent {
                            Text("\(migration.legacyLists.count) found")
                                .contentTransition(.numericText(value: Double(migration.legacyLists.count)))
                        } label: {
                            Label("Migrate [DJ] Lists", systemImage: "arrow.triangle.swap")
                        }
                    }
                }
            }

            Section {
                NavigationLink {
                    SettingsView()
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }

                if let username = user?.username, let url = URL(string: "https://hardcover.app/@\(username)") {
                    Link(destination: url) {
                        Label("Open Profile on Hardcover", systemImage: "arrow.up.right.square")
                    }
                }
            }
        }
        .navigationTitle("You")
        .motionAnimation(value: migration.legacyLists.isEmpty)
        // This view is the root of the You stack. Lists and series pushed from here use this Book destination.
        .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
        .task {
            await migration.detectLegacyListsIfNeeded()
        }
    }

    private var profileHeader: some View {
        HStack(spacing: 14) {
            avatar
                .frame(width: 60, height: 60)
                .clipShape(Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(user?.username ?? "Your account")
                    .font(.headline)
                    .lineLimit(1)
                ViewThatFits(in: .horizontal) {
                    countsLine
                    VStack(alignment: .leading, spacing: 2) {
                        countsLine
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var countsLine: some View {
        HStack(spacing: 6) {
            if let count = user?.books_count {
                Text("\(count) \(count == 1 ? "book" : "books")")
            }
            if let followers = user?.followers_count {
                Text("· \(followers) \(followers == 1 ? "follower" : "followers")")
            }
            if let following = user?.followed_users_count {
                Text("· \(following) following")
            }
        }
    }

    @ViewBuilder
    private var avatar: some View {
        if let imageURL = user?.cached_image?.url, let url = URL(string: imageURL) {
            AsyncImage(url: url, transaction: Transaction(animation: .easeInOut(duration: 0.2))) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    avatarPlaceholder
                }
            }
        } else {
            avatarPlaceholder
        }
    }

    private var avatarPlaceholder: some View {
        Image(systemName: "person.crop.circle.fill")
            .resizable()
            .foregroundStyle(.secondary)
    }
}

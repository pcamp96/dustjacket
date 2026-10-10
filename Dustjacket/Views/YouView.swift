import SwiftUI

/// The You tab: the account header and the places that hang off it.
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
                    GoalsView()
                } label: {
                    Label("Goals", systemImage: "target")
                }

                NavigationLink {
                    ActivityView()
                } label: {
                    Label("Activity", systemImage: "bell")
                }

                NavigationLink {
                    StatsView(user: user)
                } label: {
                    Label("Stats", systemImage: "chart.bar")
                }
            }

            Section("Collection") {
                NavigationLink {
                    AllListsView(hardcoverService: hardcoverService)
                } label: {
                    Label("Lists", systemImage: "list.bullet")
                }

                NavigationLink {
                    LegacyListMigrationView()
                } label: {
                    LabeledContent {
                        if !migration.legacyLists.isEmpty {
                            Text("\(migration.legacyLists.count) found")
                        }
                    } label: {
                        Label("Migrate [DJ] Lists", systemImage: "arrow.triangle.swap")
                    }
                }
            }

            Section("Discover") {
                NavigationLink {
                    ExploreView(hardcoverService: hardcoverService)
                } label: {
                    Label("Explore", systemImage: "safari")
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
        .task {
            await migration.detectLegacyLists()
        }
    }

    private var profileHeader: some View {
        HStack(spacing: 14) {
            avatar
                .frame(width: 60, height: 60)
                .clipShape(Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(user?.username ?? "Your account")
                    .font(.headline)
                HStack(spacing: 6) {
                    if let count = user?.books_count {
                        Text("\(count) books")
                    }
                    if let followers = user?.followers_count {
                        Text("· \(followers) followers")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var avatar: some View {
        if let imageURL = user?.cached_image?.url, let url = URL(string: imageURL) {
            AsyncImage(url: url) { phase in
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

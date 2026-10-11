import SwiftUI

/// The user's own Hardcover lists. Legacy [DJ] lists are hidden here; they are handled by the migration.
struct AllListsView: View {
    let hardcoverService: HardcoverServiceProtocol

    @State private var lists: [HardcoverList] = []
    @State private var isLoading = false
    @State private var loadFailed = false

    private var visibleLists: [HardcoverList] {
        lists.filter { !$0.name.hasPrefix("[DJ]") }
    }

    var body: some View {
        Group {
            if isLoading && lists.isEmpty {
                List {
                    WorkingRow(title: "Loading lists…")
                    SkeletonBookRows(count: 4)
                }
                .transition(.opacity)
            } else if loadFailed && lists.isEmpty {
                ContentUnavailableView {
                    Label("Could Not Load Lists", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("Check your connection and try again.")
                } actions: {
                    AsyncButton("Try Again", workingTitle: "Loading…", isWorking: isLoading) {
                        await loadLists()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .transition(.opacity)
            } else if visibleLists.isEmpty {
                ContentUnavailableView(
                    "No Lists",
                    systemImage: "list.bullet",
                    description: Text("Lists you create on Hardcover will appear here.")
                )
            } else {
                List(visibleLists, id: \.id) { list in
                    NavigationLink {
                        ListDetailView(
                            title: list.name,
                            subtitle: listSubtitle(list),
                            books: (list.list_books ?? []).compactMap { row in row.book.map { Book(from: $0) } }
                        )
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(list.name)
                                .font(.body.weight(.semibold))
                            Text(listSubtitle(list) ?? "No books yet")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let description = list.description, !description.isEmpty {
                                Text(description)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("Lists")
        .motionAnimation(value: isLoading)
        .motionAnimation(value: lists.count)
        .task { await loadLists() }
        .refreshable { await loadLists() }
    }

    private func listSubtitle(_ list: HardcoverList) -> String? {
        guard let count = list.books_count else { return nil }
        return "\(count) \(count == 1 ? "book" : "books")"
    }

    private func loadLists() async {
        isLoading = true
        loadFailed = false
        defer { isLoading = false }
        do {
            lists = try await hardcoverService.getUserLists()
        } catch {
            loadFailed = true
        }
    }
}

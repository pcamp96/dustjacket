import Charts
import SwiftUI

/// Real reading statistics: finishes by month, owned copies by format and books by status.
struct StatsView: View {
    let hardcoverService: HardcoverServiceProtocol

    @ObservedObject private var libraryManager = LibraryManager.shared
    @State private var finishedReads: [FinishedReadRecord] = []
    @State private var isLoading = false
    @State private var loadFailed = false

    private let year = Calendar.current.component(.year, from: Date())

    var body: some View {
        Group {
            if isLoading && finishedReads.isEmpty && !loadFailed && libraryManager.books.isEmpty {
                ProgressView("Loading stats…")
                    .transition(.opacity)
            } else if libraryManager.books.isEmpty && !libraryManager.isLoading {
                ContentUnavailableView(
                    "No Stats Yet",
                    systemImage: "chart.bar",
                    description: Text("Add books to your library and your reading stats will appear here.")
                )
            } else {
                content
            }
        }
        .navigationTitle("Stats")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Library stats show at once. This year's finishes load from Hardcover, shown by a spinner here.
            if isLoading {
                ToolbarItem(placement: .topBarTrailing) {
                    ProgressView()
                        .accessibilityLabel("Loading this year's reads")
                }
            }
        }
        .motionAnimation(value: finishedReads.count)
        .motionAnimation(value: isLoading)
        .task { await load() }
        .refreshable { await load() }
    }

    private var content: some View {
        let stats = ReadingStats.make(
            year: year,
            books: libraryManager.books,
            ownedEditions: libraryManager.ownedEditionsByBook.values.flatMap { $0 },
            finishedReads: finishedReads
        )

        return List {
            Section {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    tile(value: stats.booksFinishedThisYear, label: "Finished in \(String(year))", icon: "checkmark.circle.fill")
                    tile(value: stats.pagesFinishedThisYear, label: "Pages finished", icon: "book.pages.fill")
                    tile(value: stats.ownedCopiesTotal, label: "Owned copies", icon: "books.vertical.fill")
                    tile(value: stats.libraryCount, label: "Books in library", icon: "bookmark.fill")
                }
                .padding(.vertical, 4)
            }

            Section {
                if isLoading && finishedReads.isEmpty {
                    WorkingRow(title: "Loading this year's reads…")
                } else if loadFailed && finishedReads.isEmpty {
                    Label("Could not load this year's finished reads. Pull to refresh.", systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if stats.finishesByMonth.allSatisfy({ $0.count == 0 }) {
                    Text("No books finished in \(String(year)) yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Chart(stats.finishesByMonth) { month in
                        BarMark(
                            x: .value("Month", monthLabel(month.month)),
                            y: .value("Reads finished", month.count)
                        )
                        .foregroundStyle(Color.accentColor.gradient)
                    }
                    .chartYAxis { AxisMarks(position: .leading) }
                    .frame(height: 180)
                    .accessibilityLabel("Reads finished by month in \(String(year))")
                    .accessibilityValue(finishesSummary(stats.finishesByMonth))
                }
            } header: {
                Text("Finished by Month")
            }

            Section {
                if stats.ownedCopiesByFormat.isEmpty {
                    Text("Mark editions as owned to see your copies by format.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Chart(stats.ownedCopiesByFormat) { item in
                        BarMark(
                            x: .value("Copies", item.count),
                            y: .value("Format", item.format.rawValue)
                        )
                        .foregroundStyle(by: .value("Format", item.format.rawValue))
                        .annotation(position: .trailing) {
                            Text("\(item.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .chartLegend(.hidden)
                    .frame(height: CGFloat(max(stats.ownedCopiesByFormat.count, 1)) * 44 + 20)
                    .accessibilityLabel("Owned copies by format")
                    .accessibilityValue(formatSummary(stats.ownedCopiesByFormat))
                }
            } header: {
                Text("Owned Copies by Format")
            }

            Section {
                Chart(stats.booksByStatus) { item in
                    BarMark(
                        x: .value("Books", item.count),
                        y: .value("Status", item.status.label)
                    )
                    .foregroundStyle(Color.accentColor.gradient)
                    .annotation(position: .trailing) {
                        Text("\(item.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(height: 220)
                .accessibilityLabel("Books by status")
                .accessibilityValue(statusSummary(stats.booksByStatus))
            } header: {
                Text("Books by Status")
            } footer: {
                Text("Pages and finishes come from Hardcover's read dates. Owned copies come from your Owned list.")
            }
        }
    }

    private func tile(value: Int, label: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text(value.formatted())
                .font(.title2.bold())
                .contentTransition(.numericText())
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    private func monthLabel(_ month: Int) -> String {
        let symbols = Calendar.current.shortMonthSymbols
        guard symbols.indices.contains(month - 1) else { return "\(month)" }
        return symbols[month - 1]
    }

    private func finishesSummary(_ months: [ReadingStats.MonthCount]) -> String {
        months.filter { $0.count > 0 }
            .map { "\(monthLabel($0.month)): \($0.count)" }
            .joined(separator: ", ")
    }

    private func formatSummary(_ formats: [ReadingStats.FormatCount]) -> String {
        formats.map { "\($0.format.rawValue): \($0.count)" }.joined(separator: ", ")
    }

    private func statusSummary(_ statuses: [ReadingStats.StatusCount]) -> String {
        statuses.filter { $0.count > 0 }.map { "\($0.status.label): \($0.count)" }.joined(separator: ", ")
    }

    private func load() async {
        isLoading = true
        loadFailed = false
        defer { isLoading = false }
        do {
            let rows = try await hardcoverService.getFinishedReads(since: "\(year)-01-01")
            finishedReads = rows.flatMap { userBook in
                (userBook.user_book_reads ?? []).compactMap { read -> FinishedReadRecord? in
                    guard let date = read.finished_at else { return nil }
                    return FinishedReadRecord(
                        userBookId: userBook.id,
                        finishedDate: date,
                        pages: read.edition?.pages ?? userBook.book?.pages
                    )
                }
            }
        } catch {
            loadFailed = true
        }
    }
}

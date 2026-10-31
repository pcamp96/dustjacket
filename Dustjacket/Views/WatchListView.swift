import SwiftUI

/// Series, brands and authors to spot on any shelf ("American Girl", "Star Trek"). Each shelf scan flags
/// their books with where they are. Reached from the shelf scan and You.
struct WatchListView: View {
    @State private var showAddSheet = false
    private let store = WatchListStore.shared

    var body: some View {
        List {
            if store.watches.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("Nothing to Spot Yet", systemImage: "binoculars")
                    } description: {
                        Text("Add a series, brand or author you collect. Shelf scans will flag any of their books, even ones you've never added to Hardcover.")
                    } actions: {
                        Button("Add One") { showAddSheet = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(store.watches) { watch in
                        NavigationLink {
                            WatchDetailView(watchId: watch.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(watch.name)
                                    .font(.headline)
                                Text(summary(watch))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { store.remove(atOffsets: $0) }
                } footer: {
                    Text("Matches come from the series or brand printed on the spine, titles in attached Hardcover series, and Apple Intelligence's judgment, which is marked \"Possibly\".")
                }
            }
        }
        .navigationTitle("Series and Authors to Spot")
        .navigationBarTitleDisplayMode(.inline)
        .motionAnimation(value: store.watches.map(\.id))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add", systemImage: "plus") { showAddSheet = true }
            }
        }
        .sheet(isPresented: $showAddSheet) {
            NavigationStack {
                AddWatchSheet()
            }
        }
        .task { store.loadIfNeeded() }
    }

    private func summary(_ watch: WatchTarget) -> String {
        var parts = [watch.kind.title]
        if !watch.hardcoverSeries.isEmpty {
            parts.append("\(watch.hardcoverSeries.count) Hardcover series, \(watch.knownTitles.count) titles")
        }
        if !watch.aliases.isEmpty { parts.append("also \(watch.aliases.joined(separator: ", "))") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Add

private struct AddWatchSheet: View {
    @State private var name = ""
    @State private var kind: WatchTarget.Kind = .series
    @State private var aliases = ""
    @Environment(\.dismiss) private var dismiss
    private let store = WatchListStore.shared

    var body: some View {
        Form {
            Section {
                TextField(kind == .series ? "Series or brand, like American Girl" : "Author's full name", text: $name)
                    .textInputAutocapitalization(.words)
                Picker("Kind", selection: $kind) {
                    ForEach(WatchTarget.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            if kind == .series {
                Section {
                    TextField("Other names, separated by commas", text: $aliases)
                } footer: {
                    Text("Other names printed on spines, like \"The American Girls Collection\". Optional. You can attach Hardcover series after adding.")
                }
            }
        }
        .navigationTitle("Spot on Shelves")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") {
                    store.add(
                        name: name,
                        kind: kind,
                        aliases: aliases.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    )
                    dismiss()
                }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}

// MARK: - Detail

private struct WatchDetailView: View {
    let watchId: UUID

    @State private var query = ""
    @State private var results: [HardcoverSeriesSearchResult] = []
    @State private var isSearching = false
    @State private var searchError: String?
    @State private var aliasText = ""
    private let store = WatchListStore.shared

    private var watch: WatchTarget? { store.watches.first { $0.id == watchId } }

    var body: some View {
        List {
            if let watch {
                if watch.kind == .series {
                    Section {
                        TextField("Other names, separated by commas", text: $aliasText)
                            .onSubmit { saveAliases(watch) }
                    } header: {
                        Text("Also Printed As")
                    }

                    Section {
                        if watch.hardcoverSeries.isEmpty {
                            Text("None yet. Attach series so their titles match even when the spine doesn't show the brand.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(watch.hardcoverSeries, id: \.id) { series in
                            Text(series.name)
                                .swipeActions {
                                    Button("Remove", role: .destructive) {
                                        Task { await store.detach(seriesId: series.id, from: watch.id) }
                                    }
                                }
                        }
                    } header: {
                        Text("Hardcover Series")
                    } footer: {
                        if !watch.knownTitles.isEmpty {
                            Text("\(watch.knownTitles.count) titles are matched on the device.")
                        }
                    }

                    Section {
                        if isSearching { WorkingRow(title: "Searching Hardcover…") }
                        if let searchError {
                            Text(searchError)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(results) { result in
                            seriesRow(result, watch: watch)
                        }
                        if let error = store.lastError {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("Add a Series")
                    }
                } else {
                    Section {
                        Text("Shelf scans flag books whose spine shows \(watch.name) as the author.")
                            .font(.subheadline)
                    }
                }
            }
        }
        .navigationTitle(watch?.name ?? "Series")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search Hardcover series")
        .onSubmit(of: .search) { Task { await search() } }
        .task {
            if let watch {
                aliasText = watch.aliases.joined(separator: ", ")
                if query.isEmpty, watch.kind == .series {
                    query = watch.name
                    await search()
                }
            }
        }
        .onDisappear {
            if let watch { saveAliases(watch) }
        }
    }

    private func seriesRow(_ result: HardcoverSeriesSearchResult, watch: WatchTarget) -> some View {
        let attached = watch.hardcoverSeries.contains { $0.id == result.id }
        return Button {
            Task { await store.attach(result, to: watch.id) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(result.name)
                        .foregroundStyle(.primary)
                    let detail = [result.authorName, result.booksCount.map { "\($0) books" }].compactMap { $0 }.joined(separator: " · ")
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if store.attachingSeriesId == result.id {
                    ProgressView()
                } else if attached {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                } else {
                    Image(systemName: "plus.circle")
                        .foregroundStyle(.tint)
                }
            }
        }
        .disabled(attached || store.attachingSeriesId != nil)
        .accessibilityLabel(attached ? "\(result.name), attached" : "Attach \(result.name)")
    }

    private func saveAliases(_ watch: WatchTarget) {
        var updated = watch
        updated.aliases = aliasText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if updated != watch { store.update(updated) }
    }

    private func search() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSearching = true
        searchError = nil
        defer { isSearching = false }
        do {
            results = try await AppEnvironment.shared.hardcoverService.searchSeries(query: trimmed)
            if results.isEmpty { searchError = "No series found for \"\(trimmed)\"." }
        } catch {
            searchError = "Search didn't work. \(error.localizedDescription)"
        }
    }
}

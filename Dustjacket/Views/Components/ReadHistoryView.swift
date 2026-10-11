import SwiftUI

/// Every read of one book, newest first. Past reads can be corrected (dates and progress) or deleted.
/// Edits go straight to Hardcover, so a failure is shown here rather than queued.
extension HardcoverUserBookRead: Identifiable {}

struct ReadHistoryView: View {
    /// Read live, so edits and deletes show up as soon as the caller reloads.
    let model: BookDetailModel
    let isAudiobook: Bool
    let hardcoverService: HardcoverServiceProtocol
    /// Called after a successful edit or delete, so the caller reloads its copy of the reads.
    var onChanged: () async -> Void

    @State private var editingRead: HardcoverUserBookRead?
    @State private var readPendingDelete: HardcoverUserBookRead?
    @State private var errorMessage: String?

    var body: some View {
        List {
            if model.reads.isEmpty {
                ContentUnavailableView(
                    "No Reads Yet",
                    systemImage: "calendar",
                    description: Text("Start reading this book to record a read.")
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(model.reads) { read in
                    readRow(read)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                readPendingDelete = read
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            Button {
                                editingRead = read
                            } label: {
                                Label("Edit", systemImage: "pencil")
                            }
                            .tint(.indigo)
                        }
                        .contextMenu {
                            Button {
                                editingRead = read
                            } label: {
                                Label("Edit", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                readPendingDelete = read
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Read History")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editingRead) { read in
            ReadEditSheet(
                read: read,
                isAudiobook: isAudiobook,
                onSave: { input in
                    try await hardcoverService.updateUserBookRead(id: read.id, read: input)
                    // The library holds the open read's dates and progress, so reload it with the reads.
                    await LibraryManager.shared.refreshAll()
                    await onChanged()
                }
            )
        }
        .confirmationDialog(
            "Delete this read?",
            isPresented: Binding(
                get: { readPendingDelete != nil },
                set: { if !$0 { readPendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Read", role: .destructive) {
                if let read = readPendingDelete {
                    Task { await delete(read) }
                }
            }
        } message: {
            Text("This removes the read's dates and progress from your Hardcover account.")
        }
        .alert(
            "Couldn’t Update Read",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func readRow(_ read: HardcoverUserBookRead) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(dateRangeText(for: read))
                .font(.subheadline.weight(.semibold))
            if let progress = progressText(for: read) {
                Text(progress)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func dateRangeText(for read: HardcoverUserBookRead) -> String {
        let started = formatted(read.started_at)
        let finished = formatted(read.finished_at)
        switch (started, finished) {
        case let (start?, end?): return "\(start) to \(end)"
        case let (start?, nil): return "Started \(start), in progress"
        case let (nil, end?): return "Finished \(end)"
        case (nil, nil): return "No dates recorded"
        }
    }

    private func progressText(for read: HardcoverUserBookRead) -> String? {
        if isAudiobook, let seconds = read.progress_seconds, seconds > 0 {
            return "\(seconds / 3600) h \((seconds % 3600) / 60) m listened"
        }
        if let pages = read.progress_pages, pages > 0 {
            return "\(pages) pages"
        }
        return nil
    }

    private func formatted(_ value: String?) -> String? {
        guard let date = HardcoverDateFormat.date(from: value) else { return nil }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func delete(_ read: HardcoverUserBookRead) async {
        readPendingDelete = nil
        do {
            try await hardcoverService.deleteUserBookRead(id: read.id)
            // Clear the open-read id now, so a queued progress update cannot target the deleted read.
            if let bookId = model.userBook?.book.id {
                LibraryManager.shared.applyReadDeleted(bookId: bookId, readId: read.id)
            }
            await LibraryManager.shared.refreshAll()
            await onChanged()
        } catch {
            errorMessage = "The read wasn’t deleted. Check your connection and try again."
        }
    }
}

// MARK: - Edit sheet

private struct ReadEditSheet: View {
    let read: HardcoverUserBookRead
    let isAudiobook: Bool
    var onSave: (HardcoverReadInput) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var hasStart: Bool
    @State private var startDate: Date
    @State private var hasFinish: Bool
    @State private var finishDate: Date
    @State private var pagesText: String
    @State private var hours: Int
    @State private var minutes: Int
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(read: HardcoverUserBookRead, isAudiobook: Bool, onSave: @escaping (HardcoverReadInput) async throws -> Void) {
        self.read = read
        self.isAudiobook = isAudiobook
        self.onSave = onSave
        let start = HardcoverDateFormat.date(from: read.started_at)
        let finish = HardcoverDateFormat.date(from: read.finished_at)
        _hasStart = State(initialValue: start != nil)
        _startDate = State(initialValue: start ?? .now)
        _hasFinish = State(initialValue: finish != nil)
        _finishDate = State(initialValue: finish ?? .now)
        _pagesText = State(initialValue: read.progress_pages.map(String.init) ?? "")
        let seconds = read.progress_seconds ?? 0
        _hours = State(initialValue: seconds / 3600)
        _minutes = State(initialValue: (seconds % 3600) / 60)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Dates") {
                    Toggle("Started", isOn: $hasStart)
                    if hasStart {
                        DatePicker("Start date", selection: $startDate, displayedComponents: .date)
                    }
                    Toggle("Finished", isOn: $hasFinish)
                    if hasFinish {
                        DatePicker("Finish date", selection: $finishDate, displayedComponents: .date)
                    }
                }

                Section("Progress") {
                    if isAudiobook {
                        Stepper("Hours \(hours)", value: $hours, in: 0...99)
                        Stepper("Minutes \(minutes)", value: $minutes, in: 0...59)
                    } else {
                        LabeledContent("Pages") {
                            TextField("Optional", text: $pagesText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Edit Read")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await save() }
                    }
                    .disabled(isSaving)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() async {
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        var clearing: Set<HardcoverReadInput.Field> = []
        if !hasStart { clearing.insert(.startedAt) }
        if !hasFinish { clearing.insert(.finishedAt) }

        let pages = Int(pagesText.trimmingCharacters(in: .whitespaces))
        let seconds = hours * 3600 + minutes * 60
        if pages == nil && !isAudiobook { clearing.insert(.progressPages) }

        let input = HardcoverReadInput(
            startedAt: hasStart ? HardcoverDateFormat.string(from: startDate) : nil,
            finishedAt: hasFinish ? HardcoverDateFormat.string(from: finishDate) : nil,
            progressPages: isAudiobook ? nil : pages,
            progressSeconds: isAudiobook ? seconds : nil,
            clearing: clearing
        )

        do {
            try await onSave(input)
            dismiss()
        } catch {
            errorMessage = "Couldn’t save this read. Check your connection and try again."
        }
    }
}

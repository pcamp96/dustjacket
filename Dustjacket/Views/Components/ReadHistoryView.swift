import SwiftUI

/// Every read of one book, newest first. Past reads can be corrected (dates and progress), deleted, or added.
/// Changes go through the offline queue: they show at once and are sent when Hardcover can be reached.
extension HardcoverUserBookRead: Identifiable {}

struct ReadHistoryView: View {
    /// Read live, so queued edits and deletes show up as soon as they are made.
    let model: BookDetailModel
    let book: Book
    /// Reloads the caller's copy of the reads (pull to refresh).
    var onReload: () async -> Void

    @ObservedObject private var libraryManager = LibraryManager.shared
    @State private var editingRead: HardcoverUserBookRead?
    @State private var isAddingRead = false
    @State private var readPendingDelete: HardcoverUserBookRead?
    @State private var statusSuggestion: StatusSuggestion?
    @State private var savedTick = 0

    /// A status change offered after an edit left the status out of step with the reads.
    private enum StatusSuggestion: Identifiable {
        case markRead
        case markReading

        var id: Int { self == .markRead ? 3 : 2 }
    }

    private var currentBook: Book {
        libraryManager.anyBook(withID: book.id) ?? book
    }

    var body: some View {
        List {
            if model.reads.isEmpty {
                ContentUnavailableView(
                    "No Reads Yet",
                    systemImage: "calendar",
                    description: Text("Start reading this book, or add a read you finished before.")
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(model.reads) { read in
                    if read.id < 0 {
                        // Added on this device and not yet on Hardcover. It has no id to edit or delete yet.
                        readRow(read, waitingToSync: true)
                            .revealTransition()
                    } else {
                        readRow(read, waitingToSync: false)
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
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Read History")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isAddingRead = true
                } label: {
                    Label("Add Past Read", systemImage: "plus")
                }
            }
        }
        .refreshable { await onReload() }
        .motionAnimation(value: model.reads.map(\.id))
        .sensoryFeedback(.success, trigger: savedTick)
        .sheet(item: $editingRead) { read in
            ReadEditSheet(
                read: read,
                isAudiobook: currentBook.isAudiobook,
                isNew: false,
                onSave: { input in save(input, for: read) }
            )
        }
        .sheet(isPresented: $isAddingRead) {
            ReadEditSheet(
                read: HardcoverUserBookRead(id: 0, progress: nil, progress_pages: nil, progress_seconds: nil, started_at: nil, finished_at: nil),
                isAudiobook: currentBook.isAudiobook,
                isNew: true,
                onSave: { input in addPastRead(input) }
            )
        }
        // Started from a swipe action or context menu, which leave no control to anchor a dialog to: a centred alert.
        .alert(
            "Delete This Read?",
            isPresented: Binding(
                get: { readPendingDelete != nil },
                set: { if !$0 { readPendingDelete = nil } }
            )
        ) {
            Button("Delete Read", role: .destructive) {
                if let read = readPendingDelete {
                    delete(read)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the read's dates and progress from your Hardcover account.")
        }
        // Offered after an edit sheet closes, so nothing on screen triggered it: a centred alert.
        .alert(
            statusSuggestion == .markRead ? "Mark the Book as Read?" : "Mark the Book as Currently Reading?",
            isPresented: Binding(
                get: { statusSuggestion != nil },
                set: { if !$0 { statusSuggestion = nil } }
            ),
            presenting: statusSuggestion
        ) { suggestion in
            Button(suggestion == .markRead ? "Mark as Read" : "Mark as Currently Reading") {
                let statusId = suggestion == .markRead
                    ? ReadLifecyclePlanner.readStatusId
                    : ReadLifecyclePlanner.currentlyReadingStatusId
                ReadingProgressManager.shared.setStatus(book: currentBook, statusId: statusId)
                savedTick += 1
                ToastCenter.shared.confirm(suggestion == .markRead ? "Marked as Read" : "Marked as Currently Reading")
            }
            Button("Keep Current Status", role: .cancel) {}
        } message: { suggestion in
            Text(suggestion == .markRead
                 ? "This read now has a finish date, but the book is still Currently Reading."
                 : "This read no longer has a finish date, but the book is marked Read.")
        }
    }

    private func readRow(_ read: HardcoverUserBookRead, waitingToSync: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(dateRangeText(for: read))
                .font(.subheadline.weight(.semibold))
            if let progress = progressText(for: read) {
                Text(progress)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if waitingToSync {
                Label("Waiting to sync", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption2)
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
        case let (start?, nil):
            // Did Not Finish leaves the read open on Hardcover. It is not finished, and not in progress either.
            return currentBook.statusId == ReadingStatus.didNotFinish.rawValue
                ? "Started \(start), not finished"
                : "Started \(start), in progress"
        case let (nil, end?): return "Finished \(end)"
        case (nil, nil): return "No dates recorded"
        }
    }

    private func progressText(for read: HardcoverUserBookRead) -> String? {
        if currentBook.isAudiobook, let seconds = read.progress_seconds, seconds > 0 {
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

    // MARK: - Changes

    private func save(_ input: HardcoverReadInput, for read: HardcoverUserBookRead) {
        SyncManager.shared.enqueueEditRead(bookId: book.id, readId: read.id, input: input)
        model.applyReadEdit(bookId: book.id, readId: read.id, input: input)

        let wasOpen = read.finished_at == nil
        let isOpenRead = wasOpen && (currentBook.openReadId == nil || currentBook.openReadId == read.id)
        if isOpenRead, input.progressPages != nil || input.progressSeconds != nil {
            libraryManager.updateBookProgressOptimistically(
                bookId: book.id,
                currentProgress: input.progressPages,
                progressSeconds: input.progressSeconds
            )
        }
        savedTick += 1
        ToastCenter.shared.confirm("Read updated", systemImage: "calendar")
        statusSuggestion = Self.suggestion(
            wasOpen: wasOpen,
            nowFinished: input.finishedAt != nil,
            isLatestRead: model.reads.first(where: { $0.id > 0 })?.id == read.id,
            statusId: currentBook.statusId
        )
    }

    private func addPastRead(_ input: HardcoverReadInput) {
        SyncManager.shared.enqueueAddPastRead(bookId: book.id, editionId: currentBook.editionId, input: input)
        Motion.withMotion { model.refreshQueuedOverlays(bookId: book.id) }
        savedTick += 1
        ToastCenter.shared.confirm("Past read added", systemImage: "calendar.badge.plus")
    }

    private func delete(_ read: HardcoverUserBookRead) {
        readPendingDelete = nil
        SyncManager.shared.enqueueDeleteRead(bookId: book.id, readId: read.id)
        Motion.withMotion { model.applyReadDeleted(bookId: book.id, readId: read.id) }
        savedTick += 1
        ToastCenter.shared.confirm("Read deleted", systemImage: "trash.fill")
    }

    /// Whether an edit left the status out of step with the reads, and which status to offer.
    static func statusSuggestionIsMarkRead(wasOpen: Bool, nowFinished: Bool, isLatestRead: Bool, statusId: Int?) -> Bool? {
        if wasOpen, nowFinished, statusId == ReadLifecyclePlanner.currentlyReadingStatusId {
            return true
        }
        if !wasOpen, !nowFinished, isLatestRead, statusId == ReadLifecyclePlanner.readStatusId {
            return false
        }
        return nil
    }

    private static func suggestion(wasOpen: Bool, nowFinished: Bool, isLatestRead: Bool, statusId: Int?) -> StatusSuggestion? {
        statusSuggestionIsMarkRead(wasOpen: wasOpen, nowFinished: nowFinished, isLatestRead: isLatestRead, statusId: statusId)
            .map { $0 ? .markRead : .markReading }
    }
}

// MARK: - Edit sheet

private struct ReadEditSheet: View {
    let read: HardcoverUserBookRead
    let isAudiobook: Bool
    /// Adding a past read rather than editing one. A past read needs a finish date.
    let isNew: Bool
    var onSave: (HardcoverReadInput) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var hasStart: Bool
    @State private var startDate: Date
    @State private var hasFinish: Bool
    @State private var finishDate: Date
    @State private var pagesText: String
    @State private var hours: Int
    @State private var minutes: Int

    init(read: HardcoverUserBookRead, isAudiobook: Bool, isNew: Bool, onSave: @escaping (HardcoverReadInput) -> Void) {
        self.read = read
        self.isAudiobook = isAudiobook
        self.isNew = isNew
        self.onSave = onSave
        let start = HardcoverDateFormat.date(from: read.started_at)
        let finish = HardcoverDateFormat.date(from: read.finished_at)
        _hasStart = State(initialValue: start != nil || isNew)
        _startDate = State(initialValue: start ?? .now)
        _hasFinish = State(initialValue: finish != nil || isNew)
        _finishDate = State(initialValue: finish ?? .now)
        _pagesText = State(initialValue: read.progress_pages.map(String.init) ?? "")
        let seconds = read.progress_seconds ?? 0
        _hours = State(initialValue: seconds / 3600)
        _minutes = State(initialValue: (seconds % 3600) / 60)
    }

    private var datesAreValid: Bool {
        if isNew && !hasFinish { return false }
        return !startsAfterFinish
    }

    /// Compares days only: the picker keeps a time of day that isn't shown.
    private var startsAfterFinish: Bool {
        hasStart && hasFinish && Calendar.current.compare(startDate, to: finishDate, toGranularity: .day) == .orderedDescending
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Started", isOn: $hasStart)
                    if hasStart {
                        DatePicker("Start date", selection: $startDate, in: ...Date.now, displayedComponents: .date)
                    }
                    if !isNew {
                        Toggle("Finished", isOn: $hasFinish)
                    }
                    if hasFinish {
                        DatePicker("Finish date", selection: $finishDate, in: ...Date.now, displayedComponents: .date)
                    }
                } header: {
                    Text("Dates")
                } footer: {
                    if startsAfterFinish {
                        Text("The start date must be on or before the finish date.")
                    } else if isNew {
                        Text("Records a read you finished before. Saved to Hardcover when you are online.")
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
            }
            .navigationTitle(isNew ? "Add Past Read" : "Edit Read")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(makeInput())
                        dismiss()
                    }
                    .disabled(!datesAreValid)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func makeInput() -> HardcoverReadInput {
        let pages = Int(pagesText.trimmingCharacters(in: .whitespaces))
        let seconds = hours * 3600 + minutes * 60

        var clearing: Set<HardcoverReadInput.Field> = []
        if !isNew {
            if !hasStart { clearing.insert(.startedAt) }
            if !hasFinish { clearing.insert(.finishedAt) }
            if pages == nil && !isAudiobook { clearing.insert(.progressPages) }
        }

        return HardcoverReadInput(
            startedAt: hasStart ? HardcoverDateFormat.string(from: startDate) : nil,
            finishedAt: hasFinish ? HardcoverDateFormat.string(from: finishDate) : nil,
            progressPages: isAudiobook ? nil : pages,
            progressSeconds: isAudiobook ? (seconds > 0 || !isNew ? seconds : nil) : nil,
            clearing: clearing
        )
    }
}

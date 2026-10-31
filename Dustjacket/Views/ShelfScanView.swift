import PhotosUI
import SwiftUI

/// Scan a bookstore shelf: Dustjacket reads the spines, flags books on the user's wishlist and Want to Read
/// with where they are, and ranks the rest by fit. Presented full screen from Search and from App Intents.
struct ShelfScanView: View {
    @State private var manager = ShelfScanManager()
    @State private var pickerItem: PhotosPickerItem?
    @State private var showCamera = false
    @State private var selectedItemID: UUID?
    @State private var foundTick = 0
    @AppStorage(ShelfScanManager.Detail.storageKey) private var detail: ShelfScanManager.Detail = .maximum
    @Environment(\.dismiss) private var dismiss

    private let status = IntelligenceStatus.shared
    private let watchList = WatchListStore.shared

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if manager.photo == nil {
                    startSections
                } else {
                    photoSection
                    progressSection
                    resultSections
                }
            }
            .listStyle(.insetGrouped)
            .onChange(of: selectedItemID) { _, id in
                guard let id else { return }
                withAnimation(Motion.standard) { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .navigationTitle("Scan a Shelf")
        .navigationBarTitleDisplayMode(.inline)
        .motionAnimation(value: manager.items.map(\.match?.bookId))
        .motionAnimation(value: manager.phase)
        .sensoryFeedback(.success, trigger: foundTick)
        .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") {
                    manager.cancel()
                    dismiss()
                }
            }
            if manager.photo != nil && !manager.phase.isWorking {
                ToolbarItem(placement: .primaryAction) {
                    Button("New Photo", systemImage: "camera") {
                        manager.reset()
                        selectedItemID = nil
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            ShelfCameraView { image in
                showCamera = false
                if let image { manager.start(image) }
            }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    manager.start(image)
                }
                pickerItem = nil
            }
        }
        .onChange(of: manager.phase) { _, phase in
            if phase == .finished, !manager.lookingForItems.isEmpty { foundTick += 1 }
        }
        .task {
            status.refresh()
            watchList.loadIfNeeded()
        }
        .onDisappear { manager.cancel() }
    }

    // MARK: - Start

    @ViewBuilder
    private var startSections: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("Photograph a shelf in a bookstore or library.")
                    .font(.headline)
                Text("Dustjacket finds books from your wishlist and Want to Read, shows where they are, and ranks the rest by how well they fit your reading.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)

            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button {
                    showCamera = true
                } label: {
                    Label("Take a Photo", systemImage: "camera")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
            }

            PhotosPicker(selection: $pickerItem, matching: .images) {
                Label("Choose a Photo", systemImage: "photo.on.rectangle")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
        }

        Section {
            Label("Fit two to four shelves in the photo. Each shelf is read at full resolution.", systemImage: "arrow.up.left.and.arrow.down.right")
            Label("Hold the phone level and avoid glare on shiny spines.", systemImage: "sun.max")
            Label("Spines read best in good light. Turn on the flash if it's dim.", systemImage: "bolt")
        } header: {
            Text("For Best Results")
        } footer: {
            if !status.imageInputAvailable {
                Text("Without Apple Intelligence, Dustjacket reads spines with text recognition only, which finds fewer books.")
            }
        }
        .font(.subheadline)

        Section {
            NavigationLink {
                WatchListView()
            } label: {
                LabeledContent {
                    Text(watchList.watches.isEmpty ? "None" : "\(watchList.watches.count)")
                } label: {
                    Label("Series and Authors to Spot", systemImage: "binoculars")
                }
            }
        } footer: {
            Text("Every scan also flags books from these, like American Girl or Star Trek.")
        }

        Section {
            Picker("Detail", selection: $detail) {
                ForEach(ShelfScanManager.Detail.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            AIQuotaNotice()
        } header: {
            Text("Detail")
        } footer: {
            Text(detail == .maximum
                 ? "Reads the photo shelf by shelf in sections at full resolution, so small spines and logos are legible. Uses up to \(ShelfTiling.defaultMaxTiles) Apple Intelligence requests per scan."
                 : "Reads the whole photo at once in a single Apple Intelligence request. Faster and lighter on your daily limit, but small spine text is harder to read.")
        }
    }

    // MARK: - Photo

    private var photoSection: some View {
        Section {
            if let photo = manager.photo {
                ShelfPhotoOverlay(photo: photo, items: manager.items, selectedItemID: $selectedItemID)
                    .listRowInsets(EdgeInsets())
            }
        } footer: {
            if manager.phase == .finished {
                footerText
            }
        }
    }

    @ViewBuilder
    private var footerText: some View {
        if manager.usedOCRFallback {
            Text("Read with on-device text recognition. Tap a highlighted book to jump to it.")
        } else {
            VStack(alignment: .leading, spacing: 4) {
                AIEngineFootnote(engine: manager.engine, subject: "Spines read")
                if let megapixels = manager.photoMegapixels, let tiles = manager.tilesRead {
                    Text(tiles > 1
                         ? "\(megapixels.formatted(.number.precision(.fractionLength(0)))) MP photo, read in \(tiles) full-resolution sections."
                         : "\(megapixels.formatted(.number.precision(.fractionLength(0)))) MP photo, read in one pass.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var progressSection: some View {
        switch manager.phase {
        case .matching(let done, let total):
            Section {
                CountedProgressView(title: manager.phase.title, completed: done, total: total, detail: "Checking Hardcover for each spine")
            }
        case .readingSections(let done, let total):
            Section {
                CountedProgressView(title: manager.phase.title, completed: done, total: total, detail: "Apple Intelligence, at full resolution")
            }
        case .preparing, .learningTaste, .findingText, .reading, .scoring:
            Section {
                WorkingRow(
                    title: manager.phase.title,
                    detail: manager.phase == .learningTaste ? TasteManager.shared.buildStep?.title : nil
                )
            }
        case .failed(let message):
            Section {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                Button("Try Another Photo") { manager.reset() }
            }
        case .idle, .finished:
            EmptyView()
        }
    }

    // MARK: - Results

    @ViewBuilder
    private var resultSections: some View {
        if !manager.sectionLabels.isEmpty {
            Section {
                Label(manager.sectionLabels.joined(separator: ", "), systemImage: "signpost.right")
                    .font(.subheadline)
            } header: {
                Text(manager.sectionLabels.count == 1 ? "Section" : "Sections")
            }
        }

        if !manager.lookingForItems.isEmpty {
            Section {
                ForEach(manager.lookingForItems) { item in
                    row(item)
                }
            } header: {
                Text("Looking For")
            } footer: {
                Text("Wishlist books show whether the copy looks like the edition you saved. Series and author finds marked \"Possibly\" are Apple Intelligence's judgment, so check the spine.")
            }
            .revealTransition()
        }

        if !manager.rankedPicks.isEmpty {
            Section("Top Picks for You") {
                ForEach(manager.rankedPicks) { item in
                    row(item)
                }
            }
            .revealTransition()
        }

        if !manager.unscoredItems.isEmpty {
            Section(manager.phase.isWorking ? "Found So Far" : "Also on the Shelf") {
                ForEach(manager.unscoredItems) { item in
                    row(item)
                }
            }
        }

        if !manager.alreadyYours.isEmpty {
            Section {
                DisclosureGroup("Already Yours (\(manager.alreadyYours.count))") {
                    ForEach(manager.alreadyYours) { item in
                        row(item)
                    }
                }
            }
        }

        if manager.phase == .finished, manager.remainingSearchCount > 0 {
            Section {
                Button {
                    manager.searchMore()
                } label: {
                    Label("Check \(min(manager.remainingSearchCount, ShelfScanManager.maxSearches)) More Books", systemImage: "magnifyingglass")
                }
            } footer: {
                Text("\(manager.remainingSearchCount) spines haven't been looked up yet. Dustjacket checks the likeliest picks first, about one book a second.")
            }
        }

        if manager.phase == .finished, !manager.unidentified.isEmpty {
            Section {
                DisclosureGroup("Couldn't Identify (\(manager.unidentified.count))") {
                    ForEach(manager.unidentified) { item in
                        NavigationLink {
                            SpineSearchView(initialQuery: item.guess.searchQuery)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.guess.title)
                                    .font(.subheadline)
                                Text(item.positionText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .id(item.id)
                    }
                }
            } footer: {
                Text("Tap one to search for it.")
            }
        }
    }

    @ViewBuilder
    private func row(_ item: ShelfItem) -> some View {
        Group {
            if let book = manager.book(for: item) {
                NavigationLink(value: book) {
                    ShelfItemRow(item: item, isSelected: selectedItemID == item.id)
                }
            } else {
                // A watch-list find not looked up yet: the spine reading and its place are still useful.
                ShelfItemRow(item: item, isSelected: selectedItemID == item.id)
            }
        }
        .id(item.id)
        .listRowBackground(selectedItemID == item.id ? Color.accentColor.opacity(0.12) : nil)
    }
}

// MARK: - Row

struct ShelfItemRow: View {
    let item: ShelfItem
    var isSelected = false

    var body: some View {
        HStack(spacing: 12) {
            BookCoverView(url: item.match?.coverURL, width: 40, height: 60, cornerRadius: 4)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.match?.title ?? item.guess.title)
                    .font(.system(.subheadline, design: .serif, weight: .semibold))
                    .lineLimit(2)
                if let authors = item.match?.authors, !authors.isEmpty {
                    Text(authors.joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Label(item.positionText, systemImage: "mappin.and.ellipse")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let lookingFor = item.lookingFor {
                    HStack(spacing: 6) {
                        Text(lookingFor.title)
                            .foregroundStyle(.pink)
                        if let detail = lookingFor.detail {
                            Text("· \(detail)")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption.weight(.semibold))
                }
            }
            Spacer(minLength: 0)
            if let verdict = item.verdict, verdict.relation == nil {
                VStack(alignment: .trailing, spacing: 2) {
                    TierBadge(tier: verdict.tier)
                    Text("\(verdict.score)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else if let relation = item.verdict?.relation {
                Text(relation.shortLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

extension LibraryRelation {
    var shortLabel: String {
        switch self {
        case .read: return "Read"
        case .didNotFinish: return "DNF"
        case .currentlyReading: return "Reading"
        case .ignored: return "Ignored"
        case .wantToRead: return "Want to Read"
        case .owned: return "Owned"
        }
    }
}

// MARK: - Photo with highlights

/// The shelf photo with a numbered outline on each identified book. Tapping one selects its row.
struct ShelfPhotoOverlay: View {
    let photo: UIImage
    let items: [ShelfItem]
    @Binding var selectedItemID: UUID?

    var body: some View {
        Image(uiImage: photo)
            .resizable()
            .aspectRatio(photo.size, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    ForEach(items.filter { $0.guess.box != nil && ($0.match != nil || $0.lookingFor != nil) }) { item in
                        if let box = item.guess.box {
                            highlight(item, frame: CGRect(
                                x: box.minX * geometry.size.width,
                                y: box.minY * geometry.size.height,
                                width: box.width * geometry.size.width,
                                height: box.height * geometry.size.height
                            ))
                        }
                    }
                }
            }
            .accessibilityLabel("Shelf photo with \(items.filter { $0.match != nil }.count) books found")
    }

    private func highlight(_ item: ShelfItem, frame: CGRect) -> some View {
        let color = tint(for: item)
        let selected = selectedItemID == item.id
        return RoundedRectangle(cornerRadius: 3)
            .strokeBorder(color, lineWidth: selected || item.lookingFor != nil ? 3 : 1.5)
            .background(color.opacity(selected ? 0.25 : 0.08), in: RoundedRectangle(cornerRadius: 3))
            .frame(width: max(frame.width, 14), height: max(frame.height, 14))
            .position(x: frame.midX, y: frame.midY)
            .contentShape(Rectangle())
            .onTapGesture { selectedItemID = item.id }
            .accessibilityHidden(true)
    }

    private func tint(for item: ShelfItem) -> Color {
        if item.lookingFor != nil { return .pink }
        if let verdict = item.verdict, verdict.relation == nil { return verdict.tier.color }
        return .white
    }
}

// MARK: - Camera

/// The system camera, for one shelf photo. `onFinish(nil)` when cancelled.
struct CameraPicker: UIViewControllerRepresentable {
    let onFinish: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onFinish: (UIImage?) -> Void

        init(onFinish: @escaping (UIImage?) -> Void) {
            self.onFinish = onFinish
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onFinish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onFinish(nil)
        }
    }
}

// MARK: - Manual search for an unreadable spine

struct SpineSearchView: View {
    @State private var query: String
    @State private var results: [HardcoverSearchResult] = []
    @State private var isSearching = false
    @State private var errorMessage: String?

    init(initialQuery: String) {
        _query = State(initialValue: initialQuery)
    }

    var body: some View {
        List {
            if isSearching && results.isEmpty {
                SkeletonBookRows(count: 4)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(results, id: \.id) { result in
                let book = Book(searchResult: result)
                NavigationLink(value: book) {
                    HStack(spacing: 12) {
                        BookCoverView(url: result.imageURL, width: 36, height: 54, cornerRadius: 4)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(result.title ?? "Untitled")
                                .font(.system(.subheadline, design: .serif, weight: .semibold))
                            Text(result.authorNames.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Find This Book")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
        .onSubmit(of: .search) { Task { await search() } }
        .task { await search() }
    }

    private func search() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSearching = true
        errorMessage = nil
        defer { isSearching = false }
        do {
            results = try await AppEnvironment.shared.hardcoverService.searchBooks(query: trimmed, page: 1, perPage: 10)
                .filter { $0.id != nil }
        } catch {
            errorMessage = "Search didn't work. \(error.localizedDescription)"
        }
    }
}

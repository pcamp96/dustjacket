import PhotosUI
import SwiftUI

/// Scan a bookstore shelf: Dustjacket reads the spines, flags books on the user's wishlist and Want to Read
/// with where they are, and lists the rest to tap. Presented full screen from Search and from App Intents.
///
/// With `.addToLibrary`, the user photographs their own shelf instead and adds the books to their copies,
/// each in the edition that matches its spine.
struct ShelfScanView: View {
    @State private var manager: ShelfScanManager
    @State private var pickerItem: PhotosPickerItem?
    @State private var photoLoad = PhotoLoad.none
    @State private var showCamera = false
    @State private var selectedItemID: UUID?
    @State private var foundTick = 0
    @State private var addedTick = 0
    @State private var editionItem: ShelfItem?
    @State private var rematchItem: ShelfItem?
    @State private var lookup: SpineLookup?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private enum PhotoLoad { case none, loading, failed }

    private let watchList = WatchListStore.shared

    init(purpose: ShelfScanManager.Purpose = .discover) {
        _manager = State(initialValue: ShelfScanManager(purpose: purpose))
    }

    private var isAdding: Bool { manager.purpose == .addToLibrary }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if !manager.isShowingScan {
                    startSections
                } else {
                    photoSection
                    progressSection
                    if isAdding {
                        addResultSections
                    } else {
                        resultSections
                    }
                }
            }
            .listStyle(.insetGrouped)
            .onChange(of: selectedItemID) { _, id in
                guard let id else { return }
                withAnimation(Motion.standard) { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .navigationTitle(isAdding ? "Add a Shelf" : "Scan a Shelf")
        .navigationBarTitleDisplayMode(.inline)
        .motionAnimation(value: manager.items.map(\.match?.bookId))
        .motionAnimation(value: manager.phase)
        .motionAnimation(value: manager.addedBookIds)
        .sensoryFeedback(.success, trigger: foundTick)
        .sensoryFeedback(.success, trigger: addedTick)
        .safeAreaInset(edge: .bottom) {
            if isAdding, manager.readyToAddCount > 0 {
                addButton
            }
        }
        .sheet(item: $editionItem) { item in
            if let bookId = item.match?.bookId {
                EditionPickerSheet(
                    bookId: bookId,
                    bookTitle: item.match?.title ?? item.guess.title,
                    purpose: .ownedCopy,
                    currentEditionId: manager.chosenEdition(for: bookId)?.id,
                    ownedEditionIds: Set(LibraryManager.shared.ownedEditions(for: bookId).map(\.editionId)),
                    wantedEditionIds: Set(LibraryManager.shared.wishedEditions(for: bookId).map(\.editionId)),
                    hardcoverService: AppEnvironment.shared.hardcoverService,
                    preferredFormat: ShelfEditionChooser.preferredFormat(for: item.guess.format),
                    onSelect: { manager.setEdition($0, forBookId: bookId) }
                )
            }
        }
        .sheet(item: $rematchItem) { item in
            NavigationStack {
                SpineSearchView(initialQuery: item.guess.searchQuery) { result in
                    manager.rematch(itemID: item.id, to: result)
                    rematchItem = nil
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { rematchItem = nil }
                    }
                }
            }
        }
        .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
        .navigationDestination(item: $lookup) { SpineLookupView(item: $0.item, manager: manager) }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") {
                    manager.leave()
                    dismiss()
                }
            }
            if manager.isShowingScan && !manager.phase.isWorking {
                ToolbarItem(placement: .primaryAction) {
                    Button("New Photo", systemImage: "camera") {
                        manager.leave()
                        selectedItemID = nil
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            ShelfCameraView { photo in
                showCamera = false
                if let photo { manager.start(photo.image, isOneShelf: photo.isOneShelf, takenAt: photo.takenAt) }
            }
        }
        // Ends when the screen closes, so a photo still downloading from iCloud can't start a scan nobody sees.
        .task(id: pickerItem) {
            guard let item = pickerItem else { return }
            photoLoad = .loading
            let data = try? await item.loadTransferable(type: Data.self)
            if Task.isCancelled { return }
            if let image = data.flatMap(UIImage.init(data:)) {
                photoLoad = .none
                manager.start(image)
            } else {
                photoLoad = .failed
            }
            pickerItem = nil
        }
        .onChange(of: manager.phase) { _, phase in
            if phase == .finished, !manager.lookingForItems.isEmpty { foundTick += 1 }
        }
        .task {
            watchList.loadIfNeeded()
            await manager.loadSavedScan()
        }
        .onChange(of: scenePhase) { _, scene in
            switch scene {
            case .background: manager.appDidEnterBackground()
            case .active: manager.appDidBecomeActive()
            default: break
            }
        }
        // Opening a book's page also hides this view, and the scan goes on behind it. Sign-out closes the scan.
        .onDisappear {
            if !AppRouter.shared.shelfScanRequested { manager.leave() }
        }
    }

    // MARK: - Start

    @ViewBuilder
    private var startSections: some View {
        switch photoLoad {
        case .none:
            EmptyView()
        case .loading:
            Section { WorkingRow(title: "Getting the photo…") }
        case .failed:
            Section {
                Label("That photo couldn't be opened. Check your connection if it's in iCloud, or choose another.", systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
            }
        }
        if let saved = manager.savedScan {
            Section {
                Button {
                    Task { await manager.openSavedScan() }
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(saved.isUnfinished ? "Continue Your Last Scan" : "Open Your Last Scan")
                            Text("\(saved.bookCount == 1 ? "1 book" : "\(saved.bookCount) books") found, \(saved.date.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                }
            } footer: {
                Text("Taking or choosing a new photo replaces it.")
            }
        }

        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text(isAdding ? "Photograph one of your bookshelves." : "Photograph a shelf in a bookstore or library.")
                    .font(.headline)
                Text(isAdding
                     ? "Dustjacket reads every spine, finds each book on Hardcover and picks the edition that matches it. You choose which ones to add to your copies."
                     : "Dustjacket finds books from your wishlist and Want to Read, and shows where they are. The other books are listed too. Tap one to look it up.")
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
            Label("Scan one shelf at a time, and fill the frame with it.", systemImage: "arrow.up.left.and.arrow.down.right")
            Label("Hold the phone level and avoid glare on shiny spines.", systemImage: "sun.max")
            Label("Spines read best in good light.", systemImage: "lightbulb")
        } header: {
            Text("For Best Results")
        }
        .font(.subheadline)

        if !isAdding {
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
            VStack(alignment: .leading, spacing: 4) {
                if let first = manager.firstResultSeconds {
                    Text("First books after \(seconds(first)), finished after \(seconds(manager.secondsWorked)).\(manager.photoMegapixels.map { " \(ShelfCamera.sizeLabel(megapixels: $0)) photo." } ?? "")")
                }
                Text("Read on your iPhone. Tap a highlighted book to jump to it.")
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                AIEngineFootnote(engine: manager.engine, subject: "Spines read")
                if let megapixels = manager.photoMegapixels, let tiles = manager.tilesRead {
                    Text(tiles > 1
                         ? "\(megapixels.formatted(.number.precision(.fractionLength(0)))) MP photo, read in \(tiles) sections in \(timeWorked)."
                         : "\(megapixels.formatted(.number.precision(.fractionLength(0)))) MP photo, read in one pass in \(timeWorked).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func seconds(_ value: Double) -> String {
        Duration.seconds(value).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated, fractionalPart: .show(length: 1)))
    }

    private var timeWorked: String {
        Duration.seconds(manager.secondsWorked).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
    }

    @ViewBuilder
    private var progressSection: some View {
        progressRow
        if manager.phase.isWorking, !manager.items.isEmpty {
            Section {
                Button("Stop and Keep These Books", systemImage: "stop.circle") { manager.stop() }
            }
        }
        if manager.phase == .finished, manager.booksMissingEditions > 0 {
            Section {
                Button("Find Missing Editions", systemImage: "books.vertical") { manager.findEditions() }
            } footer: {
                Text(manager.booksMissingEditions == 1
                     ? "One book needs an edition before you can add it."
                     : "\(manager.booksMissingEditions) books need an edition before you can add them.")
            }
        }
        if manager.phase == .finished, manager.unreadSectionCount > 0 {
            Section {
                Button("Keep Scanning", systemImage: "play.circle") { manager.keepScanning() }
            } footer: {
                Text(manager.unreadSectionCount == 1
                     ? "One section of the photo hasn't been fully read yet."
                     : "\(manager.unreadSectionCount) sections of the photo haven't been fully read yet.")
            }
        }
    }

    @ViewBuilder
    private var progressRow: some View {
        switch manager.phase {
        case .matching(let done, let total):
            Section {
                CountedProgressView(title: manager.phase.title, completed: done, total: total, detail: "Checking Hardcover for each spine")
            }
        case .pickingEditions(let done, let total):
            Section {
                CountedProgressView(title: manager.phase.title, completed: done, total: total, detail: "Picking the edition that matches each spine")
            }
        case .readingSections(let done, let total):
            Section {
                CountedProgressView(title: manager.phase.title, completed: done, total: total)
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
                Button("Try Another Photo") { manager.leave() }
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
                Text("Wishlist books show whether the copy looks like the edition you saved.")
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

        if manager.phase == .finished, !manager.otherShelves.isEmpty {
            Section("Read Another Shelf") {
                ForEach(manager.otherShelves, id: \.self) { row in
                    Button(ShelfPositionText.shelf(row: row, rowCount: manager.shelfCount), systemImage: "books.vertical") { manager.readShelf(row) }
                }
            }
        }

        ForEach(manager.otherItemsByShelf.filter { !$0.items.isEmpty }, id: \.row) { shelf in
            Section {
                ForEach(shelf.items) { item in
                    if item.match != nil {
                        row(item)
                    } else {
                        readRow(item)
                    }
                }
            } header: {
                Text("\(shelf.row.map { ShelfPositionText.shelf(row: $0, rowCount: manager.shelfCount) } ?? "On This Shelf") (\(shelf.items.count))")
            } footer: {
                Text("As read from the spines, so some letters may be wrong. Tap one to look it up on Hardcover.")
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

    }

    // MARK: - Adding a shelf

    @ViewBuilder
    private var addResultSections: some View {
        let candidates = manager.addCandidates
        if !candidates.isEmpty {
            Section {
                ForEach(candidates) { item in
                    addRow(item)
                }
            } header: {
                HStack {
                    Text("Books to Add (\(candidates.count))")
                    Spacer()
                    if !selectableBookIds.isEmpty {
                        Button(allSelected ? "Select None" : "Select All") { toggleAll() }
                            .font(.caption)
                            .textCase(nil)
                    }
                }
            } footer: {
                Text("Each book gets the edition that best matches its spine: the publisher printed on it, and whether it's a hardcover or paperback. Use the menu to change the edition, or fix a book that was read wrong.")
            }
        }

        if !manager.alreadyOwnedItems.isEmpty {
            Section {
                DisclosureGroup("Already in Your Copies (\(manager.alreadyOwnedItems.count))") {
                    ForEach(manager.alreadyOwnedItems) { item in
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
                    Label("Look Up \(min(manager.remainingSearchCount, ShelfScanManager.maxCatalogSearches)) More Spines", systemImage: "magnifyingglass")
                }
            }
        }

        if manager.phase == .finished, !manager.unidentified.isEmpty {
            Section {
                DisclosureGroup("Couldn't Identify (\(manager.unidentified.count))") {
                    ForEach(manager.unidentified) { item in
                        Button {
                            rematchItem = item
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.guess.title)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Text(item.positionText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .id(item.id)
                    }
                }
            } footer: {
                Text("Tap one to search for it and add it.")
            }
        }
    }

    private func addRow(_ item: ShelfItem) -> some View {
        let bookId = item.match?.bookId ?? 0
        return ShelfAddRow(
            item: item,
            pick: manager.editionPicks[bookId],
            isScanWorking: manager.phase.isWorking,
            isSelected: manager.selectedBookIds.contains(bookId),
            isAdded: manager.addedBookIds.contains(bookId),
            isHighlighted: selectedItemID == item.id,
            onToggle: {
                if manager.selectedBookIds.contains(bookId) {
                    manager.selectedBookIds.remove(bookId)
                } else {
                    manager.selectedBookIds.insert(bookId)
                }
            },
            onChangeEdition: { editionItem = item },
            onWrongBook: { rematchItem = item },
            onFindEditions: { manager.findEditions() }
        )
        .id(item.id)
        .listRowBackground(selectedItemID == item.id ? Color.accentColor.opacity(0.12) : nil)
    }

    /// Books that can be ticked: an edition is picked and they haven't been added yet.
    private var selectableBookIds: Set<Int> {
        Set(manager.addCandidates.compactMap(\.match?.bookId).filter {
            manager.chosenEdition(for: $0) != nil && !manager.addedBookIds.contains($0)
        })
    }

    private var allSelected: Bool {
        selectableBookIds.isSubset(of: manager.selectedBookIds)
    }

    private func toggleAll() {
        if allSelected {
            manager.selectedBookIds.subtract(selectableBookIds)
        } else {
            manager.selectedBookIds.formUnion(selectableBookIds)
        }
    }

    private var addButton: some View {
        let count = manager.readyToAddCount
        return Button {
            let added = manager.addSelected()
            addedTick += 1
            ToastCenter.shared.confirm(added == 1 ? "Added 1 book to your copies" : "Added \(added) books to your copies")
        } label: {
            Text(count == 1 ? "Add 1 Book to Your Copies" : "Add \(count) Books to Your Copies")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .padding(.horizontal)
        .padding(.bottom, 8)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// A spine that hasn't been looked up.
    private func readRow(_ item: ShelfItem) -> some View {
        Button {
            lookup = SpineLookup(item: item)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.guess.title)
                        .font(.system(.subheadline, design: .serif, weight: .semibold))
                        .lineLimit(2)
                    if let rest = item.guess.spineText?.components(separatedBy: "\n").dropFirst(), !rest.isEmpty {
                        Text(rest.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "magnifyingglass")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .tint(.primary)
        .accessibilityHint("Looks it up on Hardcover")
        .id(item.id)
        .listRowBackground(selectedItemID == item.id ? Color.accentColor.opacity(0.12) : nil)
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
            } else if let relation = item.relation ?? item.verdict?.relation {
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

// MARK: - Looking up one spine

/// The spine being looked up. Told apart by its id, so the page stays open while the list behind it changes.
private struct SpineLookup: Hashable {
    let item: ShelfItem

    static func == (lhs: SpineLookup, rhs: SpineLookup) -> Bool { lhs.item.id == rhs.item.id }
    func hash(into hasher: inout Hasher) { hasher.combine(item.id) }
}

/// Looks up a spine the user tapped, then shows the book, or a search to put right when nothing clearly matches.
struct SpineLookupView: View {
    let item: ShelfItem
    let manager: ShelfScanManager

    @State private var book: Book?
    @State private var isDone = false

    var body: some View {
        if let book {
            BookDetailView(book: book)
        } else if isDone {
            SpineSearchView(initialQuery: item.guess.searchQuery)
        } else {
            List { WorkingRow(title: "Looking it up…") }
                .navigationTitle(item.guess.title)
                .navigationBarTitleDisplayMode(.inline)
                .task {
                    // A failed request goes to the search, which says what went wrong.
                    book = try? await manager.lookUp(item)
                    isDone = true
                }
        }
    }
}

// MARK: - Manual search for an unreadable spine

struct SpineSearchView: View {
    @State private var query: String
    @State private var results: [HardcoverSearchResult] = []
    @State private var isSearching = false
    @State private var errorMessage: String?
    /// When set, tapping a result picks it (adding a shelf) instead of opening the book.
    private let onPick: ((HardcoverSearchResult) -> Void)?

    init(initialQuery: String, onPick: ((HardcoverSearchResult) -> Void)? = nil) {
        _query = State(initialValue: initialQuery)
        self.onPick = onPick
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
                if let onPick {
                    Button {
                        onPick(result)
                    } label: {
                        resultLabel(result)
                    }
                    .tint(.primary)
                } else {
                    NavigationLink(value: Book(searchResult: result)) {
                        resultLabel(result)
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

    private func resultLabel(_ result: HardcoverSearchResult) -> some View {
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

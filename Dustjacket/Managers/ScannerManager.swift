import AudioToolbox
import Foundation
import SwiftUI

/// One edition added during a batch scan. Undo removes it again.
struct BatchScanItem: Identifiable, Equatable {
    let id: UUID
    let edition: Edition
    let title: String
    let coverURL: String?
}

@MainActor
final class ScannerManager: ObservableObject {
    @Published var scanState: ScanState = .scanning
    @Published var foundBook: Book?
    @Published var foundEdition: Edition?
    @Published var missingImportDraft: MissingEditionDraft?
    @Published var pendingImport: PendingEditionImportStatus?
    @Published var lastScannedISBN: String?
    @Published var errorMessage: String?
    @Published var isLookingUp = false
    @Published private(set) var scannerSessionID = UUID()

    /// Batch mode adds each scanned owned edition to `batchItems` and keeps scanning, instead of showing a result sheet.
    @Published var isBatchMode = false
    @Published private(set) var batchItems: [BatchScanItem] = []
    /// Bumps on every batch add, so the view can play haptic feedback.
    @Published private(set) var batchTick = 0
    /// A short note shown after a batch scan, such as "Already in your copies".
    @Published private(set) var batchNote: String?

    private let editionImportManager = EditionImportManager.shared
    private let duplicateCooldown: TimeInterval = 1.5
    private var recentAttempts: [String: Date] = [:]
    private var lookupTask: Task<Void, Never>?
    private var activeLookupID = UUID()

    init(hardcoverService _: HardcoverServiceProtocol) {}

    deinit {
        lookupTask?.cancel()
    }

    // MARK: - Tier 1: Barcode

    func handleBarcodeDetected(_ barcode: String) {
        guard let isbn = ISBNLookupService.normalizedISBN(from: barcode) else {
            return
        }

        submitLookup(for: isbn)
    }

    // MARK: - Tier 2: ISBN in text

    func handleTextDetected(_ text: String) {
        guard ISBNLookupService.likelyContainsISBN(text) else { return }
        guard let isbn = ISBNLookupService.extractISBN(from: text) else {
            return
        }

        submitLookup(for: isbn)
    }

    // MARK: - ISBN Lookup

    private func submitLookup(for isbn: String) {
        guard scanState == .scanning, !isLookingUp else { return }
        guard shouldAttemptLookup(for: isbn) else { return }

        lookupISBN(isbn)
    }

    private func lookupISBN(_ isbn: String) {
        lookupTask?.cancel()

        let lookupID = UUID()
        activeLookupID = lookupID
        isLookingUp = true
        errorMessage = nil
        batchNote = nil
        scanState = .lookingUp
        lastScannedISBN = isbn

        lookupTask = Task { [editionImportManager] in
            do {
                let outcome = try await editionImportManager.lookupISBN(isbn, source: .scanner)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    finishLookup(lookupID: lookupID, outcome: outcome)
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    finishLookupError(lookupID: lookupID, error: error)
                }
            }
        }
    }

    // MARK: - Reset

    func resumeScanning() {
        lookupTask?.cancel()
        activeLookupID = UUID()
        scanState = .scanning
        foundBook = nil
        foundEdition = nil
        missingImportDraft = nil
        pendingImport = nil
        errorMessage = nil
        isLookingUp = false
        scannerSessionID = UUID()
    }

    func reset() {
        recentAttempts = [:]
        lastScannedISBN = nil
        resumeScanning()
    }

    private func finishLookup(lookupID: UUID, outcome: ISBNLookupOutcome) {
        guard lookupID == activeLookupID else { return }

        isLookingUp = false
        apply(outcome)
    }

    private func finishLookupError(lookupID: UUID, error: Error) {
        guard lookupID == activeLookupID else { return }

        isLookingUp = false
        scanState = .scanning
        errorMessage = "Couldn’t look up this ISBN right now. Try again."
        scannerSessionID = UUID()
    }

    func submitMissingEditionImport() async {
        guard let missingImportDraft else { return }

        do {
            let outcome = try await editionImportManager.submitImport(missingImportDraft)
            apply(outcome)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshPendingImport() async {
        guard let pendingImport,
              let outcome = await editionImportManager.checkPendingImport(pendingImport.isbn) else {
            return
        }

        apply(outcome)
    }

    /// Applies a lookup result. Single-scan mode shows it as a sheet. Batch mode records owned editions to the tray.
    func apply(_ outcome: ISBNLookupOutcome) {
        errorMessage = nil

        switch outcome {
        case .found(let edition):
            if isBatchMode {
                addToBatch(edition)
                return
            }
            foundEdition = edition
            foundBook = Book(from: edition)
            missingImportDraft = nil
            pendingImport = nil
            scanState = .found

        case .missing(let draft):
            foundBook = nil
            foundEdition = nil
            missingImportDraft = draft
            pendingImport = nil
            scanState = .missingImport

        case .pending(let pending):
            foundBook = nil
            foundEdition = nil
            missingImportDraft = nil
            pendingImport = pending
            scanState = .pendingImport
        }
    }

    // MARK: - Batch

    func setBatchMode(_ enabled: Bool) {
        isBatchMode = enabled
        batchNote = nil
        if !enabled {
            batchItems = []
        }
    }

    /// Adds one edition as owned, unless it already is. Keeps scanning either way.
    private func addToBatch(_ edition: Edition) {
        let library = LibraryManager.shared
        if library.isEditionOwned(bookId: edition.bookId, editionId: edition.id) {
            batchNote = "Already in your copies: \(edition.displayTitle)"
            settleToScanning()
            return
        }

        library.setEditionOwned(EditionListEntry(edition: edition), owned: true, book: Book(from: edition))
        batchItems.insert(
            BatchScanItem(id: UUID(), edition: edition, title: edition.displayTitle, coverURL: edition.coverURL),
            at: 0
        )
        batchNote = nil
        batchTick += 1
        AudioServicesPlaySystemSound(1057)
        settleToScanning()
    }

    /// Returns to scanning without restarting the camera, so batch mode keeps the viewfinder running.
    private func settleToScanning() {
        activeLookupID = UUID()
        scanState = .scanning
        isLookingUp = false
        errorMessage = nil
        foundBook = nil
        foundEdition = nil
        missingImportDraft = nil
        pendingImport = nil
    }

    /// Removes a batch add from the library. A queued add is cancelled instead of sent.
    func undoBatchItem(_ id: UUID) {
        guard let item = batchItems.first(where: { $0.id == id }) else { return }
        LibraryManager.shared.setEditionOwned(EditionListEntry(edition: item.edition), owned: false)
        batchItems.removeAll { $0.id == id }
    }

    private func shouldAttemptLookup(for isbn: String) -> Bool {
        pruneRecentAttempts()

        if let lastAttempt = recentAttempts[isbn],
           Date().timeIntervalSince(lastAttempt) < duplicateCooldown {
            return false
        }

        recentAttempts[isbn] = Date()
        return true
    }

    private func pruneRecentAttempts() {
        let cutoff = Date().addingTimeInterval(-duplicateCooldown)
        recentAttempts = recentAttempts.filter { $0.value >= cutoff }
    }
}

// MARK: - Scan State

enum ScanState: Equatable {
    case scanning
    case lookingUp
    case found
    case missingImport
    case pendingImport
}

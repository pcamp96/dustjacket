import SwiftUI
import VisionKit

/// Full-screen barcode scanner, opened from Search. Single scans open a result sheet. Batch mode adds each
/// owned edition to a tray that can be undone one item at a time.
struct ScannerView: View {
    @StateObject private var manager: ScannerManager
    @State private var importSheetDraft: MissingEditionDraft?
    /// Nil until the user has answered the camera request.
    @State private var hasCameraAccess: Bool?
    @Environment(\.dismiss) private var dismiss
    let hardcoverService: HardcoverServiceProtocol

    init(hardcoverService: HardcoverServiceProtocol) {
        self.hardcoverService = hardcoverService
        _manager = StateObject(wrappedValue: ScannerManager(hardcoverService: hardcoverService))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            scannerSurface
                .ignoresSafeArea()

            if manager.scanState == .lookingUp {
                lookingUpCapsule
                    .revealTransition(edge: .bottom)
            }

            if manager.scanState == .missingImport {
                missingImportCard
                    .revealTransition(edge: .bottom)
            }

            if manager.scanState == .pendingImport {
                pendingImportCard
                    .revealTransition(edge: .bottom)
            }

            if let message = manager.batchNote ?? manager.errorMessage, manager.scanState == .scanning {
                Label(message, systemImage: manager.errorMessage != nil ? "exclamationmark.triangle.fill" : "info.circle")
                    .font(.caption)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: Capsule())
                    .padding(.bottom, manager.isBatchMode ? 200 : 24)
                    .id(message)
                    .revealTransition(edge: .bottom)
            }

            if manager.isBatchMode {
                batchTray
                    .revealTransition(edge: .bottom)
            }
        }
        .task { hasCameraAccess = await CameraAccess.request() }
        .navigationTitle("Scan")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { dismiss() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    manager.setBatchMode(!manager.isBatchMode)
                } label: {
                    Label(
                        manager.isBatchMode ? "Batch On" : "Batch",
                        systemImage: "square.stack.3d.up.fill"
                    )
                    .symbolEffect(.bounce, value: manager.isBatchMode)
                }
                .tint(manager.isBatchMode ? .orange : nil)
                .accessibilityHint("Adds each scanned owned edition to a tray")
            }
        }
        .sheet(isPresented: resultSheetBinding) {
            if let edition = manager.foundEdition {
                NavigationStack {
                    ScanResultView(edition: edition) {
                        manager.resumeScanning()
                    }
                    .navigationTitle("Scanned Edition")
                    .navigationBarTitleDisplayMode(.inline)
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
        .sheet(item: $importSheetDraft) { draft in
            EditionImportSheet(initialDraft: draft) { outcome in
                manager.apply(outcome)
            }
        }
        .sensoryFeedback(.success, trigger: manager.batchTick)
        .sensoryFeedback(.error, trigger: manager.errorMessage) { _, new in new != nil }
        .sensoryFeedback(.impact(weight: .light), trigger: manager.scanState) { _, new in new == .lookingUp }
        .motionAnimation(.snappy, value: manager.scanState)
        .motionAnimation(.snappy, value: manager.batchItems.count)
        .motionAnimation(.snappy, value: manager.isBatchMode)
        .motionAnimation(.snappy, value: manager.batchNote ?? manager.errorMessage)
        .toastHost()
    }

    private var resultSheetBinding: Binding<Bool> {
        Binding(
            get: { manager.scanState == .found && manager.foundEdition != nil },
            set: { presented in
                if !presented { manager.resumeScanning() }
            }
        )
    }

    // MARK: - Overlays

    private var lookingUpCapsule: some View {
        Label {
            Text("Looking up \(manager.lastScannedISBN ?? "book")")
        } icon: {
            ProgressView()
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: Capsule())
        .padding(.bottom, 40)
    }

    private var missingImportCard: some View {
        overlayCard(
            systemImage: "square.and.arrow.down",
            title: "Edition Missing From Hardcover",
            message: "This ISBN isn’t on Hardcover yet. Import it first so Dustjacket can keep the book tied to a real edition."
        ) {
            if let isbn = manager.lastScannedISBN {
                Text(isbn)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Button("Import Missing Edition") {
                importSheetDraft = manager.missingImportDraft
            }
            .buttonStyle(.borderedProminent)
            Button("Scan Again") {
                manager.reset()
            }
            .buttonStyle(.bordered)
        }
    }

    private var pendingImportCard: some View {
        overlayCard(
            systemImage: "clock.arrow.circlepath",
            title: "Edition Import Pending",
            message: "Hardcover is still processing this ISBN. Dustjacket will keep checking for the finished edition."
        ) {
            if let pending = manager.pendingImport {
                Text(pending.isbn)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let lastError = pending.lastError, !lastError.isEmpty {
                    Text(lastError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
            }
            AsyncButton("Check Again", workingTitle: "Checking Hardcover…") {
                await manager.refreshPendingImport()
            }
            .buttonStyle(.borderedProminent)
            Button("Scan Again") {
                manager.reset()
            }
            .buttonStyle(.bordered)
        }
    }

    private func overlayCard<Content: View>(
        systemImage: String,
        title: String,
        message: String,
        @ViewBuilder actions: () -> Content
    ) -> some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title3.bold())
                .multilineTextAlignment(.center)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            actions()
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 20)
        .padding(.bottom, 40)
    }

    // MARK: - Batch tray

    private var batchTray: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label {
                    Text("\(manager.batchItems.count) added")
                        .contentTransition(.numericText(value: Double(manager.batchItems.count)))
                } icon: {
                    Image(systemName: "checkmark.circle")
                        .symbolEffect(.bounce, value: manager.batchItems.count)
                }
                .font(.headline)
                Spacer()
                Button("Done") {
                    manager.setBatchMode(false)
                }
                .fontWeight(.semibold)
            }

            if manager.batchItems.isEmpty {
                Text("Scan owned editions to add them here. Tap undo on any item to remove it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(manager.batchItems) { item in
                            batchCell(item)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    private func batchCell(_ item: BatchScanItem) -> some View {
        VStack(spacing: 6) {
            BookCoverView(url: item.coverURL, width: 56, height: 84, cornerRadius: 6)
                .overlay(alignment: .topTrailing) {
                    Button {
                        manager.undoBatchItem(item.id)
                    } label: {
                        Image(systemName: "arrow.uturn.backward.circle.fill")
                            .font(.title3)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .red)
                    }
                    .buttonStyle(.plain)
                    .offset(x: 10, y: -10)
                    .accessibilityLabel("Undo \(item.title)")
                }

            Text(item.title)
                .font(.caption2)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(width: 70)
        }
        .transition(.scale.combined(with: .opacity))
    }

    @ViewBuilder
    private var scannerSurface: some View {
        if hasCameraAccess == nil {
            Color.black
        } else if hasCameraAccess == false {
            CameraAccessOffView(description: "Allow camera access for Dustjacket in Settings, or search by ISBN instead.")
        } else if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
            DataScannerRepresentable(
                mode: manager.recognitionMode,
                onBarcodeDetected: { barcode in
                    Task { @MainActor in
                        manager.handleBarcodeDetected(barcode)
                    }
                },
                onTextDetected: { text in
                    Task { @MainActor in
                        manager.handleTextDetected(text)
                    }
                }
            )
            // Recognized data types are fixed when the scanner is created, so a mode change makes a new one.
            .id("\(manager.scannerSessionID)-\(manager.recognitionMode.rawValue)")
            .overlay {
                scannerOverlay
            }
            .onChange(of: manager.scannerSessionID, initial: true) {
                manager.startBarcodeCountdown()
            }
        } else {
            ContentUnavailableView(
                "Camera Not Available",
                systemImage: "camera.fill",
                description: Text("The camera can't scan barcodes right now. You can search by ISBN instead.")
            )
        }
    }

    private var scannerOverlay: some View {
        VStack(spacing: 16) {
            Spacer()

            RoundedRectangle(cornerRadius: 24)
                .strokeBorder(.white.opacity(0.8), lineWidth: 2)
                .frame(width: DataScannerRepresentable.frameSize.width, height: DataScannerRepresentable.frameSize.height)
                .overlay(alignment: .top) {
                    Text(manager.recognitionMode == .barcode ? "Point at the barcode" : "Fit the printed ISBN in the frame")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: Capsule())
                        .offset(y: -18)
                        .contentTransition(.opacity)
                }
                .allowsHitTesting(false)

            if manager.scanState == .scanning {
                Group {
                    if manager.recognitionMode == .barcode {
                        Button("No barcode? Read the ISBN", systemImage: "text.viewfinder") {
                            manager.readPrintedISBN()
                        }
                    } else {
                        Button("Back to Barcode", systemImage: "barcode.viewfinder") {
                            manager.useBarcodeOnly()
                        }
                    }
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.glass)
                .transition(.opacity)
            }

            Spacer()
        }
        .motionAnimation(.snappy, value: manager.recognitionMode)
    }
}

// MARK: - DataScanner UIKit Wrapper

struct DataScannerRepresentable: UIViewControllerRepresentable {
    /// The on-screen frame. In ISBN-text mode, only text inside it is read.
    static let frameSize = CGSize(width: 260, height: 180)

    var mode: ScanRecognitionMode = .barcode
    var onBarcodeDetected: (String) -> Void
    var onTextDetected: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        var types: Set<DataScannerViewController.RecognizedDataType> = [
            .barcode(symbologies: [.ean13, .ean8, .upce])
        ]
        if mode == .isbnText {
            types.insert(.text())
        }
        let scanner = DataScannerViewController(
            recognizedDataTypes: types,
            qualityLevel: .balanced,
            recognizesMultipleItems: true,
            isHighFrameRateTrackingEnabled: true,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {
        context.coordinator.updateCallbacks(
            onBarcodeDetected: onBarcodeDetected,
            onTextDetected: onTextDetected
        )

        // Text is read only inside the frame (with some slack), so the rest of the back cover is ignored. Set
        // here because the view has no size when it is created.
        if mode == .isbnText {
            let bounds = uiViewController.view.bounds
            if !bounds.isEmpty {
                let size = CGSize(width: Self.frameSize.width + 40, height: Self.frameSize.height + 40)
                uiViewController.regionOfInterest = CGRect(
                    x: bounds.midX - size.width / 2,
                    y: bounds.midY - size.height / 2,
                    width: size.width,
                    height: size.height
                )
            }
        }

        if !uiViewController.isScanning {
            do {
                try uiViewController.startScanning()
            } catch {
                assertionFailure("Failed to start scanner: \(error.localizedDescription)")
            }
        }
    }

    static func dismantleUIViewController(_ uiViewController: DataScannerViewController, coordinator: Coordinator) {
        uiViewController.stopScanning()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onBarcodeDetected: onBarcodeDetected, onTextDetected: onTextDetected)
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private var onBarcodeDetected: (String) -> Void
        private var onTextDetected: (String) -> Void
        private let duplicateCooldown: TimeInterval = 0.75
        private var recentEmissions: [String: Date] = [:]

        init(onBarcodeDetected: @escaping (String) -> Void, onTextDetected: @escaping (String) -> Void) {
            self.onBarcodeDetected = onBarcodeDetected
            self.onTextDetected = onTextDetected
        }

        func updateCallbacks(onBarcodeDetected: @escaping (String) -> Void, onTextDetected: @escaping (String) -> Void) {
            self.onBarcodeDetected = onBarcodeDetected
            self.onTextDetected = onTextDetected
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            process(addedItems)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            process(updatedItems)
        }

        private func process(_ items: [RecognizedItem]) {
            pruneRecentEmissions()

            for item in items {
                if case .barcode(let barcode) = item,
                   let value = barcode.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   shouldEmit(value) {
                    onBarcodeDetected(value)
                    return
                }
            }

            for item in items {
                if case .text(let text) = item {
                    let transcript = text.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !transcript.isEmpty,
                          ISBNLookupService.likelyContainsISBN(transcript),
                          shouldEmit(transcript) else {
                        continue
                    }

                    onTextDetected(transcript)
                    return
                }
            }
        }

        private func shouldEmit(_ payload: String) -> Bool {
            if let lastEmission = recentEmissions[payload],
               Date().timeIntervalSince(lastEmission) < duplicateCooldown {
                return false
            }

            recentEmissions[payload] = Date()
            return true
        }

        private func pruneRecentEmissions() {
            let cutoff = Date().addingTimeInterval(-duplicateCooldown)
            recentEmissions = recentEmissions.filter { $0.value >= cutoff }
        }
    }
}

import AVFoundation
import SwiftUI
import UIKit

/// A photo of a shelf, and how it was taken.
struct ShelfPhoto {
    let image: UIImage
    /// Taken with the guide, so only the part inside it counts.
    let isOneShelf: Bool
    let takenAt: ContinuousClock.Instant
}

/// The shelf-scan camera, with a guide to fit one shelf in. Shoots 48 MP stills where the iPhone can: spine text is
/// small, and only the part inside the guide is kept. Falls back to the system camera when the capture session can't be
/// set up.
struct ShelfCameraView: View {
    let onFinish: (ShelfPhoto?) -> Void

    @State private var camera = ShelfCamera()
    @State private var state: CameraState = .starting
    @State private var isCapturing = false
    @State private var captureTask: Task<Void, Never>?
    @State private var shutterTick = 0

    private enum CameraState: Equatable {
        case starting
        case ready
        case denied
        case fallback
    }

    var body: some View {
        Group {
            switch state {
            case .fallback:
                CameraPicker { image in onFinish(image.map { ShelfPhoto(image: $0, isOneShelf: false, takenAt: .now) }) }
                    .ignoresSafeArea()
            case .denied:
                deniedView
            case .starting, .ready:
                cameraView
            }
        }
        .task {
            switch await CameraAccess.request() {
            case false:
                state = .denied
            case true:
                state = await camera.configure() ? .ready : .fallback
                // Closed while setting up: never start a session nobody will stop.
                if state == .ready, !Task.isCancelled { camera.start() }
            }
        }
        .onDisappear { camera.stop() }
    }

    private var cameraView: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(camera: camera)
                .overlay { if state == .ready { ShelfGuideOverlay(isSideways: camera.isSideways) } }
                .ignoresSafeArea()
            VStack {
                HStack {
                    Button("Cancel") {
                        captureTask?.cancel()
                        onFinish(nil)
                    }
                        .buttonStyle(.glass)
                    Spacer()
                    if let label = camera.resolutionLabel {
                        Text(label)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: Capsule())
                            .accessibilityLabel("Photo size \(label)")
                    }
                }
                .padding()
                Spacer()
                Button {
                    capture()
                } label: {
                    ZStack {
                        Circle().strokeBorder(.white, lineWidth: 4).frame(width: 76, height: 76)
                        Circle().fill(.white).frame(width: 62, height: 62)
                        if isCapturing { ProgressView().tint(.black) }
                    }
                }
                .disabled(state != .ready || isCapturing)
                .accessibilityLabel("Take Photo")
                .padding(.bottom, 30)
            }
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: shutterTick)
    }

    private var deniedView: some View {
        CameraAccessOffView(
            description: "Allow camera access for Dustjacket in Settings, or choose a photo from your library instead.",
            onCancel: { onFinish(nil) }
        )
    }

    private func capture() {
        isCapturing = true
        shutterTick += 1
        let takenAt = ContinuousClock.now
        captureTask = Task {
            let image = await camera.capture()
            isCapturing = false
            // Cancelled while the photo was being processed.
            if Task.isCancelled { return }
            // A failed capture leaves the camera open to try again.
            if let image { onFinish(ShelfPhoto(image: image, isOneShelf: true, takenAt: takenAt)) }
        }
    }
}

// MARK: - Capture session

/// A still-photo capture session at maximum resolution. Session work runs on a private queue, as
/// AVFoundation requires; the UI reads `resolutionLabel` on the main actor.
@MainActor
@Observable
final class ShelfCamera {
    /// "48 MP", the size asked for, once the session is set up. The results show the size that arrived.
    private(set) var resolutionLabel: String?
    /// The phone is held sideways, so the shelf runs up the screen.
    private(set) var isSideways = false

    @ObservationIgnored private var angleObservation: NSKeyValueObservation?
    @ObservationIgnored private let worker = CaptureWorker()
    /// For the preview layer. Owned and configured by the worker on its queue.
    var session: AVCaptureSession { worker.session }
    @ObservationIgnored private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var device: AVCaptureDevice?
    @ObservationIgnored private weak var previewLayer: AVCaptureVideoPreviewLayer?

    /// Sets up the back camera and photo output at the largest supported size. False when it can't.
    func configure() async -> Bool {
        guard let result = await worker.configure() else { return false }
        device = result.device
        makeRotationCoordinatorIfReady()
        resolutionLabel = Self.sizeLabel(megapixels: Double(result.dimensions.width) * Double(result.dimensions.height) / 1_000_000)
        return true
    }

    /// "48 MP". Rounded down, as Apple does: 8064×6048 is 48.8 million pixels.
    static func sizeLabel(megapixels: Double) -> String { "\(Int(megapixels)) MP" }

    /// The still size to ask for: the largest, except 5712×4284. That one arrives as 24 MP only with deferred delivery
    /// (AVCapturePhotoOutput.h), which hands over a stand-in first and the photo later.
    nonisolated static func photoSize(from sizes: [CMVideoDimensions]) -> CMVideoDimensions? {
        func pixels(_ size: CMVideoDimensions) -> Int { Int(size.width) * Int(size.height) }
        return sizes.filter { max($0.width, $0.height) != 5_712 }.max { pixels($0) < pixels($1) }
    }

    /// Keeps photos level with the horizon whichever way the phone is held. Needs the preview layer.
    /// The preview usually appears before `configure()` finishes, so the coordinator is made by whichever of
    /// the two happens second.
    func attach(previewLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        makeRotationCoordinatorIfReady()
    }

    private func makeRotationCoordinatorIfReady() {
        guard rotationCoordinator == nil, let device, let previewLayer else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = coordinator
        previewLayer.connection?.videoRotationAngle = coordinator.videoRotationAngleForHorizonLevelPreview
        // The capture angle is a quarter turn off upright when the phone is on its side.
        angleObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] coordinator, _ in
            let isSideways = coordinator.videoRotationAngleForHorizonLevelCapture.truncatingRemainder(dividingBy: 180) == 0
            Task { @MainActor in self?.isSideways = isSideways }
        }
    }

    func start() { worker.start() }
    func stop() { worker.stop() }

    func capture() async -> UIImage? {
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        guard let data = await worker.capture(rotationAngle: angle) else { return nil }
        return UIImage(data: data)
    }
}

/// Owns the AVFoundation objects off the main actor. All access goes through `queue`.
private final class CaptureWorker: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    struct Configuration: @unchecked Sendable {
        let device: AVCaptureDevice
        let dimensions: CMVideoDimensions
    }

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.campanale.dustjacket.shelfcamera")
    private let output = AVCapturePhotoOutput()
    private var maxDimensions: CMVideoDimensions?
    private var pending: CheckedContinuation<Data?, Never>?

    func configure() async -> Configuration? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.configureOnQueue())
            }
        }
    }

    private func configureOnQueue() -> Configuration? {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        session.beginConfiguration()
        session.sessionPreset = .photo
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            return nil
        }
        session.addInput(input)
        session.addOutput(output)
        // Commit first: the preset and input settle the device's active format, which sets the sizes on offer.
        session.commitConfiguration()
        guard let size = ShelfCamera.photoSize(from: device.activeFormat.supportedMaxPhotoDimensions) else { return nil }
        output.maxPhotoDimensions = size
        output.maxPhotoQualityPrioritization = .balanced
        maxDimensions = size
        return Configuration(device: device, dimensions: size)
    }

    func start() {
        queue.async { if !self.session.isRunning { self.session.startRunning() } }
    }

    func stop() {
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    func capture(rotationAngle: CGFloat) async -> Data? {
        await withCheckedContinuation { continuation in
            queue.async {
                // capturePhoto raises an exception without a running session and an active video connection.
                guard self.pending == nil, self.session.isRunning,
                      let connection = self.output.connection(with: .video), connection.isEnabled, connection.isActive else {
                    continuation.resume(returning: nil)
                    return
                }
                self.pending = continuation
                if connection.isVideoRotationAngleSupported(rotationAngle) {
                    connection.videoRotationAngle = rotationAngle
                }
                let settings = AVCapturePhotoSettings()
                if let maxDimensions = self.maxDimensions { settings.maxPhotoDimensions = maxDimensions }
                // `.quality` can keep the user waiting for seconds.
                settings.photoQualityPrioritization = .balanced
                self.output.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let data = error == nil ? photo.fileDataRepresentation() : nil
        queue.async {
            self.pending?.resume(returning: data)
            self.pending = nil
        }
    }

    /// The last callback of every capture. Frees the shutter if no photo arrived (an interrupted session).
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        queue.async {
            self.pending?.resume(returning: nil)
            self.pending = nil
        }
    }
}

// MARK: - Guide

/// Dims everything but the strip the shelf should fill.
private struct ShelfGuideOverlay: View {
    let isSideways: Bool

    var body: some View {
        GeometryReader { geometry in
            // The preview shows the whole 3:4 photo, as wide as the screen allows.
            let width = min(geometry.size.width, geometry.size.height * 3 / 4)
            let frame = CGSize(width: width, height: width * 4 / 3)
            let strip = ShelfGuide.strip(onScreen: frame, isSideways: isSideways)
                .offsetBy(dx: (geometry.size.width - frame.width) / 2, dy: (geometry.size.height - frame.height) / 2)
            Path { path in
                path.addRect(CGRect(origin: .zero, size: geometry.size))
                path.addRect(strip)
            }
            .fill(.black.opacity(0.5), style: FillStyle(eoFill: true))
            Rectangle()
                .strokeBorder(.white.opacity(0.9), lineWidth: 2)
                .frame(width: strip.width, height: strip.height)
                .position(x: strip.midX, y: strip.midY)
            if !isSideways {
                Text("Fit one shelf in the frame")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .position(x: strip.midX, y: strip.minY - 22)
            }
        }
        .motionAnimation(value: isSideways)
        .allowsHitTesting(false)
    }
}

// MARK: - Preview

private struct CameraPreview: UIViewRepresentable {
    let camera: ShelfCamera

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = .resizeAspect
        camera.attach(previewLayer: view.previewLayer)
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        camera.attach(previewLayer: view.previewLayer)
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        // swiftlint:disable:next force_cast
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

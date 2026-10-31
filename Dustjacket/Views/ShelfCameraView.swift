import AVFoundation
import SwiftUI
import UIKit

/// The shelf-scan camera. Shoots stills at the sensor's largest size (48 MP on iPhones that have it), because
/// spine text is small and every pixel helps; the system picker stops at 12 MP. Falls back to the system
/// camera when the capture session can't be set up.
struct ShelfCameraView: View {
    let onFinish: (UIImage?) -> Void

    @State private var camera = ShelfCamera()
    @State private var state: CameraState = .starting
    @State private var isCapturing = false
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
                CameraPicker(onFinish: onFinish)
                    .ignoresSafeArea()
            case .denied:
                deniedView
            case .starting, .ready:
                cameraView
            }
        }
        .task {
            switch await ShelfCamera.requestAccess() {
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
                .ignoresSafeArea()
            VStack {
                HStack {
                    Button("Cancel") { onFinish(nil) }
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
        ContentUnavailableView {
            Label("Camera Access Is Off", systemImage: "camera.fill")
        } description: {
            Text("Allow camera access for Dustjacket in Settings, or choose a photo from your library instead.")
        } actions: {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Cancel") { onFinish(nil) }
        }
    }

    private func capture() {
        isCapturing = true
        shutterTick += 1
        Task {
            let image = await camera.capture()
            isCapturing = false
            // A failed capture leaves the camera open to try again.
            if let image { onFinish(image) }
        }
    }
}

// MARK: - Capture session

/// A still-photo capture session at maximum resolution. Session work runs on a private queue, as
/// AVFoundation requires; the UI reads `resolutionLabel` on the main actor.
@MainActor
@Observable
final class ShelfCamera {
    /// "48 MP", once the session knows its largest photo size.
    private(set) var resolutionLabel: String?

    @ObservationIgnored private let worker = CaptureWorker()
    /// For the preview layer. Owned and configured by the worker on its queue.
    var session: AVCaptureSession { worker.session }
    @ObservationIgnored private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var device: AVCaptureDevice?
    @ObservationIgnored private weak var previewLayer: AVCaptureVideoPreviewLayer?

    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    /// Sets up the back camera and photo output at the largest supported size. False when it can't.
    func configure() async -> Bool {
        guard let result = await worker.configure() else { return false }
        device = result.device
        makeRotationCoordinatorIfReady()
        let megapixels = Double(result.dimensions.width) * Double(result.dimensions.height) / 1_000_000
        resolutionLabel = "\(Int(megapixels.rounded())) MP"
        return true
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
        // The largest still the sensor's format offers: 8064×6048 (48 MP) on iPhones with a 48 MP camera.
        let sizes = device.activeFormat.supportedMaxPhotoDimensions
        guard let largest = sizes.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) else {
            return nil
        }
        output.maxPhotoDimensions = largest
        output.maxPhotoQualityPrioritization = .quality
        maxDimensions = largest
        return Configuration(device: device, dimensions: largest)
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
                settings.photoQualityPrioritization = .quality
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

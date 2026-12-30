import AVFoundation
import SwiftUI
import UIKit

/// Camera permission for the barcode scanner and the shelf camera.
enum CameraAccess {
    /// Asks the first time, then returns the user's answer.
    static func request() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }
}

/// Shown in place of the camera when the user has turned access off.
struct CameraAccessOffView: View {
    let description: String
    var onCancel: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label("Camera Access Is Off", systemImage: "camera.fill")
        } description: {
            Text(description)
        } actions: {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            if let onCancel {
                Button("Cancel", action: onCancel)
            }
        }
    }
}

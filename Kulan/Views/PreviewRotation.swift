import AVFoundation
import ObjectiveC
import UIKit

/// Keeps a camera preview the right way up in whatever way the window is turned, with Apple's
/// `AVCaptureDevice.RotationCoordinator` (adaptive layout, 2026-11-17). On an iPad, or an iPhone
/// screen that turns with the app, a preview left at its default angle showed the picture on its
/// side.
///
/// An iPhone held upright gets 90 degrees, the angle the preview and the story camera's output
/// always had, so nothing changes there.
///
/// The host view calls `sync(in:)` from `didMoveToWindow` and `layoutSubviews` (a turn changes the
/// bounds). The capture side reads `captureAngle(for:)` from any thread: the angle the preview
/// shows, so a photo or clip comes out the way it looked on screen.
@MainActor
final class PreviewRotation {
    private weak var layer: AVCaptureVideoPreviewLayer?
    private var coordinator: AVCaptureDevice.RotationCoordinator?
    private var watch: NSKeyValueObservation?

    init(layer: AVCaptureVideoPreviewLayer) { self.layer = layer }

    /// Builds the coordinator once the layer is on screen and its session has a camera, and again
    /// when the camera changes (front / back).
    func sync(in view: UIView) {
        guard view.window != nil, let layer, let session = layer.session else { return }
        let device = session.inputs.lazy
            .compactMap { $0 as? AVCaptureDeviceInput }
            .first { $0.device.hasMediaType(.video) }?.device
        guard let device else { return }
        if let coordinator, coordinator.device === device {
            apply(coordinator.videoRotationAngleForHorizonLevelPreview)
            return
        }
        let c = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        coordinator = c
        watch = c.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] c, _ in
            let angle = c.videoRotationAngleForHorizonLevelPreview
            Task { @MainActor in self?.apply(angle) }
        }
        apply(c.videoRotationAngleForHorizonLevelPreview)
    }

    private func apply(_ angle: CGFloat) {
        guard let layer, let conn = layer.connection, conn.isVideoRotationAngleSupported(angle) else { return }
        if conn.videoRotationAngle != angle { conn.videoRotationAngle = angle }
        if let session = layer.session {
            objc_setAssociatedObject(session, &Self.angleKey, NSNumber(value: Double(angle)),
                                     .OBJC_ASSOCIATION_RETAIN)
        }
    }

    nonisolated(unsafe) private static var angleKey: UInt8 = 0

    /// The angle a capture from `session` should use: the one its preview shows, 90 (upright
    /// portrait, the old fixed value) before any preview has answered.
    nonisolated static func captureAngle(for session: AVCaptureSession) -> CGFloat {
        guard let n = objc_getAssociatedObject(session, &angleKey) as? NSNumber else { return 90 }
        return CGFloat(n.doubleValue)
    }
}

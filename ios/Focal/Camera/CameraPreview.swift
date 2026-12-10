import SwiftUI
import AVFoundation

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

/// The live viewfinder: the capture session's own preview layer (no extra frame copy).
/// Tap = focus/expose there, long press = AE/AF lock, pinch = zoom. Gestures are UIKit ones because
/// SwiftUI only reports a tap's location from iOS 16.
struct CameraPreview: UIViewRepresentable {
    let camera: CameraController
    var onTap: (CGPoint, CGPoint) -> Void          // (point in the view, point in device space)
    var onLongPress: (CGPoint, CGPoint) -> Void
    var onPinch: (CGFloat, UIGestureRecognizer.State) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PreviewUIView {
        let v = PreviewUIView()
        v.backgroundColor = .black
        v.previewLayer.session = camera.session
        v.previewLayer.videoGravity = .resizeAspect      // show exactly the framing that is sent
        camera.previewLayer = v.previewLayer
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:)))
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.6
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinch(_:)))
        tap.require(toFail: hold)
        v.addGestureRecognizer(tap)
        v.addGestureRecognizer(hold)
        v.addGestureRecognizer(pinch)
        return v
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject {
        var parent: CameraPreview
        init(_ parent: CameraPreview) { self.parent = parent }

        private func points(_ g: UIGestureRecognizer) -> (CGPoint, CGPoint)? {
            guard let v = g.view as? PreviewUIView else { return nil }
            let p = g.location(in: v)
            return (p, v.previewLayer.captureDevicePointConverted(fromLayerPoint: p))
        }

        @objc func tap(_ g: UITapGestureRecognizer) {
            if let r = points(g) { parent.onTap(r.0, r.1) }
        }

        @objc func hold(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let r = points(g) else { return }
            parent.onLongPress(r.0, r.1)
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            parent.onPinch(g.scale, g.state)
        }
    }
}

import SwiftUI
import AVFoundation

/// Reads the QR code the PC app shows. Only accepts links Focal can use (http/https with a host).
final class QRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "focal.qr")
    private var preview: AVCaptureVideoPreviewLayer?
    private var done = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let pl = AVCaptureVideoPreviewLayer(session: session)
        pl.videoGravity = .resizeAspectFill
        view.layer.addSublayer(pl)
        preview = pl
        queue.async { [weak self] in self?.setup() }
    }

    private func setup() {
        session.beginConfiguration()
        if let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
           let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) {
            session.addInput(input)
            let out = AVCaptureMetadataOutput()
            if session.canAddOutput(out) {
                session.addOutput(out)
                out.setMetadataObjectsDelegate(self, queue: .main)
                out.metadataObjectTypes = [.qr]
            }
        }
        session.commitConfiguration()
        session.startRunning()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
        if let c = preview?.connection, c.isVideoOrientationSupported,
           let io = view.window?.windowScene?.interfaceOrientation,
           let o = AVCaptureVideoOrientation(rawValue: io.rawValue) {
            c.videoOrientation = o
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        queue.async { [session] in session.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !done,
              let s = (metadataObjects.first as? AVMetadataMachineReadableCodeObject)?.stringValue,
              PCLink(s) != nil else { return }
        done = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onCode?(s)
    }
}

struct QRScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerController {
        let vc = QRScannerController()
        vc.onCode = onCode
        return vc
    }

    func updateUIViewController(_ vc: QRScannerController, context: Context) {}
}

/// Full-screen scanner with a glass frame and caption.
struct ScannerScreen: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ZStack {
            QRScannerView { code in model.scanned(code) }
                .ignoresSafeArea()

            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .strokeBorder(Color.white.opacity(0.85), lineWidth: 3)
                .frame(width: 250, height: 250)
                .shadow(color: .black.opacity(0.4), radius: 12)

            VStack {
                HStack {
                    Spacer()
                    GlassIconButton(systemName: "xmark", size: 44) { model.showScanner = false }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                Spacer()
                VStack(spacing: 6) {
                    Text("Scan the code in Focal")
                        .font(.headline)
                    Text("Open Focal on your PC. The QR code is in its window.")
                        .font(.footnote)
                        .foregroundStyle(Theme.dim)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
                .glassSurface(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .padding(.horizontal, 24)
                .padding(.bottom, 30)
            }
        }
        .preferredColorScheme(.dark)
    }
}

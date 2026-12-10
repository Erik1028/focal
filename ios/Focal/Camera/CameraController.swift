import AVFoundation
import UIKit

enum Quality: String, CaseIterable, Identifiable {
    case p720_30, p1080_30, p720_60, p1080_60

    var id: String { rawValue }
    var width: Int32 { (self == .p720_30 || self == .p720_60) ? 1280 : 1920 }
    var height: Int32 { (self == .p720_30 || self == .p720_60) ? 720 : 1080 }
    var fps: Int { (self == .p720_60 || self == .p1080_60) ? 60 : 30 }

    /// Bitrate ceiling. Discord re-encodes a shared window anyway, so more rarely shows.
    var kbps: Int {
        switch self {
        case .p720_30: return 3000
        case .p1080_30: return 6000
        case .p720_60: return 5000
        case .p1080_60: return 9000
        }
    }

    var label: String {
        switch self {
        case .p720_30: return "720p · 30 fps"
        case .p1080_30: return "1080p · 30 fps"
        case .p720_60: return "720p · 60 fps"
        case .p1080_60: return "1080p · 60 fps"
        }
    }
}

struct LensChip: Identifiable, Equatable {
    let id: String
    let label: String
    let display: CGFloat        // user-facing zoom (1 = the main wide lens)
}

struct CameraState: Equatable {
    var running = false
    var interrupted = false
    var position: AVCaptureDevice.Position = .back
    var lenses: [LensChip] = []
    var zoom: CGFloat = 1
    var minZoom: CGFloat = 1
    var maxZoom: CGFloat = 10
    var torchAvailable = false
    var torchOn = false
    var locked = false
    var bias: Float = 0
    var minBias: Float = -2
    var maxBias: Float = 2
    var active: Quality = .p720_30
    var available: [Quality] = [.p720_30]
}

/// Owns the AVCaptureSession. Frames go straight to WebRTC (onFrame); the preview layer shares the
/// session, so the picture on the phone costs no extra copy. On the back camera it opens the VIRTUAL
/// multi-camera device, so zooming crosses ultra-wide / wide / tele optically and seamlessly —
/// the thing Safari's getUserMedia could never do.
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    var onFrame: ((CVPixelBuffer, Int64) -> Void)?
    var onState: ((CameraState) -> Void)?             // delivered on the main queue
    weak var previewLayer: AVCaptureVideoPreviewLayer?

    private let sessionQueue = DispatchQueue(label: "focal.camera.session")
    private let outputQueue = DispatchQueue(label: "focal.camera.frames", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private var device: AVCaptureDevice?
    private var state = CameraState()
    private var wideFactor: CGFloat = 1                // device zoom factor that equals the "1x" lens
    private var orientation: AVCaptureVideoOrientation = .portrait
    private var observers: [NSObjectProtocol] = []

    override init() {
        super.init()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: outputQueue)

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session,
                                        queue: nil) { [weak self] _ in
            self?.sessionQueue.async { self?.state.interrupted = true; self?.publish() }
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session,
                                        queue: nil) { [weak self] _ in
            self?.sessionQueue.async { self?.state.interrupted = false; self?.publish() }
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session,
                                        queue: nil) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.asyncAfter(deadline: .now() + 0.5) {
                if self.state.running && !self.session.isRunning { self.session.startRunning() }
            }
        })
        observers.append(nc.addObserver(forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil,
                                        queue: nil) { [weak self] note in
            guard let self, let dev = note.object as? AVCaptureDevice else { return }
            self.sessionQueue.async {
                // the scene changed after a tap-to-focus: go back to centre, continuous
                guard dev == self.device, !self.state.locked else { return }
                self.applyFocus(CGPoint(x: 0.5, y: 0.5), lock: false, monitor: false)
            }
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: lifecycle

    func start(position: AVCaptureDevice.Position, quality: Quality) {
        sessionQueue.async {
            self.configure(position: position, quality: quality)
            if !self.session.isRunning { self.session.startRunning() }
            self.state.running = self.session.isRunning
            self.publish()
        }
    }

    func stop() {
        sessionQueue.async {
            if let d = self.device, d.hasTorch, d.torchMode != .off, (try? d.lockForConfiguration()) != nil {
                d.torchMode = .off
                d.unlockForConfiguration()
            }
            if self.session.isRunning { self.session.stopRunning() }
            self.state.running = false
            self.state.torchOn = false
            self.publish()
        }
    }

    private func publish() {
        let s = state
        DispatchQueue.main.async { self.onState?(s) }
    }

    // MARK: configuration

    static func pickDevice(_ position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = position == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInWideAngleCamera, .builtInTrueDepthCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: position).devices
        for t in types {
            if let d = found.first(where: { $0.deviceType == t }) { return d }
        }
        return found.first
    }

    static func bestFormat(_ dev: AVCaptureDevice, _ q: Quality) -> AVCaptureDevice.Format? {
        let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let matches = dev.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard d.width == q.width, d.height == q.height else { return false }
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            guard sub == full || sub == video else { return false }
            return f.videoSupportedFrameRateRanges.contains {
                $0.maxFrameRate >= Double(q.fps) - 0.01 && $0.minFrameRate <= Double(q.fps) + 0.01
            }
        }
        return matches.first { CMFormatDescriptionGetMediaSubType($0.formatDescription) == full } ?? matches.first
    }

    private func configure(position: AVCaptureDevice.Position, quality: Quality) {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if session.outputs.isEmpty, session.canAddOutput(output) {
            session.addOutput(output)
        }
        let sameDevice = device?.position == position && input != nil
        if !sameDevice {
            if let input { session.removeInput(input) }
            input = nil
            device = nil
            guard let dev = Self.pickDevice(position),
                  let inp = try? AVCaptureDeviceInput(device: dev),
                  session.canAddInput(inp) else { return }
            session.addInput(inp)
            input = inp
            device = dev
        }
        guard let dev = device else { return }

        state.position = position
        state.available = Quality.allCases.filter { Self.bestFormat(dev, $0) != nil }
        if state.available.isEmpty { state.available = [.p720_30] }
        state.active = applyFormat(dev, quality)

        if !sameDevice {
            setupLenses(dev)
            if (try? dev.lockForConfiguration()) != nil {
                dev.videoZoomFactor = max(dev.minAvailableVideoZoomFactor, min(dev.maxAvailableVideoZoomFactor, wideFactor))
                if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                dev.isSubjectAreaChangeMonitoringEnabled = false
                dev.unlockForConfiguration()
            }
            state.zoom = 1
            state.locked = false
            state.bias = 0
            state.minBias = dev.minExposureTargetBias
            state.maxBias = dev.maxExposureTargetBias
            state.torchAvailable = dev.hasTorch
            state.torchOn = false
        }
        applyConnection()
    }

    /// Picks the closest real sensor format; falls back 60 -> 30 fps and 1080p -> 720p if needed.
    private func applyFormat(_ dev: AVCaptureDevice, _ q: Quality) -> Quality {
        var ladder: [Quality] = [q]
        if q.fps == 60 { ladder.append(q.height == 1080 ? .p1080_30 : .p720_30) }
        if q.height == 1080 { ladder.append(q.fps == 60 ? .p720_60 : .p720_30) }
        ladder.append(.p720_30)
        for cand in ladder {
            guard let f = Self.bestFormat(dev, cand) else { continue }
            do {
                try dev.lockForConfiguration()
                dev.activeFormat = f
                let d = CMTime(value: 1, timescale: CMTimeScale(cand.fps))
                dev.activeVideoMinFrameDuration = d
                dev.activeVideoMaxFrameDuration = d
                dev.unlockForConfiguration()
                return cand
            } catch {
                continue
            }
        }
        return state.active
    }

    private func setupLenses(_ dev: AVCaptureDevice) {
        var chips: [LensChip] = []
        wideFactor = 1
        if dev.isVirtualDevice {
            let switches = dev.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
            let kinds = dev.constituentDevices.map { $0.deviceType }
            let hasUltraWide = kinds.contains(.builtInUltraWideCamera)
            let hasTele = kinds.contains(.builtInTelephotoCamera)
            if hasUltraWide, let first = switches.first { wideFactor = first }
            if hasUltraWide { chips.append(LensChip(id: "uw", label: "0.5", display: 1 / wideFactor)) }
            chips.append(LensChip(id: "w", label: "1", display: 1))
            if hasTele, let last = switches.last {
                let d = last / wideFactor
                chips.append(LensChip(id: "t", label: Self.fmt(d), display: d))
            }
        }
        state.lenses = chips
        state.minZoom = dev.minAvailableVideoZoomFactor / wideFactor
        state.maxZoom = min(dev.maxAvailableVideoZoomFactor / wideFactor, 10)
    }

    static func fmt(_ v: CGFloat) -> String {
        abs(v - v.rounded()) < 0.05 ? String(Int(v.rounded())) : String(format: "%.1f", Double(v))
    }

    private func applyConnection() {
        guard let c = output.connection(with: .video) else { return }
        if c.isVideoOrientationSupported { c.videoOrientation = orientation }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = false                   // viewers see you the right way round
        }
        if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .off }   // lowest latency
    }

    // MARK: controls

    func setOrientation(_ o: AVCaptureVideoOrientation) {
        sessionQueue.async {
            self.orientation = o
            self.applyConnection()
        }
        if let c = previewLayer?.connection, c.isVideoOrientationSupported {
            c.videoOrientation = o
        }
    }

    func setZoom(_ display: CGFloat, ramp: Bool) {
        sessionQueue.async {
            guard let dev = self.device else { return }
            let lo = dev.minAvailableVideoZoomFactor
            let hi = min(dev.maxAvailableVideoZoomFactor, self.wideFactor * 10)
            let f = max(lo, min(hi, display * self.wideFactor))
            if (try? dev.lockForConfiguration()) != nil {
                if ramp {
                    dev.ramp(toVideoZoomFactor: f, withRate: 6)
                } else {
                    dev.cancelVideoZoomRamp()
                    dev.videoZoomFactor = f
                }
                dev.unlockForConfiguration()
            }
            self.state.zoom = f / self.wideFactor
            self.publish()
        }
    }

    func setTorch(_ on: Bool) {
        sessionQueue.async {
            guard let d = self.device, d.hasTorch, d.isTorchAvailable else { return }
            if (try? d.lockForConfiguration()) != nil {
                if on {
                    try? d.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
                } else {
                    d.torchMode = .off
                }
                d.unlockForConfiguration()
                self.state.torchOn = d.torchMode == .on
            }
            self.publish()
        }
    }

    /// Tap = focus + exposure on that point (follows the scene). Long press = lock AE/AF there.
    func focus(at devicePoint: CGPoint, lock: Bool) {
        sessionQueue.async {
            self.applyFocus(devicePoint, lock: lock, monitor: !lock)
            self.publish()
        }
    }

    func unlock() {
        sessionQueue.async {
            self.applyFocus(CGPoint(x: 0.5, y: 0.5), lock: false, monitor: false)
            self.publish()
        }
    }

    private func applyFocus(_ p: CGPoint, lock: Bool, monitor: Bool) {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = p }
        if lock, d.isFocusModeSupported(.autoFocus) {
            d.focusMode = .autoFocus                      // focuses once, then holds
        } else if d.isFocusModeSupported(.continuousAutoFocus) {
            d.focusMode = .continuousAutoFocus
        }
        if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = p }
        if lock, d.isExposureModeSupported(.autoExpose) {
            d.exposureMode = .autoExpose                  // meters once, then holds
        } else if d.isExposureModeSupported(.continuousAutoExposure) {
            d.exposureMode = .continuousAutoExposure
        }
        d.isSubjectAreaChangeMonitoringEnabled = monitor
        d.setExposureTargetBias(0, completionHandler: nil)
        d.unlockForConfiguration()
        state.locked = lock
        state.bias = 0
    }

    func setBias(_ value: Float) {
        sessionQueue.async {
            guard let d = self.device else { return }
            let v = max(d.minExposureTargetBias, min(d.maxExposureTargetBias, value))
            if (try? d.lockForConfiguration()) != nil {
                d.setExposureTargetBias(v, completionHandler: nil)
                d.unlockForConfiguration()
            }
            self.state.bias = v
            self.publish()
        }
    }

    // MARK: frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onFrame?(pb, Int64(CMTimeGetSeconds(t) * 1_000_000_000))
    }
}

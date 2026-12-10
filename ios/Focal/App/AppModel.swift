import SwiftUI
import AVFoundation
import UIKit

enum LinkPhase: Equatable {
    case idle
    case connecting
    case waiting            // relay open, no PC viewer yet
    case live
    case failed(String)
}

enum Health { case ok, warn, bad }

/// Launch arguments for the simulator checks in CI:
///   -focalDemo <scene>  renders a screen with fake state (no camera, no network) for screenshots
///   -focalTest <link>   streams a synthetic test pattern to a real Focal server (end-to-end test)
enum LaunchMode {
    case normal
    case demo(String)
    case test(String)

    static let current: LaunchMode = {
        let d = UserDefaults.standard
        if let s = d.string(forKey: "focalDemo") { return .demo(s) }
        if let s = d.string(forKey: "focalTest") { return .test(s) }
        return .normal
    }()

    var isSimulated: Bool {
        if case .normal = self { return false }
        return true
    }
}

/// Ties the camera, the WebRTC engine and the relay socket together. Main queue only.
final class AppModel: ObservableObject {
    @Published private(set) var link: PCLink?
    @Published private(set) var phase: LinkPhase = .idle
    @Published private(set) var running = false
    @Published var showScanner = false
    @Published private(set) var cam = CameraState()
    @Published private(set) var quality: Quality
    @Published private(set) var position: AVCaptureDevice.Position
    @Published var autoBitrate: Bool {
        didSet {
            UserDefaults.standard.set(autoBitrate, forKey: "autoBitrate")
            engine.configure(maxKbps: cam.active.kbps, fps: cam.active.fps, auto: autoBitrate)
        }
    }
    @Published private(set) var stats: StreamStats?
    @Published private(set) var health: Health = .ok
    @Published private(set) var viewers = 0
    @Published private(set) var dimmed = false
    @Published private(set) var thermal: ProcessInfo.ThermalState = .nominal
    @Published var toast: String?
    @Published var focusMark: CGPoint?
    @Published var showBias = false

    let camera = CameraController()
    let engine = StreamEngine()
    let mode = LaunchMode.current
    private let testPattern = TestPattern()
    private var signaling: Signaling?
    private var reconnect: DispatchWorkItem?
    private var statsTimer: Timer?
    private var toastWork: DispatchWorkItem?
    private var biasWork: DispatchWorkItem?
    private var savedBrightness: CGFloat?
    private var pinchStart: CGFloat = 1
    private var observers: [NSObjectProtocol] = []

    init() {
        let d = UserDefaults.standard
        quality = Quality(rawValue: d.string(forKey: "quality") ?? "") ?? .p720_30
        position = d.string(forKey: "position") == "front" ? .front : .back
        autoBitrate = d.object(forKey: "autoBitrate") as? Bool ?? true
        if let s = d.string(forKey: "link") { link = PCLink(s) }

        camera.onFrame = { [engine] pb, ns in engine.push(pb, ns) }
        camera.onState = { [weak self] s in self?.cameraChanged(s) }
        engine.send = { [weak self] m in self?.signaling?.send(m) }
        engine.onAggregate = { [weak self] c, ing in self?.aggregate(connected: c, connecting: ing) }

        UIDevice.current.isBatteryMonitoringEnabled = true
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        let nc = NotificationCenter.default
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.sendBattery()
            })
        }
        observers.append(nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil,
                                        queue: .main) { [weak self] _ in self?.thermalChanged() })
        observers.append(nc.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil,
                                        queue: .main) { [weak self] _ in self?.updateOrientation() })
        thermal = ProcessInfo.processInfo.thermalState

        switch mode {
        case .demo(let scene):
            DispatchQueue.main.async { self.applyDemo(scene) }
        case .test(let s):
            if let l = PCLink(s) {
                CertPins.clear(l.host)
                DispatchQueue.main.async { self.start(l) }
            }
        case .normal:
            // like the Safari page's autostart: a known PC reconnects on launch
            if let link {
                DispatchQueue.main.async { self.start(link) }
            }
        }
    }

    // MARK: start / stop

    func scanned(_ code: String) {
        showScanner = false
        guard let l = PCLink(code) else { return }
        CertPins.clear(l.host)                       // a fresh scan re-trusts that PC
        start(l)
    }

    func pasteLink() {
        guard let s = UIPasteboard.general.string, let l = PCLink(s) else {
            flash("The clipboard has no Focal link.")
            return
        }
        CertPins.clear(l.host)
        start(l)
    }

    func start(_ l: PCLink) {
        teardown()
        link = l
        UserDefaults.standard.set(l.raw, forKey: "link")
        if case .test = mode {
            begin(l)                                  // the test pattern needs no camera permission
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            begin(l)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async {
                    if ok { self.begin(l) } else { self.phase = .failed(Self.cameraDenied) }
                }
            }
        default:
            phase = .failed(Self.cameraDenied)
        }
    }

    private static let cameraDenied =
        "Camera access is off. Allow it in Settings for LiveContainer, then try again."

    private func begin(_ l: PCLink) {
        running = true
        phase = .connecting
        UIApplication.shared.isIdleTimerDisabled = true
        updateOrientation()
        if case .test = mode {
            cam = Self.demoCamera
            testPattern.start(width: 1280, height: 720, fps: 30) { [engine] pb, ns in engine.push(pb, ns) }
            engine.configure(maxKbps: Quality.p720_30.kbps, fps: 30, auto: autoBitrate)
        } else {
            camera.start(position: position, quality: quality)
            engine.configure(maxKbps: quality.kbps, fps: quality.fps, auto: autoBitrate)
        }
        let sig = Signaling(link: l)
        signaling = sig
        sig.onEvent = { [weak self, weak sig] ev in
            guard let self, let sig, self.signaling === sig else { return }
            self.handle(ev)
        }
        sig.fetchIce { [weak self, weak sig] servers in
            guard let self, let sig, self.signaling === sig else { return }
            self.engine.setIce(servers)
            sig.connect()
        }
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.tickStats()
        }
    }

    /// Stops everything but keeps the remembered PC.
    func stop() {
        teardown()
        phase = .idle
    }

    func forgetPC() {
        stop()
        link = nil
        UserDefaults.standard.removeObject(forKey: "link")
    }

    private func teardown() {
        running = false
        reconnect?.cancel()
        reconnect = nil
        statsTimer?.invalidate()
        statsTimer = nil
        signaling?.invalidate()
        signaling = nil
        engine.closeAll()
        testPattern.stop()
        if !mode.isSimulated { camera.stop() }
        UIApplication.shared.isIdleTimerDisabled = false
        wake()
        viewers = 0
        stats = nil
    }

    // MARK: relay events (same protocol as the Safari page)

    private func handle(_ ev: Signaling.Event) {
        switch ev {
        case .open:
            signaling?.send(["type": "hello", "role": "sender", "key": link?.key ?? ""])
            phase = .waiting
            sendBattery()
        case .closed:
            engine.closeAll()
            guard running else { return }
            phase = .connecting
            scheduleReconnect()
        case .certChanged:
            teardown()
            phase = .failed("This PC's certificate changed. Scan the QR code in Focal again.")
        case .message(let m):
            route(m)
        }
    }

    private func route(_ m: [String: Any]) {
        let type = m["type"] as? String ?? ""
        switch type {
        case "viewer-join":
            if let id = m["id"] as? Int { engine.addViewer(id) }
        case "viewer-leave":
            if let id = m["id"] as? Int { engine.removeViewer(id) }
        case "answer":
            if let id = m["from"] as? Int, let sdp = m["sdp"] as? String { engine.setAnswer(from: id, sdp: sdp) }
        case "ice":
            if let id = m["from"] as? Int, let c = m["candidate"] as? [String: Any] {
                engine.addRemoteCandidate(from: id, c)
            }
        case "peer-gone":
            engine.closeAll()
            if running { phase = .waiting }
        case "denied":
            teardown()
            phase = .failed("Wrong or missing key. Scan the QR code shown in Focal on your PC.")
        case "superseded":
            teardown()
            phase = .failed("Another phone connected to Focal, so this one stopped.")
        default:
            break
        }
    }

    private func scheduleReconnect() {
        reconnect?.cancel()
        let w = DispatchWorkItem { [weak self] in
            // re-check at fire time: the socket may have come up in the meantime (at launch the
            // app turns active while the first connect is still in flight) — never kill a live one
            guard let self, self.running, let sig = self.signaling, !sig.isActive else { return }
            sig.connect()
        }
        reconnect = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }

    private func aggregate(connected: Int, connecting: Bool) {
        viewers = connected
        guard running, signaling?.isOpen == true else { return }
        phase = connected > 0 ? .live : .waiting
    }

    // MARK: stats -> the PC's HUD + bitrate control

    private func tickStats() {
        engine.reportAggregate()                      // safety net: the status converges even if a callback is lost
        engine.sampleStats { [weak self] s in
            guard let self else { return }
            self.stats = s
            guard let s else { return }
            if s.lossPct > 3 || s.rttMs > 350 {
                self.health = .bad
            } else if s.lossPct >= 1 || s.rttMs > 200 || s.fps == 0 {
                self.health = .warn
            } else {
                self.health = .ok
            }
            self.signaling?.send(["type": "meta", "stats": [
                "w": s.width, "h": s.height, "fps": s.fps,
                "mbps": (s.mbps * 100).rounded() / 100,
                "loss": (s.lossPct * 10).rounded() / 10,
                "rtt": s.rttMs,
            ] as [String: Any]])
            self.engine.adapt(lossPct: s.lossPct)
        }
    }

    private func sendBattery() {
        let d = UIDevice.current
        guard d.batteryLevel >= 0 else { return }
        let charging = d.batteryState == .charging || d.batteryState == .full
        let battery: [String: Any] = ["level": Int(d.batteryLevel * 100), "charging": charging]
        signaling?.send(["type": "meta", "battery": battery])
    }

    // MARK: camera

    private func cameraChanged(_ s: CameraState) {
        let formatChanged = s.active != cam.active
        cam = s
        if s.running && formatChanged && s.active != quality {
            flash("\(quality.label) isn't available on this camera — using \(s.active.label).")
        }
        // only on a real format change: a zoom or focus update must not reset the bitrate controller
        if running && formatChanged {
            engine.configure(maxKbps: s.active.kbps, fps: s.active.fps, auto: autoBitrate)
        }
    }

    func setQuality(_ q: Quality) {
        quality = q
        UserDefaults.standard.set(q.rawValue, forKey: "quality")
        if running { camera.start(position: position, quality: q) }
    }

    func flip() {
        position = position == .back ? .front : .back
        UserDefaults.standard.set(position == .front ? "front" : "back", forKey: "position")
        if running { camera.start(position: position, quality: quality) }
    }

    func setZoom(_ display: CGFloat, ramp: Bool = true) {
        camera.setZoom(display, ramp: ramp)
    }

    func pinch(_ scale: CGFloat, _ state: UIGestureRecognizer.State) {
        if state == .began { pinchStart = cam.zoom }
        let z = max(cam.minZoom, min(cam.maxZoom, pinchStart * scale))
        camera.setZoom(z, ramp: false)
    }

    func toggleTorch() {
        camera.setTorch(!cam.torchOn)
    }

    func tapFocus(view: CGPoint, device: CGPoint) {
        camera.focus(at: device, lock: false)
        markFocus(view)
        showBias = true
        armBiasHide()
    }

    func lockFocus(view: CGPoint, device: CGPoint) {
        camera.focus(at: device, lock: true)
        markFocus(view)
        flash("AE/AF locked — tap anywhere to release")
        showBias = true
        armBiasHide()
    }

    func setBias(_ v: Float) {
        camera.setBias(v)
        armBiasHide()
    }

    private func markFocus(_ p: CGPoint) {
        focusMark = p
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            if self?.focusMark == p { self?.focusMark = nil }
        }
    }

    private func armBiasHide() {
        biasWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.showBias = false }
        biasWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: w)
    }

    func updateOrientation() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let io = scene?.interfaceOrientation, io != .unknown,
              let o = AVCaptureVideoOrientation(rawValue: io.rawValue) else { return }
        camera.setOrientation(o)
    }

    // MARK: screen off (OLED black + minimum backlight) — the phone's biggest power draw

    func dim() {
        guard !dimmed else { return }
        savedBrightness = UIScreen.main.brightness
        UIScreen.main.brightness = 0
        dimmed = true
    }

    func wake() {
        guard dimmed else { return }
        if let b = savedBrightness { UIScreen.main.brightness = b }
        savedBrightness = nil
        dimmed = false
    }

    // MARK: system

    private func thermalChanged() {
        thermal = ProcessInfo.processInfo.thermalState
        guard running, thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue,
              cam.active != .p720_30 else { return }
        setQuality(.p720_30)
        flash("The phone is hot — dropped to 720p · 30 fps.")
    }

    func scenePhaseChanged(_ p: ScenePhase) {
        switch p {
        case .background:
            wake()
        case .active:
            updateOrientation()
            if running, signaling?.isActive != true { scheduleReconnect() }
        default:
            break
        }
    }

    // MARK: simulator demo (CI screenshots)

    static let demoCamera: CameraState = {
        var c = CameraState()
        c.running = true
        c.lenses = [LensChip(id: "uw", label: "0.5", display: 0.5),
                    LensChip(id: "w", label: "1", display: 1),
                    LensChip(id: "t", label: "3", display: 3)]
        c.zoom = 1
        c.minZoom = 0.5
        c.maxZoom = 10
        c.torchAvailable = true
        c.active = .p720_30
        c.available = Quality.allCases
        return c
    }()

    private func applyDemo(_ scene: String) {
        link = PCLink("https://192.168.1.100:8443/?k=demo")
        let live = StreamStats(width: 1280, height: 720, fps: 30, mbps: 2.8, lossPct: 0, rttMs: 14)
        switch scene {
        case "connect-error":
            phase = .failed("Wrong or missing key. Scan the QR code shown in Focal on your PC.")
        case "scanner":
            showScanner = true
        case "waiting":
            running = true; cam = Self.demoCamera; phase = .waiting
        case "live", "live-landscape", "live-bias", "dim":
            running = true; cam = Self.demoCamera; phase = .live; viewers = 1; stats = live; health = .ok
            if scene == "live-bias" {
                showBias = true
                focusMark = CGPoint(x: 230, y: 360)
            }
            if scene == "dim" { dimmed = true }
            if scene == "live-landscape" { requestLandscape() }
        default:
            break                                   // "connect": the first screen as is
        }
    }

    private func requestLandscape() {
        guard #available(iOS 16.0, *) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
        }
    }

    func flash(_ text: String) {
        toast = text
        toastWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2, execute: w)
    }
}

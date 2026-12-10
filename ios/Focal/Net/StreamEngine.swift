import Foundation
import CoreVideo
import WebRTC

/// H.264 first: on the iPhone that is the VideoToolbox HARDWARE encoder (cool + cheap). Both PC-side
/// viewers accept it (the QtWebEngine preview and the aiortc virtual-camera bridge). VP8 stays as a
/// software fallback only if a viewer can't do H.264.
final class PreferH264EncoderFactory: NSObject, RTCVideoEncoderFactory {
    private let base = RTCDefaultVideoEncoderFactory()

    func createEncoder(_ info: RTCVideoCodecInfo) -> RTCVideoEncoder? {
        base.createEncoder(info)
    }

    func supportedCodecs() -> [RTCVideoCodecInfo] {
        let all = base.supportedCodecs()
        return all.filter { $0.name == "H264" } + all.filter { $0.name != "H264" }
    }
}

/// One RTCPeerConnection per viewer (the PC preview, the virtual-camera bridge, OBS) — exactly the
/// relay model the Safari page uses. The delegate callbacks hop to the main queue.
final class Viewer: NSObject, RTCPeerConnectionDelegate {
    let id: Int
    var pc: RTCPeerConnection?
    var sender: RTCRtpSender?
    weak var engine: StreamEngine?
    var prevBytes: Double = 0
    var prevTs: Double = 0
    var prevLost: Double = 0
    var prevSent: Double = 0

    init(id: Int, engine: StreamEngine) {
        self.id = id
        self.engine = engine
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    // REQUIRED, so Swift always binds it to the right selector — the dependable "connection changed" signal
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async { [weak self] in
            self?.engine?.reportAggregate()
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let c: [String: Any] = [
            "candidate": candidate.sdp,
            "sdpMid": candidate.sdpMid ?? "0",
            "sdpMLineIndex": Int(candidate.sdpMLineIndex),
        ]
        let id = self.id
        DispatchQueue.main.async { [weak self] in
            self?.engine?.send?(["type": "ice", "to": id, "candidate": c])
        }
    }

    // OPTIONAL and sharing its Swift name with four required methods: without the explicit selector
    // Swift binds it as "peerConnection:didChange:", WebRTC never calls it, and the app never shows
    // LIVE (caught by the CI end-to-end screenshot: video flowing, pill stuck on "waiting")
    @objc(peerConnection:didChangeConnectionState:)
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        DispatchQueue.main.async { [weak self] in
            self?.engine?.reportAggregate()
        }
    }
}

struct StreamStats {
    var width = 0
    var height = 0
    var fps = 0
    var mbps = 0.0
    var lossPct = 0.0
    var rttMs = 0
}

final class StreamEngine {
    static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: PreferH264EncoderFactory(),
                                        decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    let source: RTCVideoSource
    let capturer: RTCVideoCapturer
    let track: RTCVideoTrack

    private(set) var viewers: [Int: Viewer] = [:]     // main queue only
    private var iceServers: [RTCIceServer] = [RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302"])]

    var send: (([String: Any]) -> Void)?
    var onAggregate: ((Int, Bool) -> Void)?           // (connected viewers, any still connecting)

    private(set) var maxKbps = 3000
    private(set) var fps = 30
    private(set) var autoBitrate = true
    private(set) var targetKbps = 3000

    init() {
        source = Self.factory.videoSource()
        capturer = RTCVideoCapturer(delegate: source)
        track = Self.factory.videoTrack(with: source, trackId: "focal-video")
    }

    /// Called from the camera's output queue for every frame. The pixels are already upright
    /// (the capture connection rotates them), so the frame carries no rotation tag.
    func push(_ pixelBuffer: CVPixelBuffer, _ timeStampNs: Int64) {
        let buffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        let frame = RTCVideoFrame(buffer: buffer, rotation: ._0, timeStampNs: timeStampNs)
        source.capturer(capturer, didCapture: frame)
    }

    func setIce(_ list: [[String: Any]]) {
        let servers: [RTCIceServer] = list.compactMap { d in
            var urls: [String] = []
            if let a = d["urls"] as? [String] {
                urls = a
            } else if let s = d["urls"] as? String {
                urls = [s]
            }
            guard !urls.isEmpty else { return nil }
            return RTCIceServer(urlStrings: urls, username: d["username"] as? String,
                                credential: d["credential"] as? String)
        }
        if !servers.isEmpty { iceServers = servers }
    }

    func configure(maxKbps: Int, fps: Int, auto: Bool) {
        self.maxKbps = maxKbps
        self.fps = fps
        self.autoBitrate = auto
        targetKbps = auto ? min(maxKbps, max(1500, maxKbps * 2 / 3)) : maxKbps
        for v in viewers.values { applyParams(v) }
    }

    // MARK: viewers

    func addViewer(_ id: Int) {
        removeViewer(id, report: false)
        let cfg = RTCConfiguration()
        cfg.iceServers = iceServers
        cfg.sdpSemantics = .unifiedPlan
        cfg.bundlePolicy = .maxBundle
        cfg.rtcpMuxPolicy = .require
        let v = Viewer(id: id, engine: self)
        let none = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = Self.factory.peerConnection(with: cfg, constraints: none, delegate: v) else { return }
        v.pc = pc
        v.sender = pc.add(track, streamIds: ["focal"])
        viewers[id] = v
        applyParams(v)
        // start the bandwidth estimate near the target instead of WebRTC's ~300 kbps default, so the
        // picture opens sharp on a LAN instead of crawling up from 360p (the PC side's own estimate
        // still takes over within seconds, and pulls this down on a weak line)
        let start = min(autoBitrate ? targetKbps : maxKbps, 1500) * 1000
        _ = pc.setBweMinBitrateBps(NSNumber(value: 300_000), currentBitrateBps: NSNumber(value: start),
                                   maxBitrateBps: nil)
        pc.offer(for: none) { [weak self] sdp, _ in
            guard let sdp else { return }
            pc.setLocalDescription(sdp) { err in
                guard err == nil else { return }
                DispatchQueue.main.async {
                    guard let self, self.viewers[id] === v else { return }
                    self.send?(["type": "offer", "to": id, "sdp": sdp.sdp])
                }
            }
        }
        reportAggregate()
    }

    func removeViewer(_ id: Int, report: Bool = true) {
        if let v = viewers.removeValue(forKey: id) {
            v.pc?.close()
            v.pc = nil
        }
        if report { reportAggregate() }
    }

    func closeAll() {
        for v in viewers.values {
            v.pc?.close()
            v.pc = nil
        }
        viewers.removeAll()
        reportAggregate()
    }

    func setAnswer(from id: Int, sdp: String) {
        guard let pc = viewers[id]?.pc else { return }
        pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { _ in }
    }

    func addRemoteCandidate(from id: Int, _ c: [String: Any]) {
        guard let pc = viewers[id]?.pc, let s = c["candidate"] as? String, !s.isEmpty else { return }
        let mid = c["sdpMid"] as? String
        let index = (c["sdpMLineIndex"] as? NSNumber)?.int32Value ?? 0
        pc.add(RTCIceCandidate(sdp: s, sdpMLineIndex: index, sdpMid: mid)) { _ in }
    }

    func reportAggregate() {
        var connected = 0
        var connecting = false
        for v in viewers.values {
            guard let pc = v.pc else { continue }
            switch pc.connectionState {
            case .connected: connected += 1
            case .new, .connecting: connecting = true
            default: break
            }
        }
        onAggregate?(connected, connecting)
    }

    // MARK: bitrate

    private func applyParams(_ v: Viewer) {
        guard let s = v.sender else { return }
        let p = s.parameters
        if p.encodings.isEmpty { return }
        let kbps = autoBitrate ? targetKbps : maxKbps
        for e in p.encodings {
            e.maxBitrateBps = NSNumber(value: kbps * 1000)
            e.maxFramerate = NSNumber(value: fps)
        }
        // a webcam would rather drop sharpness than stutter
        p.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainFramerate.rawValue)
        s.parameters = p
    }

    /// AIMD, the same rule as the Safari page: back off on loss, creep up on a clean line.
    func adapt(lossPct: Double) {
        guard autoBitrate else { return }
        let before = targetKbps
        if lossPct > 3 {
            targetKbps = max(800, Int(Double(targetKbps) * 0.8))
        } else if lossPct < 1 {
            targetKbps = min(maxKbps, targetKbps + 300)
        }
        if targetKbps != before {
            for v in viewers.values { applyParams(v) }
        }
    }

    // MARK: stats (worst loss / RTT across viewers, summed throughput) — feeds the PC's HUD

    func sampleStats(_ done: @escaping (StreamStats?) -> Void) {
        let list = viewers.values.filter { $0.pc?.connectionState == .connected }
        guard !list.isEmpty else { done(nil); return }
        let group = DispatchGroup()
        let lock = NSLock()
        var reports: [(Viewer, RTCStatisticsReport)] = []
        for v in list {
            guard let pc = v.pc else { continue }
            group.enter()
            pc.statistics { report in
                lock.lock()
                reports.append((v, report))
                lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .main) {
            var out = StreamStats()
            var any = false
            for (v, report) in reports {
                var bytes = 0.0, ts = 0.0, sent = 0.0, lost = 0.0, rtt = 0.0
                var fps = 0, w = 0, h = 0
                for stat in report.statistics.values {
                    let val = stat.values
                    let kind = (val["kind"] as? String) ?? (val["mediaType"] as? String) ?? ""
                    guard kind == "video" else { continue }
                    if stat.type == "outbound-rtp" {
                        bytes = (val["bytesSent"] as? NSNumber)?.doubleValue ?? 0
                        ts = stat.timestamp_us
                        sent = (val["packetsSent"] as? NSNumber)?.doubleValue ?? 0
                        fps = (val["framesPerSecond"] as? NSNumber)?.intValue ?? fps
                        w = (val["frameWidth"] as? NSNumber)?.intValue ?? w
                        h = (val["frameHeight"] as? NSNumber)?.intValue ?? h
                    } else if stat.type == "remote-inbound-rtp" {
                        rtt = (val["roundTripTime"] as? NSNumber)?.doubleValue ?? rtt
                        lost = (val["packetsLost"] as? NSNumber)?.doubleValue ?? lost
                    }
                }
                var mbps = 0.0
                if v.prevTs > 0, ts > v.prevTs {
                    mbps = (bytes - v.prevBytes) * 8 / ((ts - v.prevTs) / 1_000_000) / 1_000_000
                }
                let dLost = max(0, lost - v.prevLost), dSent = max(0, sent - v.prevSent)
                let loss = (dLost + dSent) > 0 ? dLost / (dLost + dSent) * 100 : 0
                v.prevBytes = bytes; v.prevTs = ts; v.prevLost = lost; v.prevSent = sent
                out.mbps += max(0, mbps)
                out.lossPct = max(out.lossPct, loss)
                out.rttMs = max(out.rttMs, Int(rtt * 1000))
                if w > 0 { out.width = w; out.height = h; out.fps = fps }
                any = true
            }
            done(any ? out : nil)
        }
    }
}

import Foundation
import CoreVideo
import QuartzCore

/// A moving synthetic picture in the camera's own pixel format (NV12, full range). Used by the
/// end-to-end test (`-focalTest <link>`), which runs in the iOS Simulator where there is no camera:
/// the frames go through exactly the same WebRTC path as real camera frames.
final class TestPattern {
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var frame = 0
    private let queue = DispatchQueue(label: "focal.testpattern", qos: .userInteractive)

    func start(width: Int, height: Int, fps: Int, onFrame: @escaping (CVPixelBuffer, Int64) -> Void) {
        stop()
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
        pool = p
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(fps))
        t.setEventHandler { [weak self] in
            guard let self, let pb = self.draw(width, height) else { return }
            onFrame(pb, Int64(CACurrentMediaTime() * 1_000_000_000))
        }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func draw(_ w: Int, _ h: Int) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let pb = out else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        frame += 1
        if let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let bar = (frame * 12) % max(1, w - 80)
            for row in 0..<h {
                let line = y.advanced(by: row * stride)
                memset(line, Int32(40 + (row * 150) / max(1, h)), w)       // vertical ramp
                memset(line.advanced(by: bar), 235, 80)                       // moving white bar
            }
        }
        if let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            for row in 0..<(h / 2) {
                memset(uv.advanced(by: row * stride), 128, w)                 // neutral colour
            }
        }
        return pb
    }
}

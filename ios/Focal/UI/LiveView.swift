import SwiftUI

/// The streaming screen: the viewfinder edge to edge, Liquid Glass controls floating on it.
/// Portrait puts the controls along the bottom; landscape (phone on a stand) along the right edge.
struct LiveView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            ZStack {
                if model.mode.isSimulated {
                    DemoFrame()                               // the simulator has no camera
                } else {
                    CameraPreview(camera: model.camera,
                                  onTap: { v, d in
                                      if model.cam.locked { model.camera.unlock() } else { model.tapFocus(view: v, device: d) }
                                  },
                                  onLongPress: { v, d in model.lockFocus(view: v, device: d) },
                                  onPinch: { s, st in model.pinch(s, st) })
                        .ignoresSafeArea()
                }

                if let p = model.focusMark {
                    FocusMark(locked: model.cam.locked)
                        .position(p)
                        .allowsHitTesting(false)
                        .ignoresSafeArea()
                }

                if model.cam.interrupted {
                    Label("Camera paused — another app or a call is using it", systemImage: "pause.circle")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassSurface(Capsule())
                }

                VStack(spacing: 10) {
                    HStack(alignment: .top) {
                        StatusPill()
                        Spacer()
                        if model.thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                            HotChip()
                        }
                    }
                    if let toast = model.toast {
                        ToastView(text: toast)
                    }
                    Spacer()
                    if !landscape {
                        VStack(spacing: 12) {
                            if model.showBias { BiasSlider() }
                            LensBar()
                            ControlRow(vertical: false)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, landscape ? 8 : 14)

                if landscape {
                    // phone on a stand: buttons in one column on the trailing edge, the lens chips in
                    // their own column beside it (stacked together they don't fit the short side)
                    HStack(alignment: .center, spacing: 14) {
                        Spacer()
                        if model.showBias { BiasSlider().frame(width: 260) }
                        LensBar(vertical: true)
                        ControlRow(vertical: true, size: 46)
                    }
                    .padding(.trailing, 14)
                    .padding(.vertical, 12)
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.showBias)
            .animation(.easeInOut(duration: 0.2), value: model.toast)
            .onAppear { model.updateOrientation() }
            .onChange(of: landscape) { _ in model.updateOrientation() }   // keep the sent picture upright
        }
    }
}

// MARK: - pieces

struct StatusPill: View {
    @EnvironmentObject var model: AppModel

    private var dot: Color {
        switch model.phase {
        case .live:
            switch model.health {
            case .ok: return Theme.ok
            case .warn: return Theme.warn
            case .bad: return Theme.bad
            }
        case .failed: return Theme.bad
        default: return Theme.warn
        }
    }

    private var title: String {
        switch model.phase {
        case .live: return model.viewers > 1 ? "LIVE · \(model.viewers)" : "LIVE"
        case .waiting: return "WAITING FOR THE PC"
        case .connecting: return "CONNECTING"
        default: return "OFFLINE"
        }
    }

    private var detail: String? {
        switch model.phase {
        case .live:
            guard let s = model.stats, s.width > 0 else { return nil }
            return "\(s.width)×\(s.height) · \(s.fps) fps · " + String(format: "%.1f Mbps", s.mbps)
        case .waiting, .connecting:
            return model.link?.display
        default:
            return nil
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(dot).frame(width: 8, height: 8)
            Text(title)
                .font(.system(size: 12, weight: .bold))
                .tracking(0.8)
            if let detail {
                Text(detail)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.dim)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
        .glassSurface(Capsule())
    }
}

struct HotChip: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "thermometer.high")
            Text("HOT").tracking(0.8)
        }
        .font(.system(size: 12, weight: .bold))
        .foregroundStyle(Theme.bad)
        .padding(.horizontal, 12)
        .frame(height: 36)
        .glassSurface(Capsule())
    }
}

/// iPhone-camera-style lens chips: 0.5 · 1 · 3. The active lens shows the live zoom value.
struct LensBar: View {
    @EnvironmentObject var model: AppModel
    var vertical = false

    private var activeID: String? {
        let z = model.cam.zoom
        return (model.cam.lenses.last { $0.display <= z + 0.01 } ?? model.cam.lenses.first)?.id
    }

    var body: some View {
        if model.cam.lenses.count > 1 {
            let chips = ForEach(model.cam.lenses) { lens in
                let active = lens.id == activeID
                Button {
                    model.setZoom(lens.display)
                } label: {
                    Text(active ? CameraController.fmt(model.cam.zoom) + "×" : lens.label)
                        .font(.system(size: active ? 13 : 12, weight: .bold, design: .rounded))
                        .foregroundStyle(active ? Theme.warn : Color.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.black.opacity(active ? 0.38 : 0.18)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
            }
            Group {
                if vertical {
                    VStack(spacing: 4) { chips }
                } else {
                    HStack(spacing: 4) { chips }
                }
            }
            .padding(5)
            .glassSurface(Capsule())
        }
    }
}

struct ControlRow: View {
    @EnvironmentObject var model: AppModel
    var vertical: Bool
    var size: CGFloat = 50

    var body: some View {
        GlassGroup(spacing: 14) {
            if vertical {
                VStack(spacing: 12) { buttons }
            } else {
                HStack(spacing: 14) { buttons }
            }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        GlassIconButton(systemName: "arrow.triangle.2.circlepath.camera", size: size) { model.flip() }
        GlassIconButton(systemName: model.cam.torchOn ? "flashlight.on.fill" : "flashlight.off.fill",
                        active: model.cam.torchOn,
                        size: size,
                        enabled: model.cam.torchAvailable) { model.toggleTorch() }
        QualityMenu(size: size)
        GlassIconButton(systemName: "moon.fill", size: size) { model.dim() }
        GlassIconButton(systemName: "stop.fill", tint: Theme.bad.opacity(0.85), size: size) { model.stop() }
    }
}

struct QualityMenu: View {
    @EnvironmentObject var model: AppModel
    var size: CGFloat = 50

    var body: some View {
        Menu {
            Section("Quality") {
                ForEach(Quality.allCases) { q in
                    Button {
                        model.setQuality(q)
                    } label: {
                        if q == model.cam.active {
                            Label(q.label, systemImage: "checkmark")
                        } else {
                            Text(q.label)
                        }
                    }
                    .disabled(!model.cam.available.contains(q))
                }
            }
            Toggle("Auto bitrate", isOn: $model.autoBitrate)
            Section {
                Button(role: .destructive) {
                    model.forgetPC()
                } label: {
                    Label("Forget this PC", systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: size * 0.36, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: size, height: size)
                .contentShape(Circle())
                .glassSurface(Circle(), interactive: true)
        }
    }
}

/// Exposure compensation, shown for a few seconds after a tap.
struct BiasSlider: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sun.min")
            Slider(value: Binding(get: { Double(model.cam.bias) },
                                  set: { model.setBias(Float($0)) }),
                   in: Double(max(model.cam.minBias, -3))...Double(min(model.cam.maxBias, 3)))
                .tint(Theme.warn)
            Image(systemName: "sun.max.fill")
        }
        .font(.system(size: 14, weight: .semibold))
        .padding(.horizontal, 16)
        .frame(height: 46)
        .glassSurface(Capsule())
        .transition(.scale(scale: 0.9).combined(with: .opacity))
    }
}

struct FocusMark: View {
    var locked: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(Theme.warn, lineWidth: 1.5)
            .frame(width: 74, height: 74)
            .overlay(alignment: .top) {
                if locked {
                    Text("AE/AF LOCK")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Theme.warn))
                        .offset(y: -22)
                }
            }
    }
}

/// Screen off: black pixels cost an OLED nothing and the backlight drops to minimum.
/// The stream keeps running underneath. The faint line drifts so nothing burns in.
struct DimOverlay: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 20)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate / 20
            ZStack {
                Color.black
                VStack(spacing: 4) {
                    Text(model.phase == .live ? "Focal is live" : "Focal is waiting for the PC")
                    Text("Tap to wake")
                }
                .font(.footnote)
                .foregroundStyle(Color.white.opacity(0.22))
                .offset(x: CGFloat(sin(t) * 60), y: CGFloat(cos(t * 0.7) * 140))
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture { model.wake() }
    }
}

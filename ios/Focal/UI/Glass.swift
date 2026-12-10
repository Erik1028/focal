import SwiftUI

// Liquid Glass on iOS 26 (the real material, SwiftUI glassEffect), and a blurred material that looks
// close enough on iOS 15-18. Every glass surface in the app goes through these two helpers.

@available(iOS 26.0, *)
private func focalGlass(tint: Color?, interactive: Bool) -> Glass {
    var g = Glass.regular
    if let tint {
        g = g.tint(tint)
    }
    if interactive {
        g = g.interactive()
    }
    return g
}

extension View {
    /// A glass surface in the given shape. `tint` colours the glass (used for the one prominent action
    /// and for active toggles); `interactive` makes it react to touches on iOS 26.
    @ViewBuilder
    func glassSurface<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(focalGlass(tint: tint, interactive: interactive), in: shape)
        } else {
            self
                .background(shape.fill((tint ?? Color.clear).opacity(tint == nil ? 0 : 0.55)))
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.14), lineWidth: 0.6))
        }
    }

    /// Hides the home indicator and status bar where the OS allows it (iOS 16+).
    @ViewBuilder
    func hideSystemOverlays(_ hide: Bool) -> some View {
        if #available(iOS 16.0, *) {
            self.persistentSystemOverlays(hide ? .hidden : .automatic)
        } else {
            self
        }
    }
}

/// Groups glass shapes so that, on iOS 26, neighbouring pieces blend and morph into each other.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

/// A round glass button with an SF Symbol.
struct GlassIconButton: View {
    let systemName: String
    var active: Bool = false
    var tint: Color? = nil
    var size: CGFloat = 50
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size * 0.36, weight: .semibold))
                .foregroundStyle(active ? Theme.onAccent : Color.white)
                .frame(width: size, height: size)
                .contentShape(Circle())
                .glassSurface(Circle(), tint: active ? Theme.accentA : tint, interactive: true)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }
}

/// A wide pill button: the prominent one is tinted with the accent.
struct GlassPillButton: View {
    let title: String
    var systemName: String? = nil
    var prominent: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                if let systemName {
                    Image(systemName: systemName)
                }
                Text(title)
            }
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(prominent ? Theme.onAccent : Color.white)
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .contentShape(Capsule())
            .glassSurface(Capsule(), tint: prominent ? Theme.accentA : nil, interactive: true)
        }
        .buttonStyle(.plain)
    }
}

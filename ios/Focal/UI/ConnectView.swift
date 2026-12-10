import SwiftUI

/// First screen: pair with the PC by scanning the QR code Focal shows, or reconnect to the last PC.
struct ConnectView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ZStack {
            Backdrop()
            VStack(spacing: 0) {
                Spacer(minLength: 40)
                Image("Logo")
                    .resizable()
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
                Text("Focal")
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                    .padding(.top, 18)
                Text("Your iPhone as a wireless webcam")
                    .font(.subheadline)
                    .foregroundStyle(Theme.dim)
                    .padding(.top, 4)
                Spacer(minLength: 28)

                if case .failed(let message) = model.phase {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.bad)
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                    .glassSurface(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(.bottom, 14)
                }

                // controls float straight on the backdrop: glass belongs to the control layer only,
                // never glass-on-glass
                GlassGroup(spacing: 12) {
                    VStack(spacing: 12) {
                        GlassPillButton(title: "Scan QR code", systemName: "qrcode.viewfinder", prominent: true) {
                            model.showScanner = true
                        }
                        if let link = model.link {
                            GlassPillButton(title: "Reconnect to \(link.shortDisplay)",
                                            systemName: "arrow.clockwise") {
                                model.start(link)
                            }
                        }
                        GlassPillButton(title: "Paste link", systemName: "doc.on.clipboard") {
                            model.pasteLink()
                        }
                    }
                }

                Text("Open Focal on your PC and scan the QR code in its window. "
                     + "Your iPhone and PC need to be on the same Wi-Fi.")
                    .font(.footnote)
                    .foregroundStyle(Theme.dim)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.top, 16)

                if model.link != nil {
                    Button("Forget this PC") { model.forgetPC() }
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.faint)
                        .padding(.top, 10)
                }
                Spacer(minLength: 24)
            }
            .padding(.horizontal, 22)
            .frame(maxWidth: 520)

            if let toast = model.toast {
                VStack {
                    ToastView(text: toast)
                    Spacer()
                }
                .padding(.top, 10)
            }
        }
    }
}

/// Soft colour behind the glass, so there is something for it to bend.
/// The glows sit in an overlay so their fixed size never widens the screen's layout.
struct Backdrop: View {
    var body: some View {
        Theme.bg
            .overlay(
                ZStack {
                    Circle()
                        .fill(Theme.accentA.opacity(0.55))
                        .frame(width: 420, height: 420)
                        .blur(radius: 120)
                        .offset(x: -130, y: -260)
                    Circle()
                        .fill(Theme.accentB.opacity(0.55))
                        .frame(width: 460, height: 460)
                        .blur(radius: 130)
                        .offset(x: 150, y: 260)
                }
            )
            .clipped()
            .ignoresSafeArea()
    }
}

struct ToastView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassSurface(Capsule())
            .padding(.horizontal, 24)
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}

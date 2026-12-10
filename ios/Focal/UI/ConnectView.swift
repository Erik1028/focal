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

                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Connect to your PC")
                            .font(.headline)
                        Text("Open Focal on your PC and scan the QR code in its window. "
                             + "Your phone and PC need to be on the same Wi-Fi.")
                            .font(.footnote)
                            .foregroundStyle(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    GlassGroup(spacing: 12) {
                        VStack(spacing: 12) {
                            GlassPillButton(title: "Scan QR code", systemName: "qrcode.viewfinder", prominent: true) {
                                model.showScanner = true
                            }
                            if let link = model.link {
                                GlassPillButton(title: "Reconnect to \(link.display)",
                                                systemName: "arrow.clockwise") {
                                    model.start(link)
                                }
                            }
                            GlassPillButton(title: "Paste link", systemName: "doc.on.clipboard") {
                                model.pasteLink()
                            }
                        }
                    }
                }
                .padding(20)
                .glassSurface(RoundedRectangle(cornerRadius: 30, style: .continuous))

                if model.link != nil {
                    Button("Forget this PC") { model.forgetPC() }
                        .font(.footnote)
                        .foregroundStyle(Theme.faint)
                        .padding(.top, 16)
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
struct Backdrop: View {
    var body: some View {
        ZStack {
            Theme.bg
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

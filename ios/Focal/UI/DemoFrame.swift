import SwiftUI

/// Stand-in "camera picture" for the simulator (demo screenshots and the end-to-end test have no camera):
/// a dusky room with lamp bokeh and a silhouette, busy enough to judge how the glass reads on top.
struct DemoFrame: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                LinearGradient(colors: [Color(hex: 0x1e2634), Color(hex: 0x10131a)],
                               startPoint: .top, endPoint: .bottom)
                Circle().fill(Color(hex: 0xffb06e).opacity(0.55))
                    .frame(width: w * 0.9, height: w * 0.9)
                    .blur(radius: 60)
                    .position(x: w * 0.95, y: h * 0.12)
                Circle().fill(Color(hex: 0x3cb4d2).opacity(0.35))
                    .frame(width: w * 0.7, height: w * 0.7)
                    .blur(radius: 70)
                    .position(x: w * 0.05, y: h * 0.32)
                ForEach(0..<14, id: \.self) { i in
                    let x = CGFloat((i * 37) % 100) / 100
                    let y = CGFloat((i * 53) % 60) / 100
                    Circle()
                        .fill((i % 3 == 0 ? Color(hex: 0x6ed2e6) : Color(hex: 0xffc482)).opacity(0.35))
                        .frame(width: 18 + CGFloat(i % 4) * 14, height: 18 + CGFloat(i % 4) * 14)
                        .blur(radius: 10)
                        .position(x: w * x, y: h * y)
                }
                Rectangle()
                    .fill(Color(hex: 0x101218))
                    .frame(height: h * 0.2)
                    .position(x: w / 2, y: h * 0.9)
                Ellipse()
                    .fill(Color(hex: 0x0e1117))
                    .frame(width: min(w, h) * 0.95, height: min(w, h) * 0.75)
                    .position(x: w * 0.5, y: h * 0.95)
                Capsule()
                    .fill(Color(hex: 0x0e1117))
                    .frame(width: min(w, h) * 0.22, height: min(w, h) * 0.3)
                    .position(x: w * 0.5, y: h * 0.62)
                Ellipse()
                    .fill(Color(hex: 0x10131a))
                    .frame(width: min(w, h) * 0.42, height: min(w, h) * 0.55)
                    .overlay(Ellipse().stroke(Color(hex: 0xffbe82).opacity(0.55), lineWidth: 4).blur(radius: 3))
                    .position(x: w * 0.5, y: h * 0.45)
            }
        }
        .ignoresSafeArea()
    }
}

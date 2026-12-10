import SwiftUI

@main
struct FocalApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if model.running {
                LiveView()
                    .transition(.opacity)
            } else {
                ConnectView()
                    .transition(.opacity)
            }
            if model.dimmed {
                DimOverlay()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.running)
        .animation(.easeInOut(duration: 0.25), value: model.dimmed)
        .fullScreenCover(isPresented: $model.showScanner) {
            ScannerScreen()
                .environmentObject(model)
        }
        .onChange(of: scenePhase) { phase in
            model.scenePhaseChanged(phase)
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(model.running)
        .hideSystemOverlays(model.running)
    }
}

import SwiftUI

@main
struct DebrisApp: App {
    var body: some Scene {
        WindowGroup {
            CameraView().ignoresSafeArea()
        }
    }
}

struct CameraView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> DetectorViewController { DetectorViewController() }
    func updateUIViewController(_ vc: DetectorViewController, context: Context) {}
}

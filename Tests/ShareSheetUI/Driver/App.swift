import SwiftUI
import UIKit

private struct FixtureSheet: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { renderer in
            UIColor.systemBlue.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        return UIActivityViewController(activityItems: [image], applicationActivities: nil)
    }

    func updateUIViewController(_ view: UIActivityViewController, context: Context) {}
}

private struct DriverView: View {
    @State private var sharing = false

    var body: some View {
        Button("Share fixture") { sharing = true }
            .sheet(isPresented: $sharing) { FixtureSheet() }
    }
}

@main
struct DriverApp: App {
    var body: some Scene { WindowGroup { DriverView() } }
}

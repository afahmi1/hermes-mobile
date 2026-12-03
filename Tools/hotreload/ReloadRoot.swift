// Appended to the simulator compiler overlay by prepare-overlay.
#if DEBUG && HM_HOT_RELOAD && targetEnvironment(simulator)
private struct ReloadRoot: ViewModifier {
    let look: String
    @State private var reloadTick = 0
    @State private var reloadStatus = ""

    func body(content: Content) -> some View {
        content
            .id(look + String(reloadTick))
            .overlay(alignment: .top) {
                if !reloadStatus.isEmpty {
                    Text(reloadStatus).font(.caption.monospacedDigit()).lineLimit(2)
                        .padding(6).background(.regularMaterial, in: Capsule())
                        .allowsHitTesting(false)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .init("HMReloadStatus"))) { note in
                guard let row = note.object as? [String: Any] else { return }
                if row["event"] as? String == "loaded" {
                    reloadTick += 1
                    let elapsed = Date().timeIntervalSince1970 - (row["mtime"] as? Double ?? 0)
                    reloadStatus = String(format: "Reloaded in %.2f s", elapsed)
                    for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                        for window in scene.windows where !window.isHidden {
                            var controllers = [window.rootViewController].compactMap { $0 }
                            while let controller = controllers.popLast() {
                                controller.viewIfLoaded?.setNeedsLayout()
                                controller.viewIfLoaded?.setNeedsDisplay()
                                controllers.append(contentsOf: controller.children)
                                if let presented = controller.presentedViewController { controllers.append(presented) }
                            }
                            window.setNeedsLayout()
                            window.setNeedsDisplay()
                        }
                    }
                } else {
                    reloadStatus = row["detail"] as? String ?? "Compile failed"
                }
            }
    }
}
#endif

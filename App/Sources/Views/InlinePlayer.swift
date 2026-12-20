import AVFoundation
import SwiftUI

/// Video and audio inside a message, played from the bridge. The bridge serves Range, so a long video scrubs
/// without downloading whole. Quick Look stays one tap away for anything else.
struct InlinePlayer: View {
    let request: URLRequest
    let name: String
    let video: Bool
    @StateObject private var playback = AttachmentPlayback()
    private var player: AVPlayer? { playback.player }
    @State private var poster: UIImage?
    @Environment(\.scenePhase) private var phase
    private var playing: Bool { playback.playing }
    @State private var fullScreen = false

    var body: some View {
        let box = MediaFit.video(aspect: poster.map { $0.size.width / max($0.size.height, 1) })
        ZStack {
            if video {
                if let poster, player == nil {
                    Image(uiImage: poster).resizable().scaledToFill()
                        .frame(width: box.width, height: box.height).clipped()
                    Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white)
                } else if let player {
                    if !fullScreen {
                        VideoPlayerView(player: player)
                        PlaybackStatus(player: player, restart: start)
                    }
                } else {
                    HMDesign.panel.overlay { Image(systemName: "film").font(.title2).foregroundStyle(HMDesign.text2) }
                }
            } else {
                audioRow
            }
        }
        // A fixed box from the video's shape. A fill image with only a minimum height measured differently on every
        // layout pass, and the newest video at the bottom of a chat bounced up and down.
        .frame(width: video ? box.width : nil, height: video ? box.height : nil)
        .frame(maxWidth: video ? nil : .infinity, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .onTapGesture { toggle() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(video ? "Video \(name)" : "Audio \(name)")
        .accessibilityValue(playing ? "Playing" : "Paused")
        .accessibilityHint(playing ? "Pauses playback" : "Starts playback")
        .accessibilityAddTraits([.isButton, .startsMediaSession])
        .task { if video { await loadPoster() } }
        .fullScreenCover(isPresented: $fullScreen) {
            if let player { FullVideo(player: player, name: name, restart: start, toggle: toggle, playing: playing) }
        }
        .overlay(alignment: .topTrailing) {
            if video {
                Button { start(); fullScreen = true } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").padding(12).background(.thinMaterial, in: Circle())
                }.accessibilityLabel("Full screen").padding(4)
            }
        }
        .onDisappear { if !fullScreen { player?.pause() } }
        .onChange(of: phase) { _, phase in if phase == .background { player?.pause() } }
        .contextMenu {
            if video { Button { fullScreen = true; start() } label: { Label("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") } }
        }
    }

    private var audioRow: some View {
        HStack(spacing: 10) {
            Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill")
                .font(.title2).foregroundStyle(HMDesign.accent)
            Text(name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 6)
            Image(systemName: "waveform").foregroundStyle(HMDesign.text2)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: 300, alignment: .leading)
        .hmPanel(radius: 12)
    }

    private func start() {
        playback.start(request)
    }

    private func toggle() {
        if playing { player?.pause() } else { start() }
    }

    private func loadPoster() async {
        guard poster == nil, let asset = playback.asset(for: request) else { return }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 600, height: 600)
        #if DEBUG
        do {
            let cg = try await gen.image(at: .zero).image
            poster = UIImage(cgImage: cg)
            DebugMediaLog.log.notice("HMMedia poster \(name, privacy: .public) \(cg.width, privacy: .public)x\(cg.height, privacy: .public)")
        } catch {
            DebugMediaLog.log.notice("HMMedia poster \(name, privacy: .public) failed \(String(describing: error), privacy: .public)")
        }
        #else
        if let cg = try? await gen.image(at: .zero).image { poster = UIImage(cgImage: cg) }
        #endif
    }
}

/// AVPlayerLayer in SwiftUI. AVKit's VideoPlayer pulls in more than a transcript row needs.
private struct VideoPlayerView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerView { let v = PlayerView(); v.player = player; return v }
    func updateUIView(_ view: PlayerView, context: Context) { view.player = player }
}

private final class PlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var player: AVPlayer? { get { (layer as? AVPlayerLayer)?.player } set { (layer as? AVPlayerLayer)?.player = newValue } }
}

private struct FullVideo: View {
    let player: AVPlayer
    let name: String
    let restart: () -> Void
    let toggle: () -> Void
    let playing: Bool
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            VideoPlayerView(player: player).ignoresSafeArea()
            PlaybackStatus(player: player, restart: restart)
            Button(action: toggle) {
                Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill").font(.title).padding()
            }
            .accessibilityLabel("\(playing ? "Pause" : "Play") \(name)")
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill").font(.title).padding()
            }
            .accessibilityLabel("Close \(name)")
        }
        .accessibilityAction(.escape) { dismiss() }
    }
}

private struct PlaybackStatus: View {
    let player: AVPlayer
    let restart: () -> Void
    @State private var ended = false
    @State private var failed = false

    var body: some View {
        ZStack {
            if failed {
                Button("Retry", action: restart).buttonStyle(.borderedProminent)
            } else if ended {
                // Through `start`, which seeks back to the beginning and takes the audio session before it plays.
                Button("Replay") {
                    restart()
                    ended = false
                }.buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .id(ObjectIdentifier(player))
        .onReceive(player.publisher(for: \.status)) { failed = $0 == .failed || player.currentItem?.status == .failed }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime, object: player.currentItem)) { _ in ended = true }
        .onAppear {
            if let item = player.currentItem {
                ended = item.duration.isNumeric && player.currentTime() >= item.duration
                failed = item.status == .failed
            }
        }
    }
}

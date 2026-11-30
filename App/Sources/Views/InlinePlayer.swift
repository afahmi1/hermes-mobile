import AVFoundation
import SwiftUI

/// Video and audio inside a message, played from the bridge. The bridge serves Range, so a long video scrubs
/// without downloading whole. Quick Look stays one tap away for anything else.
struct InlinePlayer: View {
    let request: URLRequest
    let name: String
    let video: Bool
    @State private var player: AVPlayer?
    @State private var poster: UIImage?
    @State private var playing = false
    @State private var fullScreen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let box = MediaFit.video(aspect: poster.map { $0.size.width / max($0.size.height, 1) })
        ZStack {
            if video {
                if let poster, player == nil {
                    Image(uiImage: poster).resizable().scaledToFill()
                        .frame(width: box.width, height: box.height).clipped()
                } else if let player {
                    VideoPlayerView(player: player).onDisappear { player.pause() }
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
        .onTapGesture { video ? start() : toggleAudio() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(video ? "Video \(name)" : "Audio \(name)")
        .accessibilityHint(video ? "Plays it" : (playing ? "Pauses" : "Plays"))
        .accessibilityAddTraits(.startsMediaSession)
        .task { if video { await loadPoster() } }
        .fullScreenCover(isPresented: $fullScreen) {
            if let player { FullVideo(player: player, name: name) }
        }
        .contextMenu {
            Button { fullScreen = true; start() } label: { Label("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") }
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
        let item = AVURLAsset(url: request.url!, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let next = AVPlayer(playerItem: AVPlayerItem(asset: item))
        player = next
        next.play()
        playing = true
        if !reduceMotion { fullScreen = false }
    }

    private func toggleAudio() {
        if player == nil { start() }
        else if playing { player?.pause(); playing = false } else { player?.play(); playing = true }
    }

    private var headers: [String: String] {
        request.allHTTPHeaderFields ?? [:]
    }

    private func loadPoster() async {
        guard let url = request.url else { return }
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 600, height: 600)
        if let cg = try? await gen.image(at: .zero).image { poster = UIImage(cgImage: cg) }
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
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            VideoPlayerView(player: player).ignoresSafeArea()
            Button { player.pause(); dismiss() } label: {
                Image(systemName: "xmark.circle.fill").font(.title).padding()
            }
            .accessibilityLabel("Close \(name)")
        }
    }
}

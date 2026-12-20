import AVFoundation
import SwiftUI

/// Video and audio inside a message, played from the bridge. The bridge serves Range, so a long video scrubs
/// without downloading whole. Quick Look is always near: the eye on the audio row, a long press on either, and the
/// fallback beside the system's reason when a clip can't play.
struct InlinePlayer: View {
    let request: URLRequest
    let name: String
    let video: Bool
    /// The whole file on the phone, for Quick Look (the file card's download).
    let download: () async throws -> URL
    @StateObject private var playback = AttachmentPlayback()
    private var player: AVPlayer? { playback.player }
    @State private var poster: UIImage?
    @Environment(\.scenePhase) private var phase
    private var playing: Bool { playback.playing }
    @State private var fullScreen = false
    @State private var preview: URL?
    @State private var fetching = false
    @State private var fetchProblem: String?

    var body: some View {
        Group { if video { videoTile } else { audioRow } }
            .quickLookPreview($preview)
            .onDisappear { if !fullScreen { playback.pause() } }
            .onChange(of: phase) { _, phase in if phase == .background { playback.pause() } }
            .contextMenu {
                if video { Button { fullScreen = true; start() } label: { Label("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") } }
                Button(action: quickLook) { Label("Open in Quick Look", systemImage: "eye") }
            }
    }

    /// Spoken state for the play control: what it is doing, where it is, or why it can't.
    private var state: String {
        if let failure = playback.failure { return "Couldn't play: \(failure)" }
        if playback.waiting { return "Loading" }
        return "\(playing ? "Playing" : "Paused"), \(MediaWords.spoken(playback.elapsed)) of \(MediaWords.spoken(playback.duration))"
    }

    private var fraction: Double {
        guard let total = playback.duration, total > 0 else { return 0 }
        return min(1, playback.elapsed / total)
    }

    private var videoTile: some View {
        let box = MediaFit.video(aspect: poster.map { $0.size.width / max($0.size.height, 1) })
        return ZStack {
            if let poster, player == nil {
                Image(uiImage: poster).resizable().scaledToFill()
                    .frame(width: box.width, height: box.height).clipped()
                Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white)
            } else if let player {
                if !fullScreen {
                    VideoPlayerView(player: player)
                    if playback.failure == nil { PlaybackStatus(player: player, restart: start) }
                }
            } else {
                HMDesign.panel.overlay { Image(systemName: "film").font(.title2).foregroundStyle(HMDesign.text2) }
            }
            if playback.waiting && !fullScreen { ProgressView().tint(.white) }
        }
        // A fixed box from the video's shape. A fill image with only a minimum height measured differently on every
        // layout pass, and the newest video at the bottom of a chat bounced up and down.
        .frame(width: box.width, height: box.height)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .onTapGesture { toggle() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Video \(name)")
        .accessibilityValue(state)
        .accessibilityHint(playing ? "Pauses playback" : "Starts playback")
        .accessibilityAddTraits([.isButton, .startsMediaSession])
        .overlay(alignment: .bottom) {
            if player != nil, playback.failure == nil, !fullScreen {
                ProgressLine(fraction: fraction, track: .white.opacity(0.35), fill: .white).padding(.horizontal, 10).padding(.bottom, 8)
            }
        }
        .overlay {
            if let failure = playback.failure {
                problem(failure).padding(10).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10)).padding(8)
            } else if let fetchProblem {
                Text(fetchProblem).font(.caption2).padding(8).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .frame(maxHeight: .infinity, alignment: .bottom).padding(8)
            }
        }
        .overlay(alignment: .topTrailing) {
            if playback.failure == nil {
                Button { start(); fullScreen = true } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").padding(12).background(.thinMaterial, in: Circle())
                }.accessibilityLabel("Full screen").padding(4)
            }
        }
        .task { await loadPoster() }
        .fullScreenCover(isPresented: $fullScreen) {
            if let player { FullVideo(player: player, name: name, restart: start, toggle: toggle, playing: playing) }
        }
    }

    private var audioRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button(action: toggle) {
                    HStack(spacing: 10) {
                        Group {
                            if playback.waiting { ProgressView() }
                            else { Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill").font(.title2) }
                        }
                        .foregroundStyle(HMDesign.accent).frame(width: 28, height: 28)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            ProgressLine(fraction: fraction, track: HMDesign.text2.opacity(0.25), fill: HMDesign.accent)
                            HStack {
                                Text(MediaWords.clock(playback.elapsed))
                                Spacer(minLength: 8)
                                Text(MediaWords.clock(playback.duration))
                            }
                            .font(HMDesign.number(.caption2)).foregroundStyle(HMDesign.text2)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Audio \(name)")
                .accessibilityValue(state)
                .accessibilityHint(playing ? "Pauses playback" : "Starts playback")
                .accessibilityAddTraits(.startsMediaSession)
                if playback.failure == nil {
                    Button(action: quickLook) {
                        Group { if fetching { ProgressView() } else { Image(systemName: "eye") } }
                            .foregroundStyle(HMDesign.text2).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open \(name) in Quick Look")
                }
            }
            if let failure = playback.failure { problem(failure) }
            else if let fetchProblem { Text(fetchProblem).font(.caption2).foregroundStyle(HMDesign.dangerText) }
        }
        .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 8)
        .frame(maxWidth: 300, alignment: .leading)
        .hmPanel(radius: 12)
        .task { await playback.loadDuration(request) }
    }

    /// The system's reason for a clip that can't play, and Quick Look in its place.
    private func problem(_ failure: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text("Couldn't play: \(failure)").font(.caption2).foregroundStyle(HMDesign.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(HMDesign.danger).accessibilityHidden(true)
            }
            HStack(spacing: 8) {
                Button(action: quickLook) {
                    if fetching { ProgressView() } else { Label("Open in Quick Look", systemImage: "eye") }
                }
                .accessibilityLabel("Open \(name) in Quick Look")
                Button("Retry", action: start).accessibilityLabel("Retry \(name)")
            }
            .font(.caption.weight(.semibold)).buttonStyle(.bordered).controlSize(.small)
            if let fetchProblem { Text(fetchProblem).font(.caption2).foregroundStyle(HMDesign.dangerText) }
        }
    }

    private func start() {
        playback.start(request)
    }

    private func toggle() {
        if playing { playback.pause() } else { start() }
    }

    /// Quick Look plays its own copy, so the inline one pauses. A file the phone already has opens at once.
    private func quickLook() {
        guard !fetching else { return }
        playback.pause()
        if let url = request.url, url.isFileURL { preview = url; return }
        fetching = true
        fetchProblem = nil
        Task { @MainActor in
            defer { fetching = false }
            do { preview = try await download() } catch { fetchProblem = "Couldn't open: \(error.localizedDescription)" }
        }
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

/// A clip's progress as a 2 pt line: the played part in `fill`, the rest a hairline track. Drawn as shapes, so it
/// renders the same in snapshots and never changes the row's height.
private struct ProgressLine: View {
    let fraction: Double
    let track: Color
    let fill: Color
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(fill).frame(width: max(0, min(1, fraction)) * g.size.width)
            }
        }
        .frame(height: 2)
        .accessibilityHidden(true)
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

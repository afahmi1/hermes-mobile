import Combine
import AVFoundation
import ImageIO
import os
import SwiftUI

/// Exact sizes for media in the transcript. A tile whose height depends on what the list proposes (scaledToFit in a
/// max frame, scaledToFill with only a min height) measures differently on each layout pass of the lazy stack. At the
/// bottom of a chat that re-triggers the stay-on-newest snap every time: the newest photo or video bounced up and
/// down. Every tile gets a fixed width and height from the media's shape, the same before, during and after loading.
enum MediaFit {
    /// A photo shown alone: never blown up past its real size, at most 240 wide and 220 tall, shape kept.
    static func photo(_ pixels: CGSize, maxWidth: CGFloat = 240, maxHeight: CGFloat = 220) -> CGSize {
        guard pixels.width > 0, pixels.height > 0 else { return CGSize(width: 110, height: 110) }
        let scale = min(1, maxWidth / pixels.width, maxHeight / pixels.height)
        return CGSize(width: max(44, (pixels.width * scale).rounded()), height: max(44, (pixels.height * scale).rounded()))
    }

    /// A video box from its shape: landscape fills 300 wide, portrait stands 320 tall. Unknown shape: 16:9.
    static func video(aspect: CGFloat?) -> CGSize {
        guard let a = aspect, a.isFinite, a > 0 else { return CGSize(width: 300, height: 169) }
        if a >= 1 { return CGSize(width: 300, height: max(120, (300 / a).rounded())) }
        return CGSize(width: max(140, (320 * a).rounded()), height: 320)
    }

    private static var cache: [URL: CGSize] = [:]

    /// A local image's size in pixels (EXIF orientation applied) from its header, without decoding it.
    @MainActor static func pixelSize(_ url: URL) -> CGSize? {
        if let known = cache[url] { return known }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? CGFloat, let h = props[kCGImagePropertyPixelHeight] as? CGFloat
        else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? UInt32 ?? 1
        let size = (5...8).contains(orientation) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        cache[url] = size
        return size
    }
}

/// Horizontal scrollers inside a message (tables, code, photo rows) report when a finger is moving them, so the
/// chat's swipe-left-for-times gesture leaves them alone.
@MainActor enum SidewaysScroll {
    static var activeUntil = Date.distantPast
    static var active: Bool { Date() < activeUntil }
}

extension View {
    /// Marks a horizontal ScrollView as owning sideways swipes while it is touched or gliding.
    @ViewBuilder func ownsSidewaysSwipes() -> some View {
        if #available(iOS 18.0, *) {
            onScrollPhaseChange { _, phase in
                SidewaysScroll.activeUntil = phase == .idle ? Date().addingTimeInterval(0.25) : .distantFuture
            }
        } else {
            self
        }
    }
}

/// ImageIO keeps the compressed source. Decode only the frame being displayed.
actor GIFFrames {
    private let source: CGImageSource
    let count: Int

    init?(_ data: Data) {
        guard data.starts(with: Data("GIF8".utf8)),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 1 else { return nil }
        self.source = source
        count = CGImageSourceGetCount(source)
    }

    func frame(_ index: Int, pixels: Int) -> (UIImage, Double)? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: pixels,
                                        kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] ?? gif?[kCGImagePropertyGIFDelayTime]) as? Double ?? 0.1
        return (UIImage(cgImage: cg), delay > 0 ? max(0.01, delay) : 0.1)
    }
}

struct GIFPlayback: View {
    let frames: GIFFrames
    let poster: UIImage
    let pixels: Int
    let playing: Bool
    @Environment(\.scenePhase) private var phase
    @State private var index = 0
    @State private var current: UIImage?

    var body: some View {
        Image(uiImage: current ?? poster).resizable()
            .task(id: playing && phase == .active) {
                guard playing && phase == .active else { return }
                var deadline = ContinuousClock.now
                while !Task.isCancelled, let (image, seconds) = await frames.frame(index, pixels: pixels) {
                    guard !Task.isCancelled else { return }
                    current = image
                    deadline = max(deadline, .now - .milliseconds(50)) + .seconds(seconds)
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    index = (index + 1) % frames.count
                }
            }
    }
}


/// One inline player's state. It takes the app's audio session through InlineAudio before it plays (sound through the
/// silent switch) and hands it back when it pauses, ends, fails or goes away. The row reads the clock, the length and,
/// when the item fails, the system's reason from here.
@MainActor final class AttachmentPlayback: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var playing = false
    /// Play was asked for and the player is waiting for data.
    @Published private(set) var waiting = false
    @Published private(set) var elapsed: Double = 0
    /// The clip's length: from the file's header before the first play, then from the player.
    @Published private(set) var duration: Double?
    /// The system's reason, set when the item fails and cleared by the next start.
    @Published private(set) var failure: String?
    private var observation: AnyCancellable?
    private var clock: TimeWatch?
    private var asset: AVURLAsset?
    /// This player's key in InlineAudio.
    private let id = UUID().uuidString

    deinit {
        let id = self.id
        Task { @MainActor in InlineAudio.shared.stopped(id) }
    }

    func start(_ request: URLRequest) {
        if let player, failure == nil, player.currentItem?.status != .failed, player.status != .failed {
            if let item = player.currentItem, item.duration.isNumeric, player.currentTime() >= item.duration {
                player.seek(to: .zero)
            }
            hold()
            player.play()
            return
        }
        if player != nil { asset = nil }
        failure = nil
        elapsed = 0
        guard let asset = asset(for: request) else { return }
        let item = AVPlayerItem(asset: asset)
        let next = AVPlayer(playerItem: item)
        // A KVO value is stale by the time it reaches the main queue, so each change re-reads the player itself.
        observation = Publishers.Merge(next.publisher(for: \.timeControlStatus).map { _ in () },
                                       item.publisher(for: \.status).map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak next] in
                guard let self, let next, self.player === next else { return }
                self.sync(next)
            }
        clock = TimeWatch(next, every: 0.25) { [weak self] time in
            MainActor.assumeIsolated {
                let seconds = time.seconds
                guard let self, seconds.isFinite, abs(seconds - self.elapsed) >= 0.05 else { return }
                self.elapsed = max(0, seconds)
            }
        }
        player = next
        #if DEBUG
        DebugMediaLog.watch(next, tag: String(request.url?.lastPathComponent.prefix(12) ?? "?"))
        #endif
        hold()
        next.play()
    }

    func pause() { player?.pause() }

    /// The length from the file's header, so the row shows it before the first play. A failure stays quiet here:
    /// playing reports it with the system's reason.
    func loadDuration(_ request: URLRequest) async {
        guard duration == nil, let asset = asset(for: request),
              let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0 else { return }
        if duration == nil { duration = seconds }
    }

    /// Before `play()`: the category is set before any sound starts. Voice mode starting pauses this player.
    private func hold() {
        InlineAudio.shared.played(id) { [weak self] in self?.player?.pause() }
    }

    private func sync(_ player: AVPlayer) {
        let item = player.currentItem
        if item?.status == .failed || player.status == .failed {
            let reason = MediaWords.reason(item?.error ?? player.error)
            if failure != reason { failure = reason }
        }
        if let seconds = item?.duration.seconds, seconds.isFinite, seconds > 0, duration != seconds { duration = seconds }
        let now = player.timeControlStatus != .paused && failure == nil
        let stalled = now && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if playing != now { playing = now }
        if waiting != stalled { waiting = stalled }
        if now { hold() } else { InlineAudio.shared.stopped(id) }
    }

    func asset(for request: URLRequest) -> AVURLAsset? {
        if let asset { return asset }
        guard let url = request.url else { return nil }
        let next = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": request.allHTTPHeaderFields ?? [:]])
        asset = next
        return next
    }
}

/// A periodic time observer that is removed with its owner, so a row going away never leaves one on a player.
private final class TimeWatch {
    private let player: AVPlayer
    private let token: Any

    init(_ player: AVPlayer, every seconds: Double, _ tick: @escaping @Sendable (CMTime) -> Void) {
        self.player = player
        token = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: seconds, preferredTimescale: 600),
                                               queue: .main, using: tick)
    }

    deinit { player.removeTimeObserver(token) }
}

#if DEBUG
/// Debug builds only: each inline player's item status, error and clock go to the unified log, so a simulator run
/// against a scratch bridge names the stage that failed. Read with
/// `xcrun simctl spawn <udid> log stream --predicate 'subsystem == "local.hermes.media"'` (Tests/media_sim_probe.py).
@MainActor enum DebugMediaLog {
    static let log = Logger(subsystem: "local.hermes.media", category: "playback")
    private static var watches: [ObjectIdentifier: NSKeyValueObservation] = [:]

    static func watch(_ player: AVPlayer, tag: String) {
        guard let item = player.currentItem else { return }
        watches[ObjectIdentifier(item)] = item.observe(\.status, options: [.initial, .new]) { item, _ in
            let status = item.status == .readyToPlay ? "readyToPlay" : item.status == .failed ? "failed" : "unknown"
            let error = item.error.map { error -> String in
                let e = error as NSError
                let under = (e.userInfo[NSUnderlyingErrorKey] as? NSError).map { " underlying \($0.domain) \($0.code)" } ?? ""
                return "\(e.domain) \(e.code) \(e.localizedDescription) | \(e.localizedFailureReason ?? "-")\(under)"
            } ?? "none"
            log.notice("HMMedia \(tag, privacy: .public) item \(status, privacy: .public) error \(error, privacy: .public)")
        }
        Task { @MainActor [weak player] in
            for _ in 0..<8 {
                try? await Task.sleep(for: .seconds(1))
                guard let player else { return }
                let size = player.currentItem?.presentationSize ?? .zero
                log.notice("HMMedia \(tag, privacy: .public) t=\(player.currentTime().seconds, privacy: .public) rate=\(player.rate, privacy: .public) size=\(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public)")
            }
        }
    }
}
#endif

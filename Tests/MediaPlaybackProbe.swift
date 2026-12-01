import AVFoundation
import UIKit

/// Compile with MediaFit.swift for the simulator and pass two GIF paths and one MP4 path.
@main struct MediaPlaybackProbe {
    @MainActor static func main() async throws {
        for path in CommandLine.arguments[1...2] {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            let frames = GIFFrames(bytes)!
            var distinct = Set<Data>()
            var duration = 0.0
            for index in 0..<frames.count {
                let (frame, delay) = await frames.frame(index, pixels: 128)!
                precondition(max(frame.size.width, frame.size.height) <= 128)
                distinct.insert(frame.pngData()!)
                duration += delay
            }
            precondition(distinct.count > 1 && duration > 0)
            print(URL(fileURLWithPath: path).lastPathComponent, frames.count, "frames,", distinct.count, "distinct,", duration, "seconds")
        }
        let request = URLRequest(url: URL(fileURLWithPath: CommandLine.arguments[3]))
        let playback = AttachmentPlayback()
        let asset = playback.asset(for: request)!
        let duration = try await asset.load(.duration)
        playback.start(request)
        let player = playback.player!
        for _ in 0..<100 where player.currentTime().seconds < 0.1 {
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(player.currentTime().seconds >= 0.1)
        let position = player.currentTime()
        playback.start(request)
        precondition(playback.player === player && player.currentTime() >= position)
        precondition(player.currentItem?.asset === asset)
        player.pause()
        await player.seek(to: duration, toleranceBefore: .zero, toleranceAfter: .zero)
        playback.start(request)
        try await Task.sleep(for: .milliseconds(200))
        precondition(player.currentTime() < duration && player.rate > 0)
        print("MP4 advanced to", position.seconds, "seconds, retained player and asset, replayed at", player.currentTime().seconds)
        player.pause()
        let retry = AttachmentPlayback()
        retry.start(URLRequest(url: request.url!.appendingPathExtension("missing")))
        let failed = retry.player!
        for _ in 0..<100 where failed.currentItem?.status != .failed {
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(failed.currentItem?.status == .failed)
        retry.start(request)
        precondition(retry.player !== failed)
        for _ in 0..<100 where retry.player!.currentTime().seconds < 0.1 {
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(retry.player!.currentTime().seconds >= 0.1)
        print("Retry advanced after failed item")
    }
}

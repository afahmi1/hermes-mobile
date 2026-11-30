// media_helper: the macOS half of the media digest (bridge_digest.py). Compiled once with swiftc and cached by the
// hash of this file. Two jobs ffmpeg can't do well on this Mac:
//
//   media_helper ocr <image>...
//       Apple Vision text recognition (accurate, language correction off so "atlas-demo.dev" stays as written).
//       Prints one JSON object per image: {"path", "lines": [{"text", "confidence", "box": [x, y, w, h]}]},
//       box in 0..1 image coordinates with the origin at the top left.
//
//   media_helper frames <video> <out dir> <max long edge> <seconds>...
//       Exact frames through AVFoundation: HDR (PQ, HLG, Dolby Vision) tone mapped to SDR, rotation applied, the
//       primary view of a spatial (MV-HEVC) video. Prints {"ok", "frames": [{"requested", "actual", "path"}]}.
//       "actual" is the presentation time of the frame decoded, not the time asked for.
import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

func emit(_ object: Any) {
    if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
       let text = String(data: data, encoding: .utf8) {
        print(text)
        fflush(stdout)
    }
}

func ocr(_ paths: [String]) {
    for path in paths {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            emit(["path": path, "error": "unreadable"])
            continue
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.006
        if #available(macOS 13.0, *) { request.automaticallyDetectsLanguage = true }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            emit(["path": path, "error": "\(error.localizedDescription)"])
            continue
        }
        var lines: [[String: Any]] = []
        for observation in request.results ?? [] {
            guard let best = observation.topCandidates(1).first else { continue }
            let b = observation.boundingBox
            lines.append(["text": best.string, "confidence": Double(best.confidence),
                          "box": [Double(b.minX), Double(1 - b.maxY), Double(b.width), Double(b.height)]])
        }
        // Reading order: top to bottom, then left to right within a row.
        lines.sort {
            let a = $0["box"] as! [Double], b = $1["box"] as! [Double]
            if abs(a[1] - b[1]) > 0.01 { return a[1] < b[1] }
            return a[0] < b[0]
        }
        emit(["path": path, "lines": lines])
    }
}

func frames(_ video: String, _ outDir: String, _ maxEdge: Int, _ times: [Double]) {
    let asset = AVURLAsset(url: URL(fileURLWithPath: video))
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    if maxEdge > 0 { generator.maximumSize = CGSize(width: maxEdge, height: maxEdge) }
    if #available(macOS 15.0, *) { generator.dynamicRangePolicy = .forceSDR }
    var out: [[String: Any]] = []
    var failures = 0
    for (index, seconds) in times.enumerated() {
        let requested = CMTime(seconds: seconds, preferredTimescale: 600)
        var actual = CMTime.zero
        var grabbed: CGImage?
        let done = DispatchSemaphore(value: 0)
        generator.generateCGImageAsynchronously(for: requested) { image, time, _ in
            grabbed = image
            actual = time
            done.signal()
        }
        done.wait()
        do {
            guard let image = grabbed else { throw CocoaError(.fileReadCorruptFile) }
            let path = (outDir as NSString).appendingPathComponent(String(format: "f%05d.jpg", index))
            let url = URL(fileURLWithPath: path) as CFURL
            guard let dest = CGImageDestinationCreateWithURL(url, UTType.jpeg.identifier as CFString, 1, nil) else {
                failures += 1
                continue
            }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
            if CGImageDestinationFinalize(dest) {
                out.append(["requested": seconds, "actual": actual.seconds.isFinite ? actual.seconds : seconds,
                            "path": path])
            } else {
                failures += 1
            }
        } catch {
            failures += 1
        }
    }
    emit(["ok": failures == 0, "frames": out, "failed": failures])
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write("usage: media_helper ocr <image>... | frames <video> <dir> <max> <t>...\n".data(using: .utf8)!)
    exit(2)
}
switch args[1] {
case "ocr":
    ocr(Array(args.dropFirst(2)))
case "frames" where args.count >= 5:
    frames(args[2], args[3], Int(args[4]) ?? 0, args.dropFirst(5).compactMap { Double($0) })
case "version":
    print("1")
default:
    exit(2)
}

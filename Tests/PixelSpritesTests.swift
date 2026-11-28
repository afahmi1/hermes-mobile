import SwiftUI

/// The sprites' drawings: eight distinct frames on the 16 × 12 grid, every key inked, and the
/// rainbow trout a true reskin of the salmon (same cells every frame, its own silver and pink).
@main
enum PixelSpritesTests {
    static func main() {
        for art in SpriteArt.allCases {
            let frames = art.frames
            precondition(frames.count == 8, "\(art) has \(frames.count) frames")
            precondition(Set(frames.map { $0.map { String($0) } }).count == 8, "\(art) repeats a frame")
            for (index, frame) in frames.enumerated() {
                precondition(frame.count == SpriteArt.height && frame.allSatisfy { $0.count == SpriteArt.width }, "\(art) frame \(index) size")
                for key in frame.joined() where key != "." {
                    precondition(art.ink[key] != nil, "\(art) frame \(index) key \(key) has no color")
                }
            }
        }
        for (salmon, trout) in zip(SpriteArt.salmon.frames, SpriteArt.trout.frames) {
            for (a, b) in zip(salmon.joined(), trout.joined()) {
                precondition((a == ".") == (b == "."), "the trout must fill exactly the salmon's cells")
            }
            precondition(salmon != trout, "the trout has its own colors")
        }
        // The band runs from the gill cover to the tail along the widest row; flanks and belly are silver.
        let trout = SpriteArt.trout.frames[0]
        precondition(trout[6][3] == "C" && (4...10).allSatisfy { trout[6][$0] == "P" }, "pink band")
        func chroma(_ rgb: UInt32) -> Int {
            let c = [Int(rgb >> 16 & 255), Int(rgb >> 8 & 255), Int(rgb & 255)]
            return c.max()! - c.min()!
        }
        for key: Character in ["V", "W", "R", "L"] { precondition(chroma(SpriteArt.trout.ink[key]!) < 20, "\(key) is silver") }
        precondition(chroma(SpriteArt.trout.ink["P"]!) > 80, "the band is pink")
        precondition(ThinkingStyle(rawValue: "trout") == .trout && ThinkingStyle.trout.title == "Trout")
        precondition(SpriteArt.trout.swims && SpriteArt.salmon.swims && !SpriteArt.macaw.swims)
        print("PixelSprites: salmon, macaw and rainbow trout, 8 frames each; the trout swims the salmon's frames in silver and pink")
    }
}

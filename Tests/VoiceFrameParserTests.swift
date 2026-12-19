import Foundation

/// The shared stream fixture (docs/voice/fixtures, CONTRACT.md "Wire: the audio stream"): the parser
/// fed stream.bin in any split must produce exactly stream.expected.json.
@main
struct VoiceFrameParserTests {
    static func main() throws {
        let stream = try Data(contentsOf: URL(fileURLWithPath: "docs/voice/fixtures/stream.bin"))
        let expectedJSON = try Data(contentsOf: URL(fileURLWithPath: "docs/voice/fixtures/stream.expected.json"))
        let expected = try JSONSerialization.jsonObject(with: expectedJSON) as! [String: Any]
        let expectedFrames = expected["frames"] as! [[String: Any]]
        precondition(stream.count == expected["total_bytes"] as! Int, "fixture size")

        for split in [1, 7, 4096, stream.count] {
            let frames = try parse(stream, split: split)
            check(frames, against: expectedFrames, label: "split \(split)")
            let pcm = frames.reduce(0) { total, frame in
                if case .pcm(let data) = frame { return total + data.count }
                return total
            }
            precondition(pcm == expected["pcm_bytes"] as! Int, "pcm bytes for split \(split)")
        }

        // The fixture has no frame of an unknown type, so splice some in at frame boundaries (start,
        // after the first event, before the end) and check they vanish in every split.
        let boundaries = frameBoundaries(stream)
        var spliced = Data()
        let junk: [(UInt8, Int)] = [(3, 0), (0, 5), (255, 70_000), (9, 4096)]
        var junkIndex = 0
        for (offset, boundary) in boundaries.enumerated() {
            if [0, 1, boundaries.count - 2].contains(offset) || offset == 6 {
                let (type, length) = junk[junkIndex % junk.count]
                junkIndex += 1
                spliced.append(frame(type: type, payload: Data(repeating: 0x41, count: length)))
            }
            spliced.append(stream[boundary.lowerBound..<boundary.upperBound])
        }
        precondition(spliced.count > stream.count, "junk spliced in")
        for split in [1, 7, 4096, spliced.count] {
            check(try parse(spliced, split: split), against: expectedFrames, label: "spliced split \(split)")
        }

        // Events decode; the unknown event is ignored (decodes to .unknown and nothing else).
        let events = try parse(stream, split: stream.count).compactMap { frame -> VoiceStreamEvent? in
            if case .event(let json) = frame { return VoiceStreamEvent.decode(json) }
            return nil
        }
        precondition(events.count == 8, "eight events")
        guard case .sentenceStart(let first) = events[0] else { preconditionFailure("first event") }
        precondition(first == .init(index: 0, utteranceID: "u_ack1", turnID: "turn_a", kind: "ack",
                                    spoken: "Checking that now."))
        guard case .sentenceStart(let reply) = events[2] else { preconditionFailure("reply event") }
        precondition(reply.spoken == "I found it. It’s in the scroll handler — café test.", "UTF-8 survives")
        precondition(events[1] == .keepalive)
        precondition(events[3] == .turnEnd(turnID: "turn_a"))
        precondition(events[5] == .flushed)
        precondition(events[6] == .unknown(type: "future_event_clients_must_ignore"))
        precondition(events[7] == .end)
        precondition(VoiceStreamEvent.decode(Data("not json".utf8)) == .unknown(type: ""))
        precondition(VoiceStreamEvent.decode(Data(#"{"type":"sentence_start","index":4,"utterance_id":"u","kind":"status","spoken":"Hi","extra":[1]}"#.utf8))
                     == .sentenceStart(.init(index: 4, utteranceID: "u", turnID: nil, kind: "status", spoken: "Hi")),
                     "say lines have no turn_id; unknown keys are ignored")

        // A corrupt length is an error, not a 4 GB allocation.
        var parser = VoiceFrameParser()
        var threw = false
        do { _ = try parser.feed(Data([2, 0xFF, 0xFF, 0xFF, 0xFF])) } catch { threw = true }
        precondition(threw, "an oversize frame throws")
        precondition(parser.bufferedBytes == 0, "and the parser resets")
        print("VoiceFrameParser: ok")
    }

    static func parse(_ data: Data, split: Int) throws -> [VoiceFrameParser.Frame] {
        var parser = VoiceFrameParser()
        var frames: [VoiceFrameParser.Frame] = []
        var index = data.startIndex
        while index < data.endIndex {
            let end = min(index + split, data.endIndex)
            frames += try parser.feed(data[index..<end])
            index = end
        }
        precondition(parser.bufferedBytes == 0, "nothing left over")
        return frames
    }

    static func check(_ frames: [VoiceFrameParser.Frame], against expected: [[String: Any]], label: String) {
        precondition(frames.count == expected.count, "\(label): \(frames.count) frames, expected \(expected.count)")
        for (frame, want) in zip(frames, expected) {
            switch frame {
            case .event(let json):
                precondition(want["frame"] as? String == "event", "\(label): expected \(want)")
                let got = try! JSONSerialization.jsonObject(with: json) as! NSDictionary
                precondition(got == (want["json"] as! NSDictionary), "\(label): event \(got) != \(want)")
            case .pcm(let data):
                precondition(want["frame"] as? String == "pcm", "\(label): expected \(want)")
                precondition(data.count == want["bytes"] as! Int, "\(label): pcm size")
                precondition(Int(data.first!) == want["first"] as! Int, "\(label): first byte")
                precondition(Int(data.last!) == want["last"] as! Int, "\(label): last byte")
            }
        }
    }

    static func frameBoundaries(_ data: Data) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var index = 0
        let bytes = [UInt8](data)
        while index < bytes.count {
            let length = bytes[(index + 1)...(index + 4)].reduce(0) { $0 << 8 | Int($1) }
            ranges.append(index..<(index + 5 + length))
            index += 5 + length
        }
        return ranges
    }

    static func frame(type: UInt8, payload: Data) -> Data {
        let n = UInt32(payload.count)
        return Data([type, UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]) + payload
    }
}

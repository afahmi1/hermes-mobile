import Foundation

/// Reads the voice audio stream (`GET /m/voice/sessions/<vs>/audio`, docs/voice/CONTRACT.md "Wire:
/// the audio stream"). A frame is 1 byte type, 4 bytes big-endian payload length, then the payload.
/// Type 1 is a UTF-8 JSON event, type 2 is PCM (s16le, mono, 24 kHz). Any other type is skipped
/// without buffering its payload. Bytes may arrive in any split; frames come out whole and in order.
struct VoiceFrameParser {
    enum Frame: Equatable, Sendable {
        case event(Data)
        case pcm(Data)
    }

    enum ParseError: Error, Equatable {
        /// A length this large means the stream is corrupt; the caller drops the connection.
        case frameTooLarge(type: UInt8, length: Int)
    }

    static let eventType: UInt8 = 1
    static let pcmType: UInt8 = 2
    static let headerLength = 5
    /// 8 MB, about three minutes of 24 kHz audio in one frame: far above anything the bridge sends.
    static let maxPayload = 8 << 20

    private var pending: [UInt8] = []
    private var start = 0
    private var header: (type: UInt8, length: Int)?
    private var skipping = 0
    private(set) var skippedFrames = 0

    /// Bytes held for a frame that has not finished arriving.
    var bufferedBytes: Int { pending.count - start }

    mutating func feed(_ chunk: Data) throws -> [Frame] {
        var frames: [Frame] = []
        var input = chunk[...]
        if skipping > 0 {
            let drop = min(skipping, input.count)
            skipping -= drop
            input = input.dropFirst(drop)
        }
        pending.append(contentsOf: input)
        while true {
            if skipping > 0 {
                let drop = min(skipping, pending.count - start)
                skipping -= drop
                start += drop
                if skipping > 0 { break }
            }
            if header == nil {
                guard pending.count - start >= Self.headerLength else { break }
                let type = pending[start]
                var length = 0
                for offset in 1...4 { length = length << 8 | Int(pending[start + offset]) }
                start += Self.headerLength
                guard length <= Self.maxPayload else {
                    reset()
                    throw ParseError.frameTooLarge(type: type, length: length)
                }
                if type == Self.eventType || type == Self.pcmType {
                    header = (type, length)
                } else {
                    skippedFrames += 1
                    skipping = length
                    continue
                }
            }
            guard let current = header, pending.count - start >= current.length else { break }
            let payload = Data(pending[start..<(start + current.length)])
            start += current.length
            header = nil
            frames.append(current.type == Self.eventType ? .event(payload) : .pcm(payload))
        }
        compact()
        return frames
    }

    mutating func reset() {
        pending.removeAll(keepingCapacity: false)
        start = 0
        header = nil
        skipping = 0
        skippedFrames = 0
    }

    private mutating func compact() {
        guard start > 0 else { return }
        if start >= pending.count {
            pending.removeAll(keepingCapacity: true)
        } else {
            pending.removeFirst(start)
        }
        start = 0
    }
}

/// One JSON event from the audio stream. Unknown `type` values and unknown keys are ignored, as the
/// contract asks: they decode to `.unknown` and nothing acts on them.
enum VoiceStreamEvent: Equatable, Sendable {
    struct SentenceStart: Equatable, Sendable {
        var index: Int
        var utteranceID: String
        /// Absent for `say` lines.
        var turnID: String?
        /// `reply`, `ack`, `progress`, `status`, `notice` or `prompt`; kept raw so new kinds pass.
        var kind: String
        var spoken: String
    }

    case sentenceStart(SentenceStart)
    case turnEnd(turnID: String)
    case flushed
    case keepalive
    case end
    case unknown(type: String)

    static func decode(_ json: Data) -> VoiceStreamEvent {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let type = object["type"] as? String else { return .unknown(type: "") }
        switch type {
        case "sentence_start":
            guard let utterance = object["utterance_id"] as? String else { return .unknown(type: type) }
            return .sentenceStart(SentenceStart(
                index: (object["index"] as? NSNumber)?.intValue ?? 0,
                utteranceID: utterance,
                turnID: object["turn_id"] as? String,
                kind: object["kind"] as? String ?? "reply",
                spoken: object["spoken"] as? String ?? ""))
        case "turn_end":
            guard let turn = object["turn_id"] as? String else { return .unknown(type: type) }
            return .turnEnd(turnID: turn)
        case "flushed": return .flushed
        case "keepalive": return .keepalive
        case "end": return .end
        default: return .unknown(type: type)
        }
    }
}

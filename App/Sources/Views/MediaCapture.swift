import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

// The ways into a chat that aren't a picker: the voice recorder, the document scanner, drag and drop, and the
// progress line shown while a photo, video or file comes down from iCloud. ChatView only hooks these up.

/// What the composer shows while an attachment is being fetched: iCloud downloads, a long Files batch.
@MainActor @Observable final class MediaIntake {
    private(set) var label: String?
    /// 0...1, or nil while the amount isn't known.
    private(set) var fraction: Double?
    private var token = 0

    /// Shown only if the work is still going after a moment, so local items never flash a bar.
    func begin(_ label: String, fraction: Double? = nil, after delay: Duration = .milliseconds(400)) {
        token += 1
        let mine = token
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard mine == self.token else { return }
            self.label = label
            if let fraction { self.fraction = fraction }
        }
    }

    func update(_ fraction: Double) { self.fraction = min(1, max(0, fraction)) }

    func rename(_ label: String) { if self.label != nil { self.label = label } }

    func end() {
        token += 1
        label = nil
        fraction = nil
    }
}

struct ImportProgressRow: View {
    let intake: MediaIntake
    var body: some View {
        if let label = intake.label {
            HStack(spacing: HMDesign.small) {
                Image(systemName: "icloud.and.arrow.down").foregroundStyle(HMDesign.accent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(label).font(HMDesign.metadata).lineLimit(1).truncationMode(.middle)
                    if let fraction = intake.fraction { ProgressView(value: fraction).tint(HMDesign.accent) }
                    else { ProgressView().progressViewStyle(.linear).tint(HMDesign.accent) }
                }
                if let fraction = intake.fraction {
                    Text("\(Int(fraction * 100))%").font(HMDesign.metadata.monospacedDigit()).foregroundStyle(HMDesign.text2)
                }
            }
            .padding(.horizontal, HMDesign.gutter)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(intake.fraction.map { "\(label), \(Int($0 * 100)) percent" } ?? label)
        }
    }
}

// MARK: - Voice recorder

/// Records AAC in an .m4a, the format Voice Memos uses; the Mac transcribes it like a Telegram voice note.
@MainActor @Observable final class VoiceRecorder: NSObject, AVAudioRecorderDelegate {
    private(set) var recording = false
    private(set) var elapsed: TimeInterval = 0
    /// Recent input levels, 0...1, newest last, for the meter.
    private(set) var levels: [Float] = Array(repeating: 0, count: 28)
    var problem: String?
    private var recorder: AVAudioRecorder?
    private var meter: Task<Void, Never>?
    private var url: URL?
    private var borrowedSession = false

    static let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100,
                                          AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
                                          AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]

    func start() async -> Bool {
        guard !recording else { return true }
        guard await AVAudioApplication.requestRecordPermission() else {
            problem = "Allow microphone access in iPhone Settings to record."
            return false
        }
        do {
            // A clip playing in the chat stops and hands the session back before the recorder sets it up.
            InlineAudio.shared.voiceWillStart("recorder")
            borrowedSession = InlineAudio.shared.hasBaseHold
            try VoiceAudioSessionPlan.apply(VoiceAudioSessionPlan.recorderStart(borrowed: borrowedSession),
                                            to: .sharedInstance())
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(Self.filename())
            let r = try AVAudioRecorder(url: target, settings: Self.settings)
            r.delegate = self
            r.isMeteringEnabled = true
            guard r.record() else { throw CocoaError(.fileWriteUnknown) }
            recorder = r
            url = target
            recording = true
            elapsed = 0
            meter = Task { @MainActor [weak self] in
                while let self, self.recording, !Task.isCancelled {
                    self.tick()
                    try? await Task.sleep(for: .milliseconds(60))
                }
            }
            return true
        } catch {
            InlineAudio.shared.voiceDidEnd("recorder")
            problem = "The microphone couldn't start. Close other apps using it, then try again."
            return false
        }
    }

    private func tick() {
        guard let recorder else { return }
        recorder.updateMeters()
        // -50 dB and below reads as silence; 0 dB is full scale.
        let db = recorder.averagePower(forChannel: 0)
        levels.removeFirst()
        levels.append(max(0, min(1, (db + 50) / 50)))
        elapsed = recorder.currentTime
    }

    /// The finished recording, or nil if nothing usable was recorded.
    func stop() -> URL? {
        guard recording, let recorder else { return nil }
        let length = recorder.currentTime
        recorder.stop()
        finish()
        guard length >= 0.5, let url else { discard(); return nil }
        self.url = nil
        return url
    }

    func cancel() {
        recorder?.stop()
        finish()
        discard()
    }

    private func finish() {
        recording = false
        meter?.cancel()
        meter = nil
        recorder = nil
        let calls = VoiceAudioSessionPlan.stop(borrowed: borrowedSession || InlineAudio.shared.hasBaseHold)
        try? VoiceAudioSessionPlan.apply(calls, to: .sharedInstance())
        InlineAudio.shared.voiceDidEnd("recorder")
    }

    private func discard() {
        if let url { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        url = nil
    }

    static func filename(now: Date = Date()) -> String {
        let stamp = now.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        return "Voice \(stamp).m4a"
    }

    /// The recording as an attachment: inline when small, otherwise through the resumable upload.
    nonisolated static func attachment(from url: URL, uploads: Bool) throws -> SendAttachment {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else { throw FileImport.Failure.empty }
        let mime = MediaFormats.mime(for: UTType(filenameExtension: "m4a"), filename: url.lastPathComponent)
        if uploads {
            return try UploadFiles.adopt(url, filename: url.lastPathComponent, mime: mime, move: true)
        }
        guard size <= UploadFiles.inlineLimit else { throw FileImport.Failure.tooLarge(UploadFiles.inlineLimit) }
        return SendAttachment(mime: mime, filename: url.lastPathComponent, base64: try Data(contentsOf: url).base64EncodedString())
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in self.problem = "Recording stopped: the audio couldn't be saved." ; self.cancel() }
    }
}

/// Hold the mic to record and let go to attach, slide left to cancel; or tap Record and Stop.
struct VoiceRecorderSheet: View {
    let done: (URL) -> Void
    @State private var recorder = VoiceRecorder()
    @State private var slide: CGFloat = 0
    @State private var holding = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let cancelDistance: CGFloat = 110
    private var willCancel: Bool { holding && slide < -cancelDistance }

    var body: some View {
        VStack(spacing: HMDesign.medium) {
            HStack {
                Button("Cancel") { recorder.cancel(); dismiss() }.frame(minHeight: HMDesign.touch)
                Spacer()
                Text(time).font(.headline.monospacedDigit()).accessibilityLabel("Recorded \(Int(recorder.elapsed)) seconds")
                Spacer()
                Button("Attach") { attach() }.fontWeight(.semibold)
                    .disabled(!recorder.recording).frame(minHeight: HMDesign.touch)
            }
            LevelMeter(levels: recorder.levels, active: recorder.recording, reduceMotion: reduceMotion)
                .frame(height: 44)
                .accessibilityHidden(true)
            Text(hint).font(.footnote).foregroundStyle(willCancel ? HMDesign.danger : HMDesign.text2)
                .frame(maxWidth: .infinity)
            micButton
            if let problem = recorder.problem {
                Text(problem).font(.footnote).foregroundStyle(HMDesign.dangerText).multilineTextAlignment(.center)
            }
        }
        .padding(HMDesign.medium)
        .presentationDetents([.height(330)])
        .presentationDragIndicator(.visible)
        .onDisappear { recorder.cancel() }
    }

    private var time: String {
        let s = Int(recorder.elapsed)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private var hint: String {
        if willCancel { return "Release to cancel" }
        if holding { return "Release to attach · slide left to cancel" }
        if recorder.recording { return "Recording · tap Stop or Attach when done" }
        return "Hold to record, or tap to start"
    }

    private var micButton: some View {
        ZStack {
            Circle().fill(recorder.recording ? HMDesign.danger : HMDesign.accent)
                .frame(width: 84, height: 84)
                .scaleEffect(reduceMotion || !holding ? 1 : 1.12)
            Image(systemName: recorder.recording ? (holding ? "mic.fill" : "stop.fill") : "mic.fill")
                .font(.system(size: 32, weight: .semibold)).foregroundStyle(.white)
        }
        .offset(x: holding ? max(-cancelDistance - 30, min(0, slide)) : 0)
        .animation(reduceMotion ? nil : .spring(duration: 0.25), value: holding)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    slide = value.translation.width
                    guard !holding, !recorder.recording else { return }
                    holding = true
                    Task { _ = await recorder.start() }
                }
                .onEnded { value in
                    defer { holding = false; slide = 0 }
                    let tapped = abs(value.translation.width) < 8 && abs(value.translation.height) < 8
                    if holding && !tapped {
                        // A hold: release attaches, a slide past the line cancels.
                        if value.translation.width < -cancelDistance { recorder.cancel() } else { attach() }
                    } else if !holding && recorder.recording {
                        attach()   // tap while recording: stop and attach
                    }
                    // A quick tap that started recording keeps recording until Stop or Attach.
                }
        )
        .accessibilityElement()
        .accessibilityLabel(recorder.recording ? "Stop and attach recording" : "Record voice")
        .accessibilityHint(recorder.recording ? "Attaches the recording to your message" : "Starts recording. Tap again to stop.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if recorder.recording { attach() } else { Task { _ = await recorder.start() } }
        }
    }

    private func attach() {
        guard let url = recorder.stop() else {
            if recorder.problem == nil { recorder.problem = "That was too short to send. Hold a little longer." }
            return
        }
        done(url)
        dismiss()
    }
}

/// The input level as bars, newest on the right. With Reduce Motion it is one plain bar that changes length.
private struct LevelMeter: View {
    let levels: [Float]
    let active: Bool
    let reduceMotion: Bool

    var body: some View {
        if reduceMotion {
            GeometryReader { g in
                Capsule().fill(HMDesign.panel)
                    .overlay(alignment: .leading) {
                        Capsule().fill(HMDesign.accent).frame(width: g.size.width * CGFloat(levels.last ?? 0))
                    }
            }
            .frame(height: 8)
            .frame(maxHeight: .infinity)
        } else {
            HStack(alignment: .center, spacing: 3) {
                ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                    Capsule().fill(active ? HMDesign.accent : HMDesign.text2.opacity(0.4))
                        .frame(width: 4, height: max(4, CGFloat(level) * 44))
                }
            }
            .frame(maxWidth: .infinity)
            .animation(.linear(duration: 0.06), value: levels)
        }
    }
}

// MARK: - Document scanner

/// VisionKit's scanner (edge detection, perspective correction, multi-page), handing back the pages.
struct DocumentScanner: UIViewControllerRepresentable {
    let done: ([UIImage]?) -> Void

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let done: ([UIImage]?) -> Void
        init(_ done: @escaping ([UIImage]?) -> Void) { self.done = done }
        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            done((0..<scan.pageCount).map(scan.imageOfPage(at:)))
        }
        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) { done(nil) }
        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) { done(nil) }
    }

    static var isSupported: Bool { VNDocumentCameraViewController.isSupported }
    func makeCoordinator() -> Coordinator { Coordinator(done) }
    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let scanner = VNDocumentCameraViewController()
        scanner.delegate = context.coordinator
        return scanner
    }
    func updateUIViewController(_ controller: VNDocumentCameraViewController, context: Context) {}
}

enum ScanPDF {
    /// The pages as one PDF, each page at its scanned size, images stored as JPEG so a page stays a few hundred KB.
    /// Written to its own temporary folder (the caller deletes the folder once read).
    static func write(_ pages: [UIImage], now: Date = Date()) throws -> URL {
        guard !pages.isEmpty else { throw FileImport.Failure.empty }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = now.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute())
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        let url = folder.appendingPathComponent("Scan \(stamp).pdf")
        let first = pages[0].size
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: first))
        try renderer.writePDF(to: url) { context in
            for page in pages {
                let compact = page.jpegData(compressionQuality: 0.8).flatMap(UIImage.init(data:)) ?? page
                context.beginPage(withBounds: CGRect(origin: .zero, size: page.size), pageInfo: [:])
                compact.draw(in: CGRect(origin: .zero, size: page.size))
            }
        }
        return url
    }
}

// MARK: - Drag and drop

/// Whatever was dropped on the chat: files (any type, photos and videos as their original files, folders) and text
/// or web links, which go into the message box.
enum DropIntake {
    struct Result {
        var files: [URL] = []
        var texts: [String] = []
        var failed = 0
    }

    static func resolve(_ providers: [NSItemProvider]) async -> Result {
        var out = Result()
        for provider in providers {
            if let type = PastedFile.type(in: provider.registeredTypeIdentifiers) {
                do { out.files.append(try await PastedFile.load(provider, type: type)) } catch { out.failed += 1 }
            } else if provider.canLoadObject(ofClass: URL.self), let url = await object(URL.self, from: provider) {
                out.texts.append(url.absoluteString)
            } else if provider.canLoadObject(ofClass: String.self), let text = await object(String.self, from: provider) {
                out.texts.append(text)
            } else {
                out.failed += 1
            }
        }
        return out
    }

    private static func object<T: _ObjectiveCBridgeable>(_ type: T.Type, from provider: NSItemProvider) async -> T?
    where T._ObjectiveCType: NSItemProviderReading {
        await withCheckedContinuation { done in
            _ = provider.loadObject(ofClass: type) { value, _ in done.resume(returning: value) }
        }
    }
}

// MARK: - Portrait extras

extension PhotoExtras {
    /// The depth map and portrait matte of a Portrait photo as small PNG attachments named after it. Empty otherwise.
    static func attachments(for photo: Data, named name: String) -> [SendAttachment] {
        extras(photo).map { extra in
            SendAttachment(mime: "image/png", filename: PhotoExtras.name(for: extra, photo: name),
                           base64: extra.png.base64EncodedString())
        }
    }
}

import Testing
import Foundation
@testable import Domain
@testable import Protocols
@testable import Core
@testable import Infrastructure

/// End-to-end exercise of the burn pipeline's Cohere path. Mirrors what the
/// GUI does when the user picks `OfflineASREngine.cohereTranscribe2Nano`:
/// extract audio with FFmpeg, then transcribe with `CohereOfflineRecognizer`.
///
/// Skipped unless `SCRIBE_SAMPLE_VIDEO` points at a media file with speech
/// (a `.wav` is fed to the recognizer as-is, skipping FFmpeg):
///
///     SCRIBE_SAMPLE_VIDEO=~/Movies/talk.mp4 swift test --filter CohereOfflineRecognizerE2E
///
/// First-time invocation downloads ~560 MB into
/// `~/Library/Application Support/FluidAudio/Models/`. Unlike the Qwen3
/// suite this needs no `mlx.metallib` — the engine runs on CoreML.
@Suite("CohereOfflineRecognizerE2E")
struct CohereOfflineRecognizerE2ETests {

    private static var sampleVideo: URL? {
        guard let raw = ProcessInfo.processInfo.environment["SCRIBE_SAMPLE_VIDEO"], !raw.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: NSString(string: raw).expandingTildeInPath)
    }

    private static var sampleExists: Bool {
        guard let sampleVideo else { return false }
        return FileManager.default.fileExists(atPath: sampleVideo.path)
    }

    @Test("Cohere Transcribe 2 Nano end-to-end emits ordered, timed cues",
          .enabled(if: sampleExists),
          .timeLimit(.minutes(30)))
    func endToEnd() async throws {
        let video = try #require(Self.sampleVideo)
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scribe-cohere-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let audioURL: URL
        if video.pathExtension.lowercased() == "wav" {
            audioURL = video
        } else {
            audioURL = workDir.appendingPathComponent("test_audio.wav")
            try await FFmpegAudioExtractor().extract(from: video, to: audioURL)
        }
        let duration = try AudioFileReader.readMono16k(at: audioURL).duration

        // SCRIBE_COHERE_VARIANT=large exercises the 2B checkpoint (~4.3 GB).
        let large = ProcessInfo.processInfo.environment["SCRIBE_COHERE_VARIANT"] == "large"
        let recognizer = CohereOfflineRecognizer(variant: large ? .large : .nano)
        let clock = ContinuousClock()
        let started = clock.now
        let result = try await recognizer.transcribe(audioAt: audioURL, progress: PrintProgress())
        let elapsed = clock.now - started

        print("=== Cohere Transcribe 2 Nano: \(result.segments.count) cues, \(duration)s audio in \(elapsed) (incl. model load) ===")
        for segment in result.segments.prefix(40) {
            print(String(format: "[%7.2f → %7.2f] %@", segment.start, segment.end, segment.text))
        }

        #expect(!result.text.isEmpty, "Cohere returned an empty transcript")
        #expect(!result.segments.isEmpty, "Cohere returned no cues")
        // Cues come from acoustic word timings: in order, non-overlapping,
        // and inside the recording.
        for (previous, next) in zip(result.segments, result.segments.dropFirst()) {
            #expect(next.start >= previous.end, "cue \"\(next.text)\" starts before the previous one ends")
        }
        for segment in result.segments {
            #expect(segment.end > segment.start)
            #expect(segment.end <= duration + 0.5)
        }
    }
}

/// Console progress reporter so a manual run shows download and load status.
private final class PrintProgress: Protocols.ProgressReporting, @unchecked Sendable {
    private var lastPercent = -1
    func reportProgress(_ percent: Int) {
        guard percent != lastPercent else { return }
        lastPercent = percent
        print("[progress] \(percent)%")
    }
    func reportStatus(_ message: String) {
        print("[status] \(message)")
    }
}

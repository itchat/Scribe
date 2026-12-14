@preconcurrency import AVFoundation
import Testing
import Foundation
@testable import Infrastructure

/// Feeds a real audio file through the Live Captions Cohere engine at
/// real-time pace, the way `SystemAudioCapture` would. Gated on
/// `SCRIBE_SAMPLE_WAV` (a 16 kHz-readable audio file) because it needs the
/// ~560 MB model and takes as long as the clip.
@Suite("CohereStreamingRecognizerE2E")
struct CohereStreamingRecognizerE2ETests {

    private static var sample: URL? {
        guard let path = ProcessInfo.processInfo.environment["SCRIBE_SAMPLE_WAV"],
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    @Test("Streams a clip in real time and keeps up", .enabled(if: sample != nil))
    func streamsInRealTime() async throws {
        let (samples, duration) = try AudioFileReader.readMono16k(at: #require(Self.sample))
        let recognizer = CohereStreamingRecognizer()
        try await recognizer.start()

        let stream = await recognizer.partials
        let collector = Task { () -> (partials: Int, finals: [String]) in
            var partials = 0
            var finals: [String] = []
            for await update in stream {
                if update.isFinal { finals.append(update.text) } else { partials += 1 }
            }
            return (partials, finals)
        }

        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let chunk = 1_600  // 100 ms, about what the capture tap delivers
        let clock = ContinuousClock()
        let began = clock.now
        var offset = 0
        while offset < samples.count {
            let count = min(chunk, samples.count - offset)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { src in
                buffer.floatChannelData![0].update(from: src.baseAddress! + offset, count: count)
            }
            try await recognizer.appendAudio(buffer)
            offset += count
            try await clock.sleep(until: began + .milliseconds(100 * (offset / chunk)))
        }

        let stats = await recognizer.testingDecodeStats
        let finishBegan = clock.now
        let transcript = try await recognizer.finish()
        let finishSeconds = (clock.now - finishBegan) / .seconds(1)
        let seen = await collector.value

        print("duration=\(duration)s decodes=\(stats.count) avgDecode=\(stats.seconds / Double(max(stats.count, 1)))s "
              + "partials=\(seen.partials) finals=\(seen.finals.count) finish=\(finishSeconds)s")
        for line in seen.finals { print("  FINAL: \(line)") }
        print("TRANSCRIPT: \(transcript)")

        #expect(!transcript.isEmpty)
        #expect(seen.partials > 0)
        // Keeping up with live audio: stopping must not have a backlog to chew through.
        #expect(finishSeconds < 3)
    }
}

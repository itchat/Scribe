import Foundation
import os
import FluidAudio
import Domain
import Protocols

/// Offline batch ASR powered by Cohere Transcribe 2.0 — the 450M Nano or the
/// 2B checkpoint, per `CohereModelVariant` — running on the Neural Engine
/// through FluidAudio's CoreML port. Used by the burn pipeline when the user
/// picks `OfflineASREngine.cohereTranscribe2Nano` or `.cohereTranscribe2`.
///
/// Why this engine is shaped differently from `Qwen3OfflineRecognizer`:
/// - **No VAD pass.** `CoherePipeline.transcribeLong` cuts long audio itself.
///   We ask for pause-aligned chunks rather than its default: with the
///   language left to auto-detect the default is a 35 s sliding window,
///   which drops whole sentences on long Chinese and Japanese speech
///   (FluidAudio #1140) — the content this engine exists for.
/// - **Real timestamps.** The 2.0 checkpoints carry word-timestamp heads, so
///   cues are anchored to the audio (`WordTimedCueBuilder`) instead of being
///   spread across a segment by character count.
/// - **No MLX.** CoreML on the ANE; nothing here touches the MLX cache.
///
/// SOLID:
/// - **SRP**: only converts an audio file to a `TranscriptionResult`. Audio
///   I/O lives in `AudioFileReader`, cue shaping in `WordTimedCueBuilder`.
/// - **DIP**: implements `SpeechRecognizing`; the pipeline never sees this
///   concrete type.
/// - **LSP**: returns the same `TranscriptionResult` shape as the other
///   recognizers, so `SubtitleFormatter` is indifferent to the engine.
/// - **actor**: serialises model loading and the lazily-populated cache.
public actor CohereOfflineRecognizer: SpeechRecognizing {

    private let store: CohereModelStore
    private var engineLabel: String { store.variant.engineLabel }

    private let pipeline = CoherePipeline()
    private var models: CoherePipeline.LoadedModels?
    private let logger = Logger(subsystem: "com.scribe", category: "asr.cohere.offline")

    public init(variant: CohereModelVariant = .nano) {
        self.store = CohereModelStore(variant: variant)
    }

    // MARK: - SpeechRecognizing

    public func transcribe(
        audioAt url: URL,
        progress: (any Protocols.ProgressReporting)?
    ) async throws -> Domain.TranscriptionResult {
        let loaded = try await ensureModelsLoaded(progress: progress)

        progress?.reportStatus("Transcribing with \(engineLabel)…")
        let (samples, duration) = try AudioFileReader.readMono16k(at: url)

        let result: CoherePipeline.TranscriptionResult
        do {
            result = try await pipeline.transcribeLong(
                audio: samples,
                models: loaded,
                // nil = let the model detect the language per chunk, which is
                // also what lets it follow Mandarin/English code-switching.
                language: nil,
                chunking: .pauseAligned(),
                // Videos routinely carry silent stretches (intros, muted
                // mics); skipping them costs nothing and saves encoder passes.
                skipSilentWindows: true
            )
        } catch {
            throw ScribeError.transcriptionFailed(underlying: error)
        }

        if result.cappedWindows > 0 {
            // A chunk hit the decoder's token budget, so its tail is missing.
            logger.warning("Cohere dropped the tail of \(result.cappedWindows, privacy: .public) chunk(s): token budget exhausted")
        }
        if let alignmentError = result.alignmentError {
            logger.warning("Cohere word alignment degraded: \(alignmentError, privacy: .public)")
        }

        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = (result.wordTimings ?? []).map {
            WordTimedCueBuilder.Word(text: $0.word, start: $0.startTime, end: $0.endTime)
        }
        let segments = WordTimedCueBuilder.makeSegments(text: text, words: words, duration: duration)

        // Timings are public (the only perf instrumentation in the app); the
        // transcript itself is the user's speech and stays out of the log.
        let rtfx = result.totalSeconds > 0 ? duration / result.totalSeconds : 0
        logger.info("Cohere produced \(segments.count, privacy: .public) cues from \(words.count, privacy: .public) timed words over \(duration, format: .fixed(precision: 1), privacy: .public)s audio, \(rtfx, format: .fixed(precision: 0), privacy: .public)x realtime")
        progress?.reportProgress(100)
        return Domain.TranscriptionResult(text: text, segments: segments)
    }

    // MARK: - Model Management

    /// Whether every file the engine needs is already on disk.
    public static func isModelCached(_ variant: CohereModelVariant) -> Bool {
        CohereModelStore(variant: variant).isCached
    }

    private func ensureModelsLoaded(
        progress: (any Protocols.ProgressReporting)?
    ) async throws -> CoherePipeline.LoadedModels {
        if let models { return models }
        let label = engineLabel

        do {
            if !store.isCached {
                progress?.reportStatus("Downloading \(label) (\(store.variant.downloadSizeLabel))…")
                logger.info("Downloading \(label, privacy: .public)")
                try await store.download { [weak progress] fraction in
                    progress?.reportStatus("Downloading \(label)… \(Int(fraction * 100))%")
                    // Stage-local progress: the download fills the first
                    // sixth of this stage, as it does for Parakeet.
                    progress?.reportProgress(Int(fraction * 16))
                }
            }

            progress?.reportStatus("Loading \(label)…")
            let loaded = try await store.load(wordTimestamps: true)
            if loaded.alignment == nil {
                logger.warning("Cohere word-timestamp heads did not load; cues will use character-weighted timing")
            }
            self.models = loaded
            logger.info("\(label, privacy: .public) ready")
            return loaded
        } catch {
            throw ScribeError.modelLoadFailed(underlying: error)
        }
    }
}

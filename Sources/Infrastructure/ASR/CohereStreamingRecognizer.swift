@preconcurrency import AVFoundation
import Foundation
import os
@preconcurrency import FluidAudio
import Domain
import Protocols

/// Live-Captions engine backed by Cohere Transcribe 2.0 Nano (CoreML, Neural
/// Engine) + FluidAudio's CoreML Silero VAD. Used when the user picks
/// `LiveCaptionEngine.cohereTranscribe2Nano`.
///
/// Cohere Transcribe has no streaming mode — the encoder always sees one
/// fixed 35 s window. So this is the same pseudo-streaming shape as
/// `Qwen3ASRStreamingRecognizer`: VAD finds utterances, the utterance so far
/// is re-decoded about once a second for a provisional line, and the whole
/// utterance is decoded once more when it ends.
///
/// Differences from the Qwen3 engine worth knowing:
/// - **No MLX.** Both the decoder and the VAD are CoreML (the Qwen3 engine's
///   VAD comes from speech-swift and runs on MLX), so there is no GPU cache
///   to police and no metallib to ship for this engine.
/// - **Decoding is async.** The actor is re-entrant across each decode, so
///   audio keeps arriving while one runs; `finish()`/`reset()` wait for the
///   in-flight drain before touching session state.
/// - **Every decode costs a full encoder pass** regardless of utterance
///   length (the window is padded to 35 s), which sets the floor on partial
///   latency.
///
/// SOLID:
/// - **SRP**: ASR lifecycle + VAD bridging only. Capture lives in
///   `SystemAudioCapture`, model files in `CohereModelStore`.
/// - **LSP/DIP**: a `StreamingTranscribing` like every other live engine;
///   the view model never sees this type.
/// - **actor**: serialises the sample buffer and session cursors.
public actor CohereStreamingRecognizer: StreamingTranscribing {

    // MARK: - Tunables

    private static let sampleRate: Int = 16_000
    /// How often the in-progress utterance is re-decoded.
    private static let partialInterval: Float = 1.0
    /// Forced split so one long run of speech cannot grow the slice forever.
    private static let maxSegmentDuration: Float = 12.0
    /// Shorter than this is a click or a breath, not worth an encoder pass.
    private static let minSegmentDuration: Float = 0.3
    private static let partialMaxTokens: Int = 96
    /// End an utterance after half a second of silence: short enough that
    /// captions settle promptly, long enough not to split on a breath.
    private static let vadConfig = VadSegmentationConfig(minSilenceDuration: 0.5)

    // MARK: - Dependencies

    private let logger = Logger(subsystem: "com.scribe", category: "asr.cohere.streaming")
    nonisolated private let audioConverter: AudioConverter
    private let pipeline = CoherePipeline()

    // MARK: - Loaded state

    private var models: CoherePipeline.LoadedModels?
    private var vad: VadManager?
    private var vadState = VadStreamState.initial()

    // MARK: - Streaming state

    /// Samples not yet compacted out; `bufferStartAbs` is the absolute
    /// (since session start) index of `samples[0]`.
    private var samples: [Float] = []
    private var droppedSampleCount: Int = 0
    private var bufferStartAbs: Int = 0
    /// Where the VAD has consumed up to (absolute index).
    private var processedAbs: Int = 0
    /// Start of the current speech run, or `nil` in silence.
    private var speechStartAbs: Int?
    private var lastPartialAbs: Int = 0

    private var committed: String = ""
    private var currentLive: String = ""

    private var continuation: AsyncStream<LiveCaptionUpdate>.Continuation?
    private var stream: AsyncStream<LiveCaptionUpdate>?
    private var processingTask: Task<Void, Never>?

    // MARK: - Init

    public init() {
        self.audioConverter = AudioConverter(sampleRate: Double(Self.sampleRate))
    }

    // MARK: - StreamingTranscribing

    public var partials: AsyncStream<LiveCaptionUpdate> {
        get async {
            if let stream { return stream }
            let (newStream, newCont) = AsyncStream<LiveCaptionUpdate>.makeStream(
                bufferingPolicy: .bufferingNewest(1)
            )
            self.stream = newStream
            self.continuation = newCont
            return newStream
        }
    }

    public func start() async throws {
        if !testingSkipModelLoad, models == nil || vad == nil {
            logger.info("Loading Cohere streaming engine")
            let store = CohereModelStore(variant: .nano)
            if !store.isCached {
                try await store.download()
            }
            // Live Captions never reads word timings, so skip the heads.
            self.models = try await store.load(wordTimestamps: false)
            self.vad = try await VadManager()
            logger.info("Cohere streaming engine ready")
        }

        // Always re-arm the per-session pieces: a second start() after a
        // finish() must not leave the engine loaded but inert.
        await stopProcessingLoop()
        resetSessionState()
        startProcessingLoop()
    }

    public nonisolated func appendAudio(_ buffer: AVAudioPCMBuffer) async throws {
        // Resample off the actor, same pattern as the other engines.
        let samples = try audioConverter.resampleBuffer(buffer)
        await self.enqueue(samples)
    }

    public func finish() async throws -> String {
        await stopProcessingLoop()

        // Run whatever audio the loop had not reached, then commit speech
        // still open when the user pressed Stop — including the tail shorter
        // than one VAD chunk — so the last utterance is not dropped.
        await drain()
        if let speechStartAbs {
            await commitFinal(from: speechStartAbs, upTo: bufferStartAbs + samples.count)
            self.speechStartAbs = nil
        }

        let cont = await ensureContinuation()
        cont.yield(LiveCaptionUpdate(text: committed, isFinal: true))
        cont.finish()
        self.continuation = nil
        self.stream = nil

        // Keep the models so the next start() does not re-pay the load.
        let final = committed
        resetSessionState()
        return final
    }

    public func reset() async throws {
        await stopProcessingLoop()
        resetSessionState()
        startProcessingLoop()
    }

    // MARK: - Internal: queue

    private var maxBufferedSamples: Int {
        Int(MemoryBudget.maxLiveBufferSeconds * Double(Self.sampleRate))
    }

    private func enqueue(_ newSamples: [Float]) {
        samples.append(contentsOf: newSamples)
        enforceBufferCeiling()
    }

    /// Drop the oldest audio once the buffer exceeds its ceiling, so a
    /// machine that cannot keep up loses transcript rather than memory.
    private func enforceBufferCeiling() {
        let ceiling = maxBufferedSamples
        guard samples.count > ceiling else { return }
        let overflow = samples.count - ceiling
        samples.removeFirst(overflow)
        bufferStartAbs += overflow
        processedAbs = max(processedAbs, bufferStartAbs)
        if let start = speechStartAbs, start < bufferStartAbs {
            speechStartAbs = bufferStartAbs
        }
        lastPartialAbs = max(lastPartialAbs, bufferStartAbs)
        droppedSampleCount += overflow
        if droppedSampleCount >= Self.sampleRate * 10 {
            let seconds = Double(droppedSampleCount) / Double(Self.sampleRate)
            logger.warning(
                "ASR falling behind realtime — dropped \(seconds, format: .fixed(precision: 1), privacy: .public)s of audio"
            )
            droppedSampleCount = 0
        }
    }

    private func resetSessionState() {
        samples.removeAll(keepingCapacity: false)
        droppedSampleCount = 0
        bufferStartAbs = 0
        processedAbs = 0
        speechStartAbs = nil
        lastPartialAbs = 0
        committed = ""
        currentLive = ""
        vadState = .initial()
    }

    // MARK: - Internal: VAD/ASR loop

    private func startProcessingLoop() {
        processingGeneration += 1
        processingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.drain()
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    /// Cancel the loop and wait for it. Waiting matters here in a way it
    /// does not for the synchronous engines: a drain suspended inside a
    /// decode would otherwise resume after the session state was reset and
    /// commit text into the next session.
    private func stopProcessingLoop() async {
        guard let task = processingTask else { return }
        processingTask = nil
        task.cancel()
        await task.value
    }

    private func drain() async {
        guard let vad else { return }

        let chunkSize = VadManager.chunkSize
        while available(at: processedAbs) >= chunkSize {
            let localOffset = processedAbs - bufferStartAbs
            let chunk = Array(samples[localOffset ..< localOffset + chunkSize])
            processedAbs += chunkSize
            do {
                let result = try await vad.processStreamingChunk(chunk, state: vadState, config: Self.vadConfig)
                vadState = result.state
                if let event = result.event {
                    await handleVADEvent(event)
                }
            } catch {
                logger.error("VAD failed: \(error.localizedDescription, privacy: .public)")
            }

            if let speechStartAbs {
                let interval = Int(Self.partialInterval * Float(Self.sampleRate))
                let maxDuration = Int(Self.maxSegmentDuration * Float(Self.sampleRate))

                if processedAbs - speechStartAbs >= maxDuration {
                    await commitFinal(from: speechStartAbs, upTo: processedAbs)
                    self.speechStartAbs = processedAbs
                    self.lastPartialAbs = processedAbs
                } else if processedAbs - lastPartialAbs >= interval,
                    // Only decode a partial once caught up with the audio.
                    // Otherwise a slow decode queues another behind it and
                    // the captions drift further and further from live.
                    available(at: processedAbs) < interval, !Task.isCancelled
                {
                    lastPartialAbs = processedAbs
                    await emitPartial(from: speechStartAbs, upTo: processedAbs)
                }
            }
        }
        compactBuffer()
    }

    /// `event.sampleIndex` counts from the start of the VAD stream, which is
    /// the start of the session — the same origin as our absolute indices.
    private func handleVADEvent(_ event: VadStreamEvent) async {
        switch event.kind {
        case .speechStart:
            let start = max(event.sampleIndex, bufferStartAbs)
            speechStartAbs = start
            lastPartialAbs = start
        case .speechEnd:
            if let start = speechStartAbs {
                let endAbs = min(event.sampleIndex, processedAbs)
                if endAbs > start {
                    await commitFinal(from: start, upTo: endAbs)
                }
            }
            speechStartAbs = nil
        }
    }

    private func emitPartial(from startAbs: Int, upTo endAbs: Int) async {
        let text = await transcribeSegment(fromAbs: startAbs, toAbs: endAbs, maxTokens: Self.partialMaxTokens)
        // The utterance may have been committed while this decode ran.
        guard !text.isEmpty, speechStartAbs == startAbs else { return }
        currentLive = text
        continuation?.yield(LiveCaptionUpdate(text: text, isFinal: false))
    }

    private func commitFinal(from startAbs: Int, upTo endAbs: Int) async {
        let text = await transcribeSegment(fromAbs: startAbs, toAbs: endAbs, maxTokens: nil)
        currentLive = ""
        guard !text.isEmpty else { return }
        appendCommitted(text)
        continuation?.yield(LiveCaptionUpdate(text: text, isFinal: true))
    }

    private func appendCommitted(_ text: String) {
        guard let last = committed.last else {
            committed = text
            return
        }
        // The model punctuates; CJK sentence ends need no joining space.
        let needsSpace = !"。？！，、；：".contains(last)
        committed += (needsSpace ? " " : "") + text
    }

    /// Decode `samples[startAbs ..< endAbs)`. The slice is copied before the
    /// first suspension, so later buffer compaction cannot invalidate it.
    private func transcribeSegment(fromAbs startAbs: Int, toAbs endAbs: Int, maxTokens: Int?) async -> String {
        guard let models else { return "" }
        let startLocal = max(0, startAbs - bufferStartAbs)
        let endLocal = min(samples.count, endAbs - bufferStartAbs)
        let minSamples = Int(Self.minSegmentDuration * Float(Self.sampleRate))
        guard endLocal - startLocal >= minSamples else { return "" }
        let slice = Array(samples[startLocal ..< endLocal])

        let began = ContinuousClock.now
        do {
            let result = try await pipeline.transcribe(
                audio: slice,
                models: models,
                // nil = detect per utterance; follows zh/en code-switching.
                language: nil,
                maxNewTokens: maxTokens
            )
            decodeCount += 1
            decodeSeconds += (ContinuousClock.now - began) / .seconds(1)
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            logger.error("Cohere decode failed: \(error.localizedDescription, privacy: .public)")
            return ""
        }
    }

    /// Free samples no live cursor can still need.
    private func compactBuffer() {
        let keepFromAbs = min(processedAbs, speechStartAbs ?? processedAbs)
        let dropCount = keepFromAbs - bufferStartAbs
        guard dropCount > 0, dropCount <= samples.count else { return }
        samples.removeFirst(dropCount)
        bufferStartAbs += dropCount
    }

    private func available(at abs: Int) -> Int {
        let localOffset = abs - bufferStartAbs
        guard localOffset >= 0 else { return 0 }
        return samples.count - localOffset
    }

    private func ensureContinuation() async -> AsyncStream<LiveCaptionUpdate>.Continuation {
        if let continuation { return continuation }
        _ = await partials
        return continuation!
    }

    // MARK: - Test hooks

    /// Lets lifecycle tests run `start()` without downloading weights.
    private var testingSkipModelLoad = false
    internal func testingMarkModelsLoaded() { testingSkipModelLoad = true }

    internal var testingIsProcessing: Bool {
        guard let task = processingTask else { return false }
        return !task.isCancelled
    }

    private var processingGeneration = 0
    internal var testingProcessingTaskID: Int { processingGeneration }

    /// Decode count and total decode wall time, for latency measurement.
    private var decodeCount = 0
    private var decodeSeconds = 0.0
    internal var testingDecodeStats: (count: Int, seconds: Double) { (decodeCount, decodeSeconds) }
}

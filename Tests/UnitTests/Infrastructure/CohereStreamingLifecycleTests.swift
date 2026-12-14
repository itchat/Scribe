import Testing
import Foundation
@testable import Infrastructure

/// Lifecycle-only tests for `CohereStreamingRecognizer`, mirroring
/// `Qwen3StreamingLifecycleTests`: the start/finish/start dance must re-arm
/// the processing loop, and none of it needs model weights.
@Suite("CohereStreamingLifecycle")
struct CohereStreamingLifecycleTests {

    @Test("Calling start twice with finish in between re-arms the processing loop")
    func restartAfterFinishRearmsProcessing() async throws {
        let recognizer = CohereStreamingRecognizer()
        await recognizer.testingMarkModelsLoaded()

        try await recognizer.start()
        #expect(await recognizer.testingIsProcessing)

        let transcript = try await recognizer.finish()
        #expect(transcript.isEmpty)
        #expect(await !recognizer.testingIsProcessing)

        try await recognizer.start()
        #expect(await recognizer.testingIsProcessing)
        _ = try await recognizer.finish()
    }

    @Test("Reset cancels the old processing loop and starts a new one")
    func resetReprovisionsLoop() async throws {
        let recognizer = CohereStreamingRecognizer()
        await recognizer.testingMarkModelsLoaded()
        try await recognizer.start()
        let before = await recognizer.testingProcessingTaskID
        try await recognizer.reset()
        #expect(await recognizer.testingProcessingTaskID > before)
        #expect(await recognizer.testingIsProcessing)
        _ = try await recognizer.finish()
    }
}

import Foundation
import FluidAudio

/// Which Cohere Transcribe 2.0 checkpoint to run.
///
/// OCP: a new checkpoint is a new case here; the recognizers and the store
/// read everything they need from the variant and never branch on it.
public enum CohereModelVariant: Sendable {
    /// 450M parameters, INT8 encoder. Fast enough for Live Captions.
    case nano
    /// 2B parameters, FP16 encoder (INT8 destroys its output). Roughly
    /// 4 GB resident and several times slower; offline only.
    case large

    var repo: Repo {
        switch self {
        case .nano:  return .cohereTranscribe2NanoCoreml
        case .large: return .cohereTranscribe2Coreml
        }
    }

    var model: CohereAsrConfig.Model {
        switch self {
        case .nano:  return .transcribe2Nano
        case .large: return .transcribe2
        }
    }

    var engineLabel: String {
        switch self {
        case .nano:  return "Cohere Transcribe 2 Nano"
        case .large: return "Cohere Transcribe 2"
        }
    }

    var downloadSizeLabel: String {
        switch self {
        case .nano:  return "~560 MB"
        case .large: return "~4.3 GB"
        }
    }
}

/// Where a Cohere Transcribe 2.0 checkpoint's CoreML files live and how they
/// are fetched and loaded. Shared by the offline and the Live Captions engines
/// so both use one download and agree on what "cached" means.
///
/// SOLID:
/// - **SRP**: model files only — no audio, no transcription.
/// - **DIP**: the recognizers depend on this narrow surface rather than each
///   re-deriving FluidAudio's directory layout.
struct CohereModelStore: Sendable {

    let variant: CohereModelVariant

    /// Where FluidAudio's downloader puts this repo's files.
    var directory: URL {
        MLModelConfigurationUtils.defaultModelsDirectory(for: variant.repo)
    }

    /// Whether every file the engine needs is already on disk.
    var isCached: Bool {
        let directory = directory
        return ModelNames.CohereTranscribe.requiredModelsWithWordTimestamps.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    /// Download the model files. `onProgress` receives a 0…1 fraction.
    func download(onProgress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await ModelHub.download(
            variant.repo,
            to: MLModelConfigurationUtils.defaultModelsDirectory(),
            progressHandler: { onProgress?($0.fractionCompleted) }
        )
    }

    /// Load the compiled models. `wordTimestamps: false` skips the alignment
    /// heads, which Live Captions never reads.
    func load(wordTimestamps: Bool) async throws -> CoherePipeline.LoadedModels {
        let directory = directory
        return try await CoherePipeline.loadModels(
            encoderDir: directory,
            decoderDir: directory,
            vocabDir: directory,
            model: variant.model,
            wordTimestamps: wordTimestamps
        )
    }
}

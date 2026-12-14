import Foundation

/// Which offline ASR engine the burn pipeline uses to transcribe audio
/// extracted from a video file.
///
/// SOLID:
/// - **OCP**: Future engines get a new case + a new `SpeechRecognizing`
///   conformer; existing engines and the pipeline assembly stay untouched.
/// - **DIP**: The pipeline depends on `SpeechRecognizing`; this enum only
///   selects which conformer to instantiate at the composition root.
public enum OfflineASREngine: String, Codable, Sendable, CaseIterable {

    /// FluidAudio Parakeet v2 — English-only, ANE-accelerated via CoreML.
    /// Default since it's the fastest for the dominant English use case.
    case parakeetV2 = "Parakeet v2"

    /// Cohere Transcribe 2.0 Nano (450M, INT8 CoreML on the Neural Engine) —
    /// 14 languages incl. Mandarin, Japanese, Korean and English, automatic
    /// language detection, zh-en code-switching and acoustic word timestamps.
    /// Took over the "fast multilingual" slot from Qwen3-ASR 0.6B.
    /// Model: `FluidInference/cohere-transcribe-2.0-nano-coreml` on HuggingFace.
    case cohereTranscribe2Nano = "Cohere Transcribe 2 Nano"

    /// Cohere Transcribe 2.0 (2B, FP16 CoreML on the Neural Engine) — the
    /// same features as the Nano from a model about four times the size:
    /// more accurate, several times slower, ~4 GB resident while it runs.
    /// Model: `FluidInference/cohere-transcribe-2.0-coreml` on HuggingFace.
    case cohereTranscribe2 = "Cohere Transcribe 2"

    /// Qwen3-ASR 1.7B (4-bit MLX) — same coverage as 0.6B with higher
    /// accuracy at ~2.86x the runtime.
    /// Model: `aufklarer/Qwen3-ASR-1.7B-MLX-4bit` on HuggingFace.
    case qwen3_1_7B = "Qwen3 ASR 1.7B"

    /// Human-readable label shown in the Settings picker. Includes a hint
    /// about language coverage so users can pick without reading docs.
    public var displayName: String {
        switch self {
        case .parakeetV2:  return "Parakeet v2 (English, fastest)"
        case .cohereTranscribe2Nano: return "Cohere Transcribe 2 Nano (Multilingual incl. zh+en, fast)"
        case .cohereTranscribe2: return "Cohere Transcribe 2 (Multilingual incl. zh+en, accurate, 4 GB)"
        case .qwen3_1_7B:  return "Qwen3 ASR 1.7B (Multilingual incl. zh+en, accurate)"
        }
    }

    /// Approximate first-run download size shown in the UI. The Cohere
    /// totals cover the encoder, FP16 decoder and word-timestamp heads.
    public var downloadSizeLabel: String {
        switch self {
        case .parakeetV2:  return "~1.2 GB"
        case .cohereTranscribe2Nano: return "~560 MB"
        case .cohereTranscribe2: return "~4.3 GB"
        case .qwen3_1_7B:  return "~1.04 GB (incl. word-aligner)"
        }
    }

    // MARK: - Codable

    /// Raw value of the retired Qwen3-ASR 0.6B case, still present in
    /// config files written before Cohere Transcribe 2 Nano replaced it.
    static let retiredQwen3SmallRawValue = "Qwen3 ASR 0.6B"

    /// Decodes the stored raw value, mapping the retired Qwen3-ASR 0.6B
    /// choice onto its replacement. Without this an old config would fail to
    /// decode as a whole and the user would lose every other setting too.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if let engine = Self(rawValue: raw) {
            self = engine
        } else if raw == Self.retiredQwen3SmallRawValue {
            self = .cohereTranscribe2Nano
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unknown offline ASR engine: \(raw)"
            )
        }
    }
}

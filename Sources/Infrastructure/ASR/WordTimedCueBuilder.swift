import Foundation
import Domain

/// Turns a transcript plus per-word acoustic timings into reading-shaped
/// cues whose start/end come from the audio rather than from character
/// counts.
///
/// The cue *texts* come from `SentenceChunker` (same width and punctuation
/// policy as every other offline engine). Each cue is then anchored to the
/// words it contains: its start is the first word's start, its end the last
/// word's end.
///
/// Words are located in the transcript by their letters and digits, the one
/// thing both sides agree on: the aligner emits no entry for punctuation,
/// the chunker strips soft punctuation, and Chinese/Japanese arrive as one
/// timing per decoder piece rather than per word. Matching by content rather
/// than by count matters because the aligner also leaves real characters
/// untimed (measured on Cohere Transcribe 2 Nano: "医疗" timed as "医" only,
/// "翻译" not at all) — counting would shift every later cue by the number of
/// characters lost so far. A word can also be far larger than a cue (a whole
/// mixed Chinese/English clause arrives as one "word"), so a cue boundary
/// inside a word takes its time from the position within that word.
///
/// SOLID:
/// - **SRP**: only maps (text, word timings) → timed cues. No model, no
///   audio, no engine types — the input is a plain value so this is testable
///   without CoreML.
/// - **OCP**: any engine that yields word timings can reuse it by mapping
///   its own timing type to `Word`.
public enum WordTimedCueBuilder {

    /// One aligned word (or decoder piece, for scripts without spaces).
    public struct Word: Sendable, Equatable {
        public let text: String
        public let start: TimeInterval
        public let end: TimeInterval

        public init(text: String, start: TimeInterval, end: TimeInterval) {
            self.text = text
            self.start = start
            self.end = end
        }
    }

    /// Shortest cue we emit. A cue whose words collapsed onto one alignment
    /// frame would otherwise flash for 10 ms.
    static let minimumCueDuration: TimeInterval = 0.2

    /// How far past the previous match a word is searched for. Covers the
    /// untimed characters of one whole decoder chunk; see `locate`.
    static let searchWindow = 1_000

    /// Consecutive unlocated words after which the search stops being
    /// windowed, so a long untimed stretch cannot strand every later word.
    static let missesBeforeResync = 5

    /// - Parameters:
    ///   - text: full transcript.
    ///   - words: timings in text order, on the recording's clock.
    ///   - duration: total audio duration; bounds cues the aligner left
    ///     untimed and the final cue's end.
    /// - Returns: cues in chronological order. Falls back to
    ///   `SentenceChunker`'s character-weighted timing when no word can be
    ///   located in the text.
    public static func makeSegments(
        text: String,
        words: [Word],
        duration: Double,
        maxCharsPerChunk: Int = SentenceChunker.defaultMaxCharsPerChunk
    ) -> [Domain.TranscriptionSegment] {
        let chunks = SentenceChunker.chunk(text, maxCharsPerChunk: maxCharsPerChunk)
            .map { (text: $0, content: content(of: $0)) }
            .filter { !$0.content.isEmpty }
        guard !chunks.isEmpty else { return [] }

        let anchors = locate(words, in: chunks.flatMap(\.content))
        guard !anchors.isEmpty else {
            return SentenceChunker.makeSegments(text: text, duration: duration, maxCharsPerChunk: maxCharsPerChunk)
        }

        // Pass 1: time every cue that overlaps at least one located word.
        var times: [(start: TimeInterval, end: TimeInterval)?] = []
        times.reserveCapacity(chunks.count)
        var position = 0
        var firstCandidate = 0
        for chunk in chunks {
            let range = position ..< position + chunk.content.count
            position = range.upperBound
            while firstCandidate < anchors.count, anchors[firstCandidate].range.upperBound <= range.lowerBound {
                firstCandidate += 1
            }
            var last = firstCandidate
            while last + 1 < anchors.count, anchors[last + 1].range.lowerBound < range.upperBound {
                last += 1
            }
            guard firstCandidate < anchors.count, anchors[firstCandidate].range.lowerBound < range.upperBound else {
                times.append(nil)
                continue
            }
            times.append((
                start: anchors[firstCandidate].time(at: range.lowerBound),
                end: anchors[last].time(at: range.upperBound)
            ))
        }

        // Pass 2: cues with no located word share the gap between their
        // timed neighbours by character count.
        var index = 0
        while index < chunks.count {
            guard times[index] == nil else { index += 1; continue }
            var runEnd = index
            while runEnd < chunks.count, times[runEnd] == nil { runEnd += 1 }
            let run = index ..< runEnd
            let gapStart = index > 0 ? (times[index - 1]?.end ?? 0) : 0
            let nextStart = runEnd < chunks.count ? (times[runEnd]?.start ?? duration) : duration
            let gapEnd = max(nextStart, gapStart + minimumCueDuration * Double(run.count))
            let total = run.reduce(0) { $0 + chunks[$1].content.count }
            var cursor = gapStart
            for i in run {
                let share = (gapEnd - gapStart) * Double(chunks[i].content.count) / Double(total)
                times[i] = (start: cursor, end: cursor + share)
                cursor += share
            }
            index = runEnd
        }

        // Pass 3: cues never overlap, run backwards or flash by, whatever
        // the aligner's times looked like.
        var segments: [Domain.TranscriptionSegment] = []
        segments.reserveCapacity(chunks.count)
        var previousEnd: TimeInterval = 0
        for (chunk, time) in zip(chunks, times) {
            guard let time else { continue }
            let start = max(time.start, previousEnd)
            var end = max(time.end, start + minimumCueDuration)
            if duration > start { end = min(end, duration) }
            segments.append(Domain.TranscriptionSegment(text: chunk.text, start: start, end: end))
            previousEnd = end
        }
        return segments
    }

    // MARK: - Private

    /// A word pinned to its position in the transcript's content characters.
    struct Anchor {
        let range: Range<Int>
        let start: TimeInterval
        let end: TimeInterval

        /// Time at a content position, interpolated when the position falls
        /// inside this word and clamped to the word's edges otherwise.
        func time(at position: Int) -> TimeInterval {
            if position <= range.lowerBound { return start }
            if position >= range.upperBound { return end }
            let fraction = Double(position - range.lowerBound) / Double(range.count)
            return start + (end - start) * fraction
        }
    }

    /// Find each word's content in `content`, scanning forward from the
    /// previous match. Words whose content is not found are skipped: they
    /// leave a gap that the neighbouring words' times bound.
    static func locate(_ words: [Word], in content: [Unicode.Scalar]) -> [Anchor] {
        var anchors: [Anchor] = []
        anchors.reserveCapacity(words.count)
        var cursor = 0
        var misses = 0

        for word in words {
            let needle = Self.content(of: word.text)
            guard !needle.isEmpty, cursor + needle.count <= content.count else { continue }

            let lastStart = content.count - needle.count
            let limit = misses >= missesBeforeResync ? lastStart : min(lastStart, cursor + searchWindow)
            var found: Int?
            var candidate = cursor
            while candidate <= limit {
                if content[candidate] == needle[0],
                   content[candidate ..< candidate + needle.count].elementsEqual(needle) {
                    found = candidate
                    break
                }
                candidate += 1
            }

            guard let found else {
                misses += 1
                continue
            }
            misses = 0
            anchors.append(Anchor(range: found ..< found + needle.count, start: word.start, end: word.end))
            cursor = found + needle.count
        }
        return anchors
    }

    /// Letters and digits only — the one thing the transcript and the
    /// aligner's word list agree on.
    static func content(of text: String) -> [Unicode.Scalar] {
        text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
    }
}

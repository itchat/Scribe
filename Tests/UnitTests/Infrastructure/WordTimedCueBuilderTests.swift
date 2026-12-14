import Testing
import Foundation
@testable import Domain
@testable import Infrastructure

/// Verifies that cues built from word timings take their times from the
/// audio, for both spaced (English) and unspaced (Chinese) transcripts.
@Suite("WordTimedCueBuilder")
struct WordTimedCueBuilderTests {

    private typealias Word = WordTimedCueBuilder.Word

    @Test("Each sentence spans its own words, keeping the silence between them")
    func sentencesAnchorToTheirWords() {
        let words = [
            Word(text: "Hello", start: 1.0, end: 1.4),
            Word(text: "there.", start: 1.5, end: 1.9),
            // 6 s of silence the character-weighted fallback would smear over.
            Word(text: "Goodbye", start: 8.0, end: 8.6),
            Word(text: "now.", start: 8.7, end: 9.0),
        ]
        let segments = WordTimedCueBuilder.makeSegments(
            text: "Hello there. Goodbye now.", words: words, duration: 10
        )

        #expect(segments.map(\.text) == ["Hello there.", "Goodbye now."])
        #expect(segments[0].start == 1.0)
        #expect(segments[0].end == 1.9)
        #expect(segments[1].start == 8.0)
        #expect(segments[1].end == 9.0)
    }

    @Test("Chinese pieces without punctuation timings still line up with punctuated text")
    func chinesePiecesAlign() {
        // One timing per decoder piece, none for 。 or ，.
        let words = [
            Word(text: "今天", start: 0.5, end: 0.9),
            Word(text: "天气", start: 0.9, end: 1.3),
            Word(text: "很好", start: 1.3, end: 1.8),
            Word(text: "我们", start: 4.0, end: 4.3),
            Word(text: "出去", start: 4.3, end: 4.7),
            Word(text: "走走", start: 4.7, end: 5.2),
        ]
        let segments = WordTimedCueBuilder.makeSegments(
            text: "今天天气很好。我们出去走走。", words: words, duration: 6
        )

        #expect(segments.map(\.text) == ["今天天气很好。", "我们出去走走。"])
        #expect(segments[0].start == 0.5)
        #expect(segments[0].end == 1.8)
        #expect(segments[1].start == 4.0)
        #expect(segments[1].end == 5.2)
    }

    @Test("Characters the aligner left untimed do not shift later cues")
    func missingPiecesDoNotDrift() {
        // As measured on Cohere Transcribe 2 Nano: "医疗" timed as "医" only
        // and "翻译" not at all, then 6 s of silence before the next sentence.
        let words = [
            Word(text: "聊", start: 36.0, end: 36.3),
            Word(text: "医", start: 36.3, end: 36.5),
            Word(text: "再", start: 46.2, end: 46.4),
            Word(text: "成", start: 46.8, end: 47.2),
            Word(text: "别的", start: 47.2, end: 48.0),
            Word(text: "接", start: 54.0, end: 54.2),
            Word(text: "下来", start: 54.2, end: 54.6),
        ]
        let segments = WordTimedCueBuilder.makeSegments(
            text: "聊医疗。再翻译成别的。接下来。", words: words, duration: 60
        )

        #expect(segments.map(\.text) == ["聊医疗。", "再翻译成别的。", "接下来。"])
        #expect(segments[1].start == 46.2)
        #expect(segments[1].end == 48.0)
        // Counting characters instead of matching them put this cue's start
        // back inside the previous sentence.
        #expect(segments[2].start == 54.0)
        #expect(segments[2].end == 54.6)
    }

    @Test("Cues inside one oversized word are spread across that word's time")
    func oversizedWordIsInterpolated() {
        // A mixed Chinese/English clause arrives as a single "word".
        let words = [Word(text: "接下来我们打开Xcode。然后运行", start: 10, end: 20)]
        let segments = WordTimedCueBuilder.makeSegments(text: "接下来我们打开Xcode。然后运行。", words: words, duration: 30)

        #expect(segments.map(\.text) == ["接下来我们打开Xcode。", "然后运行。"])
        #expect(segments[0].start == 10)
        // 12 of the word's 16 content characters belong to the first cue.
        #expect(abs(segments[0].end - 17.5) < 0.001)
        #expect(abs(segments[1].start - 17.5) < 0.001)
        #expect(segments[1].end == 20)
    }

    @Test("A cue with no located word sits between its timed neighbours")
    func untimedCueBetweenNeighbours() {
        let words = [
            Word(text: "One.", start: 1, end: 2),
            Word(text: "Three.", start: 8, end: 9),
        ]
        let segments = WordTimedCueBuilder.makeSegments(text: "One. Two. Three.", words: words, duration: 10)

        #expect(segments.map(\.text) == ["One.", "Two.", "Three."])
        #expect(segments[1].start == 2)
        #expect(segments[1].end == 8)
        #expect(segments[2].start == 8)
    }

    @Test("A piece straddling two cues never makes them overlap")
    func straddlingPieceDoesNotOverlap() {
        // The piece "好我" crosses the sentence boundary.
        let words = [
            Word(text: "你", start: 0.0, end: 0.4),
            Word(text: "好我", start: 0.4, end: 1.0),
            Word(text: "来了", start: 1.0, end: 1.6),
        ]
        let segments = WordTimedCueBuilder.makeSegments(text: "你好。我来了。", words: words, duration: 2)

        #expect(segments.count == 2)
        #expect(segments[1].start >= segments[0].end)
        #expect(segments[1].end > segments[1].start)
    }

    @Test("Text the aligner left untimed lands after the last timed cue")
    func untimedTailFollowsTimedCues() {
        let words = [
            Word(text: "First", start: 0.2, end: 0.6),
            Word(text: "one.", start: 0.6, end: 1.0),
        ]
        let segments = WordTimedCueBuilder.makeSegments(
            text: "First one. Second one. Third one.", words: words, duration: 5
        )

        #expect(segments.map(\.text) == ["First one.", "Second one.", "Third one."])
        #expect(segments[1].start >= segments[0].end)
        #expect(segments[2].start >= segments[1].end)
        #expect(abs(segments[2].end - 5) < 0.001)
    }

    @Test("No word timings falls back to character-weighted cues")
    func emptyWordsFallsBack() {
        let segments = WordTimedCueBuilder.makeSegments(text: "Hi. Bye.", words: [], duration: 4)
        let expected = SentenceChunker.makeSegments(text: "Hi. Bye.", duration: 4)

        #expect(segments.map(\.text) == expected.map(\.text))
        #expect(segments.map(\.end) == expected.map(\.end))
    }

    @Test("Empty text yields no cues")
    func emptyText() {
        let words = [Word(text: "x", start: 0, end: 1)]
        #expect(WordTimedCueBuilder.makeSegments(text: "  ", words: words, duration: 3).isEmpty)
    }
}

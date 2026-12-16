// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

@testable import CaptionMateKit
import Foundation
import Testing

struct NanoEngineTests {
    @Test("Empty, constant and sub-frame windows cannot produce captions; oversize windows never truncate")
    func emptyAndInvalidAudio() throws {
        #expect(try NanoFeatures.validFrames([]) == 0)
        #expect(try NanoFeatures.validFrames([0.2, -0.1]) == 0)
        #expect(try NanoFeatures.validFrames([Float](repeating: 0, count: 16_000)) == 0)
        #expect(try NanoFeatures.validFrames([Float](repeating: -0.01, count: 16_000)) == 0)
        #expect(throws: NanoError.self) { try NanoFeatures.validFrames([.nan]) }
        var audio = [Float](repeating: 0, count: 480_000)
        audio[1234] = 0.02
        #expect(try NanoFeatures.validFrames(audio) == 3000)
        audio.append(0)
        #expect(throws: NanoError.self) { try NanoFeatures.validFrames(audio) }
    }

    @Test("A cancelled load does not read model assets or hide cancellation as an invalid model")
    func cancelledLoad() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try NanoEngine(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("Byte fallback, quotation marks and repeated punctuation survive CJK alignment")
    func byteFallbackAndPunctuation() throws {
        let tokens = ["▁", "《", "<0xE9>", "<0x88>", "<0xB4>", "》", "！", "！", "次", "。"]
        let pieces = NanoPiece.words(tokens.enumerated().map { NanoPiece(text: $1, probability: Float($0) / 10) }, language: nil)
        let times = [NanoTiming(index: 1, frames: 9..<22), NanoTiming(index: 5, frames: 25..<42)]
        let cues = NanoCue.assemble(pieces, times: times, duration: 0.42, language: "und")
        #expect(cues.map(\.text) == ["《鈴》！！", "次。"])
        #expect(cues.flatMap(\.words).map(\.text).joined() == "《鈴》！！次。")
        let first = try #require(cues.first?.words.first)
        #expect(abs(first.probability - 0.3) < 0.0001)
        #expect(first.start == 0.09 && first.end == 0.22)
    }

    @Test("Alignment normalization never rewrites the displayed transcript or fabricates missing times")
    func fullTextWithoutAlignment() throws {
        let pieces = NanoPiece.words(["▁Ｆ", "ＢＩ", "▁", "▁안", "녕", "?"].map { NanoPiece(text: $0, probability: 0.8) }, language: "ko")
        let fallback = NanoCue.assemble(pieces, times: [], duration: 1.125, language: "ko")
        let cue = try #require(fallback.first)
        #expect(cue.text == "ＦＢＩ  안녕?")
        #expect(cue.start == 0 && cue.end == 1.125 && cue.words.isEmpty)
        let times = [NanoTiming(index: 0, frames: 2..<45), NanoTiming(index: 1, frames: 51..<113)]
        let aligned = NanoCue.assemble(pieces, times: times, duration: 1.125, language: "ko")
        #expect(aligned.flatMap(\.words).map(\.text) == ["ＦＢＩ", "  안녕?"])
        #expect(aligned.last?.end == 1.125)
    }

    @Test("CTC keeps identical neighboring labels distinct and follows the acoustic peaks")
    func repeatedCTCLabels() throws {
        let scores: [Float] = [8, 0, 0, 7, 0, 7, 8, 0, 0, 7, 8, 0]
        let ranges = try NanoAligner.viterbi(scores: scores, columns: 2, split: 1, targets: [1, 1])
        #expect(ranges == [8..<24, 32..<40])
        // Both expanded frames share a score row. The second row strongly favors the last label.
        let dense = try NanoAligner.viterbi(scores: [0, 7, 3, 0, 9, 0], columns: 3, split: 2, targets: [1, 2, 1])
        #expect(dense == [0..<4, 4..<8, 8..<16])
    }

    @Test("Boundary refinement respects ordering and returns no invented solution for short audio")
    func acousticBoundaries() {
        var scores = [Double](repeating: -20, count: 34)
        for frame in [1, 9] { scores[2 * frame] = 0 }
        for frame in [7, 15] { scores[2 * frame + 1] = 0 }
        let result = NanoAligner.refine(anchors: [0..<8, 8..<16], scores: scores, window: 4, penalty: 0.05, minimum: 6)
        #expect(result == [1..<7, 9..<15])
        // When the peak is on the last frame, the final boundary may include that whole frame.
        scores.removeLast(2)
        let atEnd = NanoAligner.refine(anchors: [0..<8, 8..<16], scores: scores, window: 4, penalty: 0.05, minimum: 6)
        #expect(atEnd == [1..<7, 9..<16])
        let impossible = NanoAligner.refine(anchors: [0..<8, 8..<16], scores: scores, window: 4, penalty: 0.05, minimum: 9)
        #expect(impossible == nil)
    }
}

// Copyright 2026 Symphonics. Licensed under the Apache License, Version 2.0.
// Modified for CaptionMate: Copyright 2026 Harrison Cho. See CohereTranscribe/NOTICE.

import CoreML
import Foundation

struct NanoTiming {
    let index: Int
    let frames: Range<Int>
}

struct NanoAligner {
    static let blank = 14964

    private struct Parameters: Decodable {
        let subsamplingFactor, feSamplingRate, feHopLength, blankId: Int
        let wordBoundaryWindowFrames, wordBoundaryMinDurationFrames: Int
        let wordBoundaryPenalty: Double
    }

    private let parameters: Parameters

    init(_ assets: NanoAssets) throws {
        parameters = try assets.decode("assets/aligner_params.json")
        guard parameters.subsamplingFactor == 8, parameters.feSamplingRate == 16_000, parameters.feHopLength == 160,
              parameters.blankId == Self.blank, (0...3000).contains(parameters.wordBoundaryWindowFrames),
              (1...3000).contains(parameters.wordBoundaryMinDurationFrames) else {
            throw NanoError.incompatible("alignment parameters")
        }
    }

    func align(_ words: [[Int]], frames: Int, logits: MLMultiArray, boundaries: MLMultiArray) throws -> [NanoTiming] {
        let labels = words.flatMap { $0 }
        guard !labels.isEmpty else { return [] }
        let rows = (frames + 7) / 8
        var required = labels.count
        for i in 1..<labels.count where labels[i] == labels[i - 1] { required += 1 }
        // Follow the reference's twofold CTC frame expansion for dense speech.
        guard required <= 2 * rows else { return [] }
        let split = required > rows ? 2 : 1
        var indices = [Self.blank: 0]
        var columns = [Self.blank]
        for label in labels where indices[label] == nil {
            indices[label] = columns.count
            columns.append(label)
        }
        let scores = try Self.gather(logits, columns: columns, rows: rows)
        let targets = labels.map { indices[$0]! }
        let spans = try Self.viterbi(scores: scores, columns: columns.count, split: split, targets: targets)
        var anchors: [Range<Int>] = []
        var wordIndices: [Int] = []
        var offset = 0
        for (index, word) in words.enumerated() where !word.isEmpty {
            let start = spans[offset].lowerBound
            offset += word.count
            anchors.append(start..<spans[offset - 1].upperBound)
            wordIndices.append(index)
        }
        try Task.checkCancellation()
        let scoresByFrame = try Self.boundaryScores(boundaries, frames: frames)
        // Infeasible minimum word durations still have genuine, coarser CTC anchors.
        let times = Self.refine(anchors: anchors, scores: scoresByFrame, window: parameters.wordBoundaryWindowFrames,
                                penalty: parameters.wordBoundaryPenalty, minimum: parameters.wordBoundaryMinDurationFrames)
            ?? anchors
        var result: [NanoTiming] = []
        for (i, range) in times.enumerated() {
            let end = min(frames, range.upperBound)
            guard range.lowerBound < end else { return [] }
            result.append(NanoTiming(index: wordIndices[i], frames: range.lowerBound..<end))
        }
        return result
    }

    /// Every Viterbi path consumes one score per frame, so its log-softmax normalizer is common
    /// to all paths. Gather only blank and target columns instead of unpacking 5.6M FP16 logits.
    private static func gather(_ logits: MLMultiArray, columns: [Int], rows: Int) throws -> [Float] {
        guard logits.dataType == .float16 else { throw NanoError.incompatible("ts_logits") }
        let rowStride = logits.strides[1].intValue
        let columnStride = logits.strides[2].intValue
        var packed = [UInt16](repeating: 0, count: rows * columns.count)
        logits.withUnsafeBytes { bytes in
            let source = bytes.bindMemory(to: UInt16.self)
            for row in 0..<rows {
                for (index, column) in columns.enumerated() {
                    packed[row * columns.count + index] = source[row * rowStride + column * columnStride]
                }
            }
        }
        var scores = [Float](repeating: 0, count: packed.count)
        try packed.withUnsafeBytes { input in
            try scores.withUnsafeMutableBytes { output in
                try nanoUnpack(input.baseAddress!, into: output.baseAddress!, count: packed.count)
            }
        }
        return scores
    }

    /// States alternate blank / label. Consecutive equal labels must traverse a blank.
    static func viterbi(scores: [Float], columns: Int, split: Int, targets: [Int]) throws -> [Range<Int>] {
        let steps = scores.count / columns * split
        let states = 2 * targets.count + 1
        var previous = [Float](repeating: -.infinity, count: states)
        var current = [Float](repeating: -.infinity, count: states)
        var back = [UInt8](repeating: 0, count: steps * states)
        previous[0] = scores[0]
        previous[1] = scores[targets[0]]
        for t in 1..<steps {
            if t.isMultiple(of: 32) { try Task.checkCancellation() }
            let row = t / split * columns
            for s in 0..<states {
                var best = previous[s]
                var jump: UInt8 = 0
                if s > 0, previous[s - 1] > best { best = previous[s - 1]; jump = 1 }
                let isLabel = s % 2 == 1
                if isLabel, s > 1, targets[s / 2] != targets[s / 2 - 1], previous[s - 2] > best {
                    best = previous[s - 2]
                    jump = 2
                }
                current[s] = best + scores[row + (isLabel ? targets[s / 2] : 0)]
                back[t * states + s] = jump
            }
            swap(&previous, &current)
        }
        var state = previous[states - 1] > previous[states - 2] ? states - 1 : states - 2
        guard previous[state].isFinite else { throw NanoError.invalidScores }
        let strideFrames = 8 / split
        var ranges = [Range<Int>](repeating: 0..<0, count: targets.count)
        for t in stride(from: steps - 1, through: 0, by: -1) {
            if state % 2 == 1 {
                let i = state / 2
                let end = ranges[i].isEmpty ? (t + 1) * strideFrames : ranges[i].upperBound
                ranges[i] = t * strideFrames..<end
            }
            state -= Int(back[t * states + state])
        }
        return ranges
    }

    private static func boundaryScores(_ logits: MLMultiArray, frames: Int) throws -> [Double] {
        guard logits.dataType == .float32 else { throw NanoError.incompatible("boundary_logits") }
        let rowStride = logits.strides[1].intValue
        let columnStride = logits.strides[2].intValue
        var scores = [Double](repeating: 0, count: 2 * frames)
        logits.withUnsafeBytes { bytes in
            let source = bytes.bindMemory(to: Float.self)
            for f in 0..<frames {
                for column in 0..<2 {
                    let x = source[f * rowStride + column * columnStride]
                    scores[f * 2 + column] = Double(min(x, 0) - log1pf(expf(-abs(x))))
                }
            }
        }
        return scores
    }

    /// Optimize boundary probabilities and distance to CTC anchors jointly, subject to
    /// start_i + minimum <= end_i <= start_(i+1). Keep prefix maxima for linear-time transitions.
    static func refine(anchors: [Range<Int>], scores: [Double], window: Int,
                       penalty: Double, minimum: Int) -> [Range<Int>]? {
        let frames = scores.count / 2
        let count = 2 * anchors.count
        var previousLow = 0
        var previous: [(score: Double, frame: Int)] = []
        var back: [(low: Int, parents: [Int])] = []
        for boundary in 0..<count {
            let kind = boundary % 2
            let span = anchors[boundary / 2]
            let anchor = kind == 0 ? span.lowerBound : span.upperBound
            let low = max(0, anchor - window)
            let high = min(frames, anchor + window)
            guard low <= high else { return nil }
            var parents = [Int](repeating: 0, count: high - low + 1)
            var best = (score: -Double.infinity, frame: low)
            var prefix: [(score: Double, frame: Int)] = []
            prefix.reserveCapacity(parents.count)
            for f in low...high {
                // Allow the final boundary exactly at the end of the valid audio.
                var score = scores[min(f, frames - 1) * 2 + kind] - penalty * Double(abs(f - anchor))
                if boundary > 0 {
                    let latest = min(previous.count - 1, f - kind * minimum - previousLow)
                    if latest >= 0 {
                        score += previous[latest].score
                        parents[f - low] = previous[latest].frame
                    } else {
                        score = -.infinity
                    }
                }
                if score > best.score || (score == best.score && boundary < count - 1) { best = (score, f) }
                prefix.append(best)
            }
            guard best.score.isFinite else { return nil }
            previous = prefix
            previousLow = low
            back.append((low, parents))
        }
        guard var frame = previous.last?.frame else { return [] }
        var result = [Range<Int>](repeating: 0..<0, count: anchors.count)
        for i in anchors.indices.reversed() {
            let end = back[2 * i + 1]
            let start = end.parents[frame - end.low]
            result[i] = start..<frame
            let begin = back[2 * i]
            frame = begin.parents[start - begin.low]
        }
        return result
    }
}

//
//  Copyright 2025 Harrison Cho
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//       http://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import CaptionMateKit
import Foundation
import WhisperKit

/// Only this adapter depends on the editor's result types. The engine uses Core ML directly.
enum NanoTranscriptionService {
    static func transcribe(
        path: String, engine: NanoEngine, language: String?, start: Float, progress: Progress,
        preview: @MainActor @Sendable (String) -> Void
    ) async throws -> TranscriptionResult {
        var segments: [TranscriptionSegment] = []
        var timings = TranscriptionTimings()
        timings.pipelineStart = CFAbsoluteTimeGetCurrent()
        let count = try await AudioWindowReader.forEach(path: path, start: start) { samples, offset in
            let cues = try await engine.transcribe(samples: samples, language: language)
            try Task.checkCancellation()
            let base = Float(offset) / 16_000
            for cue in cues {
                let words = cue.words.map {
                    WordTiming(word: $0.text, tokens: [], start: base + $0.start,
                               end: base + $0.end, probability: $0.probability)
                }
                segments.append(TranscriptionSegment(
                    id: segments.count, seek: offset, start: base + cue.start, end: base + cue.end,
                    text: cue.text, words: words.isEmpty ? nil : words
                ))
            }
            timings.totalEncodingRuns += 1
            if !cues.isEmpty { await preview(cues.map(\.text).joined(separator: " ")) }
            progress.completedUnitCount = min(progress.totalUnitCount - 1, Int64(offset + samples.count))
        }
        try Task.checkCancellation()
        progress.completedUnitCount = progress.totalUnitCount
        timings.fullPipeline = CFAbsoluteTimeGetCurrent() - timings.pipelineStart
        timings.inputAudioSeconds = Double(count) / 16_000
        return TranscriptionResult(text: segments.map(\.text).joined(separator: " "), segments: segments,
                                   language: language ?? "und", timings: timings)
    }
}

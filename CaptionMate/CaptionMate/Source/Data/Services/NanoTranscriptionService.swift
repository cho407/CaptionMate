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

final class NanoTranscriptionService: TranscriptionEngine {
    private var engine: NanoEngine?
    private init(engine: NanoEngine) { self.engine = engine }
    func unload() async { engine = nil }

    let isMultilingual = true
    let supportsTranslation = false
    var tokenLimit: Int? { nil }

    static func load(from directory: URL) async throws -> Self {
        do {
            let engine = try await CancellableAudioWork.run {
                try NanoModelStore.verify(at: directory)
                return try NanoEngine(directory: directory)
            }
            try Task.checkCancellation()
            return Self(engine: engine)
        } catch {
            try Task.checkCancellation()
            throw EngineLoadFailure(String(localized: "Could not load Nano. Delete it in Manage Models and download it again."))
        }
    }

    func transcribe(_ request: RecognitionRequest, progress: Progress,
                    preview: @escaping PreviewHandler) async throws -> Transcript {
        guard let engine else { throw EngineLoadFailure("Transcription model is not loaded.") }
        let language = request.language.flatMap { NanoModelStore.languages.contains($0) ? $0 : nil }
        progress.totalUnitCount = max(1, Int64(request.duration * 16_000))
        var segments: [CaptionSegment] = []
        var timings = TranscriptTimings()
        timings.pipelineStart = CFAbsoluteTimeGetCurrent()
        let count = try await AudioWindowReader.forEach(path: request.path, start: request.start) { samples, offset in
            let cues = try await engine.transcribe(samples: samples, language: language)
            try Task.checkCancellation()
            let base = Float(offset) / 16_000
            for cue in cues {
                let words = cue.words.map {
                    CaptionWord(word: $0.text, tokens: [], start: base + $0.start,
                               end: base + $0.end, probability: $0.probability)
                }
                segments.append(CaptionSegment(
                    id: segments.count, seek: offset, start: base + cue.start, end: base + cue.end,
                    text: cue.text, words: words.isEmpty ? nil : words
                ))
            }
            timings.totalEncodingRuns += 1
            if !cues.isEmpty { preview(.init(text: cues.map(\.text).joined(separator: " "), window: 0, fallbacks: 0)) }
            progress.completedUnitCount = min(progress.totalUnitCount - 1, Int64(offset + samples.count))
        }
        try Task.checkCancellation()
        progress.completedUnitCount = progress.totalUnitCount
        timings.fullPipeline = CFAbsoluteTimeGetCurrent() - timings.pipelineStart
        timings.inputAudioSeconds = Double(count) / 16_000
        return Transcript(text: segments.map(\.text).joined(separator: " "), segments: segments,
                                   language: language ?? "und", timings: timings)
    }
}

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
import NaturalLanguage

final class NanoTranscriptionService: TranscriptionEngine {
    private var engine: NanoEngine?
    private init(engine: NanoEngine) { self.engine = engine }
    func unload() async { engine = nil }

    let isMultilingual = true
    let supportsTranslation = false
    var tokenLimit: Int? { nil }

    /// Nano's automatic prompt emits no language token. Infer metadata only
    /// from a substantial transcript; never steer the decoder with a guess.
    static func inferredLanguage(in text: String) -> String {
        let sample = text.prefix(2048)
        guard sample.unicodeScalars.lazy.filter({ CharacterSet.letters.contains($0) }).prefix(10).count == 10 else {
            return "und"
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(sample))
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
              confidence >= 0.8 else { return "und" }
        let code = language.rawValue.split(separator: "-").first.map(String.init) ?? "und"
        return NanoModelStore.languages.contains(code) ? code : "und"
    }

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
        func decode(_ samples: [Float], offset: Int) async throws {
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
        let count: Int
        switch request.input {
        case let .file(path, start):
            count = try await AudioWindowReader.forEach(path: path, start: start, process: decode)
        case let .clip(samples):
            try await decode(samples, offset: 0)
            count = samples.count
        }
        try Task.checkCancellation()
        progress.completedUnitCount = progress.totalUnitCount
        let text = segments.lazy.map(\.text).joined(separator: " ")
        let source = language ?? Self.inferredLanguage(in: text)
        timings.fullPipeline = CFAbsoluteTimeGetCurrent() - timings.pipelineStart
        timings.inputAudioSeconds = Double(count) / 16_000
        return Transcript(text: text, segments: segments, language: source, timings: timings)
    }
}

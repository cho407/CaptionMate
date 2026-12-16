//
//  Copyright 2026 Harrison Cho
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
import CoreML
import Foundation
import WhisperKit

extension WordTiming: @retroactive SpeechInterval {}
extension TranscriptionSegment: @retroactive RecognizedCue {}

enum WhisperTranscriptionService {
    static func trimPadding(in result: TranscriptionResult, sampleCount: Int) {
        let duration = Float(sampleCount) / Float(WhisperKit.sampleRate)
        var segments = result.segments
        let count = segments.count
        RecognitionTimeline.trimPadding(&segments, duration: duration)
        // The SDK merges chunk-local IDs using the chunk index, not the number of preceding cues.
        for index in segments.indices where segments[index].id != index {
            segments[index].id = index
        }
        if segments.count != count {
            result.text = segments.lazy.map(\.text).joined(separator: " ")
        }
        result.segments = segments
    }

    static func transcribeFile(
        path: String,
        using kit: WhisperKit,
        options: DecodingOptions,
        progress: Progress? = nil,
        callback: TranscriptionCallback?
    ) async throws -> TranscriptionResult {
        let windowSamples = kit.featureExtractor.windowSamples ?? Constants.defaultWindowSamples
        let source = try AudioWindowReader.File(path: path, start: options.clipTimestamps.first ?? 0)
        let sampleCount: Int
        var merger = WhisperWindowMerger(options: options)

        // The app requests either the entire file or a single file-relative seek.
        // Short audio, non-VAD decoding and explicit clip ranges retain SDK semantics.
        if options.chunkingStrategy == .vad, options.clipTimestamps.count <= 1,
           source.estimatedSampleCount > windowSamples {
            progress?.totalUnitCount = Int64(max(1, source.estimatedSampleCount - source.startSample))
            let workers = max(1, options.concurrentWorkerCount)
            var batch: [AudioChunk] = []
            var firstWindowID = 0

            func decodeBatch() async throws {
                guard let last = batch.last else { return }
                try await transcribe(
                    chunks: batch, firstWindowID: firstWindowID, using: kit, options: options,
                    callback: callback, into: &merger
                )
                firstWindowID += batch.count
                batch.removeAll(keepingCapacity: true)
                // WhisperKit replaces kit.progress after each batch. Publish only
                // samples from completed batches, not the reader's lookahead.
                progress?.completedUnitCount = Int64(last.seekOffsetIndex + last.audioSamples.count - source.startSample)
            }

            sampleCount = try await source.forEach(
                windowSamples: windowSamples, vad: kit.voiceActivityDetector ?? EnergyVAD()
            ) { samples, offset in
                batch.append(AudioChunk(seekOffsetIndex: offset, audioSamples: samples))
                if batch.count == workers { try await decodeBatch() }
            }
            try await decodeBatch()
        } else {
            let samples = try await CancellableAudioWork.run {
                try AudioWindowReader.samples(at: path)
            }
            sampleCount = samples.count
            progress?.totalUnitCount = Int64(max(1, sampleCount - source.startSample))
            let observation = progress.map { fileProgress in
                kit.progress.observe(\.fractionCompleted) { sdk, _ in
                    fileProgress.completedUnitCount = Int64(Double(fileProgress.totalUnitCount) * sdk.fractionCompleted)
                }
            }
            defer { observation?.invalidate() }
            if options.chunkingStrategy == .vad, samples.count > windowSamples {
                let chunker = VADAudioChunker(vad: kit.voiceActivityDetector ?? EnergyVAD())
                let chunks = try await chunker.chunkAll(
                    audioArray: samples, maxChunkLength: windowSamples, decodeOptions: options
                )
                try await transcribe(
                    chunks: chunks, firstWindowID: 0, using: kit, options: options, callback: callback, into: &merger
                )
            } else {
                try await transcribe(samples: samples, using: kit, options: options, callback: callback, into: &merger)
            }
        }

        let result = try merger.finish(sampleCount: sampleCount)
        try Task.checkCancellation()
        if let progress {
            progress.totalUnitCount = Int64(max(1, sampleCount - source.startSample))
            progress.completedUnitCount = progress.totalUnitCount
        }
        return result
    }

    static func transcribe(
        samples: [Float], using kit: WhisperKit, options: DecodingOptions,
        callback: TranscriptionCallback?, into merger: inout WhisperWindowMerger
    ) async throws {
        try Task.checkCancellation()
        let results = try await kit.transcribe(audioArray: samples, decodeOptions: options, callback: callback)
        for result in results {
            try await WhisperWindowMerger.recoverSpeech(in: result, samples: samples, using: kit, options: options)
            try merger.append(result, samples: samples, tokenizer: kit.tokenizer)
        }
    }

    private static func transcribe(
        chunks: [AudioChunk],
        firstWindowID: Int,
        using kit: WhisperKit,
        options: DecodingOptions,
        callback: TranscriptionCallback?,
        into merger: inout WhisperWindowMerger
    ) async throws {
        try Task.checkCancellation()
        kit.progress.totalUnitCount = Int64(chunks.count)
        var chunkOptions = options
        // The reader has already applied the file seek and VAD once.
        chunkOptions.clipTimestamps = []
        chunkOptions.chunkingStrategy = ChunkingStrategy.none
        let results = await kit.transcribeWithOptions(
            audioArrays: chunks.map(\.audioSamples),
            decodeOptionsArray: Array(repeating: chunkOptions, count: chunks.count),
            seekOffsets: chunks.map(\.seekOffsetIndex)
        ) { preview in
            var event = preview
            event.windowId += firstWindowID
            return callback?(event)
        }
        try Task.checkCancellation()

        // Do not let the SDK's convenience merge discard failed chunks.
        for (index, result) in results.enumerated() {
            let chunk = chunks[index]
            for output in try result.get() {
                try await WhisperWindowMerger.recoverSpeech(
                    in: output, samples: chunk.audioSamples, using: kit, options: chunkOptions
                )
                try merger.append(output, samples: chunk.audioSamples, offset: chunk.seekOffsetIndex,
                                  tokenizer: kit.tokenizer)
            }
        }
        try Task.checkCancellation()
    }

    static func applySeekOffset(_ offset: Int, to result: TranscriptionResult) {
        // A round trip through Float seconds loses sample precision on long files.
        result.seekTime = Float(offset) / Float(WhisperKit.sampleRate)
        guard offset != 0 else { return }
        result.segments = result.segments.map {
            TranscriptionUtilities.updateSegmentTimings(segment: $0, seekOffsetIndex: offset)
        }
    }
}

/// The SDK owns mutable decoding state. Never expose its objects to the editor or disk writers.
struct WhisperEngine: TranscriptionEngine {
    private let kit: WhisperKit
    let supportsTranslation: Bool
    static let recommended: (default: String, disabled: [String]) = {
        let models = WhisperKit.recommendedModels()
        return (models.default, models.disabled)
    }()
    static let languages = Constants.languages
    static let defaultTokenLimit = Constants.maxTokenContext
    static let formatNames = ModelUtilities.formatModelFiles

    static func remoteModels(_ data: Data?) -> (supported: [String], disabled: [String]) {
        let models = data.flatMap { try? JSONDecoder().decode(ModelSupportConfig.self, from: $0) }?
            .modelSupport() ?? WhisperKit.recommendedModels()
        return (models.supported, models.disabled)
    }

    static func download(_ model: String, from repo: String, downloadBase: URL,
                         progress: @escaping @Sendable (Progress) -> Void) async throws -> URL {
        // This public, fixed repository must not inherit credentials from the shell.
        let folder = try await WhisperKit.download(
            variant: model, downloadBase: downloadBase, from: repo, token: "", progressCallback: progress
        )
        try Task.checkCancellation()
        try await WhisperVocabulary.matching(folder).stage(in: folder)
        return folder
    }

    var isMultilingual: Bool { kit.modelVariant.isMultilingual }
    var tokenLimit: Int? { min(kit.textDecoder.kvCacheMaxSequenceLength ?? Self.defaultTokenLimit, Self.defaultTokenLimit) }

    @MainActor
    static func load(_ request: ModelLoadRequest, state: @MainActor (ModelLoadState) -> Void) async throws -> Self {
        let compute = ModelComputeOptions(audioEncoderCompute: request.encoder, textDecoderCompute: request.decoder)
        let kit: WhisperKit
        do {
            kit = try await WhisperKit(WhisperTranscriptionService.configuration(compute: compute))
        } catch {
            try Task.checkCancellation()
            throw EngineLoadFailure("Model initialization failed: \(error.localizedDescription)")
        }
        do {
            try Task.checkCancellation()
            kit.modelFolder = request.directory
            let directory = request.directory
            kit.tokenizerFolder = try await CancellableAudioWork.run {
                guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                return try WhisperVocabulary.matching(directory).localDirectory(for: directory, documents: documents)
            }
            state(.prewarming)
            do {
                try await kit.prewarmModels()
            } catch {
                throw EngineLoadFailure.prewarm(error)
            }
            try Task.checkCancellation()
            state(.loading)
            do {
                try await WhisperTranscriptionService.load(kit)
            } catch {
                try Task.checkCancellation()
                let reason = error.localizedDescription
                guard reason.contains("MPSGraph") || reason.contains("No space left on device") else {
                    throw EngineLoadFailure("Model load failed: \(reason)")
                }
                request.clearCache()
                try await Task.sleep(for: .milliseconds(500))
                do {
                    try await WhisperTranscriptionService.load(kit)
                } catch {
                    throw EngineLoadFailure("Model load failed (after retry): \(error.localizedDescription)")
                }
            }
            try Task.checkCancellation()
            return Self(kit: kit, supportsTranslation: kit.modelVariant.isMultilingual &&
                        ModelCatalogService.supportsTranslation(request.model))
        } catch {
            await kit.unloadModels()
            try Task.checkCancellation()
            throw error
        }
    }

    func unload() async { await kit.unloadModels() }

    static func callback(_ preview: @escaping PreviewHandler) -> TranscriptionCallback {
        { event in
            preview(.init(text: event.text, window: event.windowId, fallbacks: Int(event.timings.totalDecodingFallbacks)))
            // A provisional result must never veto the decoder's fallback or truncate a window.
            return nil
        }
    }

    func transcribe(_ request: RecognitionRequest, progress: Progress,
                    preview: @escaping PreviewHandler) async throws -> Transcript {
        kit.audioProcessor = AudioProcessor()
        var options = DecodingOptions(
            verbose: false, task: request.translate ? .translate : .transcribe,
            language: request.language, temperature: request.temperature,
            temperatureFallbackCount: request.fallbackCount,
            sampleLength: min(max(request.sampleLength, 1), Self.defaultTokenLimit),
            usePrefillPrompt: request.promptPrefill, detectLanguage: request.language == nil,
            skipSpecialTokens: !request.includeSpecialTokens, withoutTimestamps: false,
            wordTimestamps: request.alignWords, clipTimestamps: [0],
            concurrentWorkerCount: min(max(request.workers, 1), 8),
            chunkingStrategy: request.chunking == .vad ? .vad : ChunkingStrategy.none
        )
        let result: TranscriptionResult
        switch request.input {
        case let .file(path, start):
            options.clipTimestamps = [start]
            result = try await WhisperTranscriptionService.transcribeFile(
                path: path, using: kit, options: options, progress: progress, callback: Self.callback(preview)
            )
        case let .clip(samples):
            var merger = WhisperWindowMerger(options: options)
            try await WhisperTranscriptionService.transcribe(
                samples: samples, using: kit, options: options, callback: nil, into: &merger
            )
            result = try merger.finish(sampleCount: samples.count)
            progress.totalUnitCount = 1
            progress.completedUnitCount = 1
        }
        try Task.checkCancellation()
        return Self.snapshot(result)
    }

    static func snapshot(_ result: TranscriptionResult) -> Transcript {
        let segments = result.segments.map { cue in
            CaptionSegment(
                id: cue.id, seek: cue.seek, start: cue.start, end: cue.end, text: cue.text,
                tokens: cue.tokens, tokenLogProbs: cue.tokenLogProbs, temperature: cue.temperature,
                avgLogprob: cue.avgLogprob, compressionRatio: cue.compressionRatio, noSpeechProb: cue.noSpeechProb,
                words: cue.words?.map {
                    CaptionWord(word: $0.word, tokens: $0.tokens, start: $0.start, end: $0.end, probability: $0.probability)
                }
            )
        }
        let source = result.timings
        var timings = TranscriptTimings()
        timings.pipelineStart = source.pipelineStart
        timings.firstTokenTime = source.firstTokenTime
        timings.inputAudioSeconds = source.inputAudioSeconds
        timings.modelLoading = source.modelLoading
        timings.prewarmLoadTime = source.prewarmLoadTime
        timings.encoderLoadTime = source.encoderLoadTime
        timings.decoderLoadTime = source.decoderLoadTime
        timings.encoderSpecializationTime = source.encoderSpecializationTime
        timings.decoderSpecializationTime = source.decoderSpecializationTime
        timings.tokenizerLoadTime = source.tokenizerLoadTime
        timings.audioLoading = source.audioLoading
        timings.audioProcessing = source.audioProcessing
        timings.logmels = source.logmels
        timings.encoding = source.encoding
        timings.decodingInit = source.decodingInit
        timings.decodingLoop = source.decodingLoop
        timings.decodingPredictions = source.decodingPredictions
        timings.decodingFiltering = source.decodingFiltering
        timings.decodingSampling = source.decodingSampling
        timings.decodingFallback = source.decodingFallback
        timings.decodingWindowing = source.decodingWindowing
        timings.decodingKvCaching = source.decodingKvCaching
        timings.decodingWordTimestamps = source.decodingWordTimestamps
        timings.decodingNonPrediction = source.decodingNonPrediction
        timings.totalAudioProcessingRuns = source.totalAudioProcessingRuns
        timings.totalLogmelRuns = source.totalLogmelRuns
        timings.totalEncodingRuns = source.totalEncodingRuns
        timings.totalDecodingLoops = source.totalDecodingLoops
        timings.totalKVUpdateRuns = source.totalKVUpdateRuns
        timings.totalTimestampAlignmentRuns = source.totalTimestampAlignmentRuns
        timings.totalDecodingFallbacks = source.totalDecodingFallbacks
        timings.totalDecodingWindows = source.totalDecodingWindows
        timings.fullPipeline = source.fullPipeline
        return Transcript(text: result.text, segments: segments, language: result.language,
                          timings: timings, seekTime: result.seekTime)
    }
}

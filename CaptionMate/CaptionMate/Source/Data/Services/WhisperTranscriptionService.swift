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
        var results: [TranscriptionResult] = []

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
                let decoded = try await transcribe(
                    chunks: batch, firstWindowID: firstWindowID, using: kit, options: options, callback: callback
                )
                results.append(contentsOf: decoded)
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
                try autoreleasepool { try AudioProcessor.loadAudioAsFloatArray(fromPath: path) }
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
                results = try await transcribe(
                    chunks: chunks, firstWindowID: 0, using: kit, options: options, callback: callback
                )
            } else {
                results = try await kit.transcribe(audioArray: samples, decodeOptions: options, callback: callback)
            }
        }

        try Task.checkCancellation()
        let result = TranscriptionUtilities.mergeTranscriptionResults(results)
        trimPadding(in: result, sampleCount: sampleCount)
        try Task.checkCancellation()
        if let progress {
            progress.totalUnitCount = Int64(max(1, sampleCount - source.startSample))
            progress.completedUnitCount = progress.totalUnitCount
        }
        return result
    }

    private static func transcribe(
        chunks: [AudioChunk],
        firstWindowID: Int,
        using kit: WhisperKit,
        options: DecodingOptions,
        callback: TranscriptionCallback?
    ) async throws -> [TranscriptionResult] {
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
        var decoded: [TranscriptionResult] = []
        for (index, result) in results.enumerated() {
            for output in try result.get() {
                applySeekOffset(chunks[index].seekOffsetIndex, to: output)
                decoded.append(output)
            }
        }
        return decoded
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

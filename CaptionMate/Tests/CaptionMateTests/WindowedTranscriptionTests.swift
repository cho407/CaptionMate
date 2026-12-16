// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

@testable import CaptionMate
import AVFoundation
import Foundation
import Testing
import WhisperKit

@Suite(.serialized)
struct WindowedTranscriptionTests {
    @Test("An exactly full non-final window still waits for VAD lookahead")
    func lookahead() async throws {
        let window = Constants.defaultWindowSamples
        var samples = [Float](repeating: 0.4, count: 3 * window)
        // A voiced window ends exactly at the start of an all-silent one. The
        // latter must split on the silence rather than on the read boundary.
        samples.replaceSubrange(window..<(2 * window), with: repeatElement(0, count: window))
        let url = try recording(samples)
        defer { try? FileManager.default.removeItem(at: url) }
        let expected = try await VADAudioChunker().chunkAll(
            audioArray: samples, maxChunkLength: window, decodeOptions: DecodingOptions(clipTimestamps: [0])
        )
        var offsets: [Int] = []
        var lengths: [Int] = []
        let count = try await AudioWindowReader.forEach(path: url.path, start: 0) { audio, offset in
            offsets.append(offset)
            lengths.append(audio.count)
            let matches = audio.elementsEqual(samples.dropFirst(offset).prefix(audio.count))
            #expect(matches)
        }
        #expect(offsets == expected.map(\.seekOffsetIndex))
        #expect(lengths == expected.map { $0.audioSamples.count })
        #expect(count == samples.count)
    }

    @Test("Resume rounds to a sample and preserves the exact EOF, including sub-second tails",
          arguments: [0, 1, WhisperKit.sampleRate])
    func resume(tail: Int) async throws {
        let window = Constants.defaultWindowSamples
        let start = Float(16_037.75) / Float(WhisperKit.sampleRate)
        let seek = 16_038
        var samples = [Float](repeating: 0.5, count: seek + window + tail)
        samples[seek - 1] = -0.25
        samples[seek] = 0.25
        samples[samples.count - 1] = -0.75
        let url = try recording(samples)
        defer { try? FileManager.default.removeItem(at: url) }
        var next = seek
        var lengths: [Int] = []
        let count = try await AudioWindowReader.forEach(path: url.path, start: start) { audio, offset in
            #expect(offset == next)
            let matches = audio.elementsEqual(samples.dropFirst(next).prefix(audio.count))
            #expect(matches)
            lengths.append(audio.count)
            next += audio.count
        }
        #expect(lengths == (tail == 0 ? [window] : [window, tail]))
        #expect(next == samples.count)
        #expect(count == samples.count)
    }

    @Test("A seek past EOF returns the actual file length without decoding a window")
    func seekPastEnd() async throws {
        let samples = [Float](repeating: 0.5, count: 12_345)
        let url = try recording(samples)
        defer { try? FileManager.default.removeItem(at: url) }
        let count = try await AudioWindowReader.forEach(path: url.path, start: 12) { _, _ in
            Issue.record("No source audio remains after this seek.")
        }
        #expect(count == samples.count)
    }

    @Test("Stereo downmix and resampling keep SDK read boundaries when resuming mid-block")
    func resampledStereo() async throws {
        let frames = 32 * 48_000
        let left = [Float](repeating: 0.5, count: frames)
        var right = [Float](repeating: 0.25, count: frames)
        let boundary = Int(Constants.defaultAudioReadFrameSize)
        right.replaceSubrange(boundary..., with: repeatElement(-0.75, count: frames - boundary))
        let url = try recording(left, sampleRate: 48_000, right: right)
        defer { try? FileManager.default.removeItem(at: url) }
        let reference = try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path)
        let start = Float(0.625)
        var next = 10_000
        let count = try await AudioWindowReader.forEach(path: url.path, start: start) { audio, offset in
            #expect(offset == next)
            let matches = audio.elementsEqual(reference.dropFirst(next).prefix(audio.count))
            #expect(matches)
            next += audio.count
        }
        #expect(next == reference.count)
        #expect(count == reference.count)
    }

    @Test("Long-file cue seeks retain individual samples and word times move with their cue")
    func longFileOffset() throws {
        let offset = 3 * 3600 * WhisperKit.sampleRate + 7
        let word = WordTiming(word: "Cue", tokens: [42], start: 0.25, end: 0.75, probability: 1)
        let cue = TranscriptionSegment(seek: 320, start: 0.25, end: 1, text: "Cue", words: [word])
        let result = TranscriptionResult(text: "Cue", segments: [cue], language: "en", timings: .init())
        WhisperTranscriptionService.applySeekOffset(offset, to: result)
        let shifted = try #require(result.segments.first)
        #expect(shifted.seek == offset + 320)
        #expect(shifted.start == 10_800.25)
        #expect(shifted.end == 10_801)
        #expect(shifted.words?.first?.start == shifted.start)
        #expect(shifted.words?.first?.end == 10_800.75)
    }

    @Test("Cancellation during the last decode cannot publish a successful transcript")
    func cancellationAtEOF() async throws {
        let url = try recording([Float](repeating: 0.5, count: 16_000))
        defer { try? FileManager.default.removeItem(at: url) }
        let work = Task {
            try await AudioWindowReader.forEach(path: url.path, start: 0) { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    @Test("A failed VAD decode propagates its model error rather than an empty transcript")
    func testVADTranscriptionPropagatesChunkFailures() async throws {
        let kit = try await WhisperKit(WhisperKitConfig(load: false, download: false))
        let url = try recording([Float](repeating: 0.5, count: Constants.defaultWindowSamples + WhisperKit.sampleRate))
        defer { try? FileManager.default.removeItem(at: url) }
        let options = DecodingOptions(clipTimestamps: [0], concurrentWorkerCount: 1, chunkingStrategy: .vad)
        let progress = Progress(totalUnitCount: 0)
        do {
            _ = try await WhisperTranscriptionService.transcribeFile(
                path: url.path, using: kit, options: options, progress: progress, callback: nil
            )
            Issue.record("The error from the first worker must reach the caller.")
        } catch WhisperError.modelsUnavailable {
            #expect(progress.completedUnitCount == 0)
        }
    }

    private func recording(_ left: [Float], sampleRate: Double = 16_000, right: [Float]? = nil) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: right == nil ? 1 : 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(left.count)))
        let channels = try #require(buffer.floatChannelData)
        channels[0].update(from: left, count: left.count)
        if let right { channels[1].update(from: right, count: right.count) }
        buffer.frameLength = buffer.frameCapacity
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}

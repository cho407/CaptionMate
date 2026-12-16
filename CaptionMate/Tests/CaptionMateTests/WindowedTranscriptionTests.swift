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

    private func decoded(_ language: String, _ cues: [TranscriptionSegment]) -> TranscriptionResult {
        TranscriptionResult(text: cues.map(\.text).joined(separator: " "), segments: cues, language: language,
                            timings: .init(totalDecodingWindows: 1))
    }

    @Test("Auto language counts active speech once, not empty windows, overlapping cues or fallback loops",
          arguments: [DecodingTask.transcribe, .translate])
    func speechConsensus(task: DecodingTask) throws {
        let rate = WhisperKit.sampleRate
        var merger = WhisperWindowMerger(options: .init(task: task, detectLanguage: true))
        let silent = [Float](repeating: 0, count: 6 * rate)
        let first = decoded("nn", [.init(end: 30, text: "Thank you.", avgLogprob: -0.1)])
        try merger.append(first, samples: silent, offset: 0)

        var sparse = silent
        sparse.replaceSubrange(0..<(3 * rate), with: repeatElement(0.1, count: 3 * rate))
        let overlapping = decoded("nn", [
            .init(end: 6, text: "First speaker"), .init(start: 1, end: 6, text: "Other speaker"),
        ])
        try merger.append(overlapping, samples: sparse, offset: 6 * rate)
        let voiced = [Float](repeating: 0.1, count: 6 * rate)
        let unreliable = decoded("nn", [
            .init(end: 6, text: "Uncertain but audible", avgLogprob: -1.3),
            .init(end: 6, text: "A repeated chorus", compressionRatio: 3),
        ])
        try merger.append(unreliable, samples: voiced, offset: 12 * rate)
        for offset in [18, 24] {
            let speech = decoded("ko", [.init(end: 2, text: "English words")])
            try merger.append(speech, samples: voiced, offset: offset * rate)
        }
        let result = try merger.finish(sampleCount: 30 * rate)
        #expect(result.language == "ko")
        #expect(result.segments.map(\.start) == [6, 7, 12, 12, 18, 24])
        #expect(result.text == "First speaker Other speaker Uncertain but audible A repeated chorus English words English words")
        #expect(result.timings.totalDecodingWindows == 5)
    }

    @Test("Short-file last detection cannot relabel earlier speech; keep an audible code switch",
          arguments: [false, true])
    func speechRestart(audible: Bool) throws {
        let rate = WhisperKit.sampleRate
        let cut = 4 * rate
        var samples = [Float](repeating: 0.05, count: 6 * rate)
        // A little sound from the preceding word bleeds into the seek, then just room tone.
        samples.replaceSubrange((cut + rate / 25)..., with: repeatElement(0.0005, count: 2 * rate - rate / 25))
        if audible {
            samples.replaceSubrange((cut + rate / 2)..<(cut + rate), with: repeatElement(0.03, count: rate / 2))
        }
        let speech = decoded("ru", [
            .init(end: 2, text: "앞 문장", tokens: [50258, 50264, 50359, 42]),
            .init(start: 2, end: 4, text: "다음 문장", tokens: [43]),
            .init(seek: cut, start: 4, end: 5, text: "Спасибо.", tokens: [50258, 50263, 50359, 44],
                  avgLogprob: -0.2),
        ])
        var merger = WhisperWindowMerger(options: .init(detectLanguage: true),
                                         languageTokens: [50264: "ko", 50263: "ru"])
        try merger.append(speech, samples: samples)
        let result = try merger.finish(sampleCount: samples.count)
        #expect(result.language == "ko")
        #expect(result.text == (audible ? "앞 문장 다음 문장 Спасибо." : "앞 문장 다음 문장"))
        #expect(result.segments.last?.tokens == (audible ? [50258, 50263, 50359, 44] : [43]))
    }

    @Test("Aligned duration beats long pauses; fixed source and disabled detection override voting")
    func speechOptions() throws {
        let rate = WhisperKit.sampleRate
        let samples = [Float](repeating: 0.1, count: 5 * rate)
        let word = WordTiming(word: "One", tokens: [42], start: 1, end: 1.5, probability: 0.9)
        for (options, expected) in [
            (DecodingOptions(task: .translate, detectLanguage: true), "ko"),
            (DecodingOptions(task: .translate, language: "fr", detectLanguage: true), "fr"),
            (DecodingOptions(detectLanguage: false), "nn"),
        ] {
            var merger = WhisperWindowMerger(options: options)
            try merger.append(decoded("nn", [.init(end: 5, text: "One", words: [word])]), samples: samples, offset: 0)
            try merger.append(decoded("ko", [.init(end: 1, text: "Two")]), samples: samples, offset: samples.count)
            let result = try merger.finish(sampleCount: 2 * samples.count)
            #expect(result.language == expected)
            #expect(result.text == "One Two")
            #expect(result.segments.first?.words == [word])
        }
    }

    @Test("Same-time weak duplicate yields to real speech, not to other voices, repeated words or lyrics")
    func speechRepetitions() throws {
        let samples = [Float](repeating: 0.0003, count: 6 * WhisperKit.sampleRate)
        let cues: [TranscriptionSegment] = [
            .init(start: 0, end: 1, text: "No, no, no!", avgLogprob: -1.3),
            .init(start: 0.02, end: 1, text: "No, no, no!", tokens: [72, 73]),
            .init(start: 0.02, end: 1, text: "No, no, go!", avgLogprob: -1.3),
            .init(start: 1, end: 2, text: "Sing it!", compressionRatio: 3),
            .init(start: 2, end: 3, text: "Sing it!", compressionRatio: 3),
            .init(start: 3, end: 4, text: "Thank you."),
            .init(start: 4, end: 6, text: "[MUSIC]"),
        ]
        var merger = WhisperWindowMerger(options: .init(detectLanguage: true))
        try merger.append(decoded("en", cues), samples: samples)
        let result = try merger.finish(sampleCount: samples.count)
        #expect(result.segments.map(\.text) == cues.dropFirst().map(\.text))
        #expect(result.segments.first?.tokens == [72, 73])
        #expect(result.segments.map(\.id) == [0, 1, 2, 3, 4, 5])
        #expect(result.text == "No, no, no! No, no, go! Sing it! Sing it! Thank you. [MUSIC]")
    }

    @Test("A weak loop on room tone is distinct from quiet lyrics with real acoustic activity")
    func speechWeakEcho() throws {
        let rate = WhisperKit.sampleRate
        var samples = [Float](repeating: 0.05, count: 5 * rate)
        samples.replaceSubrange(rate..<(3 * rate), with: repeatElement(0.0004, count: 2 * rate))
        let cues = (0..<5).map {
            TranscriptionSegment(start: Float($0), end: Float($0 + 1), text: "Again",
                                 avgLogprob: -1.2, compressionRatio: 3)
        }
        var merger = WhisperWindowMerger(options: .init())
        try merger.append(decoded("en", cues), samples: samples)
        let result = try merger.finish(sampleCount: samples.count)
        #expect(result.segments.map(\.start) == [0, 3, 4])
    }

    @Test("A non-speech label cannot win; equal reliable durations favor the earlier speaker",
          arguments: [1, 2])
    func speechLanguageTie(seconds: Int) throws {
        let samples = [Float](repeating: 0.05, count: 3 * WhisperKit.sampleRate)
        var merger = WhisperWindowMerger(options: .init(detectLanguage: true))
        try merger.append(decoded("en", [.init(end: 3, text: "[MUSIC]")]), samples: samples, offset: 0)
        try merger.append(decoded("ko", [.init(end: 1, text: "소개")]), samples: samples, offset: samples.count)
        try merger.append(decoded("nn", [.init(end: Float(seconds), text: "Velkomen")]),
                          samples: samples, offset: 2 * samples.count)
        let result = try merger.finish(sampleCount: 3 * samples.count)
        #expect(result.language == (seconds == 1 ? "ko" : "nn"))
        #expect(result.text == "[MUSIC] 소개 Velkomen")
    }

    @Test("Bound each VAD cue and its words before offsetting, not only at file EOF")
    func speechLocalBounds() throws {
        let rate = WhisperKit.sampleRate
        let samples = [Float](repeating: 0.05, count: 2 * rate)
        let words = [
            WordTiming(word: "Go", tokens: [5], start: 1, end: 2.1, probability: 1),
            WordTiming(word: " now", tokens: [6], start: 2.1, end: 3, probability: 1),
        ]
        let first = decoded("en", [
            .init(start: 1, end: 3, text: "<|1.00|>Go now<|3.00|>", tokens: [5, 6], words: words),
            .init(start: 1.02, end: 4, text: "Go now", avgLogprob: -1.5),
            .init(start: 2, end: 4, text: "Only padding"),
        ])
        var merger = WhisperWindowMerger(options: .init())
        try merger.append(first, samples: samples, offset: 3 * rate)
        try merger.append(decoded("en", [.init(end: 1, text: "Go now")]), samples: samples, offset: 5 * rate)
        let result = try merger.finish(sampleCount: 7 * rate)
        let cue = try #require(result.segments.first)
        #expect(result.text == "Go now Go now")
        #expect(result.segments.map(\.start) == [4, 5])
        #expect(cue.end == 5)
        #expect(cue.seek == 3 * rate)
        #expect(cue.words?.map(\.word) == ["Go"])
        #expect(cue.words?.first?.end == 5)
        #expect(cue.tokens == [5, 6])
    }

    @Test("Blank and timestamp-only decoder segments cannot hide speech or consume a neighboring caption")
    func noSpeechPlaceholders() {
        let rate = WhisperKit.sampleRate
        let empty = TranscriptionSegment(start: 0, end: 24.9, text: "")
        let marker = TranscriptionSegment(start: 2, end: 21, text: "<|ko|> <|21.00|>")
        let first = TranscriptionSegment(start: 0.5, end: 3, text: "First")
        let last = TranscriptionSegment(start: 17, end: 20, text: "Last")
        let full = WhisperWindowMerger.uncoveredRanges(in: [empty], sampleCount: 25 * rate)
        #expect(full == [0..<(25 * rate)])
        let partial = WhisperWindowMerger.uncoveredRanges(in: [empty, first, marker, last], sampleCount: 25 * rate)
        #expect(partial == [(3 * rate)..<(17 * rate)])
    }

    @Test("A recovered word cannot cross the original gap, including the first half-second of decoder padding")
    func gapTimeBase() throws {
        let rate = WhisperKit.sampleRate
        let span = (3 * rate)..<(7 * rate)
        let lead = rate / 2
        let word = WordTiming(word: "Hello", tokens: [23], start: 0.7, end: 0.95, probability: 0.99)
        let fragment = TranscriptionSegment(start: 0.4, end: 4.75, text: "Hello", words: [word])
        let cue = try #require(WhisperWindowMerger.recoveredCue(fragment, in: span, lead: lead))
        #expect(cue.start == 3 && cue.end == 7)
        #expect(cue.seek == span.lowerBound)
        #expect(cue.words?.first?.start == 3.2)
        let pad = TranscriptionSegment(start: 0, end: 0.5, text: "Padding")
        #expect(WhisperWindowMerger.recoveredCue(pad, in: span, lead: lead) == nil)
        let atStart = try #require(WhisperWindowMerger.recoveredCue(fragment, in: 0..<(4 * rate), lead: lead))
        #expect(atStart.start == 0 && atStart.end == 4 && atStart.seek == 0)
    }

    @Test("Discard a weak padded echo only when the next contiguous window supports it",
          arguments: [false, true])
    func speechPaddedEcho(aligned: Bool) throws {
        let rate = WhisperKit.sampleRate
        let samples = [Float](repeating: 0.1, count: 2 * rate)
        let word = WordTiming(word: "Yes", tokens: [1], start: 1.85, end: 1.97, probability: 0.9)
        let tail = TranscriptionSegment(start: 1.85, end: 3, text: "Yes", avgLogprob: -1.2, words: aligned ? [word] : nil)
        var merger = WhisperWindowMerger(options: .init())
        try merger.append(decoded("en", [.init(end: 1, text: "Start"), tail]), samples: samples, offset: 0)
        try merger.append(decoded("en", [.init(end: 1, text: "Yes")]), samples: samples, offset: 2 * rate)
        let result = try merger.finish(sampleCount: 4 * rate)
        #expect(result.text == (aligned ? "Start Yes Yes" : "Start Yes"))
        #expect(result.segments.map(\.start) == (aligned ? [0, 1.85, 2] : [0, 2]))
    }

    @Test("Explicit clips cannot claim speech in an excluded gap")
    func speechClipBounds() throws {
        let rate = WhisperKit.sampleRate
        let samples = [Float](repeating: 0.1, count: 7 * rate)
        var merger = WhisperWindowMerger(options: .init(clipTimestamps: [1, 3, 5, 7]))
        let output = decoded("en", [
            .init(seek: rate, start: 1, end: 4, text: "First"),
            .init(seek: rate, start: 3, end: 4, text: "Excluded"),
            .init(seek: 5 * rate, start: 5, end: 8, text: "Last"),
        ])
        try merger.append(output, samples: samples)
        let result = try merger.finish(sampleCount: samples.count)
        #expect(result.text == "First Last")
        #expect(result.segments.map(\.end) == [3, 7])
    }

    @Test("Cancellation after the last batch cannot publish a partially cleaned result")
    func speechCancellation() async {
        let work = Task {
            let samples = [Float](repeating: 0.05, count: WhisperKit.sampleRate)
            var merger = WhisperWindowMerger(options: .init(detectLanguage: true))
            try merger.append(decoded("ko", [.init(end: 1, text: "안녕하세요")]), samples: samples)
            withUnsafeCurrentTask { $0?.cancel() }
            return try merger.finish(sampleCount: samples.count)
        }
        await #expect(throws: CancellationError.self) { try await work.value }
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

// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import AVFoundation
import WhisperKit

/// Read contiguous, unpadded mono windows. The consumer provides back-pressure:
/// no more audio is read while it is decoding a window or a full worker batch.
enum AudioWindowReader {
    static func samples(at path: String) throws -> [Float] {
        try autoreleasepool { try AudioProcessor.loadAudioAsFloatArray(fromPath: path) }
    }

    /// `start` is in seconds. Offsets and the returned file length (including
    /// the skipped prefix) are measured in decoded 16 kHz samples.
    static func forEach(
        path: String,
        start: Float,
        process: ([Float], Int) async throws -> Void
    ) async throws -> Int {
        try await File(path: path, start: start).forEach(
            windowSamples: Constants.defaultWindowSamples, vad: EnergyVAD(), process: process
        )
    }

    struct File {
        private let file: AVAudioFile
        let startSample: Int
        let estimatedSampleCount: Int

        init(path: String, start: Float) throws {
            try Task.checkCancellation()
            // Match DecodingOptions.prepareSeekClips, including its Float rounding.
            guard let seek = Int(exactly: (start * Float(WhisperKit.sampleRate)).rounded()), seek >= 0 else {
                throw WhisperError.audioProcessingFailed("Invalid audio seek time.")
            }
            startSample = seek
            file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            estimatedSampleCount = Int((duration * Double(WhisperKit.sampleRate)).rounded())
        }

        func forEach(
            windowSamples: Int,
            vad: VoiceActivityDetector,
            process: ([Float], Int) async throws -> Void
        ) async throws -> Int {
            let rate = file.processingFormat.sampleRate
            let native = rate == Double(WhisperKit.sampleRate) && file.processingFormat.channelCount == 1
            let frameCount = file.length
            // Only native PCM can skip input frames without changing the decoder,
            // the per-block channel mix or the resampling phase at the seek point.
            if native, startSample > 0, file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM {
                file.framePosition = min(Int64(startSample), frameCount)
            }
            var decoded = Int(file.framePosition)
            var pending: [Float] = []
            let blockSize = native ? windowSamples : Int(Constants.defaultAudioReadFrameSize)
            let capacity = AVAudioFrameCount(min(blockSize, max(1, Int(frameCount))))
            guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else {
                throw WhisperError.loadAudioFailed("Unable to create audio buffer.")
            }

            // The SDK normalizes channels and resamples each read independently,
            // restarting its read schedule and capping the output every ten minutes.
            // Preserve those boundaries without allocating a ten-minute output buffer.
            reading: while file.framePosition < frameCount {
                let frames = min(Int64(rate * 600), frameCount - file.framePosition)
                let end = file.framePosition + frames
                let sampleLimit = decoded + Int(Double(frames) * Double(WhisperKit.sampleRate) / rate)
                while file.framePosition < end {
                    try Task.checkCancellation()
                    let requested = min(Int64(input.frameCapacity), end - file.framePosition)
                    let didRead = try autoreleasepool {
                        try file.read(into: input, frameCount: AVAudioFrameCount(requested))
                        guard input.frameLength > 0 else { return false }
                        let output = try Self.mono16k(input)
                        let count = min(Int(output.frameLength), sampleLimit - decoded)
                        let skip = min(count, max(0, startSample - decoded))
                        if skip < count {
                            guard let samples = output.floatChannelData?.pointee else {
                                throw WhisperError.loadAudioFailed("Missing audio channel data.")
                            }
                            withExtendedLifetime(output) {
                                pending.append(contentsOf: UnsafeBufferPointer(start: samples + skip, count: count - skip))
                            }
                        }
                        decoded += count
                        return true
                    }
                    guard didRead else { break reading }

                    let offset = decoded - pending.count
                    var consumed = 0
                    // Equality is undecided until another sample or EOF: the SDK
                    // only applies VAD if a window ends strictly before the clip.
                    while consumed + windowSamples < pending.count {
                        try Task.checkCancellation()
                        let cut = Self.split(pending, range: consumed..<(consumed + windowSamples), vad: vad)
                        try await process(Array(pending[consumed..<cut]), offset + consumed)
                        consumed = cut
                    }
                    if consumed > 0 { pending.removeFirst(consumed) }
                }
            }
            try Task.checkCancellation()
            if !pending.isEmpty {
                try await process(pending, decoded - pending.count)
                try Task.checkCancellation()
            }
            return decoded
        }

        private static func mono16k(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
            guard let mono = AudioProcessor.convertToMono(input, mode: .sumChannels(nil)) else {
                throw WhisperError.loadAudioFailed("Failed to mix audio channels.")
            }
            let rate = Double(WhisperKit.sampleRate)
            if mono.format.sampleRate == rate { return mono }
            guard let output = AudioProcessor.resampleAudio(fromBuffer: mono, toSampleRate: rate, channelCount: 1) else {
                throw WhisperError.loadAudioFailed("Failed to resample audio.")
            }
            return output
        }

        // VADAudioChunker's cut rule, using the same detector without making
        // speculative copies of the unconfirmed tail or dropping a short EOF.
        private static func split(_ samples: [Float], range: Range<Int>, vad: VoiceActivityDetector) -> Int {
            let middle = range.lowerBound + range.count / 2
            let activity = vad.voiceActivity(in: Array(samples[middle..<range.upperBound]))
            guard let silence = vad.findLongestSilence(in: activity) else { return range.upperBound }
            let center = silence.startIndex + (silence.endIndex - silence.startIndex) / 2
            return middle + vad.voiceActivityIndexToAudioSampleIndex(center)
        }
    }
}

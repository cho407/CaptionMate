// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import Accelerate
import AVFoundation

protocol AudioWindowDetector {
    /// Offset in samples from the beginning of the slice, or nil for continuous speech.
    func silenceMidpoint(in samples: ArraySlice<Float>) -> Int?
}

/// Read contiguous, unpadded mono windows. The consumer provides back-pressure:
/// no more audio is read while it is decoding a window or a full worker batch.
enum AudioWindowReader {
    static let sampleRate = 16_000
    private static let window = 30 * sampleRate

    private enum Failure: LocalizedError {
        case invalidTime, buffer, conversion

        var errorDescription: String? {
            switch self {
            case .invalidTime: return "Invalid audio seek time."
            case .buffer: return "Unable to create audio buffer."
            case .conversion: return "Failed to resample audio."
            }
        }
    }

    static func samples(at path: String) throws -> [Float] {
        try autoreleasepool { try File(path: path, start: 0).samples() }
    }

    /// Read [start, end) in seconds, clipped to EOF and one 30-second decoder window.
    static func samples(at path: String, start: Float, end: Float) async throws -> [Float] {
        try await CancellableAudioWork.run {
            // Round the absolute endpoints in Double. Multiplying long Float timestamps
            // by 16 kHz first can make a 30-second cue longer than the model input.
            guard let first = Int(exactly: (Double(start) * Double(sampleRate)).rounded()),
                  let last = Int(exactly: (Double(end) * Double(sampleRate)).rounded()),
                  start >= 0, end >= start else { throw Failure.invalidTime }
            let count = min(window, last - first)
            guard count > 0 else { return [] }
            return try File(path: path, start: 0).samples(in: first..<(first + count))
        }
    }

    /// `start` is in seconds. Offsets and the returned file length (including
    /// the skipped prefix) are measured in decoded 16 kHz samples.
    static func forEach(
        path: String,
        start: Float,
        process: ([Float], Int) async throws -> Void
    ) async throws -> Int {
        try await File(path: path, start: start).forEach(
            windowSamples: window, vad: EnergyDetector(), process: process
        )
    }

    struct File {
        private let file: AVAudioFile
        let startSample: Int
        let estimatedSampleCount: Int

        init(path: String, start: Float) throws {
            try Task.checkCancellation()
            // Match DecodingOptions.prepareSeekClips, including its Float rounding.
            guard let seek = Int(exactly: (start * Float(sampleRate)).rounded()), seek >= 0 else {
                throw Failure.invalidTime
            }
            startSample = seek
            file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            estimatedSampleCount = Int((duration * Double(sampleRate)).rounded())
        }

        fileprivate func samples(in interval: Range<Int>? = nil) throws -> [Float] {
            let range = interval ?? 0..<Int.max
            guard range.lowerBound < estimatedSampleCount else { return [] }
            var blocks = try Blocks(file, range: range, seekToInterval: interval != nil)
            var samples: [Float] = []
            samples.reserveCapacity(min(range.upperBound, estimatedSampleCount) - range.lowerBound)
            while try blocks.append(to: &samples) {}
            return samples
        }

        func forEach(
            windowSamples: Int,
            vad: any AudioWindowDetector,
            process: ([Float], Int) async throws -> Void
        ) async throws -> Int {
            var blocks = try Blocks(file, range: startSample..<Int.max, nativeBlockSize: windowSamples)
            var pending: [Float] = []
            while try blocks.append(to: &pending) {
                let offset = blocks.decoded - pending.count
                var consumed = 0
                // Wait for lookahead: a window ending exactly at EOF must not be split.
                while consumed + windowSamples < pending.count {
                    try Task.checkCancellation()
                    let middle = consumed + windowSamples / 2
                    let end = consumed + windowSamples
                    let cut = vad.silenceMidpoint(in: pending[middle..<end]).map { middle + $0 } ?? end
                    try await process(Array(pending[consumed..<cut]), offset + consumed)
                    consumed = cut
                }
                if consumed > 0 { pending.removeFirst(consumed) }
            }
            try Task.checkCancellation()
            if !pending.isEmpty {
                try await process(pending, blocks.decoded - pending.count)
                try Task.checkCancellation()
            }
            return blocks.decoded
        }
    }

    struct EnergyDetector: AudioWindowDetector {
        var frameLength = sampleRate / 10
        var overlap = 0
        var threshold: Float = 0.02

        func silenceMidpoint(in samples: ArraySlice<Float>) -> Int? {
            samples.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return nil }
                var run = 0
                var longest = 0
                var midpoint: Int?
                for start in stride(from: 0, to: buffer.count, by: frameLength) {
                    let count = min(frameLength + overlap, buffer.count - start)
                    var rms: Float = 0
                    vDSP_rmsqv(base + start, 1, &rms, vDSP_Length(count))
                    run = rms > threshold ? 0 : run + 1
                    // Keep the first of equal silences, rounding down in frame units.
                    if run > longest {
                        longest = run
                        midpoint = start - ((run - 1) / 2) * frameLength
                    }
                }
                return midpoint
            }
        }
    }

    /// A single pass over the file. Normalization, converter phase and the sample
    /// cap must restart at the same source boundaries as the original loader.
    private struct Blocks {
        private let file: AVAudioFile
        private let range: Range<Int>
        private let seekToInterval: Bool
        private let rate: Double
        private let lastFrame: Int64
        private let input: AVAudioPCMBuffer
        private let mono: AVAudioPCMBuffer
        private let converter: AVAudioConverter?
        private var groupEnd: Int64 = 0
        private var sampleLimit = 0
        private(set) var decoded = 0

        init(_ file: AVAudioFile, range: Range<Int>, nativeBlockSize: Int = window, seekToInterval: Bool = false) throws {
            self.file = file
            self.range = range
            self.seekToInterval = seekToInterval
            let format = file.processingFormat
            rate = format.sampleRate
            let native = rate == Double(sampleRate) && format.channelCount == 1
            lastFrame = file.length

            // Only direct PCM seeks are transparent to streaming decoders.
            if native, seekToInterval || file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM {
                decoded = min(range.lowerBound, Int(lastFrame))
                if decoded > 0 { file.framePosition = Int64(decoded) }
            }

            // 1,323,000 is the source block size even at rates other than 44.1 kHz.
            let blockSize = native ? min(nativeBlockSize, range.count) : 1_323_000
            let capacity = AVAudioFrameCount(min(blockSize, max(1, Int(lastFrame - file.framePosition))))
            guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                throw Failure.buffer
            }
            self.input = input
            if rate == Double(sampleRate) {
                mono = input
                converter = nil
            } else {
                if format.channelCount > 1 {
                    guard let mixFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                          let mix = AVAudioPCMBuffer(pcmFormat: mixFormat, frameCapacity: capacity) else {
                        throw Failure.buffer
                    }
                    mono = mix
                } else {
                    mono = input
                }
                guard let output = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1),
                      let converter = AVAudioConverter(from: mono.format, to: output) else {
                    throw Failure.conversion
                }
                self.converter = converter
            }
        }

        mutating func append(to samples: inout [Float]) throws -> Bool {
            try Task.checkCancellation()
            let position = file.framePosition
            guard position < lastFrame, decoded < range.upperBound else { return false }
            let firstInGroup = position >= groupEnd
            if firstInGroup {
                let frames = min(Int64(rate * 600), lastFrame - position)
                groupEnd = position + frames
                let limit = Int(Double(frames) * Double(sampleRate) / rate)
                sampleLimit = min(range.upperBound, decoded + limit)
            }
            let requested = min(Int64(input.frameCapacity), groupEnd - position)
            return try autoreleasepool {
                try file.read(into: input, frameCount: AVAudioFrameCount(requested))
                guard input.frameLength > 0 else { return false }
                // Advance by the frames actually returned, not by the request:
                // even uncompressed PCM can short-read before the last sample.
                let capacity = convertedSamples(Int64(input.frameLength))
                if decoded + capacity <= range.lowerBound {
                    decoded = min(sampleLimit, decoded + capacity)
                    if seekToInterval, position + requested < groupEnd {
                        skipBlocks(samples: capacity, firstInGroup: firstInGroup)
                    }
                    return true
                }
                let output = try convert(capacity: AVAudioFrameCount(capacity))
                let count = min(Int(output.frameLength), sampleLimit - decoded)
                let skip = max(0, range.lowerBound - decoded)
                if skip < count {
                    guard let data = output.floatChannelData?.pointee else { throw Failure.buffer }
                    withExtendedLifetime(output) {
                        samples.append(contentsOf: UnsafeBufferPointer(start: data + skip, count: count - skip))
                    }
                }
                decoded += count
                return true
            }
        }

        private func convertedSamples(_ frames: Int64) -> Int {
            let exact = Double(frames) * Double(sampleRate) / rate
            return max(1, Int(exact.rounded(.toNearestOrEven)))
        }

        private mutating func skipBlocks(samples: Int, firstInGroup: Bool) {
            let stride = Int64(input.frameLength)
            // Unaligned PCM reads can be shorter than requested. Observe the
            // second read's stable stride and account for each group's tail:
            // rounding each converted block can lose samples within ten minutes.
            if firstInGroup, input.frameLength < input.frameCapacity { return }
            if file.framePosition == stride, range.lowerBound >= sampleLimit {
                let tail = groupEnd % stride
                let total = Int(groupEnd / stride) * samples + (tail == 0 ? 0 : convertedSamples(tail))
                let perGroup = min(total, sampleLimit)
                let groups = range.lowerBound / perGroup
                file.framePosition = min(lastFrame, Int64(groups) * groupEnd)
                decoded = groups * perGroup
                return
            }
            let skip = min((range.lowerBound - decoded) / samples, Int((groupEnd - file.framePosition) / stride))
            if skip > 0 {
                file.framePosition += Int64(skip) * stride
                decoded = min(sampleLimit, decoded + skip * samples)
            }
        }

        private func convert(capacity: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
            if input.format.channelCount > 1 {
                guard let channels = input.floatChannelData, let mix = mono.floatChannelData?.pointee else {
                    throw Failure.buffer
                }
                mono.frameLength = input.frameLength
                let count = vDSP_Length(input.frameLength)
                let channelCount = Int(input.format.channelCount)
                var peak: Float = 0
                for index in 0..<channelCount {
                    var magnitude: Float = 0
                    vDSP_maxmgv(channels[index], 1, &magnitude, count)
                    peak = max(peak, magnitude)
                }
                // Sum in channel order, then restore the loudest input peak. When
                // no resampling is needed, reuse channel zero for the result.
                vDSP_vadd(channels[0], 1, channels[1], 1, mix, 1, count)
                for index in 2..<channelCount {
                    vDSP_vadd(mix, 1, channels[index], 1, mix, 1, count)
                }
                var mixedPeak: Float = 0
                vDSP_maxmgv(mix, 1, &mixedPeak, count)
                var gain = peak / max(mixedPeak, 0.0001)
                vDSP_vsmul(mix, 1, &gain, mix, 1, count)
            }
            guard let converter else { return mono }
            guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
                throw Failure.buffer
            }
            converter.reset()
            var error: NSError?
            // The fixed output capacity bounds the conversion. Supply the same
            // block for converter priming to preserve the samples at each seam.
            let status = converter.convert(to: output, error: &error) { [mono] _, status in
                status.pointee = .haveData
                return mono
            }
            if status == .error { throw error ?? Failure.conversion }
            return output
        }
    }
}

// Copyright 2026 Symphonics. Licensed under the Apache License, Version 2.0.
// Modified for CaptionMate: Copyright 2026 Harrison Cho. See CohereTranscribe/NOTICE.

import Accelerate
import CoreML
import Foundation

/// Cohere's pre-emphasized, centered STFT and per-band normalized log-mel features.
struct NanoFeatures {
    private let filters: [Float]
    private let window: [Float]
    private let fft: vDSP.FFT<DSPSplitComplex>

    init(_ assets: NanoAssets) throws {
        let data = try assets.read("assets/mel_filters.f32.bin")
        guard data.count == 128 * 257 * MemoryLayout<Float>.stride,
              let transform = vDSP.FFT(log2n: 9, radix: .radix2, ofType: DSPSplitComplex.self) else {
            throw NanoError.incompatible("mel filters")
        }
        fft = transform
        var transposed = [Float](repeating: 0, count: 128 * 257)
        data.withUnsafeBytes { raw in
            vDSP_mtrans(raw.bindMemory(to: Float.self).baseAddress!, 1, &transposed, 1, 257, 128)
        }
        filters = transposed
        var hann = [Float](repeating: 0, count: 512)
        for n in 0..<400 { hann[56 + n] = Float(0.5 - 0.5 * cos(2 * .pi * Double(n) / 399)) }
        window = hann
    }

    static func validFrames(_ samples: [Float]) throws -> Int {
        try Task.checkCancellation()
        guard samples.count <= 480_000, samples.allSatisfy(\.isFinite) else { throw NanoError.invalidAudio }
        // Fewer than two frames cannot be normalized. Silence (including a DC offset) has no speech.
        guard samples.count >= 320, samples.contains(where: { $0 != samples[0] }) else { return 0 }
        return samples.count / 160
    }

    func extract(_ samples: [Float], frames: Int) throws -> MLMultiArray {
        var padded = [Float](repeating: 0, count: samples.count + 512)
        padded[256] = samples[0]
        for i in 1..<samples.count { padded[256 + i] = samples[i] - 0.97 * samples[i - 1] }

        var power = [Float](repeating: 0, count: frames * 257)
        var frame = [Float](repeating: 0, count: 512)
        var real = [Float](repeating: 0, count: 256)
        var imaginary = [Float](repeating: 0, count: 256)
        for f in 0..<frames {
            if f.isMultiple(of: 64) { try Task.checkCancellation() }
            let start = f * 160
            padded.withUnsafeBufferPointer { input in
                vDSP.multiply(UnsafeBufferPointer(rebasing: input[start..<(start + 512)]), window, result: &frame)
            }
            real.withUnsafeMutableBufferPointer { rp in
                imaginary.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    frame.withUnsafeBytes { bytes in
                        vDSP_ctoz(bytes.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, 256)
                    }
                    let input = split
                    fft.forward(input: input, output: &split)
                }
            }
            // vDSP doubles real FFT amplitudes and packs DC and Nyquist into the first pair.
            let base = f * 257
            power[base] = real[0] * real[0] * 0.25
            power[base + 256] = imaginary[0] * imaginary[0] * 0.25
            for k in 1..<256 {
                power[base + k] = (real[k] * real[k] + imaginary[k] * imaginary[k]) * 0.25
            }
        }

        let features = try MLMultiArray(shape: [1, 3000, 128], dataType: .float32)
        features.withUnsafeMutableBytes { bytes, _ in
            let mel = bytes.bindMemory(to: Float.self).baseAddress!
            let valid = frames * 128
            vDSP_mmul(power, 1, filters, 1, mel, 1, vDSP_Length(frames), 128, 257)
            var epsilon: Float = 0x1p-24
            vDSP_vsadd(mel, 1, &epsilon, mel, 1, vDSP_Length(valid))
            var count = Int32(valid)
            vvlogf(mel, mel, &count)
            for band in 0..<128 {
                var sum = 0.0
                for f in 0..<frames { sum += Double(mel[f * 128 + band]) }
                let mean = sum / Double(frames)
                var squares = 0.0
                for f in 0..<frames {
                    let delta = Double(mel[f * 128 + band]) - mean
                    squares += delta * delta
                }
                let scale = sqrt(squares / Double(frames - 1)) + 1e-5
                for f in 0..<frames {
                    let index = f * 128 + band
                    mel[index] = Float((Double(mel[index]) - mean) / scale)
                }
            }
            (mel + valid).initialize(repeating: 0, count: 3000 * 128 - valid)
        }
        return features
    }
}

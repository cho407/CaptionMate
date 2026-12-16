// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import Accelerate
import AVFoundation
import SoundAnalysis

/// Only consult the local classifier for unusually sparse captions and long,
/// audible gaps. An unavailable or uncertain result leaves the decoder alone.
final class SpeechEvidence: NSObject, SNResultsObserving {
    private static let rate = AudioWindowReader.sampleRate
    private static let hop = rate / 2
    private static let voices: Set<String> = [
        "speech", "shout", "yell", "children_shouting", "screaming", "whispering",
        "singing", "choir_singing", "rapping", "humming", "yodeling", "chatter", "babble"
    ]
    private var music = 0.0
    private var possibleVoice = false
    private var speech = 0.0
    private var windows = 0
    private var completed = false

    static func isInstrumental(_ samples: [Float], between bounds: Range<Int>, caption: Range<Int>, tokenCount: Int) -> Bool {
        guard bounds.count >= 6 * rate, bounds.contains(caption), !caption.isEmpty,
              caption.count >= 6 * rate || bounds.count - caption.count >= 6 * rate,
              tokenCount <= min(bounds.count, 30 * rate) * 3 / (2 * rate) else { return false }
        // Keep the decision local to the cue, not vocals elsewhere in the file.
        let length = min(bounds.count, max(6 * rate, caption.count + 2 * rate), 30 * rate)
        guard caption.count <= length else { return false }
        let start = min(max(caption.lowerBound - (length - caption.count) / 2, bounds.lowerBound), bounds.upperBound - length)
        guard let evidence = analyze(samples[start..<(start + length)]) else { return false }
        return !evidence.possibleVoice && evidence.music >= 0.75 * Double(evidence.windows)
    }

    /// Keep the recovery path bounded. A speaker can get lost alongside a much
    /// louder turn. Recheck only substantial speech omitted by the first pass.
    static func missedSpeech(in samples: [Float], range: Range<Int>) throws -> [Range<Int>] {
        guard range.count >= 6 * rate else { return [] }
        let frame = rate / 20
        let margin = 4 * frame
        var first: Int?
        var end = range.lowerBound
        var voiced = 0
        var spans: [Range<Int>] = []
        func consider() throws {
            guard let start = first, voiced >= rate else { return }
            try Task.checkCancellation()
            let span = max(range.lowerBound, start - margin)..<min(range.upperBound, end + margin)
            if let evidence = analyze(samples[span], gain: gain(for: samples[span])), evidence.speech >= 0.8 {
                spans.append(span)
            }
        }
        for i in stride(from: range.lowerBound, to: range.upperBound, by: frame) {
            let next = min(range.upperBound, i + frame)
            guard vDSP.rootMeanSquare(samples[i..<next]) >= 0.0005 else { continue }
            if first != nil, i - end >= 18 * frame {
                try consider()
                first = nil
                voiced = 0
            }
            if first == nil { first = i }
            voiced += next - i
            end = next
        }
        try consider()
        return spans
    }

    /// A single allocation for the input, including any leading context.
    static func decoderInput(_ samples: ArraySlice<Float>, lead: Int) -> [Float] {
        var scale = gain(for: samples)
        return Array(unsafeUninitializedCapacity: lead + samples.count) { buffer, count in
            let output = buffer.baseAddress!
            if lead > 0 { output.initialize(repeating: 0, count: lead) }
            samples.withUnsafeBufferPointer { input in
                vDSP_vsmul(input.baseAddress!, 1, &scale, output + lead, 1, vDSP_Length(input.count))
            }
            count = buffer.count
        }
    }

    private static func gain(for samples: ArraySlice<Float>) -> Float {
        let peak = vDSP.maximumMagnitude(samples)
        return peak > 0 ? min(64, max(1, 0.8 / peak)) : 1
    }

    private static func analyze(_ samples: ArraySlice<Float>, gain: Float = 1) -> SpeechEvidence? {
        let hops = (samples.count + hop - 1) / hop
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(hops * hop)),
              let output = buffer.floatChannelData?[0],
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return nil }
        request.windowDuration = CMTime(value: 1, timescale: 1)
        request.overlapFactor = 0.5
        let observer = SpeechEvidence()
        let analyzer = SNAudioStreamAnalyzer(format: format)
        do { try analyzer.add(request, withObserver: observer) } catch { return nil }
        // A short answer may straddle a window boundary. Complete the final
        // half-second hop so the analyzer cannot skip the end of the cue.
        buffer.frameLength = buffer.frameCapacity
        var multiplier = gain
        samples.withUnsafeBufferPointer { input in
            vDSP_vsmul(input.baseAddress!, 1, &multiplier, output, 1, vDSP_Length(input.count))
            let extra = hops * hop - input.count
            if extra > 0 { (output + input.count).update(from: output + input.count - extra, count: extra) }
        }
        analyzer.analyze(buffer, atAudioFramePosition: 0)
        analyzer.completeAnalysis()
        return observer.completed && observer.windows == hops - 1 ? observer : nil
    }

    func request(_: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        windows += 1
        music += result.classification(forIdentifier: "music")?.confidence ?? 0
        speech = max(speech, result.classification(forIdentifier: "speech")?.confidence ?? 0)
        if !possibleVoice {
            possibleVoice = result.classifications.contains { $0.confidence >= 0.08 && Self.voices.contains($0.identifier) }
        }
    }

    func requestDidComplete(_: SNRequest) { completed = true }
}

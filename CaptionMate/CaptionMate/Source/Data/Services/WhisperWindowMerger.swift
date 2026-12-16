// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import Accelerate
import CaptionMateKit
import Foundation
import WhisperKit

/// Postprocess completed decoder results while their unpadded audio is still resident.
/// Retain SDK results for its timing aggregation, never samples or decoder state.
struct WhisperWindowMerger {
    private let options: DecodingOptions
    private let wordFloor: Float
    private var languageTokens: [Int: String]
    private var support: [String: (samples: Int, order: Int)] = [:]
    private var results: [TranscriptionResult] = []
    private var paddedTail: (nextOffset: Int, spill: Float)?

    init(options: DecodingOptions, languageTokens: [Int: String] = [:]) {
        self.options = options
        self.languageTokens = languageTokens
        wordFloor = options.logProbThreshold.map { exp($0) } ?? 0
    }

    /// A nil offset means the SDK decoded file-relative seeks rather than a reader chunk.
    mutating func append(_ result: TranscriptionResult, samples: [Float], offset: Int? = nil,
                         tokenizer: (any WhisperTokenizer)? = nil) throws {
        try Task.checkCancellation()
        let automatic = options.language == nil && options.detectLanguage
        var cues = result.segments
        let originalCount = cues.count
        let fallback = result.language
        var language = fallback
        var previousLanguage = fallback
        var seek: Int?
        var clip = 0..<samples.count
        var votedUntil = 0
        var kept = 0
        var echoEnd: Float?
        var tail: (nextOffset: Int, spill: Float)?
        for index in cues.indices {
            try Task.checkCancellation()
            let cue = cues[index]
            if cue.seek != seek {
                seek = cue.seek
                if offset == nil { clip = fileClip(at: cue.seek, count: samples.count) }
                // TranscribeTask returns only the LAST detection even on short files. Each
                // decoder seek starts with its own language token, including for translation.
                if automatic {
                    language = sourceLanguage(in: cue, tokenizer: tokenizer) ?? fallback
                }
            }

            let duration = Float(clip.upperBound) / Float(WhisperKit.sampleRate)
            guard cue.start < duration else { continue }
            let text = Self.plain(cue.text)
            guard !text.isEmpty else { continue }
            let span = Self.span(cue.start, cue.end, in: clip)
            let quality = quality(of: cue)
            let previous = kept > 0 ? cues[kept - 1] : nil
            guard !Self.silent(samples, in: span, clip: clip) else { continue }
            if clip.count >= 6 * WhisperKit.sampleRate {
                let before = previous.map { max(clip.lowerBound, Self.sample($0.end)) } ?? clip.lowerBound
                let after = index + 1 < originalCount ? min(clip.upperBound, Self.sample(cues[index + 1].start)) : clip.upperBound
                // Sparse decoder output is the signal to check the audio. The same
                // handful of tokens can spell many more letters in some scripts.
                if before < after, SpeechEvidence.isInstrumental(
                    samples, between: before..<after, caption: span, tokenCount: cue.tokens.count
                ) {
                    continue
                }
            }
            if let previous {
                let shortRestart = index == cues.count - 1 && cue.seek != previous.seek &&
                    clip.upperBound - cue.seek <= 3 * WhisperKit.sampleRate &&
                    (quality.weak || language != previousLanguage)
                let weakEcho = quality.weakLoop && Self.plain(previous.text) == text
                if (shortRestart || weakEcho), abs((echoEnd ?? previous.end) - cue.start) <= 0.2,
                   quietRestart(cue, after: previous, samples: samples, span: span, clip: clip) {
                    // The next repeat must still be quiet relative to the last real cue.
                    echoEnd = cue.end
                    continue
                }
            }
            echoEnd = nil

            // Text alone is never enough. Compare only the time inside real audio,
            // not the possibly much longer timestamp the decoder assigned in padding.
            let end = min(cue.end, duration)
            if let previous, Self.sameInterval(previous, start: cue.start, end: end), Self.plain(previous.text) == text {
                if quality.weak { continue }
                if self.quality(of: previous).weak {
                    kept -= 1
                } else if previous.start == cue.start, previous.end == end {
                    continue
                }
            }
            if kept == 0, let paddedTail, offset == paddedTail.nextOffset, !quality.weak,
               cue.start <= 0.2, cue.end <= paddedTail.spill + 0.2,
               let prior = results.last, let last = prior.segments.last, Self.plain(last.text) == text {
                var trimmed = prior.segments
                trimmed.removeLast()
                Self.replaceCues(in: prior, with: trimmed, tokenizer: tokenizer)
            }

            if automatic, !quality.weak, !(text.first == "[" && text.last == "]"),
               text.contains(where: { $0.isLetter || $0.isNumber }) {
                let count = speechSamples(cue, samples: samples, span: span, votedUntil: &votedUntil)
                if count > 0 {
                    let order = support.count
                    support[language, default: (0, order)].samples += count
                }
            }
            // Only a weak, unaligned sliver with most of its time in padding can
            // yield to a matching, stronger cue in the next contiguous chunk.
            tail = nil
            if let offset, quality.weak, duration - cue.start <= 0.2, cue.end - duration > duration - cue.start,
               !hasAlignedSpeech(cue, in: span) {
                tail = (offset + samples.count, cue.end - duration)
            }
            if cue.end > duration || cue.words?.contains(where: { $0.start >= duration || $0.end > duration }) == true {
                var bounded = [cue]
                RecognitionTimeline.trimPadding(&bounded, duration: duration)
                cues[kept] = bounded[0]
            } else if index != kept {
                cues[kept] = cue
            }
            kept += 1
            previousLanguage = language
        }
        paddedTail = tail
        if kept < originalCount {
            cues.removeLast(originalCount - kept)
            Self.replaceCues(in: result, with: cues, tokenizer: tokenizer)
        } else {
            result.segments = cues
        }
        if let offset { WhisperTranscriptionService.applySeekOffset(offset, to: result) }
        results.append(result)
    }

    /// The SDK represents a failed alignment as a full-window timestamp with
    /// empty text. Only real captions can occupy time and prevent recovery.
    static func uncoveredRanges(in cues: [TranscriptionSegment], sampleCount: Int) -> [Range<Int>] {
        let threshold = 6 * WhisperKit.sampleRate
        var cursor = 0
        var ranges: [Range<Int>] = []
        for cue in cues where cue.end > cue.start && !plain(cue.text).isEmpty {
            let start = min(sampleCount, sample(cue.start))
            if start - cursor >= threshold { ranges.append(cursor..<start) }
            cursor = max(cursor, sample(cue.end))
        }
        if sampleCount - cursor >= threshold { ranges.append(cursor..<sampleCount) }
        return ranges
    }

    /// Time-token seeking can skip a quiet turn, or even a whole window. Only
    /// revisit uncovered speech, once, without changing language or thresholds.
    static func recoverSpeech(in result: TranscriptionResult, samples: [Float], using kit: WhisperKit,
                              options: DecodingOptions) async throws {
        let rate = WhisperKit.sampleRate
        let limit = Constants.defaultWindowSamples
        guard samples.count >= 6 * rate, samples.count <= limit,
              options.clipTimestamps.isEmpty || options.clipTimestamps == [0] else { return }
        let ranges = uncoveredRanges(in: result.segments, sampleCount: samples.count)
        guard !ranges.isEmpty else { return }
        let gaps = try ranges.flatMap { try SpeechEvidence.missedSpeech(in: samples, range: $0) }
        guard !gaps.isEmpty else { return }
        let cues = result.segments.filter { $0.end > $0.start && !plain($0.text).isEmpty }
        let started = CFAbsoluteTimeGetCurrent()
        var recovered: [TranscriptionSegment] = []
        for span in gaps {
            try Task.checkCancellation()
            let lead = min(rate / 2, limit - span.count)
            let audio = SpeechEvidence.decoderInput(samples[span], lead: lead)
            for pass in try await kit.transcribe(audioArray: audio, decodeOptions: options) {
                result.timings.totalDecodingLoops += pass.timings.totalDecodingLoops
                result.timings.totalEncodingRuns += pass.timings.totalEncodingRuns
                result.timings.totalDecodingFallbacks += pass.timings.totalDecodingFallbacks
                for segment in pass.segments {
                    guard let cue = recoveredCue(segment, in: span, lead: lead) else { continue }
                    if cues.isEmpty && recovered.isEmpty { result.language = pass.language }
                    recovered.append(cue)
                }
            }
        }
        try Task.checkCancellation()
        result.timings.fullPipeline += CFAbsoluteTimeGetCurrent() - started
        guard !recovered.isEmpty else { return }
        recovered.append(contentsOf: cues)
        recovered.sort { $0.start < $1.start }
        replaceCues(in: result, with: recovered, tokenizer: kit.tokenizer)
    }

    /// A VAD cut can fall mid-syllable. Leave the decoder some leading silence,
    /// then restore the original sample clock and reject results in the padding.
    static func recoveredCue(_ segment: TranscriptionSegment, in range: Range<Int>, lead: Int) -> TranscriptionSegment? {
        let rate = Float(WhisperKit.sampleRate)
        var cue = TranscriptionUtilities.updateSegmentTimings(segment: segment, seekOffsetIndex: range.lowerBound - lead)
        cue.start = max(cue.start, Float(range.lowerBound) / rate)
        cue.end = min(cue.end, Float(range.upperBound) / rate)
        cue.seek = max(cue.seek, range.lowerBound)
        guard cue.end > cue.start, !plain(cue.text).isEmpty else { return nil }
        return cue
    }

    func finish(sampleCount: Int) throws -> TranscriptionResult {
        try Task.checkCancellation()
        let merged = TranscriptionUtilities.mergeTranscriptionResults(results)
        if let fixed = options.language {
            merged.language = fixed
        } else if options.detectLanguage, let winner = support.max(by: { lhs, rhs in
            let a = lhs.value, b = rhs.value
            return a.samples == b.samples ? a.order > b.order : a.samples < b.samples
        }) {
            merged.language = winner.key
        }
        if results.contains(where: { $0.text.isEmpty }) {
            merged.text = results.lazy.map(\.text).filter { !$0.isEmpty }.joined(separator: " ")
        }
        WhisperTranscriptionService.trimPadding(in: merged, sampleCount: sampleCount)
        return merged
    }

    private mutating func sourceLanguage(in cue: TranscriptionSegment, tokenizer: (any WhisperTokenizer)?) -> String? {
        // Filtered tokens start at SOT. Inspect the header, never text or later
        // generated tokens; a translated caption's script says nothing about its source.
        for token in cue.tokens.prefix(2) {
            if let known = languageTokens[token] { return known }
            guard let tokenizer, tokenizer.allLanguageTokens.contains(token) else { continue }
            let code = tokenizer.decode(tokens: [token]).trimmingSpecialTokenCharacters()
            languageTokens[token] = code
            return code
        }
        return nil
    }

    private func quality(of cue: TranscriptionSegment) -> (weak: Bool, weakLoop: Bool) {
        let low = options.logProbThreshold.map { cue.avgLogprob < $0 } ?? false
        let silence = options.noSpeechThreshold.map { cue.noSpeechProb > $0 } ?? false
        let repetition = options.compressionRatioThreshold.map { cue.compressionRatio > $0 } ?? false
        return (low || silence || repetition, low && repetition)
    }

    private func hasAlignedSpeech(_ cue: TranscriptionSegment, in span: Range<Int>) -> Bool {
        cue.words?.contains { $0.probability >= wordFloor && !Self.span($0.start, $0.end, in: span).isEmpty } == true
    }

    /// Count only non-overlapping, acoustically active parts of reliable cues.
    /// Aligned speech takes precedence over long cue spans containing pauses.
    private func speechSamples(_ cue: TranscriptionSegment, samples: [Float], span: Range<Int>, votedUntil: inout Int) -> Int {
        func active(_ range: Range<Int>) -> Int {
            let start = max(votedUntil, range.lowerBound)
            guard start < range.upperBound else { return 0 }
            votedUntil = range.upperBound
            let frame = WhisperKit.sampleRate / 20
            var count = 0
            for i in stride(from: start, to: range.upperBound, by: frame) {
                let end = min(i + frame, range.upperBound)
                if vDSP.rootMeanSquare(samples[i..<end]) >= 0.001 { count += end - i }
            }
            return count
        }
        guard let words = cue.words, !words.isEmpty else { return active(span) }
        var count = 0
        for word in words where word.probability >= wordFloor {
            count += active(Self.span(word.start, word.end, in: span))
        }
        return count
    }

    /// The pinned decoder reports noSpeechProb = 0 even on digital silence. Allow
    /// 200 ms for timestamp error and never infer silence from low gain alone.
    private static func silent(_ samples: [Float], in span: Range<Int>, clip: Range<Int>) -> Bool {
        let margin = WhisperKit.sampleRate / 5
        let start = max(clip.lowerBound, span.lowerBound - margin)
        let end = min(clip.upperBound, span.upperBound + margin)
        return start >= end || vDSP.maximumMagnitude(samples[start..<end]) == 0
    }

    /// A short restart in the padded tail can switch language on just room tone.
    /// Require a large drop from the preceding speech AND no burst after the first
    /// 50 ms of coarticulation. Never blacklist phrases such as “Thank you”.
    private func quietRestart(_ cue: TranscriptionSegment, after previous: TranscriptionSegment,
                              samples: [Float], span: Range<Int>, clip: Range<Int>) -> Bool {
        let rate = WhisperKit.sampleRate
        let frame = rate / 20
        guard span.count >= rate / 2, !hasAlignedSpeech(cue, in: span) else { return false }
        let prior = Self.span(previous.start, previous.end, in: clip)
        guard prior.count >= rate / 2 else { return false }
        let body = (span.lowerBound + frame)..<span.upperBound
        let level = vDSP.rootMeanSquare(samples[body])
        guard level < 0.001, level * 8 < vDSP.rootMeanSquare(samples[prior]) else { return false }
        for i in stride(from: body.lowerBound, to: body.upperBound, by: frame) {
            if vDSP.rootMeanSquare(samples[i..<min(i + frame, body.upperBound)]) >= 0.002 { return false }
        }
        return true
    }

    private static func sameInterval(_ previous: TranscriptionSegment, start: Float, end: Float) -> Bool {
        let overlap = min(previous.end, end) - max(previous.start, start)
        return overlap > 0 && overlap >= 0.8 * max(previous.duration, end - start)
    }

    private static func sample(_ time: Float) -> Int { Int((time * Float(WhisperKit.sampleRate)).rounded()) }

    private static func span(_ start: Float, _ end: Float, in clip: Range<Int>) -> Range<Int> {
        let lower = min(clip.upperBound, max(clip.lowerBound, sample(start)))
        return lower..<max(lower, min(clip.upperBound, sample(end)))
    }

    private func fileClip(at seek: Int, count: Int) -> Range<Int> {
        let times = options.clipTimestamps
        for index in stride(from: 0, to: times.count, by: 2) {
            let start = Self.sample(times[index])
            let end = index + 1 < times.count ? min(count, Self.sample(times[index + 1])) : count
            if start <= seek, seek < end { return start..<end }
        }
        return 0..<count
    }

    private static func plain(_ text: String) -> String {
        let words = text.contains("<|")
            ? text.replacingOccurrences(of: #"<\|[^|]*\|>"#, with: "", options: .regularExpression)
            : text
        return words.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replaceCues(in result: TranscriptionResult, with cues: [TranscriptionSegment],
                                    tokenizer: (any WhisperTokenizer)?) {
        result.segments = cues
        if let tokenizer, !cues.isEmpty {
            // Like TranscribeTask.finalizeTranscriptionResult, preserve token spacing
            // without leaking debug timestamps/language tags into the plain text.
            let special = tokenizer.specialTokens.specialTokenBegin
            let tokens = cues.lazy.flatMap(\.tokens).filter { $0 < special }
            result.text = tokenizer.decode(tokens: Array(tokens)).trimmingCharacters(in: .whitespaces)
        } else {
            result.text = cues.lazy.map { plain($0.text) }.joined(separator: " ")
        }
    }
}

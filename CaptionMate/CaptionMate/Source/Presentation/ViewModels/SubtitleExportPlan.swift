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

import AppKit
import CaptionMateKit
import Foundation

/// The review and the save panel edit a draft, never the document or its stored preferences.
struct SubtitleExportOptions: Equatable, Sendable {
    var format: SubtitleFileType
    var preset: SubtitleExportPreset
    var frameRate: Double
    var includeLabels: Bool
    var wordOutput: Bool
    var revealInFinder: Bool
    var openInFinalCut = false

    @MainActor static var finalCutURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.FinalCut")
    }
    private(set) var invalidFrameRateInput = false

    // Legacy YouTube projects use the General layout and rate. Keep their stored key on round-trip.
    static let visiblePresets = SubtitleExportPreset.allCases.filter { $0 != .youtube }
    var visiblePreset: SubtitleExportPreset {
        get { preset == .youtube ? .general : preset }
        set {
            guard newValue != visiblePreset else { return }
            preset = newValue
            frameRate = newValue.frameRate
            invalidFrameRateInput = false
        }
    }

    var frameRateIsValid: Bool {
        format != .fcpxml || (!invalidFrameRateInput && WriteFCPXML.accepts(frameRate: frameRate))
    }

    static func rateStyle(locale: Locale) -> FloatingPointFormatStyle<Double> {
        .number.locale(locale).grouping(.never).precision(.fractionLength(0 ... 3))
    }

    mutating func editFrameRate(_ text: String, locale: Locale) {
        let parts = text.components(separatedBy: locale.decimalSeparator ?? ".")
        guard parts.count <= 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isWholeNumber) }),
              parts.count == 1 || parts[1].count <= 3,
              let value = try? Double(text, format: Self.rateStyle(locale: locale), lenient: false),
              WriteFCPXML.accepts(frameRate: value) else {
            invalidFrameRateInput = true
            return
        }
        invalidFrameRateInput = false
        frameRate = value
    }

    mutating func chooseFormat(_ format: SubtitleFileType) {
        if format != self.format { openInFinalCut = false }
        self.format = format
        invalidFrameRateInput = false
    }
}

/// Copy-on-write snapshot. Only inputs that affect the writer's cues or their review belong here.
struct SubtitleExportRequest: Equatable, Sendable {
    let segments: [CaptionSegment]
    let assignments: [SpeakerSegmentAssignment?]
    let speakerNames: [Int: String]
    let documentIssues: [SubtitleQualityIssue]
    let format: SubtitleFileType
    let preset: SubtitleExportPreset
    let includeLabels: Bool
    let wordOutput: Bool

    /// Nonisolated async work: changing a picker cancels the previous preparation, not the document.
    func prepare() async -> SubtitleExportPlan? {
        guard !Task.isCancelled else { return nil }
        var output = SubtitleExportPlan(request: self)
        var sources: [Int] = []
        sources.reserveCapacity(segments.count)
        let invalidIndices = Set(documentIssues.lazy.filter { $0.kind == .invalidTiming }.map(\.segmentIndex))
        var needsSorting = false
        for index in segments.indices {
            guard !Task.isCancelled else { return nil }
            let segment = segments[index]
            guard validTiming(start: segment.start, end: segment.end) else {
                output.hasInvalidTiming = true
                if !invalidIndices.contains(index) {
                    output.reviewIssues.append(.init(
                        segmentIndex: index, severity: .error, kind: .invalidTiming,
                        message: "Invalid timing", suggestion: "Adjust the subtitle timing before export."
                    ))
                }
                continue
            }
            guard segment.text.contains(where: { !$0.isWhitespace }) ||
                (format == .json && segment.words?.isEmpty == false) else { continue }
            if let last = sources.last, segment.start < segments[last].start { needsSorting = true }
            sources.append(index)
        }
        if needsSorting { sources.sort { segments[$0].start < segments[$1].start } }

        output.segments.reserveCapacity(sources.count)
        for index in sources {
            guard !Task.isCancelled else { return nil }
            var segment = segments[index]
            // Older projects can contain repeated chunk-local IDs. Number the JSON rows in output order.
            if format == .json { segment.id = output.segments.count }
            let assignment = assignments.indices.contains(index) ? assignments[index] : nil
            let name = assignment.flatMap { speakerNames[$0.speakerID] }
            let text = outputText(segment.text, assignment: assignment, name: name)
            if assignment != nil { output.hasAssignedSpeakers = true }
            if format.supportsCaptionLayout {
                // Never modify the aligned words used for recovery, editing, or JSON.
                // With sentence output, only check until we find a usable alignment for the picker.
                let aligned = wordOutput || !output.hasWordTimings
                    ? outputWords(for: segment, assignment: assignment, name: name) : nil
                if aligned != nil { output.hasWordTimings = true }
                segment.words = wordOutput ? aligned : nil
            }
            segment.text = text
            if let last = output.segments.indices.last,
               output.segments[last].end > segment.start,
               validTiming(start: output.segments[last].start, end: segment.start) {
                // Same-onset captions (including two starts in the same writer millisecond)
                // must keep their positive duration, even if that leaves a review warning.
                output.segments[last].end = segment.start
            }
            output.segments.append(segment)
        }

        output.cues.reserveCapacity(output.segments.count)
        for (index, source) in sources.enumerated() {
            guard !Task.isCancelled else { return nil }
            let segment = output.segments[index]
            if format.supportsCaptionLayout, let words = segment.words, !words.isEmpty {
                for word in words {
                    output.appendCue(source: source, start: word.start, end: word.end, text: word.word)
                }
            } else {
                if format.supportsCaptionLayout && wordOutput {
                    output.fallbackCues.append(output.cues.count)
                }
                output.appendCue(source: source, start: segment.start, end: segment.end, text: segment.text)
            }
        }
        return output
    }

    private func validTiming(start: Float, end: Float) -> Bool {
        // Writers convert seconds to integral time codes. Reject unrepresentable input before conversion.
        guard start >= 0, end > start, end <= Float(Int32.max) else { return false }
        guard format == .srt || format == .vtt, floor(start) == floor(end) else { return true }
        return Int((start - floor(start)) * 1000) < Int((end - floor(end)) * 1000)
    }

    static func wrappedSubtitleText(
        _ text: String,
        maxLineLength: Int,
        maxLines: Int
    ) -> String {
        // Explicit breaks (including bilingual pairs) are authored layout, not wrapping hints.
        if text.contains(where: \.isNewline) {
            return text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: "\n")
        }
        guard text.contains(where: \.isWhitespace) else { return text }
        var wrapped = ""
        var length = 0
        var line = 1
        for word in text.split(whereSeparator: \.isWhitespace) {
            let count = word.count
            if length > 0 {
                if length + 1 + count > maxLineLength && (maxLines <= 0 || line < maxLines) {
                    wrapped.append("\n")
                    line += 1
                    length = 0
                } else {
                    // Keep overflow visible on the last line; review warns instead of truncating it.
                    wrapped.append(" ")
                    length += 1
                }
            }
            wrapped.append(contentsOf: word)
            length += count
        }
        return wrapped
    }

    private func outputText(_ raw: String, assignment: SpeakerSegmentAssignment?, name: String?) -> String {
        let text = SpeakerLabelFormatter.prefixedText(
            raw, assignment: assignment, speakerName: name, includeSpeakerLabel: includeLabels
        )
        guard format.supportsCaptionLayout else { return text }
        return Self.wrappedSubtitleText(
            text, maxLineLength: preset.maxLineLength, maxLines: preset.maxLines
        )
    }

    /// A partial or stale alignment must not silently substitute old text or drop part of an edit.
    private func outputWords(
        for segment: CaptionSegment,
        assignment: SpeakerSegmentAssignment?,
        name: String?
    ) -> [CaptionWord]? {
        guard let words = segment.words, !words.isEmpty else { return nil }
        var remaining = segment.text[...]
        var previousStart = segment.start
        var hasWord = false
        var clean: [CaptionWord] = []
        if wordOutput { clean.reserveCapacity(words.count) }
        for var word in words {
            let surface = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !surface.isEmpty else { continue }
            remaining = remaining.drop(while: \.isWhitespace)
            guard validTiming(start: word.start, end: word.end), word.start >= previousStart,
                  word.end <= segment.end, remaining.hasPrefix(surface) else { return nil }
            remaining = remaining.dropFirst(surface.count)
            previousStart = word.start
            hasWord = true
            if wordOutput {
                word.word = outputText(surface, assignment: assignment, name: name)
                clean.append(word)
            }
        }
        guard hasWord, remaining.allSatisfy(\.isWhitespace) else { return nil }
        return wordOutput ? clean : words
    }
}

struct SubtitleExportPlan: Sendable {
    struct Cue: Equatable, Sendable {
        let source: Int
        let start: Float
        let end: Float
        let text: String
        let exceedsLayout: Bool

        /// Format only the visible cue, using the same clocks as the selected writer.
        func timecode(format: SubtitleFileType, frameRate: Double) -> String {
            switch format {
            case .srt, .vtt:
                let srt = format == .srt
                let writer: any ResultWriting = srt ? WriteSRT(outputDir: "") : WriteVTT(outputDir: "")
                let marker = srt ? "," : "."
                let from = writer.formatTime(seconds: start, alwaysIncludeHours: srt, decimalMarker: marker)
                let to = writer.formatTime(seconds: end, alwaysIncludeHours: srt, decimalMarker: marker)
                return "\(from) --> \(to)"
            case .fcpxml:
                let writer = WriteFCPXML(outputDir: "", frameRate: frameRate)
                let timing = writer.titleTiming(start: start, end: end)
                return "\(timing.offset) + \(timing.duration)"
            case .txt, .doc:
                return transcriptTimeRange(start: start, end: end)
            case .json:
                return "\(start)s → \(end)s"
            }
        }
    }

    let request: SubtitleExportRequest
    fileprivate(set) var segments: [CaptionSegment] = []
    fileprivate(set) var cues: [Cue] = []
    fileprivate(set) var overflowCues: [Int] = []
    fileprivate(set) var fallbackCues: [Int] = []
    fileprivate(set) var reviewIssues: [SubtitleQualityIssue]
    fileprivate(set) var hasAssignedSpeakers = false
    fileprivate(set) var hasWordTimings = false
    fileprivate(set) var hasInvalidTiming = false
    let documentWarningCount: Int

    var hasBlockingIssues: Bool {
        hasInvalidTiming || reviewIssues.contains { $0.severity == .error }
    }

    // Keep the shortcut on the source caption, not the emitted word or the sorted preview row.
    var issueToEdit: SubtitleQualityIssue? {
        reviewIssues.first { $0.severity == .error } ??
            reviewIssues.first { $0.kind == .overlappingTiming } ??
            reviewIssues.first { $0.kind == .longLine } ??
            reviewIssues.first { $0.severity == .warning }
    }

    fileprivate init(request: SubtitleExportRequest) {
        self.request = request
        // Editing uses the general-purpose checker. Only this output review uses final cue layout.
        reviewIssues = request.documentIssues.filter { $0.kind != .longLine }
        documentWarningCount = reviewIssues.reduce(0) { $0 + ($1.severity == .warning ? 1 : 0) }
    }

    fileprivate mutating func appendCue(source: Int, start: Float, end: Float, text: String) {
        let exceedsLayout: Bool
        if request.format.supportsCaptionLayout {
            let lines = text.split(whereSeparator: \.isNewline)
            exceedsLayout = lines.count > request.preset.maxLines || lines.contains { $0.count > request.preset.maxLineLength }
        } else {
            exceedsLayout = false
        }
        if exceedsLayout {
            if overflowCues.last.map({ cues[$0].source }) != source {
                reviewIssues.append(.init(
                    segmentIndex: source, severity: .warning, kind: .longLine,
                    message: "Long subtitle line", suggestion: "Split it into shorter subtitles."
                ))
            }
            overflowCues.append(cues.count)
        }
        cues.append(Cue(source: source, start: start, end: end, text: text, exceedsLayout: exceedsLayout))
    }
}

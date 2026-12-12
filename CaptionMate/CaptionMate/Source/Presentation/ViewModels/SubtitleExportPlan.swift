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

import Foundation
import WhisperKit

/// Copy-on-write snapshot. Only inputs that affect the writer's cues or their review belong here.
struct SubtitleExportRequest: Equatable, Sendable {
    let segments: [TranscriptionSegment]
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
            let assignment = assignments.indices.contains(index) ? assignments[index] : nil
            let name = assignment.flatMap { speakerNames[$0.speakerID] }
            let text = outputText(segment.text, assignment: assignment, name: name)
            if assignment != nil { output.hasAssignedSpeakers = true }
            if format.supportsCaptionLayout {
                // Never modify the aligned words used for recovery, editing, or JSON.
                segment.words = wordOutput ? outputWords(for: segment, assignment: assignment, name: name) : nil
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

    private func outputText(_ raw: String, assignment: SpeakerSegmentAssignment?, name: String?) -> String {
        let text = SpeakerLabelFormatter.prefixedText(
            raw, assignment: assignment, speakerName: name, includeSpeakerLabel: includeLabels
        )
        guard format.supportsCaptionLayout else { return text }
        return ContentViewModel.wrappedSubtitleText(
            text, maxLineLength: preset.maxLineLength, maxLines: preset.maxLines
        )
    }

    /// A partial or stale alignment must not silently substitute old text or drop part of an edit.
    private func outputWords(
        for segment: TranscriptionSegment,
        assignment: SpeakerSegmentAssignment?,
        name: String?
    ) -> [WordTiming]? {
        guard let words = segment.words, !words.isEmpty else { return nil }
        var remaining = segment.text[...]
        var previousStart = segment.start
        var clean: [WordTiming] = []
        clean.reserveCapacity(words.count)
        for var word in words {
            let surface = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !surface.isEmpty else { continue }
            remaining = remaining.drop(while: \.isWhitespace)
            guard validTiming(start: word.start, end: word.end), word.start >= previousStart,
                  word.end <= segment.end, remaining.hasPrefix(surface) else { return nil }
            remaining = remaining.dropFirst(surface.count)
            previousStart = word.start
            word.word = outputText(surface, assignment: assignment, name: name)
            clean.append(word)
        }
        guard !clean.isEmpty, remaining.allSatisfy(\.isWhitespace) else { return nil }
        return clean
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
    fileprivate(set) var segments: [TranscriptionSegment] = []
    fileprivate(set) var cues: [Cue] = []
    fileprivate(set) var overflowCues: [Int] = []
    fileprivate(set) var fallbackCues: [Int] = []
    fileprivate(set) var reviewIssues: [SubtitleQualityIssue]
    fileprivate(set) var hasAssignedSpeakers = false
    fileprivate(set) var hasInvalidTiming = false

    fileprivate init(request: SubtitleExportRequest) {
        self.request = request
        // Editing uses the general-purpose checker. Only this output review uses final cue layout.
        reviewIssues = request.documentIssues.filter { $0.kind != .longLine }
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

//
//  Copyright 2025 Harrison Cho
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
import SpeakerKit
import WhisperKit

struct SpeakerTimelineSegment: Codable, Equatable, Sendable {
    let speakerID: Int
    let start: Float
    let end: Float
}

struct SpeakerAnalysisRecord: Codable, Equatable, Sendable {
    let timeline: [SpeakerTimelineSegment]
    let requestedSpeakerCount: Int?
}

enum SpeakerAssignmentGranularity: Equatable, Sendable {
    case segmentOverlap
}

enum SpeakerDiarizationServiceError: LocalizedError {
    case modelUnavailable(SpeakerDiarizationModelFailure)

    static let repairMessage = "Speaker model files need repair. Open Manage Models to repair them."

    var errorDescription: String? {
        switch self {
        case .modelUnavailable:
            return Self.repairMessage
        }
    }
}

struct SpeakerDiarizationService {
    let modelRootURL: URL

    func diarize(
        audioSamples: [Float],
        expectedSpeakerCount: Int? = nil,
        progressHandler: (@Sendable (Progress) -> Void)? = nil
    ) async throws -> [SpeakerTimelineSegment] {
        try Task.checkCancellation()
        let fileSnapshot = SpeakerDiarizationModelStore.fileSnapshot(for: modelRootURL)
        let report = SpeakerDiarizationModelStore.validationReport(for: modelRootURL)
        guard report.isValid else {
            throw SpeakerDiarizationServiceError.modelUnavailable(SpeakerDiarizationModelFailure(
                rootURL: modelRootURL,
                invalidRelativePaths: report.missingRelativePaths,
                fileSnapshot: fileSnapshot
            ))
        }

        let config = PyannoteConfig(
            modelRepo: SpeakerDiarizationModelStore.repoName,
            modelFolder: modelRootURL.path,
            download: false,
            load: false,
            verbose: false,
            // Carry overlapping analysis windows across chunk boundaries.
            fullRedundancy: true,
            concurrentSegmenterWorkers: 1,
            // Overlap the extra embedding work without parallel segmenter allocations.
            concurrentEmbedderWorkers: 2
        )

        var loadedSpeakerKit: SpeakerKit?
        do {
            let speakerKit = try await SpeakerKit(config)
            loadedSpeakerKit = speakerKit
            let result = try await speakerKit.diarize(
                audioArray: audioSamples,
                options: PyannoteDiarizationOptions(
                    numberOfSpeakers: expectedSpeakerCount,
                    // Keep simultaneous voices for attribution and mixed-speaker review.
                    useExclusiveReconciliation: false
                ),
                progressCallback: progressHandler
            )
            await speakerKit.unloadModels()
            loadedSpeakerKit = nil
            try Task.checkCancellation()
            return result.segments.compactMap { segment in
                guard let speakerID = segment.speaker.speakerId,
                      segment.endTime > segment.startTime else {
                    return nil
                }
                return SpeakerTimelineSegment(
                    speakerID: speakerID,
                    start: segment.startTime,
                    end: segment.endTime
                )
            }
        } catch {
            await loadedSpeakerKit?.unloadModels()
            throw Self.diagnosedError(error, modelRootURL: modelRootURL)
        }
    }

    static func diagnosedError(
        _ error: Error,
        modelRootURL: URL,
        expectedFileSHA256: [String: String] = SpeakerDiarizationModelStore.requiredFileSHA256
    ) -> Error {
        guard !(error is CancellationError), !Task.isCancelled else { return CancellationError() }
        if let failure = SpeakerDiarizationModelStore.integrityFailure(
            for: modelRootURL, expectedFileSHA256: expectedFileSHA256
        ) {
            return SpeakerDiarizationServiceError.modelUnavailable(failure)
        }
        return Task.isCancelled ? CancellationError() : error
    }
}

enum SpeakerAssignmentMapper {
    static let defaultGranularity: SpeakerAssignmentGranularity = .segmentOverlap

    static func assignments(
        for transcriptionSegments: [TranscriptionSegment],
        from timelineSegments: [SpeakerTimelineSegment]
    ) -> [SpeakerSegmentAssignment?] {
        let sortedTimelineSegments = timelineSegments.lazy.filter {
            $0.speakerID >= 0 && isValidInterval(start: $0.start, end: $0.end)
        }.sorted { $0.start < $1.start }
        let indexedSegments = transcriptionSegments.enumerated().lazy.filter {
            isValidInterval(start: $0.element.start, end: $0.element.end)
        }.sorted { lhs, rhs in
            if lhs.element.start == rhs.element.start {
                if lhs.element.end == rhs.element.end {
                    return lhs.offset < rhs.offset
                }
                return lhs.element.end < rhs.element.end
            }
            return lhs.element.start < rhs.element.start
        }
        var assignments = Array<SpeakerSegmentAssignment?>(
            repeating: nil,
            count: transcriptionSegments.count
        )
        var timelineCursor = 0

        for indexedSegment in indexedSegments {
            let segment = indexedSegment.element
            while timelineCursor < sortedTimelineSegments.count,
                  sortedTimelineSegments[timelineCursor].end <= segment.start {
                timelineCursor += 1
            }

            var scanIndex = timelineCursor
            while scanIndex < sortedTimelineSegments.count,
                  sortedTimelineSegments[scanIndex].start < segment.end {
                scanIndex += 1
            }
            guard scanIndex > timelineCursor else { continue }

            // Only trust timings that still describe the entire edited cue. With valid
            // words, activity solely in padding or pauses is not evidence for a label.
            let words = segment.words.flatMap { hasAlignedWords(in: segment, words: $0) ? $0 : nil }
            let activity = speakerActivity(
                for: segment, from: sortedTimelineSegments[timelineCursor ..< scanIndex], words: words
            )
            guard let id = strongestSpeaker(in: activity, for: segment, words: words) else { continue }
            assignments[indexedSegment.offset] = SpeakerSegmentAssignment(speakerID: id)
        }

        return assignments
    }

    // These are accumulated acoustic-overlap candidates, not calibrated confidence.
    static func speakerIDsNeedingReview(
        for segment: TranscriptionSegment,
        from timelineSegments: [SpeakerTimelineSegment]
    ) -> [Int] {
        guard isValidInterval(start: segment.start, end: segment.end) else { return [] }
        let threshold = max(0.25, (segment.end - segment.start) * 0.1)
        let timeline = timelineSegments.lazy.filter {
            $0.speakerID >= 0 && isValidInterval(start: $0.start, end: $0.end) &&
                $0.end > segment.start && $0.start < segment.end
        }.sorted { $0.start < $1.start }
        // Review the whole acoustic cue, even if only one voice has aligned words.
        let activity = speakerActivity(for: segment, from: timeline[...], words: nil)
        let candidates = activity.compactMap { $0.value.duration >= threshold ? $0.key : nil }.sorted()
        return candidates.count >= 2 ? candidates : []
    }

    private struct Activity {
        var duration: Float = 0
        var start: Float = .infinity
        var end: Float = 0

        func temporalFit(start: Float, end: Float) -> Float {
            duration / (max(self.end, end) - min(self.start, start))
        }
    }

    private static func speakerActivity(
        for segment: TranscriptionSegment,
        from timeline: ArraySlice<SpeakerTimelineSegment>,
        words: [WordTiming]?
    ) -> [Int: Activity] {
        var activity: [Int: Activity] = [:]
        var firstWord = 0
        for interval in timeline {
            guard interval.end > segment.start else { continue }
            if let words {
                // Advance by the sorted raw start, not by a previous speaker's end:
                // simultaneous voices can cover the same words.
                while firstWord < words.count, words[firstWord].end <= interval.start {
                    firstWord += 1
                }
                guard firstWord < words.count else { break }
                guard words[firstWord].start < interval.end else { continue }
            }

            var match = activity[interval.speakerID] ?? Activity()
            // Count each instant at most once per cluster, even with duplicate intervals.
            let start = max(segment.start, interval.start, match.end)
            let end = min(segment.end, interval.end)
            if end > start {
                if let words {
                    var index = firstWord
                    while index < words.count, words[index].start < end {
                        match.duration += overlap(
                            start: start, end: end, otherStart: words[index].start, otherEnd: words[index].end
                        )
                        index += 1
                    }
                } else {
                    match.duration += end - start
                }
            }
            match.start = min(match.start, interval.start)
            match.end = max(match.end, interval.end)
            activity[interval.speakerID] = match
        }
        return activity
    }

    private static func strongestSpeaker(
        in activity: [Int: Activity],
        for segment: TranscriptionSegment,
        words: [WordTiming]?
    ) -> Int? {
        guard activity.count > 1 else { return activity.keys.first }
        let start = words?.first?.start ?? segment.start
        let end = words?.last?.end ?? segment.end
        // Neither cluster numbers nor rounding of the cue's timestamps resolves a tie.
        guard let dominant = uniqueWinner(in: activity, precision: end.ulp, score: \.duration) else { return nil }
        let duration = words?.reduce(Float.zero) { $0 + ($1.end - $1.start) } ?? (end - start)
        // Two strict majorities imply simultaneous speech. Favor a turn matching
        // the cue over a longer voice talking across it, not a fleeting overlap.
        guard activity.values.count(where: { $0.duration > duration / 2 }) > 1 else { return dominant }
        return uniqueWinner(in: activity, precision: end.ulp / (end - start)) { match in
            match.duration > duration / 2 ? match.temporalFit(start: start, end: end) : 0
        }
    }

    private static func uniqueWinner(
        in activity: [Int: Activity],
        precision: Float,
        score: (Activity) -> Float
    ) -> Int? {
        var winner: Int?
        var best: Float = 0
        var runnerUp: Float = 0
        for (id, match) in activity {
            let value = score(match)
            if value > best {
                winner = id
                runnerUp = best
                best = value
            } else {
                runnerUp = max(runnerUp, value)
            }
        }
        return best - runnerUp > precision ? winner : nil
    }

    static func splitAtSpeakerChanges(
        _ segment: TranscriptionSegment,
        from timelineSegments: [SpeakerTimelineSegment]
    ) -> [TranscriptionSegment]? {
        guard let words = segment.words,
              let wordEnds = alignedWordEnds(in: segment, words: words),
              let runs = speakerRuns(for: segment, from: timelineSegments),
              !runs.isEmpty else { return nil }
        var boundaries: [Int] = []
        var runIndex = 0
        var previousRunIndex: Int?
        for wordIndex in words.indices {
            let word = words[wordIndex]
            while runIndex < runs.count, runs[runIndex].end <= word.start {
                runIndex += 1
            }
            // Never assign an unknown or mixed word by majority overlap.
            guard runIndex < runs.count,
                  runs[runIndex].start <= word.start,
                  runs[runIndex].end >= word.end else { return nil }
            if let previousRunIndex {
                if runs[previousRunIndex].speakerID == runs[runIndex].speakerID {
                    guard runs[previousRunIndex ..< runIndex].allSatisfy({
                        $0.speakerID == runs[runIndex].speakerID
                    }) else { return nil }
                } else {
                    // An intervening turn without aligned words cannot be safely partitioned.
                    guard runIndex == previousRunIndex + 1 else { return nil }
                    boundaries.append(wordIndex)
                }
            } else {
                guard runs[..<runIndex].allSatisfy({
                    $0.speakerID == runs[runIndex].speakerID
                }) else { return nil }
            }
            previousRunIndex = runIndex
        }
        guard !boundaries.isEmpty,
              runs[runIndex...].allSatisfy({
                  $0.speakerID == runs[runIndex].speakerID
              }) else { return nil }
        return split(segment, words: words, wordEnds: wordEnds, at: boundaries)
    }

    static func splitAtWordBoundary(
        _ segment: TranscriptionSegment,
        near time: Float
    ) -> [TranscriptionSegment]? {
        guard time.isFinite, time > segment.start, time < segment.end,
              let words = segment.words,
              let wordEnds = alignedWordEnds(in: segment, words: words) else { return nil }
        var boundary = 1
        var nearestDistance = Float.infinity
        for index in 1 ..< words.count {
            let distance = min(abs(words[index - 1].end - time), abs(words[index].start - time))
            // Equal distances consistently choose the earlier boundary.
            if distance < nearestDistance {
                boundary = index
                nearestDistance = distance
            }
        }
        return split(segment, words: words, wordEnds: wordEnds, at: [boundary])
    }

    // Cluster numbers are local to a run. Preserve a name only for an unchanged
    // group of subtitle turns, even when the new run permutes those numbers.
    static func reconciledNames(
        from previous: [SpeakerSegmentAssignment?],
        names: [Int: String],
        to current: [SpeakerSegmentAssignment?]
    ) -> [Int: String] {
        guard previous.count == current.count, !names.isEmpty else { return [:] }
        var previousGroups: [Int: Set<Int>] = [:]
        var currentGroups: [Int: Set<Int>] = [:]
        for index in current.indices {
            if let id = previous[index]?.speakerID { previousGroups[id, default: []].insert(index) }
            if let id = current[index]?.speakerID { currentGroups[id, default: []].insert(index) }
        }
        let namedGroups = Dictionary(uniqueKeysWithValues: previousGroups.compactMap { id, turns in
            names[id].map { (turns, $0) }
        })
        return currentGroups.reduce(into: [:]) { result, entry in
            if let name = namedGroups[entry.value] { result[entry.key] = name }
        }
    }

    static func preservedAssignments(
        for targetSegments: [TranscriptionSegment],
        from sourceSegments: [TranscriptionSegment],
        assignments: [SpeakerSegmentAssignment?]
    ) -> [SpeakerSegmentAssignment?] {
        let sortedSources = sourceSegments.indices.compactMap { sourceIndex -> (
            segment: TranscriptionSegment,
            assignment: SpeakerSegmentAssignment
        )? in
            guard assignments.indices.contains(sourceIndex),
                  let assignment = assignments[sourceIndex] else {
                return nil
            }
            return (sourceSegments[sourceIndex], assignment)
        }
        .sorted {
            if $0.segment.start == $1.segment.start {
                return $0.segment.end < $1.segment.end
            }
            return $0.segment.start < $1.segment.start
        }
        let indexedTargets = targetSegments.enumerated().sorted {
            if $0.element.start == $1.element.start {
                return $0.element.end < $1.element.end
            }
            return $0.element.start < $1.element.start
        }
        var preserved = Array<SpeakerSegmentAssignment?>(repeating: nil, count: targetSegments.count)
        var sourceCursor = 0

        for (targetIndex, segment) in indexedTargets {
            while sourceCursor < sortedSources.count,
                  sortedSources[sourceCursor].segment.end <= segment.start {
                sourceCursor += 1
            }

            var speakerScores: [Int: Float] = [:]
            var scanIndex = sourceCursor

            while scanIndex < sortedSources.count,
                  sortedSources[scanIndex].segment.start < segment.end {
                let score = overlap(
                    start: segment.start,
                    end: segment.end,
                    otherStart: sortedSources[scanIndex].segment.start,
                    otherEnd: sortedSources[scanIndex].segment.end
                )
                if score > 0 {
                    let speakerID = sortedSources[scanIndex].assignment.speakerID
                    speakerScores[speakerID, default: 0] += score
                }
                scanIndex += 1
            }

            preserved[targetIndex] = bestAssignment(from: speakerScores)
        }

        return preserved
    }

    private static func isValidInterval(start: Float, end: Float) -> Bool {
        start.isFinite && end.isFinite && start >= 0 && end > start
    }

    private static func alignedWordEnds(
        in segment: TranscriptionSegment,
        words: [WordTiming]
    ) -> [String.Index]? {
        guard words.count >= 2 else { return nil }
        var wordEnds: [String.Index] = []
        wordEnds.reserveCapacity(words.count)
        guard hasAlignedWords(in: segment, words: words, onWordEnd: { wordEnds.append($0) }) else { return nil }
        return wordEnds
    }

    private static func hasAlignedWords(
        in segment: TranscriptionSegment,
        words: [WordTiming],
        onWordEnd: (String.Index) -> Void = { _ in }
    ) -> Bool {
        guard isValidInterval(start: segment.start, end: segment.end), !words.isEmpty else { return false }
        var cursor = segment.text.startIndex
        var previousEnd = segment.start
        for word in words {
            guard isValidInterval(start: word.start, end: word.end),
                  word.start >= previousEnd, word.end <= segment.end else { return false }
            var surface = word.word.drop(while: \.isWhitespace)
            while surface.last?.isWhitespace == true {
                surface.removeLast()
            }
            guard !surface.isEmpty else { return false }
            while cursor < segment.text.endIndex, segment.text[cursor].isWhitespace {
                cursor = segment.text.index(after: cursor)
            }
            // Only edge whitespace may differ. Never reconstruct edited text from stale words,
            // normalize Unicode, insert spaces between CJK words, or discard punctuation.
            guard let range = segment.text.range(
                of: surface, options: [.anchored, .literal], range: cursor ..< segment.text.endIndex
            ), range.upperBound.samePosition(in: segment.text) != nil else { return false }
            cursor = range.upperBound
            onWordEnd(cursor)
            previousEnd = word.end
        }
        return segment.text[cursor...].allSatisfy(\.isWhitespace)
    }

    private static func speakerRuns(
        for segment: TranscriptionSegment,
        from timelineSegments: [SpeakerTimelineSegment]
    ) -> [SpeakerTimelineSegment]? {
        var timeline: [SpeakerTimelineSegment] = []
        for interval in timelineSegments {
            guard interval.start.isFinite, interval.end.isFinite else { return nil }
            guard interval.end > segment.start, interval.start < segment.end else { continue }
            guard interval.speakerID >= 0,
                  isValidInterval(start: interval.start, end: interval.end) else { return nil }
            timeline.append(SpeakerTimelineSegment(
                speakerID: interval.speakerID,
                start: max(segment.start, interval.start),
                end: min(segment.end, interval.end)
            ))
        }
        timeline.sort { $0.start < $1.start }
        var runs: [SpeakerTimelineSegment] = []
        for interval in timeline {
            if let last = runs.last, interval.start <= last.end, interval.speakerID == last.speakerID {
                runs[runs.count - 1] = SpeakerTimelineSegment(
                    speakerID: last.speakerID, start: last.start, end: max(last.end, interval.end)
                )
            } else {
                if let last = runs.last, interval.start < last.end { return nil }
                runs.append(interval)
            }
        }
        return runs
    }

    private static func split(
        _ segment: TranscriptionSegment,
        words: [WordTiming],
        wordEnds: [String.Index],
        at boundaries: [Int]
    ) -> [TranscriptionSegment] {
        let tokenCount = words.reduce(0) { $0 + $1.tokens.count }
        let hasAlignedTokenLogProbs = segment.tokenLogProbs.count == tokenCount &&
            segment.tokens.elementsEqual(words.lazy.flatMap(\.tokens))
        var parts: [TranscriptionSegment] = []
        parts.reserveCapacity(boundaries.count + 1)
        var lowerBound = 0
        var textStart = segment.text.startIndex
        var tokenOffset = 0
        for partIndex in 0 ... boundaries.count {
            let upperBound = partIndex < boundaries.count ? boundaries[partIndex] : words.count
            let textEnd = upperBound == words.count ? segment.text.endIndex : wordEnds[upperBound - 1]
            let partWords = Array(words[lowerBound ..< upperBound])
            var part = segment
            // Preserve silence gaps using real word edges, and retain the original outer cue bounds.
            part.start = lowerBound == 0 ? segment.start : words[lowerBound].start
            part.end = upperBound == words.count ? segment.end : words[upperBound - 1].end
            part.text = String(segment.text[textStart ..< textEnd])
            part.words = partWords
            part.tokens = partWords.flatMap(\.tokens)
            // Whole-cue decoder tokens can include timestamps absent from WordTiming.
            // Keep token log probabilities only when their positional alignment is established.
            part.tokenLogProbs = hasAlignedTokenLogProbs ?
                Array(segment.tokenLogProbs[tokenOffset ..< tokenOffset + part.tokens.count]) : []
            parts.append(part)
            lowerBound = upperBound
            textStart = textEnd
            tokenOffset += part.tokens.count
        }
        return parts
    }

    private static func bestAssignment(from speakerScores: [Int: Float]) -> SpeakerSegmentAssignment? {
        guard let bestSpeaker = speakerScores.max(by: { lhs, rhs in
            if lhs.value == rhs.value {
                return lhs.key > rhs.key
            }
            return lhs.value < rhs.value
        }) else {
            return nil
        }

        return SpeakerSegmentAssignment(speakerID: bestSpeaker.key)
    }

    private static func overlap(
        start: Float,
        end: Float,
        otherStart: Float,
        otherEnd: Float
    ) -> Float {
        max(0, min(end, otherEnd) - max(start, otherStart))
    }
}

enum SpeakerLabelFormatter {
    static func prefixedText(
        _ text: String,
        assignment: SpeakerSegmentAssignment?,
        speakerName: String? = nil,
        includeSpeakerLabel: Bool
    ) -> String {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard includeSpeakerLabel,
              let assignment,
              !trimmedText.isEmpty else {
            return trimmedText
        }

        let customName = speakerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (customName?.isEmpty == false ? customName : nil) ??
            assignment.displayName
        let prefix = "\(displayName):"
        let compactText = trimmedText
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
        let compactPrefix = prefix
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
        guard !compactText.hasPrefix(compactPrefix) else {
            return trimmedText
        }

        return "\(prefix) \(trimmedText)"
    }
}

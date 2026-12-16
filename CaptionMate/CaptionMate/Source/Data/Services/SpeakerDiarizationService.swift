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
import CaptionMateKit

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

typealias SpeakerAnalyzer = @Sendable (
    [Float], Int?, (@Sendable (Progress) -> Void)?
) async throws -> [SpeakerTimelineSegment]
enum SpeakerAssignmentMapper {
    static let defaultGranularity: SpeakerAssignmentGranularity = .segmentOverlap

    static func assignments(
        for transcriptionSegments: [CaptionSegment],
        from timelineSegments: [SpeakerTimelineSegment]
    ) -> [SpeakerSegmentAssignment?] {
        var assignments = Array<SpeakerSegmentAssignment?>(repeating: nil, count: transcriptionSegments.count)
        forEachOverlap(for: transcriptionSegments, from: timelineSegments) { index, timeline in
            let speech = Speech(in: transcriptionSegments[index])
            let activity = speakerActivity(for: speech, from: timeline)
            if let id = strongestSpeaker(in: activity, for: speech) {
                assignments[index] = SpeakerSegmentAssignment(speakerID: id)
            }
        }
        return assignments
    }

    static func mixedSpeakerSegmentIndices(
        for segments: [CaptionSegment],
        from timelineSegments: [SpeakerTimelineSegment]
    ) -> IndexSet {
        var mixed = IndexSet()
        guard timelineSegments.count > 1 else { return mixed }
        forEachOverlap(for: segments, from: timelineSegments) { index, timeline in
            var count = 0
            forEachReviewCandidate(for: segments[index], from: timeline) { _ in count += 1 }
            if count >= 2 { mixed.insert(index) }
        }
        return mixed
    }

    static func speakerIDsNeedingReview(
        for segment: CaptionSegment,
        from timelineSegments: [SpeakerTimelineSegment]
    ) -> [Int] {
        var candidates: [Int] = []
        forEachOverlap(for: [segment], from: timelineSegments) { _, timeline in
            forEachReviewCandidate(for: segment, from: timeline) { candidates.append($0) }
        }
        return candidates.count >= 2 ? candidates.sorted() : []
    }

    private static func forEachReviewCandidate(
        for segment: CaptionSegment,
        from timeline: [SpeakerTimelineSegment],
        _ visit: (Int) -> Void
    ) {
        guard let first = timeline.first, timeline.contains(where: { $0.speakerID != first.speakerID }) else { return }
        let speech = Speech(in: segment)
        // Keep real activity in internal pauses for review, not the adjacent turns in
        // outer padding. A long pause must not bury a short, word-aligned reply.
        let acousticThreshold = max(0.25, (speech.end - speech.start) * 0.1)
        let speechThreshold = max(0.25, speech.duration * 0.1)
        for (id, match) in speakerActivity(for: speech, from: timeline) {
            if match.acousticDuration >= acousticThreshold || match.duration >= speechThreshold {
                visit(id)
            }
        }
    }

    // SpeakerKit emits start-ordered intervals. Keep the original arrays on that path;
    // sort only the indices of out-of-order cues, never their decoder metadata.
    private static func forEachOverlap(
        for segments: [CaptionSegment],
        from timelineSegments: [SpeakerTimelineSegment],
        _ visit: (Int, [SpeakerTimelineSegment]) -> Void
    ) {
        guard !segments.isEmpty, !timelineSegments.isEmpty else { return }
        func valid(_ interval: SpeakerTimelineSegment) -> Bool {
            interval.speakerID >= 0 && isValidInterval(start: interval.start, end: interval.end)
        }
        var timeline = timelineSegments
        if !timeline.indices.allSatisfy({
            valid(timeline[$0]) && ($0 == 0 || timeline[$0 - 1].start <= timeline[$0].start)
        }) {
            timeline = timelineSegments.filter(valid)
            timeline.sort { $0.start < $1.start }
        }

        var cursor = 0
        var active: [SpeakerTimelineSegment] = []
        func process(_ index: Int) {
            let segment = segments[index]
            guard isValidInterval(start: segment.start, end: segment.end) else { return }
            // Keep only voices crossing this start. A long background voice must
            // not pin the cursor and force a rescan of all the expired replies.
            active.removeAll { $0.end <= segment.start }
            while cursor < timeline.count, timeline[cursor].start <= segment.start {
                if timeline[cursor].end > segment.start { active.append(timeline[cursor]) }
                cursor += 1
            }
            // A later cue can end earlier. Look ahead without advancing past its start.
            let retained = active.count
            var next = cursor
            while next < timeline.count, timeline[next].start < segment.end {
                active.append(timeline[next])
                next += 1
            }
            if !active.isEmpty { visit(index, active) }
            active.removeLast(active.count - retained)
        }

        if segments.indices.dropFirst().allSatisfy({ segments[$0 - 1].start <= segments[$0].start }) {
            for index in segments.indices { process(index) }
        } else {
            let indices = segments.indices.filter { segments[$0].start.isFinite }
                .sorted { segments[$0].start < segments[$1].start }
            for index in indices { process(index) }
        }
    }

    private struct Speech {
        let words: [CaptionWord]?
        let start: Float
        let end: Float
        let duration: Float

        init(in segment: CaptionSegment, useWords: Bool = true) {
            // Edited text may no longer correspond to the decoder's word timings.
            words = useWords ? segment.words.flatMap { hasAlignedWords(in: segment, words: $0) ? $0 : nil } : nil
            start = words?.first?.start ?? segment.start
            end = words?.last?.end ?? segment.end
            duration = words?.reduce(Float.zero) { $0 + $1.duration } ?? (end - start)
        }
    }

    private struct Activity {
        var duration: Float = 0
        var acousticDuration: Float = 0
        var start: Float = .infinity
        var end: Float = 0
        var supportedWords = 0
        private var wordIndex = -1
        private var wordCoverage: Float = 0

        mutating func add(_ amount: Float, to word: CaptionWord, at index: Int) {
            if wordIndex != index {
                wordIndex = index
                wordCoverage = 0
            }
            // Several disjoint fragments can support one word. Count each majority
            // once, and do not promote a rounded half-word at a speaker boundary.
            let halfway = word.duration / 2
            let hadMajority = wordCoverage - halfway > word.end.ulp / 2
            wordCoverage += amount
            if !hadMajority, wordCoverage - halfway > word.end.ulp / 2 { supportedWords += 1 }
            duration += amount
        }

        func temporalFit(start: Float, end: Float) -> Float {
            duration / (max(self.end, end) - min(self.start, start))
        }
    }

    private static func speakerActivity(
        for speech: Speech,
        from timeline: [SpeakerTimelineSegment]
    ) -> [Int: Activity] {
        var activity: [Int: Activity] = [:]
        var firstWord = 0
        for interval in timeline {
            guard interval.start < speech.end else { break }
            guard interval.end > speech.start else { continue }
            var match = activity[interval.speakerID] ?? Activity()
            // Count each instant at most once per cluster, even with duplicate intervals.
            let start = max(speech.start, interval.start, match.end)
            let end = min(speech.end, interval.end)
            guard end > start else {
                // A duplicate can extend past the last word without adding any
                // coverage. Keep that extent for the temporal-fit comparison.
                if interval.end > match.end { activity[interval.speakerID]?.end = interval.end }
                continue
            }
            match.acousticDuration += end - start
            if let words = speech.words {
                // Simultaneous voices can cover the same words. Advance by the raw
                // interval start, not by the previous voice's end.
                while firstWord < words.count, words[firstWord].end <= interval.start { firstWord += 1 }
                var index = firstWord
                while index < words.count, words[index].start < end {
                    let amount = overlap(
                        start: start, end: end, otherStart: words[index].start, otherEnd: words[index].end
                    )
                    if amount > 0 { match.add(amount, to: words[index], at: index) }
                    index += 1
                }
            } else {
                match.duration = match.acousticDuration
            }
            match.start = min(match.start, interval.start)
            match.end = interval.end
            activity[interval.speakerID] = match
        }
        return activity
    }

    private static func strongestSpeaker(in activity: [Int: Activity], for speech: Speech) -> Int? {
        // Neither cluster numbers nor rounding of the cue's timestamps resolves a tie.
        if activity.count == 1, let (id, match) = activity.first {
            return speech.words == nil || match.supportedWords > 0 ? id : nil
        }
        guard let dominant = uniqueWinner(in: activity, precision: speech.end.ulp, score: \.duration),
              let leader = activity[dominant],
              speech.words == nil || leader.supportedWords > 0 else { return nil }
        // Two strict majorities imply simultaneous speech. A temporally tighter turn
        // can win a short reply, but cannot displace evidence across more words.
        let halfway = speech.duration / 2
        func qualifies(_ match: Activity) -> Bool {
            match.duration > halfway && match.supportedWords >= leader.supportedWords
        }
        guard activity.values.count(where: qualifies) > 1 else { return dominant }
        return uniqueWinner(in: activity, precision: speech.end.ulp / (speech.end - speech.start)) { match in
            qualifies(match) ? match.temporalFit(start: speech.start, end: speech.end) : 0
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
        _ segment: CaptionSegment,
        from timelineSegments: [SpeakerTimelineSegment]
    ) -> [CaptionSegment]? {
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
        _ segment: CaptionSegment,
        near time: Float
    ) -> [CaptionSegment]? {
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
        // A named group must move as a unit and take on no extra turns. Track
        // counts per cluster rather than retaining two sets of every cue index.
        var groups: [Int: (newID: Int?, count: Int)] = [:]
        var counts: [Int: Int] = [:]
        for index in current.indices {
            let newID = current[index]?.speakerID
            if let newID { counts[newID, default: 0] += 1 }
            guard let id = previous[index]?.speakerID, names[id] != nil else { continue }
            var group = groups[id] ?? (newID, 0)
            if group.newID != newID { group.newID = nil }
            group.count += 1
            groups[id] = group
        }
        var result: [Int: String] = [:]
        for (id, group) in groups {
            if let newID = group.newID, counts[newID] == group.count {
                result[newID] = names[id]
            }
        }
        return result
    }

    static func preservedAssignments(
        for targetSegments: [CaptionSegment],
        from sourceSegments: [CaptionSegment],
        assignments: [SpeakerSegmentAssignment?]
    ) -> [SpeakerSegmentAssignment?] {
        let sources = sourceSegments.indices.compactMap { index -> SpeakerTimelineSegment? in
            guard assignments.indices.contains(index), let assignment = assignments[index] else { return nil }
            return SpeakerTimelineSegment(
                speakerID: assignment.speakerID, start: sourceSegments[index].start, end: sourceSegments[index].end
            )
        }
        var preserved = Array<SpeakerSegmentAssignment?>(repeating: nil, count: targetSegments.count)
        forEachOverlap(for: targetSegments, from: sources) { index, timeline in
            // Explicit edits preserve existing labels, including their deterministic tie rule.
            let speech = Speech(in: targetSegments[index], useWords: false)
            let winner = speakerActivity(for: speech, from: timeline).max { lhs, rhs in
                if lhs.value.duration == rhs.value.duration { return lhs.key > rhs.key }
                return lhs.value.duration < rhs.value.duration
            }
            if let winner { preserved[index] = SpeakerSegmentAssignment(speakerID: winner.key) }
        }

        return preserved
    }

    private static func isValidInterval(start: Float, end: Float) -> Bool {
        start.isFinite && end.isFinite && start >= 0 && end > start
    }

    private static func alignedWordEnds(
        in segment: CaptionSegment,
        words: [CaptionWord]
    ) -> [String.Index]? {
        guard words.count >= 2 else { return nil }
        var wordEnds: [String.Index] = []
        wordEnds.reserveCapacity(words.count)
        guard hasAlignedWords(in: segment, words: words, onWordEnd: { wordEnds.append($0) }) else { return nil }
        return wordEnds
    }

    static func hasAlignedWords(
        in segment: CaptionSegment,
        words: [CaptionWord],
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
        for segment: CaptionSegment,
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
        _ segment: CaptionSegment,
        words: [CaptionWord],
        wordEnds: [String.Index],
        at boundaries: [Int]
    ) -> [CaptionSegment] {
        let tokenCount = words.reduce(0) { $0 + $1.tokens.count }
        let hasAlignedTokenLogProbs = segment.tokenLogProbs.count == tokenCount &&
            segment.tokens.elementsEqual(words.lazy.flatMap(\.tokens))
        var parts: [CaptionSegment] = []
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
            // Whole-cue decoder tokens can include timestamps absent from CaptionWord.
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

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

/// A sparse, ordered edit script. All indices refer to the original transcript, never to
/// the partially edited list. Preview and apply share the same replacement values.
struct SubtitleQuickFixPlan {
    enum Scope: Hashable {
        case currentFilter
        case all
    }

    enum Kind: CaseIterable {
        case trimWhitespace
        case removeEmpty
        case repairTiming
        case shortenOverlap
        case split

        init?(issue: SubtitleQualityIssue.Kind) {
            switch issue {
            case .emptyText: self = .removeEmpty
            case .invalidTiming: self = .repairTiming
            case .overlappingTiming: self = .shortenOverlap
            case .longDuration, .longLine, .highReadingSpeed: self = .split
            case .shortDuration, .missingSpeaker, .defaultSpeakerName, .mixedSpeakers: return nil
            }
        }
    }

    struct Source: Equatable {
        let documentID: ObjectIdentifier?
        let segments: [TranscriptionSegment]
        let assignments: [SpeakerSegmentAssignment?]
        // nil is the explicit whole-document scope, not the review's “All” issues filter.
        let filter: SubtitleIssueFilter?
        let issues: [SubtitleQualityIssue]
    }

    struct Change: Identifiable, Equatable {
        let originalIndex: Int
        let kinds: [Kind]
        let replacements: [TranscriptionSegment]
        let lostWordTimings: Int

        var id: Int { originalIndex }
    }

    let source: Source
    private(set) var changes: [Change] = []
    private(set) var counts: [Kind: Int] = [:]
    private(set) var lostWordTimings = 0

    var scope: Scope { source.filter == nil ? .all : .currentFilter }
    var fixCount: Int { counts.values.reduce(0, +) }

    init(source: Source) {
        self.source = source
        var allowed: [Int: Set<Kind>] = [:]
        if let filter = source.filter {
            for issue in source.issues where filter.matches(issue) {
                if let kind = Kind(issue: issue.kind) {
                    allowed[issue.segmentIndex, default: []].insert(kind)
                }
            }
            guard !allowed.isEmpty else { return }
        }

        let segments = source.segments
        let successors = SubtitleQualityChecker.chronologicalSuccessors(segments)
        func nextStart(after index: Int) -> Float? {
            // Only skip blanks that this very plan removes. A hidden cue is still a boundary.
            var next = successors?[index] ?? index + 1
            while next < segments.count {
                let removable = source.filter == nil || allowed[next]?.contains(.removeEmpty) == true
                if !removable || !segments[next].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return segments[next].start
                }
                next = successors?[next] ?? next + 1
            }
            return nil
        }

        var lastID: Int?
        for index in segments.indices {
            let permissions = allowed[index]
            guard source.filter == nil || permissions != nil else { continue }
            func permits(_ kind: Kind) -> Bool { permissions?.contains(kind) ?? true }

            var cue = segments[index]
            let trimmed = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty, permits(.removeEmpty) {
                record(index, kinds: [.removeEmpty], replacements: [])
                continue
            }

            var kinds: [Kind] = []
            if (source.filter == nil || source.filter == .all), !trimmed.isEmpty, trimmed != cue.text {
                cue.text = trimmed
                kinds.append(.trimWhitespace)
            }
            if cue.end <= cue.start, permits(.repairTiming) {
                let target = cue.start + SubtitleQualityChecker.minDuration
                let end = min(target, nextStart(after: index) ?? target)
                if end > cue.start {
                    cue.end = end
                    kinds.append(.repairTiming)
                }
            } else if permits(.shortenOverlap), let next = nextStart(after: index),
                      next > cue.start, next < cue.end {
                cue.end = next
                kinds.append(.shortenOverlap)
            }
            if cue.end != segments[index].end { cue.discardClippedWordTimings() }

            if permits(.split), Self.needsSplit(cue, trimmed: trimmed),
               var parts = cue.splitForSubtitleEditing(automatic: true) {
                // Renumbering the whole transcript would also modify hidden cues.
                let newID = (lastID ?? segments.lazy.map(\.id).max() ?? 0) + 1
                lastID = newID
                parts[0].id = cue.id
                parts[1].id = newID
                kinds.append(.split)
                record(index, kinds: kinds, replacements: parts)
            } else if !kinds.isEmpty {
                record(index, kinds: kinds, replacements: [cue])
            }
        }
    }

    private mutating func record(_ index: Int, kinds: [Kind], replacements: [TranscriptionSegment]) {
        let before = source.segments[index].words?.count ?? 0
        let after = replacements.reduce(0) { $0 + ($1.words?.count ?? 0) }
        let lost = before - after
        changes.append(Change(
            originalIndex: index, kinds: kinds, replacements: replacements, lostWordTimings: lost
        ))
        for kind in kinds { counts[kind, default: 0] += 1 }
        lostWordTimings += lost
    }

    private static func needsSplit(_ cue: TranscriptionSegment, trimmed: String) -> Bool {
        let duration = cue.end - cue.start
        guard duration >= 2 * SubtitleQualityChecker.minDuration else { return false }
        if duration > SubtitleQualityChecker.maxDuration ||
            trimmed.count > SubtitleQualityChecker.maxTotalLength ||
            trimmed.split(whereSeparator: \.isNewline).contains(where: {
                $0.count > SubtitleQualityChecker.maxLineLength
            }) { return true }
        let readableCount = trimmed.reduce(0) { $0 + ($1.isWhitespace ? 0 : 1) }
        return Float(readableCount) / duration > SubtitleQualityChecker.maxCharactersPerSecond
    }

    func remappedFocus(_ index: Int) -> Int {
        var result = index
        for change in changes {
            guard change.originalIndex < index else { break }
            result += change.replacements.count - 1
        }
        return result
    }

    func materialize() -> (segments: [TranscriptionSegment], assignments: [SpeakerSegmentAssignment?]) {
        let count = source.segments.count + counts[.split, default: 0] - counts[.removeEmpty, default: 0]
        var segments: [TranscriptionSegment] = []
        var assignments: [SpeakerSegmentAssignment?] = []
        segments.reserveCapacity(count)
        assignments.reserveCapacity(count)
        var cursor = changes.makeIterator()
        var change = cursor.next()
        for index in source.segments.indices {
            let speaker = source.assignments.indices.contains(index) ? source.assignments[index] : nil
            if let current = change, current.originalIndex == index {
                for replacement in current.replacements {
                    segments.append(replacement)
                    assignments.append(speaker)
                }
                change = cursor.next()
            } else {
                segments.append(source.segments[index])
                assignments.append(speaker)
            }
        }
        return (segments, assignments)
    }
}

extension TranscriptionSegment {
    mutating func discardClippedWordTimings() {
        if words?.contains(where: { $0.start < start || $0.end > end }) == true {
            words = nil
        }
    }

    func splitForSubtitleEditing(automatic: Bool) -> [TranscriptionSegment]? {
        let midpoint = start + (end - start) / 2
        guard midpoint > start, midpoint < end else { return nil }
        if let parts = SpeakerAssignmentMapper.splitAtWordBoundary(self, near: midpoint) {
            guard !automatic || parts.allSatisfy({
                $0.end - $0.start >= SubtitleQualityChecker.minDuration
            }) else { return nil }
            return parts
        }
        // A manual split is explicit; an automatic split must not guess a boundary through
        // a timed word or discard an alignment it cannot safely partition.
        guard !automatic || words?.isEmpty != false else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 1 else { return nil }
        let middle = trimmed.index(trimmed.startIndex, offsetBy: trimmed.count / 2)
        let boundary = trimmed[middle...].firstIndex(where: \.isWhitespace) ??
            trimmed[..<middle].lastIndex(where: \.isWhitespace) ?? middle
        let first = String(trimmed[..<boundary]).trimmingCharacters(in: .whitespacesAndNewlines)
        let second = String(trimmed[boundary...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !first.isEmpty, !second.isEmpty else { return nil }
        return [
            TranscriptionSegment(start: start, end: midpoint, text: first),
            TranscriptionSegment(start: midpoint, end: end, text: second),
        ]
    }
}

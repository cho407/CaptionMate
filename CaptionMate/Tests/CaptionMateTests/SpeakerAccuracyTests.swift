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

@testable import CaptionMate
import CaptionMateKit
import Testing

struct SpeakerAccuracyTests {
    private func word(_ text: String, _ start: Float, _ end: Float) -> CaptionWord {
        CaptionWord(word: text, tokens: [1], start: start, end: end, probability: 1)
    }

    @Test("Aligned words outweigh a longer pause without hiding the other voice from review")
    func activityInPauses() {
        let cue = CaptionSegment(
            start: 0, end: 6, text: "안녕\n세계!",
            words: [word(" 안녕", 0.5, 1), word(" 세계!", 5, 5.5)]
        )
        let timeline: [SpeakerTimelineSegment] = [
            .init(speakerID: 7, start: 5, end: 6),
            .init(speakerID: 2, start: 1, end: 5),
            .init(speakerID: 7, start: 0, end: 1),
        ]
        let assignments = SpeakerAssignmentMapper.assignments(for: [cue], from: timeline)
        #expect(assignments.map { $0?.speakerID } == [7])
        #expect(SpeakerAssignmentMapper.speakerIDsNeedingReview(for: cue, from: timeline) == [2, 7])
    }

    @Test("Single words need their own acoustic evidence, not activity in the cue's padding")
    func singleWordEvidence() {
        let first = CaptionSegment(start: 0, end: 4, text: "Yes", words: [word("Yes", 3, 3.5)])
        let next = CaptionSegment(start: 4, end: 9, text: "No", words: [word("No", 5, 5.5)])
        let assignments = SpeakerAssignmentMapper.assignments(for: [next, first], from: [
            .init(speakerID: 1, start: 0, end: 3),
            .init(speakerID: 8, start: 3, end: 5),
            .init(speakerID: 1, start: 5.5, end: 9),
        ])
        #expect(assignments.map { $0?.speakerID } == [nil, 8])
    }

    @Test("Stale or invalid words fall back to whole-cue acoustic overlap")
    func unusableWordEvidence() {
        let invalid: [[CaptionWord]] = [
            [word("old", 0, 1)],
            [word("a", 0, 0.75), word("b", 0.5, 1)],
            [word("a", 0, 1), word("b", 1, .nan)],
            [word("a", 0, 0.5), word("b", 0.5, 0.5)],
        ]
        let cues = invalid.map { CaptionSegment(start: 0, end: 4, text: "a b", words: $0) }
        let assignments = SpeakerAssignmentMapper.assignments(for: cues, from: [
            .init(speakerID: 0, start: 0, end: 1),
            .init(speakerID: 1, start: 1, end: 4),
        ])
        #expect(assignments.map { $0?.speakerID } == [1, 1, 1, 1])
    }

    @Test("A short reply can match its own turn during a longer one, but a fleeting overlap cannot win")
    func simultaneousSpeech() {
        let reply = CaptionSegment(start: 3, end: 4, text: "Yes", words: [word("Yes", 3, 4)])
        let other = CaptionSegment(start: 6, end: 7, text: "longer turn")
        let timeline: [SpeakerTimelineSegment] = [
            .init(speakerID: 4, start: 0, end: 10),
            .init(speakerID: 7, start: 3, end: 3.75),
            .init(speakerID: 7, start: 6, end: 6.25),
        ]
        let assignments = SpeakerAssignmentMapper.assignments(for: [reply, other], from: timeline)
        #expect(assignments.map { $0?.speakerID } == [7, 4])
        #expect(SpeakerAssignmentMapper.speakerIDsNeedingReview(for: reply, from: timeline) == [4, 7])
    }

    @Test("Adjacent turns in the outer padding are not mixed speech, but a simultaneous short reply is")
    func paddedReply() {
        let reply = CaptionSegment(start: 0, end: 8, text: "Yes", words: [word("Yes", 4, 4.5)])
        let neighbors: [SpeakerTimelineSegment] = [
            .init(speakerID: 8, start: 0, end: 4),
            .init(speakerID: 2, start: 4, end: 5),
            .init(speakerID: 3, start: 5, end: 8),
        ]
        #expect(SpeakerAssignmentMapper.speakerIDsNeedingReview(for: reply, from: neighbors).isEmpty)
        let overlap = neighbors + [.init(speakerID: 9, start: 4, end: 4.375)]
        #expect(SpeakerAssignmentMapper.speakerIDsNeedingReview(for: reply, from: overlap) == [2, 9])
        #expect(SpeakerAssignmentMapper.assignments(for: [reply], from: overlap) == [.init(speakerID: 9)])

        var edited = reply
        edited.text = "Changed"
        #expect(SpeakerAssignmentMapper.speakerIDsNeedingReview(for: edited, from: neighbors) == [2, 3, 8])
    }

    @Test("A long pause does not hide two short aligned turns or promote a sub-floor interruption")
    func shortTurnsWithLongPause() {
        let cue = CaptionSegment(start: 0, end: 8, text: "Hi Bye", words: [
            word("Hi", 0, 0.375), word(" Bye", 7.5, 7.875),
        ])
        let timeline: [SpeakerTimelineSegment] = [
            .init(speakerID: 8, start: 0, end: 0.375),
            .init(speakerID: 3, start: 0, end: 0.125),
            .init(speakerID: 2, start: 7.5, end: 7.875),
        ]
        #expect(SpeakerAssignmentMapper.speakerIDsNeedingReview(for: cue, from: timeline) == [2, 8])
        #expect(SpeakerAssignmentMapper.assignments(for: [cue], from: timeline) == [nil])
        #expect(SpeakerAssignmentMapper.splitAtSpeakerChanges(cue, from: timeline) == nil)
    }

    @Test("A boundary tail cannot label a word; disjoint fragments of one voice can support it together")
    func partialWordAttribution() {
        let cue = CaptionSegment(start: 1, end: 4, text: "Yes", words: [word("Yes", 2, 2.5)])
        let edge = SpeakerTimelineSegment(speakerID: 6, start: 0, end: 2.125)
        let duplicate = SpeakerTimelineSegment(speakerID: 6, start: 2, end: 2.125)
        let rest = SpeakerTimelineSegment(speakerID: 6, start: 2.25, end: 2.5)
        #expect(SpeakerAssignmentMapper.assignments(for: [cue], from: [edge, duplicate]) == [nil])
        #expect(SpeakerAssignmentMapper.assignments(for: [cue], from: [rest]) == [nil])
        let assigned = SpeakerAssignmentMapper.assignments(for: [cue], from: [rest, duplicate, edge])
        #expect(assigned == [.init(speakerID: 6)])
    }

    @Test("A simultaneous interjection cannot take a whole multiword cue away from its continuing speaker")
    func continuingSpeaker() {
        let cue = CaptionSegment(start: 0, end: 10, text: "I agree", words: [
            word("I", 3, 3.25), word(" agree", 3.25, 4),
        ])
        let timeline: [SpeakerTimelineSegment] = [
            .init(speakerID: 5, start: 0, end: 10),
            .init(speakerID: 1, start: 3.25, end: 4),
        ]
        #expect(SpeakerAssignmentMapper.assignments(for: [cue], from: timeline) == [.init(speakerID: 5)])
        #expect(SpeakerAssignmentMapper.speakerIDsNeedingReview(for: cue, from: timeline) == [1, 5])
    }

    @Test("A duplicated window ending on a word cannot turn a continuing voice into a short reply")
    func overlappingWindowExtent() {
        let cue = CaptionSegment(start: 3, end: 4, text: "Yes", words: [word("Yes", 3, 4)])
        let lead = SpeakerTimelineSegment(speakerID: 2, start: 2, end: 5)
        let timeline: [SpeakerTimelineSegment] = [
            lead,
            .init(speakerID: 7, start: 3.25, end: 4),
            .init(speakerID: 7, start: 3.5, end: 10),
        ]
        #expect(SpeakerAssignmentMapper.assignments(for: [cue], from: timeline) == [.init(speakerID: 2)])
    }

    @Test("Batch review preserves original indices for nested cues, invalid ranges and a continuous background voice")
    func nestedReview() {
        let cues: [CaptionSegment] = [
            .init(start: 8, end: 9, text: "late"),
            .init(start: 0, end: 10, text: "whole"),
            .init(start: 3, end: 4, text: "alone"),
            .init(start: .nan, end: 7, text: "bad time"),
            .init(start: 1, end: 2, text: "early"),
            .init(start: 10, end: 12, text: "outside"),
        ]
        let timeline: [SpeakerTimelineSegment] = [
            .init(speakerID: 7, start: 8, end: 8.75),
            .init(speakerID: 0, start: 0, end: 10),
            .init(speakerID: -1, start: 3, end: 4),
            .init(speakerID: 6, start: 1, end: 1.75),
            .init(speakerID: 7, start: 0, end: .infinity),
        ]
        let mixed = SpeakerAssignmentMapper.mixedSpeakerSegmentIndices(for: cues, from: timeline)
        #expect(Array(mixed) == [0, 4])
        let assigned = SpeakerAssignmentMapper.assignments(for: cues, from: timeline)
        #expect(assigned.map { $0?.speakerID } == [7, 0, 0, nil, 6, nil])
    }

    @Test("Reanalysis keeps names only for exactly matching turns, never a merge, split or reassigned gap")
    func namesRequireIdenticalTurns() {
        let host = SpeakerSegmentAssignment(speakerID: 7)
        let guest = SpeakerSegmentAssignment(speakerID: 2)
        let other = SpeakerSegmentAssignment(speakerID: 4)
        let old: [SpeakerSegmentAssignment?] = [host, guest, nil, host, guest]
        let names = [7: "Host", 2: "Guest"]
        let runs: [([SpeakerSegmentAssignment?], [Int: String])] = [
            ([guest, host, nil, guest, host], [2: "Host", 7: "Guest"]),
            ([guest, host, other, other, host], [7: "Guest"]),
            ([guest, host, guest, guest, host], [7: "Guest"]),
            ([guest, host, nil, guest, guest], [:]),
            ([nil, host, guest, guest, host], [7: "Guest"]),
            ([guest, host, nil, nil, host], [7: "Guest"]),
        ]
        for (current, expected) in runs {
            #expect(SpeakerAssignmentMapper.reconciledNames(from: old, names: names, to: current) == expected)
        }
    }

    @Test("Repeated source subtitles cannot outvote a longer reviewed turn when preserving labels")
    func duplicateSourceTurn() {
        let repeated = CaptionSegment(start: 0, end: 1.5, text: "Same turn")
        let preserved = SpeakerAssignmentMapper.preservedAssignments(
            for: [.init(start: 0, end: 4, text: "Merged")],
            from: [repeated, repeated, .init(start: 1.5, end: 4, text: "Longer turn")],
            assignments: [.init(speakerID: 2), .init(speakerID: 2), .init(speakerID: 5)]
        )
        #expect(preserved == [.init(speakerID: 5)])
    }

    @Test("Rounding and surrounding activity cannot resolve equal speech coverage")
    func ambiguousSpeech() {
        let cues = [
            CaptionSegment(start: 1.2, end: 1.6, text: "equal halves"),
            CaptionSegment(start: 2, end: 5, text: "Yes", words: [word("Yes", 3, 4)]),
        ]
        let assignments = SpeakerAssignmentMapper.assignments(for: cues, from: [
            .init(speakerID: 1, start: 1.2, end: 1.4),
            .init(speakerID: 2, start: 1.4, end: 1.6),
            .init(speakerID: 1, start: 2, end: 5),
            .init(speakerID: 2, start: 3, end: 4),
        ])
        #expect(assignments.map { $0?.speakerID } == [nil, nil])
    }

    @Test("Repeated activity cannot manufacture a majority or break an ambiguous tie")
    func duplicateAndTiedEvidence() {
        let cues = [
            CaptionSegment(start: 0, end: 2, text: "two equal turns"),
            CaptionSegment(start: 2, end: 4, text: "simultaneous"),
            CaptionSegment(start: 4, end: 6, text: "one clear voice"),
        ]
        let timeline: [SpeakerTimelineSegment] = [
            .init(speakerID: 8, start: 0, end: 1),
            .init(speakerID: 8, start: 0.25, end: 1),
            .init(speakerID: 3, start: 1, end: 2),
            .init(speakerID: 3, start: 2, end: 4),
            .init(speakerID: 8, start: 2, end: 4),
            .init(speakerID: 8, start: 4, end: 4.75),
            .init(speakerID: 8, start: 4, end: 4.75),
            .init(speakerID: 3, start: 4.75, end: 6),
        ]
        let assignments = SpeakerAssignmentMapper.assignments(for: cues, from: timeline)
        #expect(assignments.map { $0?.speakerID } == [nil, nil, 3])
    }
}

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
import Testing
import WhisperKit

struct SpeakerAccuracyTests {
    private func word(_ text: String, _ start: Float, _ end: Float) -> WordTiming {
        WordTiming(word: text, tokens: [1], start: start, end: end, probability: 1)
    }

    @Test("Aligned words outweigh a longer pause without hiding the other voice from review")
    func activityInPauses() {
        let cue = TranscriptionSegment(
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
        let first = TranscriptionSegment(start: 0, end: 4, text: "Yes", words: [word("Yes", 3, 3.5)])
        let next = TranscriptionSegment(start: 4, end: 9, text: "No", words: [word("No", 5, 5.5)])
        let assignments = SpeakerAssignmentMapper.assignments(for: [next, first], from: [
            .init(speakerID: 1, start: 0, end: 3),
            .init(speakerID: 8, start: 3, end: 5),
            .init(speakerID: 1, start: 5.5, end: 9),
        ])
        #expect(assignments.map { $0?.speakerID } == [nil, 8])
    }

    @Test("Stale or invalid words fall back to whole-cue acoustic overlap")
    func unusableWordEvidence() {
        let invalid: [[WordTiming]] = [
            [word("old", 0, 1)],
            [word("a", 0, 0.75), word("b", 0.5, 1)],
            [word("a", 0, 1), word("b", 1, .nan)],
            [word("a", 0, 0.5), word("b", 0.5, 0.5)],
        ]
        let cues = invalid.map { TranscriptionSegment(start: 0, end: 4, text: "a b", words: $0) }
        let assignments = SpeakerAssignmentMapper.assignments(for: cues, from: [
            .init(speakerID: 0, start: 0, end: 1),
            .init(speakerID: 1, start: 1, end: 4),
        ])
        #expect(assignments.map { $0?.speakerID } == [1, 1, 1, 1])
    }

    @Test("A short reply can match its own turn during a longer one, but a fleeting overlap cannot win")
    func simultaneousSpeech() {
        let reply = TranscriptionSegment(start: 3, end: 4, text: "Yes", words: [word("Yes", 3, 4)])
        let other = TranscriptionSegment(start: 6, end: 7, text: "longer turn")
        let timeline: [SpeakerTimelineSegment] = [
            .init(speakerID: 4, start: 0, end: 10),
            .init(speakerID: 7, start: 3, end: 3.75),
            .init(speakerID: 7, start: 6, end: 6.25),
        ]
        let assignments = SpeakerAssignmentMapper.assignments(for: [reply, other], from: timeline)
        #expect(assignments.map { $0?.speakerID } == [7, 4])
        #expect(SpeakerAssignmentMapper.speakerIDsNeedingReview(for: reply, from: timeline) == [4, 7])
    }

    @Test("Rounding and surrounding activity cannot resolve equal speech coverage")
    func ambiguousSpeech() {
        let cues = [
            TranscriptionSegment(start: 1.2, end: 1.6, text: "equal halves"),
            TranscriptionSegment(start: 2, end: 5, text: "Yes", words: [word("Yes", 3, 4)]),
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
            TranscriptionSegment(start: 0, end: 2, text: "two equal turns"),
            TranscriptionSegment(start: 2, end: 4, text: "simultaneous"),
            TranscriptionSegment(start: 4, end: 6, text: "one clear voice"),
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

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
import Foundation
import Testing
import WhisperKit

@Suite(.serialized)
@MainActor
struct QuickFixTests {
    private func editor(
        _ segments: [TranscriptionSegment],
        speakers: [Int?] = [],
        filter: SubtitleIssueFilter = .all
    ) -> ContentViewModel {
        let model = ContentViewModel()
        model.transcriptionResult = .init(
            text: segments.map(\.text).joined(separator: " "),
            segments: segments, language: "en", timings: .init()
        )
        model.transcriptionState.confirmedSegments = segments
        model.transcriptionState.speakerAssignments = speakers.map { $0.map(SpeakerSegmentAssignment.init) }
        model.openSubtitleReview(filter: filter)
        return model
    }

    private func word(_ text: String, _ start: Float, _ end: Float) -> WordTiming {
        WordTiming(word: text, tokens: [1], start: start, end: end, probability: 1)
    }

    @Test("Preview uses original cue numbers and preserves hidden cues after removal and split")
    func scopedPreviewAndUndo() throws {
        let words = [word("안녕", 2, 3), word("세계", 4, 5)]
        let original = [
            TranscriptionSegment(id: 11, start: 0, end: 1, text: " \n"),
            TranscriptionSegment(id: 12, start: 1, end: 1, text: " Hidden error "),
            TranscriptionSegment(id: 13, start: 2, end: 6, text: "안녕세계", words: words),
            TranscriptionSegment(id: 14, start: 6, end: 10, text: String(repeating: "가", count: 48)),
            TranscriptionSegment(id: 15, start: 10, end: 20, text: " Hidden note "),
        ]
        let model = editor(original, speakers: [3, 2, nil, 4, 5], filter: .warnings)
        model.uiState.focusedSubtitleSegmentIndex = 2
        let manager = UndoManager()
        manager.groupsByEvent = false
        model.subtitleUndoManager = manager
        let preview = model.previewSubtitleQuickFixes(scope: .currentFilter)
        #expect(preview.changes == model.previewSubtitleQuickFixes(scope: .currentFilter).changes)
        #expect(preview.changes.map(\.originalIndex) == [0, 3])
        #expect(preview.counts == [.removeEmpty: 1, .split: 1])
        #expect(model.transcriptionState.confirmedSegments == original)
        #expect(model.transcriptionResult?.segments == original)
        #expect(!manager.canUndo)
        let split = try #require(preview.changes.last?.replacements)
        let expected = [original[1], original[2]] + split + [original[4]]
        manager.beginUndoGrouping()
        let count = model.applySubtitleQualityQuickFixes(preview)
        manager.endUndoGrouping()
        #expect(count == 2)
        #expect(model.transcriptionState.confirmedSegments == expected)
        #expect(model.transcriptionResult?.segments == expected)
        #expect(model.transcriptionResult?.text == expected.map(\.text).joined(separator: " "))
        #expect(model.transcriptionState.speakerAssignments.map { $0?.speakerID } == [2, nil, 4, 4, 5])
        #expect(model.uiState.focusedSubtitleSegmentIndex == 1)
        #expect(model.uiState.subtitleQualityIssues.contains { $0.kind == .invalidTiming && $0.segmentIndex == 0 })
        manager.undo()
        #expect(!manager.canUndo)
        #expect(model.transcriptionState.confirmedSegments == original)
        #expect(model.transcriptionState.speakerAssignments.map { $0?.speakerID } == [3, 2, nil, 4, 5])
        #expect(model.uiState.focusedSubtitleSegmentIndex == 2)
        manager.redo()
        #expect(model.transcriptionResult?.segments == expected)
        #expect(model.uiState.focusedSubtitleSegmentIndex == 1)
    }

    @Test("An out-of-order transcript shortens only the real overlap and keeps editor and speaker order")
    func reorderedTiming() {
        let model = editor([
            .init(start: 4, end: 6, text: "Last"),
            .init(start: 0, end: 3, text: "First"),
            .init(start: 7, end: 9, text: "After"),
            .init(start: 2, end: 4, text: "Second"),
        ], speakers: [2, 0, 3, 1], filter: .warnings)
        let plan = model.previewSubtitleQuickFixes(scope: .currentFilter)
        #expect(plan.changes.map(\.originalIndex) == [1])
        #expect(model.applySubtitleQualityQuickFixes(plan) == 1)
        #expect(model.transcriptionState.confirmedSegments.map(\.end) == [6, 2, 9, 4])
        #expect(model.transcriptionState.speakerAssignments.map { $0?.speakerID } == [2, 0, 3, 1])
        #expect(!model.uiState.subtitleQualityIssues.contains { $0.kind == .overlappingTiming })
    }

    @Test("Current filter cannot apply a hidden fix on the same cue or to an adjacent cue")
    func currentFilterRestrictsFixKinds() {
        let original = [
            TranscriptionSegment(start: 0, end: 3, text: "First"),
            TranscriptionSegment(start: 2, end: 1, text: ""),
            TranscriptionSegment(start: 2.5, end: 4, text: " Other "),
        ]
        let model = editor(original, filter: .errors)
        let plan = model.previewSubtitleQuickFixes(scope: .currentFilter)
        #expect(plan.changes.map(\.originalIndex) == [1])
        #expect(plan.counts == [.repairTiming: 1])
        #expect(model.applySubtitleQualityQuickFixes(plan) == 1)
        var expected = original
        expected[1].end = 2.5
        #expect(model.transcriptionState.confirmedSegments == expected)
        #expect(model.uiState.subtitleIssueFilter == .errors)
        #expect(model.previewSubtitleQuickFixes(scope: .currentFilter).changes.isEmpty)
        let all = model.previewSubtitleQuickFixes(scope: .all)
        #expect(all.counts == [.removeEmpty: 1, .shortenOverlap: 1, .trimWhitespace: 1])
        #expect(model.applySubtitleQualityQuickFixes(all) == 3)
        #expect(model.transcriptionState.confirmedSegments.map(\.text) == ["First", "Other"])
        #expect(model.transcriptionState.confirmedSegments.first?.end == 2.5)
    }

    @Test("An unassigned-speaker filter never guesses labels or runs hidden readability fixes")
    func speakerOnlyScopeIsReadOnly() {
        let segments = [
            TranscriptionSegment(start: 0, end: 10, text: " Long enough to split "),
            TranscriptionSegment(start: 10, end: 11, text: ""),
        ]
        let model = editor(segments, speakers: [nil, 1], filter: .unassignedSpeakers)
        let manager = UndoManager()
        model.subtitleUndoManager = manager
        let scoped = model.previewSubtitleQuickFixes(scope: .currentFilter)
        #expect(scoped.changes.isEmpty)
        #expect(model.applySubtitleQualityQuickFixes(scoped) == 0)
        #expect(!manager.canUndo)
        #expect(model.transcriptionState.confirmedSegments == segments)
        let all = model.previewSubtitleQuickFixes(scope: .all)
        #expect(all.changes.map(\.originalIndex) == [0, 1])
        #expect(all.counts == [.trimWhitespace: 1, .split: 1, .removeEmpty: 1])
        #expect(model.applySubtitleQualityQuickFixes(all) == 3)
        #expect(model.transcriptionState.speakerAssignments == [nil, nil])
    }

    @Test("A stale or already consumed preview cannot overwrite a newer document, scope or assignment")
    func stalePreviewIsRejected() {
        let original = [TranscriptionSegment(start: 0, end: 0, text: "Keep")]
        let model = editor(original, speakers: [1], filter: .errors)
        let manager = UndoManager()
        model.subtitleUndoManager = manager
        let scoped = model.previewSubtitleQuickFixes(scope: .currentFilter)
        model.uiState.subtitleIssueFilter = .notes
        #expect(model.applySubtitleQualityQuickFixes(scoped) == 0)
        let all = model.previewSubtitleQuickFixes(scope: .all)
        model.transcriptionState.speakerAssignments = [.init(speakerID: 7)]
        #expect(model.applySubtitleQualityQuickFixes(all) == 0)
        #expect(model.speakerAssignment(forSegmentAt: 0)?.speakerID == 7)
        #expect(!manager.canUndo)
        let changed = model.previewSubtitleQuickFixes(scope: .all)
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        model.updateTranscriptionSegmentText(at: 0, text: "New content")
        manager.endUndoGrouping()
        #expect(model.applySubtitleQualityQuickFixes(changed) == 0)
        #expect(model.transcriptionResult?.segments.first?.text == "New content")
        #expect(model.transcriptionResult?.segments.first?.end == 0)
        manager.undo()
        #expect(model.transcriptionResult?.segments == original)
        #expect(!manager.canUndo)
        manager.redo()
        manager.groupsByEvent = true
        let fresh = model.previewSubtitleQuickFixes(scope: .all)
        #expect(model.applySubtitleQualityQuickFixes(fresh) == 1)
        #expect(model.applySubtitleQualityQuickFixes(fresh) == 0)
    }

    @Test("Only genuinely lost word timings are counted, and exact aligned splits keep acoustic evidence")
    func wordTimingPreview() throws {
        let kept = [word("First", 0.2, 1.5)]
        let clipped = [word("Next", 2.4, 3), word("cue", 3.5, 4.5)]
        let aligned = [word("你好", 5, 7), word("世界", 8, 10)]
        let original = [
            TranscriptionSegment(start: 0, end: 3, text: " First ", words: kept),
            TranscriptionSegment(start: 2, end: 5, text: "Next cue", words: clipped),
            TranscriptionSegment(start: 4, end: 12, text: "你好世界", words: aligned),
            TranscriptionSegment(start: 12, end: 13, text: " ", words: [word("stale", 12, 13)]),
        ]
        let model = editor(original, speakers: [0, 1, nil, 3])
        let plan = model.previewSubtitleQuickFixes(scope: .all)
        #expect(plan.counts == [.trimWhitespace: 1, .shortenOverlap: 2, .split: 1, .removeEmpty: 1])
        #expect(plan.changes.map(\.lostWordTimings) == [0, 2, 0, 1])
        #expect(plan.lostWordTimings == 3)
        #expect(model.applySubtitleQualityQuickFixes(plan) == 5)
        let result = model.transcriptionState.confirmedSegments
        try #require(result.count == 4)
        #expect(result[0].words == kept)
        #expect(result[1].words == nil)
        #expect(result[2...].map(\.text).joined() == "你好世界")
        #expect(result[2...].flatMap { $0.words ?? [] } == aligned)
        #expect(result[2].end == 7)
        #expect(result[3].start == 8)
        #expect(model.transcriptionState.speakerAssignments.map { $0?.speakerID } == [0, 1, nil, nil])
    }

    @Test("An unsplittable aligned word is not destroyed to fix a long duration")
    func preservesSingleWord() {
        let cue = TranscriptionSegment(start: 0, end: 9, text: "Solo", words: [word("Solo", 1, 8)])
        let model = editor([cue])
        #expect(model.previewSubtitleQuickFixes(scope: .all).changes.isEmpty)
        #expect(model.transcriptionState.confirmedSegments == [cue])
    }

    @Test("Focus follows surviving cues, either side of a merge and the next cue after deletion")
    func structuralFocus() {
        let segments = [
            TranscriptionSegment(start: 0, end: 2, text: "Alpha beta"),
            TranscriptionSegment(start: 2, end: 4, text: "Target"),
            TranscriptionSegment(start: 4, end: 6, text: "Target two"),
        ]
        let model = editor(segments, speakers: [2, nil, 5])
        model.uiState.focusedSubtitleSegmentIndex = 1
        model.splitTranscriptionSegment(at: 0)
        #expect(model.uiState.focusedSubtitleSegmentIndex == 2)
        model.mergeTranscriptionSegment(at: 1, withNext: false)
        #expect(model.uiState.focusedSubtitleSegmentIndex == 1)
        model.deleteTranscriptionSegment(at: 0)
        #expect(model.uiState.focusedSubtitleSegmentIndex == 0)
        #expect(model.transcriptionState.speakerAssignments.map { $0?.speakerID } == [nil, 5])
        model.uiState.subtitleSearchText = "target"
        model.uiState.subtitleReplaceText = "Hit"
        model.focusNextSubtitleSearchMatch()
        #expect(model.uiState.focusedSubtitleSegmentIndex == 1)
        model.replaceNextSubtitleMatch()
        #expect(model.transcriptionState.confirmedSegments.map(\.text) == ["Target", "Hit two"])
        model.mergeTranscriptionSegment(at: 0, withNext: true)
        #expect(model.uiState.focusedSubtitleSegmentIndex == 0)
        model.deleteTranscriptionSegment(at: 0)
        #expect(model.uiState.focusedSubtitleSegmentIndex == nil)
        model.replaceNextSubtitleMatch()
        #expect(model.transcriptionState.confirmedSegments.isEmpty)
    }

    @Test("Stale focus never forms an invalid search range or returns through Undo", arguments: [Int.min, -1, 2, Int.max])
    func staleSearchAndReplace(index: Int) {
        let model = editor([
            TranscriptionSegment(start: 0, end: 2, text: "café"),
            TranscriptionSegment(start: 2, end: 4, text: "CAFÉ"),
        ])
        model.uiState.subtitleSearchText = "cafe"
        model.uiState.subtitleReplaceText = "Found"
        model.uiState.focusedSubtitleSegmentIndex = index
        model.focusNextSubtitleSearchMatch()
        #expect(model.uiState.focusedSubtitleSegmentIndex == 0)
        model.uiState.focusedSubtitleSegmentIndex = index
        model.replaceNextSubtitleMatch()
        #expect(model.transcriptionState.confirmedSegments.map(\.text) == ["Found", "CAFÉ"])
        #expect(model.uiState.focusedSubtitleSegmentIndex == 0)
        model.uiState.focusedSubtitleSegmentIndex = index
        let manager = UndoManager()
        manager.groupsByEvent = false
        model.subtitleUndoManager = manager
        manager.beginUndoGrouping()
        model.deleteTranscriptionSegment(at: 0)
        manager.endUndoGrouping()
        manager.undo()
        #expect(model.uiState.focusedSubtitleSegmentIndex == nil)
    }

    @Test("Deleting the selected last cue or removing every cue leaves search and replace safe")
    func endOfDocumentFocus() {
        let model = editor([
            TranscriptionSegment(start: 0, end: 1, text: ""),
            TranscriptionSegment(start: 1, end: 2, text: ""),
        ])
        model.uiState.focusedSubtitleSegmentIndex = 1
        model.deleteTranscriptionSegment(at: 1)
        #expect(model.uiState.focusedSubtitleSegmentIndex == 0)
        let plan = model.previewSubtitleQuickFixes(scope: .currentFilter)
        #expect(model.applySubtitleQualityQuickFixes(plan) == 1)
        #expect(model.uiState.focusedSubtitleSegmentIndex == nil)
        model.uiState.subtitleSearchText = "missing"
        model.focusNextSubtitleSearchMatch()
        model.replaceNextSubtitleMatch()
        #expect(model.uiState.focusedSubtitleSegmentIndex == nil)
        #expect(model.transcriptionResult?.text == "")
    }

    @Test("Manual timing, aligned split, merge and speaker-boundary split preserve valid words and selection")
    func manualAlignmentAndSpeakerFocus() {
        let words = [word("First", 0.2, 1.5), word(" second", 2.5, 3.5)]
        let model = editor([
            TranscriptionSegment(start: 0, end: 4, text: "First second", words: words),
            TranscriptionSegment(start: 5, end: 7, text: "Keep focus"),
        ])
        model.uiState.focusedSubtitleSegmentIndex = 1
        model.setTranscriptionSegmentEnd(at: 0, to: 4.5)
        model.splitTranscriptionSegment(at: 0)
        #expect(model.transcriptionState.confirmedSegments.flatMap { $0.words ?? [] } == words)
        model.mergeTranscriptionSegment(at: 0, withNext: true)
        #expect(model.transcriptionState.confirmedSegments.first?.words == words)
        model.transcriptionState.speakerAnalysis = .init(timeline: [
            .init(speakerID: 1, start: 0, end: 2),
            .init(speakerID: 2, start: 2, end: 4.5),
        ], requestedSpeakerCount: nil)
        model.splitAtSpeakerChanges(at: 0)
        #expect(model.uiState.focusedSubtitleSegmentIndex == 2)
        #expect(model.transcriptionState.speakerAssignments.map { $0?.speakerID } == [1, 2, nil])
    }
}

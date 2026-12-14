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
import AVFoundation
import Foundation
import Testing
import WhisperKit

struct CaptionWorkspaceTests {
    @Test("SRT and WebVTT retain timestamps and multiline text, rejecting partial imports")
    func importSubtitles() throws {
        let srt = "\u{feff}1\r\n00:00:01,050 --> 00:00:02,250\r\nHello\r\n안녕\r\n"
        let cues = try SubtitleImport.parse(srt, webVTT: false)
        #expect(cues.first?.start == 1.05 && cues.first?.end == 2.25)
        #expect(cues.first?.text == "Hello\n안녕")
        let vtt = "WEBVTT\n\nNOTE sample\n\ncue-id\n00:01.050 --> 00:02.250 align:end\nHello\n안녕"
        #expect(try SubtitleImport.parse(vtt, webVTT: true) == cues)
        #expect(throws: CocoaError.self) {
            try SubtitleImport.parse(srt + "\r\n2\r\n00:61:00,000 --> 00:61:01,000\r\nBad", webVTT: false)
        }
    }

    @Test("Opening subtitle files without audio preserves work on failure and creates an editable project") @MainActor
    func opensEditableSubtitles() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("sample.srt")
        let model = ContentViewModel(projectStore: .init(rootURL: folder))
        try "1\n00:00:01,000 --> 00:00:02,000\nText".write(to: url, atomically: true, encoding: .utf8)
        await model.importSubtitles(from: url)
        #expect(model.uiState.isSubtitleEditing && model.hasUnsavedProjectChanges)
        #expect(!model.canPlayImportedAudio)
        model.updateTranscriptionSegmentText(at: 0, text: "Corrected")
        try "Bad".write(to: url, atomically: true, encoding: .utf8)
        await model.importSubtitles(from: url)
        #expect(model.transcriptionState.confirmedSegments.first?.text == "Corrected")
        let project = try #require(model.saveCurrentProject(showMessage: false))
        #expect(project.sourceAudioPath == nil)
        #expect(project.segmentCount == 1)
    }

    @Test("Selecting a cue seeks a fresh player without starting playback") @MainActor
    func seekOnSelection() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000))
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData?[0].initialize(repeating: 0, count: Int(buffer.frameLength))
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        let model = ContentViewModel()
        defer { model.prepareForClose() }
        model.audioState.importedAudioURL = url
        model.transcriptionState.confirmedSegments = [
            .init(start: 0, end: 1, text: "Start"),
            .init(start: 1.25, end: 1.8, text: "Next"),
        ]
        model.selectSubtitle(at: 1)
        #expect(model.uiState.focusedSubtitleSegmentIndex == 1)
        #expect(model.audioPlaybackState.currentPlayerTime == 1.25)
        #expect(model.audioPlayer?.isPlaying == false)
        #expect(model.audioState.totalDuration == 2)

        model.beginSubtitleEditing(at: 0)
        #expect(model.uiState.isSubtitleEditing && model.uiState.focusedSubtitleSegmentIndex == 0)
        #expect(model.audioPlaybackState.currentPlayerTime == 1.25)
        #expect(model.audioPlayer?.isPlaying == false)

        model.toggleSegmentRepeat(at: 0)
        #expect(model.repeatingSegment == (0 ..< 1))
        model.selectSubtitle(at: 1)
        #expect(model.repeatingSegment == (1.25 ..< Double(Float(1.8))))
        #expect(model.uiState.focusedSubtitleSegmentIndex == 1)
        model.toggleSegmentRepeat(at: 1)
        #expect(model.repeatingSegment == nil)
        #expect(model.audioPlayer?.isPlaying == false)
    }

    @Test("An empty cue stays directly editable between grouped turns, without audio") @MainActor
    func editsEmptyCueInPlace() {
        let model = ContentViewModel()
        model.transcriptionState.confirmedSegments = [
            .init(start: 0, end: 1, text: "First"),
            .init(start: 1, end: 2, text: "  "),
            .init(start: 2, end: 3, text: "Last"),
        ]
        let blocks = TranscriptionReadBlock.grouped(
            segments: model.transcriptionState.confirmedSegments, speakerAssignments: []
        )
        #expect(blocks.map(\.id) == [0, 1, 2])
        model.beginSubtitleEditing(at: 1)
        #expect(model.uiState.isSubtitleEditing && model.uiState.focusedSubtitleSegmentIndex == 1)
        model.updateTranscriptionSegmentText(at: 1, text: "수정")
        model.applySubtitleEdits()
        #expect(model.transcriptionState.confirmedSegments.map(\.text) == ["First", "수정", "Last"])
        #expect(!model.uiState.isSubtitleEditing && model.uiState.focusedSubtitleSegmentIndex == 1)
    }

    @Test("Undo restores a deleted Korean correction and then its original word timings") @MainActor
    func composedEditAndDeleteHistory() {
        let model = ContentViewModel()
        let words = [WordTiming(word: "원문", tokens: [1], start: 1, end: 2, probability: 1)]
        let cues: [TranscriptionSegment] = [
            .init(start: 0, end: 1, text: "Keep"),
            .init(start: 1, end: 2, text: "원문", words: words),
        ]
        model.transcriptionState.confirmedSegments = cues
        model.transcriptionState.speakerAssignments = [nil, .init(speakerID: 2)]
        model.transcriptionResult = .init(text: "Keep 원문", segments: cues, language: "ko", timings: .init())
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.subtitleUndoManager = undo
        model.beginSubtitleEditing(at: 1)
        undo.beginUndoGrouping()
        model.updateTranscriptionSegmentText(at: 1, text: "ㅎ")
        undo.endUndoGrouping()
        model.updateTranscriptionSegmentText(at: 1, text: "한", continuingComposition: true)
        #expect(model.transcriptionResult?.segments.last?.text == "한")
        #expect(model.transcriptionResult?.segments.last?.words == nil)
        undo.beginUndoGrouping()
        model.deleteTranscriptionSegment(at: 1)
        undo.endUndoGrouping()
        #expect(model.transcriptionResult?.text == "Keep")
        undo.undo()
        #expect(model.transcriptionResult?.text == "Keep 한")
        #expect(model.speakerAssignment(forSegmentAt: 1)?.speakerID == 2)
        undo.undo()
        #expect(model.transcriptionResult?.segments == cues)
        #expect(model.transcriptionResult?.text == "Keep 원문")
        #expect(model.uiState.focusedSubtitleSegmentIndex == 1)
        undo.redo()
        #expect(model.transcriptionResult?.text == "Keep 한")
        #expect(model.transcriptionResult?.segments.last?.words == nil)
        undo.redo()
        #expect(model.transcriptionResult?.segments.map(\.text) == ["Keep"])
    }

    @Test("At a shared boundary the newer cue wins; overlapping voices resume and silence has no highlight")
    func playheadUsesOriginalIndices() {
        let timeline = PlaybackIndex([
            TranscriptionSegment(start: 2, end: 3, text: "Reply"),
            .init(start: 0, end: 5, text: "Host"),
            .init(start: 3, end: 4, text: "Guest"),
            .init(start: 7, end: 7, text: "Invalid"),
            .init(start: 8, end: 9, text: "End"),
        ])
        #expect(timeline.index(at: 0) == 1)
        #expect(timeline.index(at: 2.2) == 0)
        #expect(timeline.index(at: 3) == 2)
        #expect(timeline.index(at: 4.1) == 1)
        #expect(timeline.index(at: 5) == nil)
        #expect(timeline.index(at: 7) == nil)
        #expect(timeline.index(at: 8.5) == 4)
        #expect(timeline.index(at: 9) == nil)
    }

    @Test("Silence, elapsed time and text length bound paragraphs even without speaker labels")
    func breaksLongMonologues() {
        let cues: [TranscriptionSegment] = [
            .init(start: 0, end: 1, text: "First"),
            .init(start: 3, end: 12, text: "After silence"),
            .init(start: 12, end: 24, text: "After 20 seconds"),
            .init(start: 24, end: 25, text: String(repeating: "가", count: 235)),
        ]
        let blocks = TranscriptionReadBlock.grouped(segments: cues, speakerAssignments: [])
        #expect(blocks.map(\.id) == [0, 1, 2, 3])
        #expect(blocks.map(\.text) == cues.map(\.text))
    }

    @Test("Next and previous review wrap and continue near the corrected issue")
    func reviewNavigation() throws {
        let cues: [TranscriptionSegment] = [
            .init(start: 0, end: 1, text: String(repeating: "a", count: 20)),
            .init(start: 1, end: 3, text: "Fine"),
            .init(start: 3, end: 4, text: String(repeating: "b", count: 22)),
        ]
        let items = SubtitleQualityChecker.check(segments: cues).filter(SubtitleIssueFilter.readingSpeed.matches)
        let first = try #require(items.first)
        let last = try #require(items.last)
        #expect(first.segmentIndex == 0 && last.segmentIndex == 2)
        #expect(CaptionTimeline.adjacentIssue(in: items, selectedID: last.id, focused: 2, step: 1) == first)
        #expect(CaptionTimeline.adjacentIssue(in: items, selectedID: first.id, focused: 0, step: -1) == last)
        #expect(CaptionTimeline.adjacentIssue(in: [last], selectedID: first.id, focused: 0, step: 1) == last)
        #expect(CaptionTimeline.adjacentIssue(in: [], selectedID: first.id, focused: 0, step: 1) == nil)
    }

    @Test("Fixing a filtered cue keeps the review panel open and removes the resolved issue") @MainActor
    func reviewWhileEditing() throws {
        let model = ContentViewModel()
        let cue = TranscriptionSegment(start: 1, end: 2, text: String(repeating: "가", count: 20))
        model.transcriptionState.confirmedSegments = [cue]
        model.transcriptionResult = TranscriptionResult(text: cue.text, segments: [cue], language: "ko", timings: .init())
        model.openSubtitleReview(filter: .readingSpeed)
        model.focusSubtitleIssue(try #require(model.uiState.subtitleQualityIssues.first))
        model.updateTranscriptionSegmentText(at: 0, text: "안녕하세요")
        #expect(model.uiState.isSubtitleEditing)
        #expect(model.uiState.showSubtitleReview && !model.uiState.subtitleReviewIsForExport)
        #expect(model.uiState.subtitleIssueFilter == .readingSpeed)
        #expect(model.uiState.subtitleQualityIssues.isEmpty)
    }

    @Test("Literal dictionary prioritizes longer names, never cascades and supports one-step Undo") @MainActor
    func correctsNames() {
        let model = ContentViewModel()
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.subtitleUndoManager = undo
        let dictionary = CaptionDictionary(["캡션": "자막", "캡션 메이트": "CaptionMate", "CaptionMate": "CM", "C++": "$1"])
        let original: [TranscriptionSegment] = [
            .init(start: 1, end: 3, text: "캡션 메이트, 캡션"),
            .init(start: 3, end: 4, text: "C++ CaptionMate"),
        ]
        model.transcriptionState.confirmedSegments = original
        model.transcriptionState.speakerAssignments = [nil, .init(speakerID: 2)]
        undo.beginUndoGrouping()
        model.applyDictionary(dictionary)
        undo.endUndoGrouping()
        #expect(model.transcriptionState.confirmedSegments.map(\.text) == ["CaptionMate, 자막", "$1 CM"])
        #expect(model.speakerAssignment(forSegmentAt: 1)?.speakerID == 2)
        undo.undo()
        #expect(model.transcriptionState.confirmedSegments == original)
        undo.redo()
        #expect(model.transcriptionState.confirmedSegments.first?.text == "CaptionMate, 자막")
    }
}

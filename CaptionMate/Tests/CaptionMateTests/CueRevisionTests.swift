// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

@testable import CaptionMate
import AVFoundation
import CaptionMateKit
import Foundation
import Testing

/// A deterministic pulse reader. The middle second alone is positive; reading a neighbor fails.
private final class PulseReader: TranscriptionEngine {
    let isMultilingual = false
    let supportsTranslation = false
    let tokenLimit: Int? = nil
    private var closed = false

    func unload() async { closed = true }

    func transcribe(_ request: RecognitionRequest, progress: Progress,
                    preview: @escaping PreviewHandler) async throws -> Transcript {
        guard !closed, case let .clip(samples) = request.input,
              samples.count == 16_000, request.duration == 1,
              samples.allSatisfy({ $0 > 0 }) else { throw CocoaError(.fileReadCorruptFile) }
        let word = CaptionWord(word: "Local", tokens: [9], start: 0.1, end: 0.9, probability: 1)
        let segment = CaptionSegment(start: 0.1, end: 0.9, text: " Local", words: [word])
        return Transcript(text: segment.text, segments: [segment], language: "en")
    }
}

@Suite(.serialized) @MainActor
struct CueRevisionTests {
    private func withSelection(_ test: (ContentViewModel) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("voice.wav")
        do {
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
            let file = try AVAudioFile(forWriting: source, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
            buffer.frameLength = 48_000
            let samples = try #require(buffer.floatChannelData?[0])
            samples.initialize(repeating: -0.1, count: 48_000)
            for i in 16_000 ..< 32_000 { samples[i] = i.isMultiple(of: 2) ? 0.1 : 0.2 }
            try file.write(from: buffer)
        }
        let model = ContentViewModel(projectStore: .init(rootURL: directory), speakerModelRootURL: nil) { _, _ in
            PulseReader()
        }
        let task = model.selectedTask
        defer { model.prepareForClose(); model.selectedTask = task }
        model.modelManagementState.localModels = ["pulse"]
        model.modelManagementState.localModelPath = directory.path
        model.loadModel("pulse")
        await model.waitForModelLoadForTesting()
        model.audioState.importedAudioURL = source
        model.audioState.totalDuration = 3
        let cues = [
            CaptionSegment(id: 4, start: 0, end: 1, text: "Before"),
            CaptionSegment(id: 8, start: 1, end: 2, text: "Mine", tokens: [5], words: [
                .init(word: "Mine", tokens: [5], start: 1, end: 2, probability: 1),
            ]),
            CaptionSegment(id: 12, start: 2, end: 3, text: "After"),
        ]
        model.transcriptionResult = Transcript(text: "Before Mine After", segments: cues, language: "en")
        model.transcriptionState.confirmedSegments = cues
        model.setSpeakerAssignment(at: 1, speakerID: 2)
        model.beginSubtitleEditing(at: 1)
        try await test(model)
    }

    @Test("Only the selected samples reach the engine. Confirm once, preserve the document, then undo.")
    func compareAndUndo() async throws {
        try await withSelection { model in
            let undo = UndoManager()
            undo.groupsByEvent = false
            model.subtitleUndoManager = undo
            let original = try #require(model.transcriptionResult)
            let job = try #require(model.retranscribeCue(at: 1))
            #expect(!model.canChangeModel && !model.canImportFiles && !model.canExportTranscription)
            #expect(model.retranscribeCue(at: 2) == nil)
            await job.value
            #expect(model.transcriptionState.confirmedSegments == original.segments)
            let draft = try #require(model.cueRevision)
            undo.beginUndoGrouping()
            #expect(model.applyCueRevision(draft))
            undo.endUndoGrouping()
            #expect(!model.applyCueRevision(draft))
            #expect(model.transcriptionResult?.text == "Before Local After")
            #expect(model.transcriptionResult?.documentID == original.documentID)
            let edited = model.transcriptionState.confirmedSegments
            #expect(edited[0] == original.segments[0] && edited[2] == original.segments[2])
            #expect(edited[1].id == 8 && edited[1].start == 1 && edited[1].end == 2)
            #expect(edited[1].words?.first?.start == 1.1 && edited[1].words?.first?.end == 1.9)
            #expect(model.speakerAssignment(forSegmentAt: 1)?.speakerID == 2)
            undo.undo()
            #expect(model.transcriptionResult?.segments == original.segments)
            #expect(model.transcriptionResult?.text == original.text)
        }
    }

    @Test("Dismissal, cancellation, intervening edits and reopened documents all invalidate a suggestion")
    func staleReview() async throws {
        try await withSelection { model in
            let job = try #require(model.retranscribeCue(at: 1))
            model.cancelCueRevision()
            #expect(!model.canChangeModel)
            await job.value
            #expect(model.canChangeModel && model.cueRevision == nil)
            #expect(model.transcriptionResult?.text == "Before Mine After")
            let next = try #require(model.retranscribeCue(at: 1))
            await next.value
            let draft = try #require(model.cueRevision)
            model.updateTranscriptionSegmentText(at: 1, text: "Manual")
            #expect(!model.applyCueRevision(draft))
            #expect(model.transcriptionState.confirmedSegments[1].text == "Manual")
            model.cancelCueRevision()
            let last = try #require(model.retranscribeCue(at: 1))
            await last.value
            let pending = try #require(model.cueRevision)
            model.transcriptionResult = Transcript(text: "", segments: model.transcriptionState.confirmedSegments, language: "en")
            #expect(!model.applyCueRevision(pending))
            #expect(model.transcriptionState.confirmedSegments[1].text == "Manual")
            model.cancelCueRevision()
            let failure = try #require(model.retranscribeCue(at: 0))
            await failure.value
            #expect(model.cueRevision?.outcome == .failed)
            #expect(model.transcriptionState.confirmedSegments[0].text == "Before")
        }
    }
}

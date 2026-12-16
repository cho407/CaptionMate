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
import AVFoundation
import Foundation
import Testing
import CaptionMateKit
import WhisperKit

/// Use the normal file, cancellation, diarization and project paths without loading a model.
@MainActor
private final class SyntheticBatchModel: ContentViewModel {
    var analyzeSpeakers = false
    override var enableSpeakerDiarization: Bool {
        get { analyzeSpeakers }
        set { analyzeSpeakers = newValue }
    }

    var attempts: [Int] = []
    var decode: (Int) throws -> String? = { "Cue \($0)" }

    override func recognizeFile(path: String) async throws -> Transcript? {
        let index = try #require(currentBatchIndex)
        attempts.append(index)
        guard let text = try decode(index) else { return nil }
        let word = CaptionWord(word: text, tokens: [index], start: 0, end: 0.1, probability: 1)
        let segments = text.isEmpty ? [] : [CaptionSegment(start: 0, end: 0.1, text: text, words: [word])]
        return Transcript(text: text, segments: segments, language: "en", timings: TranscriptTimings())
    }
}

/// A second input implementation: use the same document pipeline with authored subtitle timings.
private final class SubtitleFileSession: TranscriptionEngine {
    let isMultilingual = true
    let supportsTranslation = false
    var tokenLimit: Int? { nil }
    private var isClosed = false

    func transcribe(_ request: RecognitionRequest, progress: Progress,
                    preview: @escaping PreviewHandler) async throws -> Transcript {
        guard case let .file(path, _) = request.input else { throw CocoaError(.fileReadUnsupportedScheme) }
        let url = URL(fileURLWithPath: path)
        guard !isClosed else { throw CocoaError(.fileReadUnknown) }
        let cues = try SubtitleImport.read(url)
        progress.totalUnitCount = Int64(cues.count)
        progress.completedUnitCount = progress.totalUnitCount
        return Transcript(text: cues.map(\.text).joined(separator: " "), segments: cues, language: request.language ?? "und")
    }

    func unload() async { isClosed = true }
}

@MainActor
@Suite(.serialized)
struct BatchTests {
    @Test("Legacy decoder exports and native snapshots round-trip token scores and word times", arguments: [nil, Float(1.25)])
    func decoderCompatibility(seek: Float?) throws {
        let cue = TranscriptionSegment(
            id: 9, seek: 16_000, start: 1, end: 3, text: "안녕", tokens: [4, 5], tokenLogProbs: [[4: -0.1], [5: -0.2]],
            temperature: 0.4, avgLogprob: -0.15, compressionRatio: 1.7, noSpeechProb: 0.03,
            words: [.init(word: "안녕", tokens: [4, 5], start: 1.2, end: 2.8, probability: 0.8)]
        )
        let sdk = TranscriptionResult(text: cue.text, segments: [cue], language: "ko",
                                      timings: .init(decodingTimestampAlignment: 0.5, totalDecodingFallbacks: 3), seekTime: seek)
        let copy = WhisperEngine.snapshot(sdk)
        let old = try JSONEncoder().encode(sdk)
        let new = try JSONEncoder().encode(copy)
        let restored = try JSONDecoder().decode(Transcript.self, from: old)
        let legacy = try JSONDecoder().decode(TranscriptionResult.self, from: new)
        #expect(legacy.segments == [cue])
        #expect(legacy.timings.decodingWordTimestamps == 0.5)
        #expect(legacy.timings.totalDecodingFallbacks == 3)
        #expect(legacy.seekTime == seek)
        #expect(restored.documentID != copy.documentID)
        #expect(restored.segments == copy.segments)
        sdk.segments = []
        #expect(copy.segments.first?.words?.first?.tokens == [4, 5])
        let previous = try #require(JSONSerialization.jsonObject(with: old) as? NSDictionary)
        let current = try #require(JSONSerialization.jsonObject(with: new) as? NSDictionary)
        #expect(previous == current)
    }

    @Test("A file-backed replacement can be unloaded before editing and cannot apply a prior translation")
    func switchEngineAndEdit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("captions.srt")
        try "1\n00:00:01,200 --> 00:00:02,800\n안녕\n".write(to: source, atomically: true, encoding: .utf8)
        let model = ContentViewModel(projectStore: .init(rootURL: root), speakerModelRootURL: nil) { _, _ in
            SubtitleFileSession()
        }
        let task = model.selectedTask
        defer { model.prepareForClose(); model.selectedTask = task }
        model.modelManagementState.localModels = ["subtitle-import"]
        model.modelManagementState.localModelPath = root.path
        model.loadModel("subtitle-import")
        await model.waitForModelLoadForTesting()
        try await model.transcribeCurrentFile(path: source.path)
        let first = try #require(model.transcriptionResult)
        var pending = BilingualDraft(document: first, original: first.segments)
        try pending.add("Hello", at: 0)
        try await model.transcribeCurrentFile(path: source.path)
        await model.releaseModel()
        #expect(model.engine == nil)
        #expect(!model.applyTranslation(pending))
        model.updateTranscriptionSegmentText(at: 0, text: "안녕하세요")
        model.applySubtitleEdits()
        #expect(model.transcriptionResult?.text == "안녕하세요")
        #expect(model.transcriptionResult?.segments.first?.start == 1.2)
        #expect(first.segments.first?.text == "안녕")
    }

    @Test("Multiple captions in one recognition window cannot reuse the next window's IDs")
    func distinctIDsAfterMerge() {
        func window(at offset: Float) -> TranscriptionResult {
            let cues = [
                TranscriptionSegment(id: 0, start: offset, end: offset + 1, text: "First"),
                TranscriptionSegment(id: 1, start: offset + 1, end: offset + 2, text: "Second"),
            ]
            return TranscriptionResult(text: "First Second", segments: cues, language: "en", timings: .init())
        }
        let result = TranscriptionUtilities.mergeTranscriptionResults([window(at: 0), window(at: 30)])
        WhisperTranscriptionService.trimPadding(in: result, sampleCount: 33 * WhisperKit.sampleRate)
        #expect(result.segments.map(\.id) == [0, 1, 2, 3])
        #expect(result.segments.map(\.start) == [0, 1, 30, 31])
    }

    @Test("Clip decoder padding before diarization or saving; keep text, not invented word times")
    func boundedTranscription() throws {
        let words = [
            WordTiming(word: "one", tokens: [1], start: 59, end: 59.4, probability: 1),
            WordTiming(word: " two", tokens: [2], start: 59.4, end: 60.04, probability: 1),
            WordTiming(word: " three", tokens: [3], start: 60.04, end: 60.62, probability: 1),
        ]
        let original = [
            TranscriptionSegment(start: 59, end: 60.62, text: "one two three", words: words),
            TranscriptionSegment(start: 60, end: 60.8, text: "padding"),
        ]
        let result = TranscriptionResult(text: "one two three padding", segments: original,
                                         language: "en", timings: .init())
        WhisperTranscriptionService.trimPadding(in: result, sampleCount: 960_000)
        #expect(result.text == "one two three")
        #expect(result.segments.count == 1)
        let last = try #require(result.segments.last)
        #expect(last.end == 60)
        #expect(last.text == "one two three")
        #expect(last.words?.map(\.word) == ["one", " two"])
        #expect(last.words?.last?.end == 60)
        #expect(original[0].end == 60.62)
    }

    @Test("Word alignment stays inside its caption or falls back to intact caption text")
    func boundedWords() throws {
        let words = [
            WordTiming(word: "One", tokens: [1], start: 119.8, end: 120.45, probability: 0.95),
            WordTiming(word: " two", tokens: [2], start: 120.4, end: 121.2, probability: 0.8)
        ]
        let first = TranscriptionSegment(start: 120, end: 121, text: "One two", words: words)
        let last = TranscriptionSegment(start: 122, end: 123, text: "End", words: [
            WordTiming(word: "End", tokens: [3], start: 122, end: 122, probability: 0.94)
        ])
        let result = TranscriptionResult(text: "One two End", segments: [first, last], language: "en", timings: .init())
        WhisperTranscriptionService.trimPadding(in: result, sampleCount: 125 * WhisperKit.sampleRate)
        let aligned = try #require(result.segments.first?.words)
        #expect(aligned.map(\.start) == [120, 120.45])
        #expect(aligned.map(\.end) == [120.45, 121])
        #expect(aligned.map(\.tokens) == [[1], [2]])
        #expect(result.segments.last?.words == nil)
        #expect(result.segments.last?.text == "End")
    }

    @Test("Translation presets omit English-only and OpenAI Turbo, not full-depth Argmax variants")
    func compatibleModels() {
        let turbo = "openai_whisper-large-v3-v20240930_626MB"
        let full = "openai_whisper-large-v3"
        let available = [turbo, full, "openai_whisper-base.en", "openai_whisper-small"]
        let translation = ModelCatalogService.qualityChoices(available: available, recommended: turbo, translating: true)
        #expect(translation.map(\.model) == ["openai_whisper-small", full])
        #expect(ModelCatalogService.supportsTranslation("openai_whisper-large-v3_turbo"))
        let recognition = ModelCatalogService.qualityChoices(available: available, recommended: turbo, translating: false)
        #expect(recognition.map(\.model) == [turbo, full])
        let state = ContentViewModel().modelManagementState
        state.modelSizes[turbo] = 632_000_000
        let size = ByteCountFormatter.string(fromByteCount: 632_000_000, countStyle: .file)
        #expect(state.downloadSummary(for: turbo) == "Whisper Large v3 Turbo · \(size)")
        #expect(!state.downloadSummary(for: "openai_whisper-large-v3_turbo_954MB").contains("Large v3 Turbo"))
    }

    @Test("Changing export granularity never changes the next recognition pass")
    func wordExportIsIndependent() {
        let model = ContentViewModel()
        let old = (model.collectWordTimings, model.enableWordTimestamp, model.enableSpeakerDiarization)
        defer {
            model.collectWordTimings = old.0
            model.enableWordTimestamp = old.1
            model.enableSpeakerDiarization = old.2
        }
        model.collectWordTimings = false
        model.enableSpeakerDiarization = false
        model.enableWordTimestamp = true
        #expect(!model.needsWordAlignment)
        model.enableWordTimestamp = false
        model.enableSpeakerDiarization = true
        #expect(model.needsWordAlignment)
    }

    private func withQueue(
        analyze: SpeakerAnalyzer? = nil,
        _ body: (SyntheticBatchModel, CaptionMateProjectStore, [URL]) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CaptionMateProjectStore(rootURL: root.appendingPathComponent("Projects"))
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600))
        buffer.frameLength = buffer.frameCapacity
        let channel = try #require(buffer.floatChannelData?[0])
        channel.initialize(repeating: 0.125, count: Int(buffer.frameLength))
        let urls = try (0 ..< 3).map { index in
            let folder = root.appendingPathComponent(String(index), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("Take.wav")
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            return url
        }
        let model = SyntheticBatchModel(projectStore: store, speakerAnalyzer: analyze, audioImportPreparer: { url, _ in
            let local = root.appendingPathComponent(UUID().uuidString + ".wav")
            try FileManager.default.copyItem(at: url, to: local)
            return .init(localURL: local, sourceURL: url, sourceBookmarkData: Data(url.path.utf8),
                         displayName: "Take", sidecar: nil, sidecarURL: nil, sidecarRestoreError: nil)
        }, speakerModelRootURL: root)
        defer { model.prepareForClose(); model.resetState() }
        model.modelManagementState.modelState = .loaded
        model.modelManagementState.speakerDiarizationModelState = .downloaded
        model.analyzeSpeakers = analyze != nil
        model.setBatchQueue(urls, needsSecurityScopedAccess: false)
        await model.loadBatchItem(at: 0, confirmingChanges: false)
        try await body(model, store, urls)
    }

    @Test("A single silent file stays ready to retry without opening an empty editor", arguments: ["", " \n\t"])
    func silentFileRetry(_ empty: String) async throws {
        try await withQueue { model, _, _ in
            let audio = try #require(model.audioState.importedAudioURL)
            model.decode = { _ in empty }
            model.transcribeFile(path: audio.path)
            model.uiState.isTranscribingView = true
            let task = try #require(model.transcriptionTaskForTesting)
            await task.value
            #expect(!model.uiState.isTranscribingView)
            #expect(model.uiState.userMessage?.kind == .warning)
            #expect(model.audioState.importedAudioURL == audio)
            #expect(!model.isTranscriptionBusy)
            #expect(model.transcriptionResult == nil)
            #expect(!model.canExportTranscription)
            model.decode = { _ in "Recovered" }
            model.transcribeFile(path: audio.path)
            let retry = try #require(model.transcriptionTaskForTesting)
            await retry.value
            #expect(model.transcriptionResult?.text == "Recovered")
            #expect(model.canExportTranscription)
        }
    }

    @Test("Only an explicit start processes the remaining files and each same-name take is saved separately")
    func savesInOrderWithSpeakerMetadata() async throws {
        try await withQueue(analyze: { _, _, _ in
            [.init(speakerID: 2, start: 0, end: 0.1)]
        }) { model, store, urls in
            #expect(model.attempts.isEmpty)
            model.transcriptionState.confirmedSegments = [.init(start: 0, end: 1, text: "Original edit")]
            #expect(model.startBatchTranscription() == nil)
            let original = try #require(model.saveCurrentProject(showMessage: false))
            #expect(model.startBatchTranscription() == nil)
            await model.loadBatchItem(at: 1, confirmingChanges: false)
            #expect(model.attempts.isEmpty)
            model.decode = { index in
                // The previous project's JSON must already be readable before this decode.
                let previous = try store.listSummaries().first { $0.sourceAudioPath == urls[index - 1].path }
                let saved = try store.load(id: #require(previous).id)
                #expect(saved.sidecar.segments.first?.text == (index == 1 ? "Original edit" : "Cue 1"))
                return "Cue \(index)"
            }
            let worker = try #require(model.startBatchTranscription())
            #expect(!model.canChangeModel)
            #expect(model.startBatchTranscription() == nil)
            await worker.value

            #expect(model.attempts == [1, 2])
            #expect(model.batchProgress?.saved == 2)
            #expect(model.canChangeModel)
            let summaries = try store.listSummaries()
            #expect(Set(summaries.map(\.id)).count == 3)
            #expect(try store.load(id: original.id).sidecar.segments.first?.text == "Original edit")
            for index in 1 ... 2 {
                let summary = try #require(summaries.first { $0.sourceAudioPath == urls[index].path })
                let project = try store.load(id: summary.id)
                #expect(project.sourceAudioBookmarkData == Data(urls[index].path.utf8))
                #expect(project.sidecar.segments.first?.words?.first?.word == "Cue \(index)")
                #expect(project.sidecar.segments.first?.speakerID == 2)
                #expect(project.sidecar.speakerAnalysis?.timeline.first?.speakerID == 2)
            }
        }
    }

    enum Interruption: CaseIterable {
        case missingFile, decodingError, missingResult, empty, whitespace, cancel, replaceQueue
    }

    @Test("Interruption never advances to the third file or discards the saved first project",
          arguments: Interruption.allCases)
    func stopsAtInterruptedItem(_ interruption: Interruption) async throws {
        try await withQueue { model, store, urls in
            if interruption == .missingFile { try FileManager.default.removeItem(at: urls[1]) }
            model.decode = { [weak model] index in
                if index == 0 { return "First" }
                switch interruption {
                case .missingFile: return "Wrong input"
                case .decodingError: throw CocoaError(.fileReadCorruptFile)
                case .missingResult: return nil
                case .empty: return ""
                case .whitespace: return " \n\t"
                case .cancel: model?.cancelTranscription()
                case .replaceQueue: model?.setBatchQueue([urls[2], urls[0]], needsSecurityScopedAccess: false)
                }
                return "Late result"
            }
            let worker = try #require(model.startBatchTranscription())
            await worker.value
            #expect(model.attempts == (interruption == .missingFile ? [0] : [0, 1]))
            #expect(!model.isBatchTranscribing)
            #expect(!model.isTranscriptionBusy)
            let projects = try store.listSummaries()
            #expect(projects.map(\.sourceAudioPath) == [urls[0].path])
            let project = try store.load(id: #require(projects.first).id)
            #expect(project.sidecar.segments.first?.text == "First")
            if interruption == .replaceQueue {
                #expect(model.batchProgress == nil)
                #expect(model.batchQueue.first?.url == urls[2])
            } else {
                #expect(model.batchProgress?.saved == 1)
                #expect(model.batchProgress?.isComplete == false)
                #expect(model.currentBatchIndex == (interruption == .missingFile ? 0 : 1))
            }
            if interruption != .missingFile { #expect(model.transcriptionResult == nil) }
        }
    }

    @Test("Failed project writes leave the first transcript open and retryable")
    func saveFailureKeepsUnsavedResult() async throws {
        try await withQueue { model, store, urls in
            try Data("occupied".utf8).write(to: store.rootURL)
            let worker = try #require(model.startBatchTranscription())
            await worker.value
            #expect(model.batchProgress?.saved == 0)
            #expect(model.attempts == [0])
            #expect(model.audioState.sourceAudioURL == urls[0])
            #expect(model.hasUnsavedProjectChanges)
            #expect(model.uiState.userMessage?.title == "Project Save Failed")
            #expect(model.startBatchTranscription() == nil)
            try FileManager.default.removeItem(at: store.rootURL)
            let saved = try #require(model.saveCurrentProject(showMessage: false))
            #expect(try store.load(id: saved.id).sidecar.segments.first?.text == "Cue 0")
        }
    }

    @Test("A failed speaker pass does not silently save incomplete labels or replace the transcript")
    func speakerFailureStopsForReview() async throws {
        try await withQueue(analyze: { _, _, _ in throw CocoaError(.fileReadCorruptFile) }) { model, store, _ in
            let worker = try #require(model.startBatchTranscription())
            await worker.value
            #expect(model.attempts == [0])
            #expect(model.transcriptionState.confirmedSegments.first?.text == "Cue 0")
            #expect(model.hasUnsavedProjectChanges)
            #expect(try store.listSummaries().isEmpty)
        }
    }

    @Test("A manual save during speaker analysis survives both completion and cancellation", arguments: [false, true])
    func manualSaveDuringAnalysis(cancel: Bool) async throws {
        @MainActor final class Session {
            weak var model: SyntheticBatchModel?
        }
        let session = Session()
        try await withQueue(analyze: { _, _, _ in
            try await MainActor.run {
                let model = try #require(session.model)
                _ = try #require(model.saveCurrentProject(showMessage: false))
                if cancel {
                    model.updateTranscriptionSegmentText(at: 0, text: "Keep this edit")
                    model.cancelSpeakerDiarization()
                }
            }
            return [.init(speakerID: 0, start: 0, end: 0.1)]
        }) { model, store, _ in
            session.model = model
            let worker = try #require(model.startBatchTranscription())
            await worker.value
            let active = try #require(model.projectLibraryState.activeProjectID)
            let manual = try store.load(id: active)
            #expect(manual.sidecar.segments.first?.text == "Cue 0")
            #expect(manual.sidecar.speakerAnalysis == nil)
            #expect(model.transcriptionState.confirmedSegments.first?.text == (cancel ? "Keep this edit" : "Cue 0"))
            #expect(model.hasUnsavedProjectChanges)
            #expect(model.attempts == [0])
            #expect(model.batchProgress?.isCancelled == cancel)
            #expect(model.canChangeModel)
        }
    }
}

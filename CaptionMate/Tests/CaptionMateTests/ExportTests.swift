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
import Foundation
import Testing
import UniformTypeIdentifiers

struct ExportTests {
    private func request(
        _ segments: [CaptionSegment], format: SubtitleFileType = .srt,
        preset: SubtitleExportPreset = .general, words: Bool = false, speaker: String? = nil
    ) -> SubtitleExportRequest {
        SubtitleExportRequest(
            segments: segments, assignments: [.init(speakerID: 0)],
            speakerNames: speaker.map { [0: $0] } ?? [:],
            documentIssues: SubtitleQualityChecker.check(segments: segments),
            format: format, preset: preset, includeLabels: speaker != nil, wordOutput: words
        )
    }

    private func write(_ plan: SubtitleExportPlan, frameRate: Double) throws -> String {
        let result = Transcript(
            text: plan.segments.map(\.text).joined(separator: " "), segments: plan.segments,
            language: "en", timings: .init()
        )
        return try write(result, format: plan.request.format, frameRate: frameRate)
    }

    private func write(_ result: Transcript, format: SubtitleFileType, frameRate: Double = 30) throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("회의 100%20.v2").appendingPathExtension(format.rawValue)
        switch ExportService.write(result, to: file, fileType: format, frameRate: frameRate) {
        case let .success(path):
            #expect(path == file.absoluteString)
            #expect(ExportService.outputURL(for: path).path == file.path)
            return try String(contentsOf: file, encoding: .utf8)
        case let .failure(error): throw error
        case .cancelled: throw CancellationError()
        }
    }

    @Test("Subtitle files round-trip raw cue text and millisecond word clocks across the hour",
          arguments: [SubtitleFileType.srt, .vtt])
    func roundTripSubtitles(format: SubtitleFileType) throws {
        let line = "<i>A&B</i>\n두 번째 줄"
        let segments = [
            CaptionSegment(start: 1.002, end: 2.875, text: line, words: []),
            CaptionSegment(start: 3599, end: 3601, text: "Two words", words: [
                .init(word: " Two", tokens: [1], start: 3599.5, end: 3600.125, probability: 1),
                .init(word: "words", tokens: [2], start: 3600.25, end: 3600.875, probability: 1),
            ]),
        ]
        let result = Transcript(text: line + " Two words", segments: segments, language: "en", timings: .init())
        let file = try write(result, format: format)
        // A binary Float just below 1.002 must not lose another millisecond on each edit.
        if format == .srt {
            #expect(file == "1\n00:00:01,002 --> 00:00:02,875\n\(line)\n\n" +
                "2\n00:59:59,500 --> 01:00:00,125\n Two\n\n" +
                "3\n01:00:00,250 --> 01:00:00,875\nwords\n\n")
        } else {
            #expect(file == "WEBVTT\n\n00:01.002 --> 00:02.875\n\(line)\n\n" +
                "59:59.500 --> 01:00:00.125\n Two\n\n" +
                "01:00:00.250 --> 01:00:00.875\nwords\n\n")
        }
        let cues = try SubtitleImport.parse(file, webVTT: format == .vtt)
        #expect(cues.map(\.text) == [line, " Two", "words"])
        #expect(cues.map(\.start) == [1.002, 3599.5, 3600.25])
        #expect(cues.map(\.end) == [2.875, 3600.125, 3600.875])
    }

    @Test("JSON retains legacy keys, nullable seek time, decoding statistics and word evidence")
    func roundTripJSON() throws {
        let text = "한글 \"A/B\" &\n<test>"
        var timings = TranscriptTimings()
        timings.decodingWordTimestamps = 0.75
        timings.totalKVUpdateRuns = 12
        let segment = CaptionSegment(
            id: 5, seek: 125, start: 1.25, end: 3.5, text: text, tokens: [7],
            tokenLogProbs: [[7: -0.25, 10: -0.5]], temperature: 0.2, avgLogprob: -0.25,
            compressionRatio: 1.5, noSpeechProb: 0.1,
            words: [.init(word: text, tokens: [7], start: 1.5, end: 3.25, probability: 0.875)]
        )
        for seekTime in [nil, Float(1.25)] {
            let result = Transcript(text: text, segments: [segment], language: "ko", timings: timings, seekTime: seekTime)
            let file = try write(result, format: .json)
            let data = Data(file.utf8)
            let raw = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(Set(raw.keys) == ["text", "segments", "language", "timings", "seekTime"])
            if seekTime == nil { #expect(raw["seekTime"] is NSNull) }
            let decoded = try JSONDecoder().decode(Transcript.self, from: data)
            #expect(decoded.text == text)
            #expect(decoded.language == "ko")
            #expect(decoded.seekTime == seekTime)
            #expect(decoded.timings.decodingWordTimestamps == 0.75)
            #expect(decoded.timings.totalKVUpdateRuns == 12)
            #expect(decoded.segments == [segment])
            #expect(try write(decoded, format: .json) == file)
        }
    }

    @Test("A cancelled export leaves a previously saved document intact")
    func cancelledExportPreservesDestination() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Interview.srt")
        try "Original".write(to: file, atomically: true, encoding: .utf8)
        let result = Transcript(
            text: "Edited", segments: [.init(start: 0, end: 1, text: "Edited")], language: "en", timings: .init()
        )
        let outcome = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return ExportService.write(result, to: file, fileType: .srt, frameRate: 30)
        }.value
        guard case .cancelled = outcome else {
            Issue.record("Cancellation must not report success or a write error.")
            return
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "Original")
    }

    @Test("Changing formats replaces only the export extension and preserves dotted file names")
    func savePanelNames() {
        let name = "회의 100%20.v2"
        let srt = ExportService.fileName(name, for: .srt)
        #expect(srt == "\(name).srt")
        #expect(ExportService.fileName(srt, for: .fcpxml) == "\(name).fcpxml")
        #expect(ExportService.fileName("\(name).VTT", for: .txt) == "\(name).txt")
        #expect(ExportService.fileName(srt, for: .srt) == srt)
        #expect(SubtitleFileType.fcpxml.utType.preferredFilenameExtension == "fcpxml")
    }

    @Test("A mismatched save URL cannot overwrite a sibling that wasn't confirmed")
    func rejectsDifferentWriterDestination() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let existing = root.appendingPathComponent("Interview.srt")
        try "Original".write(to: existing, atomically: true, encoding: .utf8)
        let result = Transcript(
            text: "Edited", segments: [.init(start: 0, end: 2, text: "Edited")], language: "en", timings: .init()
        )
        let selected = root.appendingPathComponent("Interview.txt")
        guard case .failure = ExportService.write(result, to: selected, fileType: .srt, frameRate: 30) else {
            Issue.record("The selected URL must match the writer's destination.")
            return
        }
        #expect(try String(contentsOf: existing, encoding: .utf8) == "Original")
        #expect(!FileManager.default.fileExists(atPath: selected.path))
    }

    @Test("A restored YouTube preset keeps its key and custom rate until another layout is selected")
    func restoredPresetAndFrameRateDraft() {
        var options = SubtitleExportOptions(
            format: .fcpxml, preset: .youtube, frameRate: 25, includeLabels: true,
            wordOutput: false, revealInFinder: false
        )
        #expect(options.visiblePreset == .general)
        #expect(!SubtitleExportOptions.visiblePresets.contains(.youtube))
        options.visiblePreset = .general
        #expect(options.preset == .youtube)
        #expect(options.frameRate == 25)

        let locale = Locale(identifier: "de_DE")
        options.editFrameRate("23,976", locale: locale)
        #expect(options.frameRateIsValid)
        #expect(options.frameRate == 23.976)
        for text in ["", "0", "241", "29,", "23,9765", "29.97"] {
            options.editFrameRate(text, locale: locale)
            #expect(!options.frameRateIsValid)
            #expect(options.frameRate == 23.976)
        }
        options.visiblePreset = .shorts
        #expect(options.frameRateIsValid)
        #expect(options.preset == .shorts)
        #expect(options.frameRate == 30)
        options.openInFinalCut = true
        options.editFrameRate("0", locale: locale)
        options.chooseFormat(.srt)
        #expect(!options.openInFinalCut)
        #expect(options.frameRateIsValid)
    }

    @Test("Word output requires usable timing, not just stale text, and labels require a real assignment")
    func availableExportControls() async throws {
        let word = CaptionWord(word: "There", tokens: [0], start: 1, end: 2, probability: 1)
        let segments = [
            CaptionSegment(start: 0, end: 1, text: " "),
            CaptionSegment(start: 1, end: 2, text: "There", words: [word]),
        ]
        let prepared = await request(segments, speaker: "Host").prepare()
        let plan = try #require(prepared)
        #expect(plan.hasWordTimings)
        #expect(!plan.hasAssignedSpeakers)
        #expect(plan.segments[0].words == nil)
        #expect(plan.cues[0].text == "There")
        let changed = [CaptionSegment(start: 1, end: 2, text: "Edited", words: [word])]
        let afterEdit = await request(changed, speaker: "Host").prepare()
        #expect(afterEdit?.hasWordTimings == false)
        #expect(afterEdit?.hasAssignedSpeakers == true)
    }

    @Test("Warnings do not interrupt full-document export, and cancelling drops the draft") @MainActor
    func exportCurrentEditsWithoutPreflight() async {
        let viewModel = ContentViewModel()
        let first = CaptionSegment(start: 0, end: 0.2, text: "First")
        let last = CaptionSegment(start: 1, end: 3, text: "Corrected")
        viewModel.transcriptionResult = .init(text: "Old", segments: [first], language: "en", timings: .init())
        viewModel.transcriptionState.confirmedSegments = [first, last]
        viewModel.uiState.focusedSubtitleSegmentIndex = 1
        viewModel.refreshSubtitleQualityIssues()
        let stored = viewModel.exportOptions
        var draft = stored
        draft.chooseFormat(.srt)
        draft.visiblePreset = stored.preset == .shorts ? .general : .shorts
        draft.includeLabels.toggle()
        draft.wordOutput.toggle()
        viewModel.exportOptions = draft
        #expect(viewModel.selectedExportPreset == stored.preset)
        #expect(viewModel.includeSpeakerLabelsInExport == stored.includeLabels)
        #expect(viewModel.enableWordTimestamp == stored.wordOutput)

        let message = viewModel.uiState.userMessage
        var exported: [String] = []
        await viewModel.exportTranscription { output, _, _ in
            exported = output.segments.map(\.text)
            return .cancelled
        }
        #expect(exported == ["First", "Corrected"])
        #expect(!viewModel.uiState.showSubtitleReview)
        #expect(viewModel.uiState.userMessage == message)
        #expect(!viewModel.isExporting)
        #expect(viewModel.transcriptionState.confirmedSegments == [first, last])
        #expect(viewModel.exportOptions.preset == viewModel.selectedExportPreset)
        #expect(viewModel.exportOptions.includeLabels == viewModel.includeSpeakerLabelsInExport)
        #expect(viewModel.exportOptions.wordOutput == viewModel.enableWordTimestamp)
    }

    @Test("Save writes the draft settings to recovery while retaining the original words") @MainActor
    func recoveryMatchesSaveDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Interview.fcpxml")
        let viewModel = ContentViewModel()
        let words = [CaptionWord(word: "Edited", tokens: [0], start: 0, end: 1, probability: 1)]
        let segments = [CaptionSegment(start: 0, end: 1, text: "Edited", words: words)]
        viewModel.transcriptionResult = .init(text: "Edited", segments: segments, language: "en", timings: .init())
        viewModel.transcriptionState.confirmedSegments = segments
        viewModel.exportOptions = SubtitleExportOptions(
            format: .fcpxml, preset: .youtube, frameRate: 23.976, includeLabels: false,
            wordOutput: false, revealInFinder: false
        )
        await viewModel.exportTranscription { output, _, rate in
            #expect(output.segments.first?.words == nil)
            return ExportService.write(output, to: file, fileType: .fcpxml, frameRate: rate)
        }
        let recovered = try #require(try CaptionMateSidecarService.readIfPresent(nextToMediaURL: file))
        #expect(recovered.segments.first?.words == words)
        #expect(recovered.exportSettings.selectedExportPreset == "youtube")
        #expect(recovered.exportSettings.frameRate == 23.976)
        #expect(!recovered.exportSettings.includeSpeakerLabelsInExport)
    }

    @Test("Direct export rejects unrepresentable timing even without an open review") @MainActor
    func directSaveRejectsInvalidTiming() async {
        let viewModel = ContentViewModel()
        let segments = [
            CaptionSegment(start: 0, end: 0.0001, text: "Too short for SRT"),
            CaptionSegment(start: 2, end: 5, text: "Valid"),
        ]
        viewModel.transcriptionResult = .init(text: "Original", segments: segments, language: "en", timings: .init())
        viewModel.transcriptionState.confirmedSegments = segments
        viewModel.exportOptions.chooseFormat(.srt)
        await viewModel.exportTranscription { _, _, _ in
            Issue.record("No partial document should reach the writer.")
            return .cancelled
        }
        #expect(viewModel.uiState.userMessage?.kind == .error)
        #expect(!viewModel.isExporting)
    }

    @Test("Paired translations survive output, undo and stale preview rejection") @MainActor
    func pairedCaptions() async throws {
        let model = ContentViewModel()
        defer { model.prepareForClose() }
        let original = [
            CaptionSegment(start: 0.0005, end: 2, text: "Hello", words: [
                .init(word: "Hello", tokens: [1], start: 0.2, end: 1, probability: 0.9),
            ]),
            CaptionSegment(start: 2, end: 4, text: "Goodbye"),
        ]
        let document = Transcript(text: "Hello Goodbye", segments: original, language: "en", timings: .init())
        model.transcriptionResult = document
        model.transcriptionState.confirmedSegments = original
        model.transcriptionState.speakerAssignments = [.init(speakerID: 3), nil]
        let manager = UndoManager()
        manager.groupsByEvent = false
        model.subtitleUndoManager = manager
        var draft = BilingualDraft(document: document, original: original)
        let cues = try SubtitleImport.parse("1\n00:00:00,000 --> 00:00:02,000\n안녕\n\n2\n00:00:02,000 --> 00:00:04,000\n잘 가", webVTT: false)
        #expect(throws: CocoaError.self) { try draft.paired(with: Array(cues.prefix(1))) }
        #expect(throws: CocoaError.self) { try draft.paired(with: cues.reversed()) }
        let fileDraft = try draft.paired(with: cues)
        try draft.add("잘 가", at: 1)
        #expect(!model.applyTranslation(draft))
        #expect(throws: CocoaError.self) { try draft.add("Overwritten", at: 1) }
        try draft.add("안녕", at: 0)
        #expect(draft.merged() == fileDraft.merged())
        manager.beginUndoGrouping()
        #expect(model.applyTranslation(draft))
        manager.endUndoGrouping()
        #expect(!model.applyTranslation(draft))
        let translated = try #require(model.transcriptionResult?.segments)
        #expect(translated.first?.words == nil)
        #expect(translated.map(\.text) == ["Hello\n안녕", "Goodbye\n잘 가"])
        #expect(document.segments == original)
        #expect(model.speakerAssignment(forSegmentAt: 0)?.speakerID == 3)
        for format in [SubtitleFileType.srt, .vtt, .fcpxml] {
            let prepared = await request(translated, format: format, words: true).prepare()
            let plan = try #require(prepared)
            let file = try write(plan, frameRate: 30)
            #expect(file.contains("Hello\n안녕"))
            #expect(file.contains("Goodbye\n잘 가"))
        }
        manager.undo()
        #expect(model.transcriptionResult?.segments == original)
        model.transcriptionResult = .init(text: document.text, segments: original, language: "en", timings: .init())
        #expect(!model.applyTranslation(fileDraft))
        #expect(model.transcriptionState.confirmedSegments == original)
    }

    @Test("Preview navigates precisely the captions emitted by the selected writer", arguments: SubtitleFileType.allCases)
    func previewMatchesFile(format: SubtitleFileType) async throws {
        let words = [
            CaptionWord(word: " Hello", tokens: [1], start: 5.25, end: 6.25, probability: 1),
            CaptionWord(word: " World", tokens: [2], start: 6.5, end: 7, probability: 1),
        ]
        let segments = [
            CaptionSegment(start: 5, end: 8, text: " Hello World ", words: words),
            CaptionSegment(start: 1.25, end: 6, text: "Earlier caption"),
        ]
        let prepared = await request(segments, format: format, words: true, speaker: "Host").prepare()
        let plan = try #require(prepared)
        let rate = 29.97
        let file = try write(plan, frameRate: rate)
        #expect(plan.cues.first?.source == 1)
        #expect(plan.cues.first?.end == 5)
        if format.supportsCaptionLayout {
            #expect(plan.cues.map(\.text) == ["Earlier caption", "Host: Hello", "Host: World"])
            #expect(plan.fallbackCues == [0])
        } else {
            #expect(plan.cues.map(\.text) == ["Earlier caption", "Host: Hello World"])
            #expect(plan.fallbackCues.isEmpty)
        }
        switch format {
        case .srt, .vtt:
            var expected = format == .vtt ? "WEBVTT\n\n" : ""
            for (index, cue) in plan.cues.enumerated() {
                if format == .srt { expected += "\(index + 1)\n" }
                expected += "\(cue.timecode(format: format, frameRate: rate))\n\(cue.text)\n\n"
            }
            #expect(file == expected)
        case .fcpxml:
            let titles = try XMLDocument(xmlString: file).nodes(forXPath: "//title")
            #expect(titles.count == plan.cues.count)
            for (node, cue) in zip(titles, plan.cues) {
                let title = try #require(node as? XMLElement)
                let offset = try #require(title.attribute(forName: "offset")?.stringValue)
                let duration = try #require(title.attribute(forName: "duration")?.stringValue)
                #expect(cue.timecode(format: format, frameRate: rate) == "\(offset) + \(duration)")
                #expect(try title.nodes(forXPath: "text/text-style").first?.stringValue == cue.text)
            }
        case .json:
            let decoded = try JSONDecoder().decode(Transcript.self, from: Data(file.utf8))
            #expect(decoded.segments.map(\.text) == plan.cues.map(\.text))
            #expect(decoded.segments.map(\.id) == [0, 1])
            #expect(decoded.segments.last?.words == words)
        case .txt, .doc:
            for cue in plan.cues {
                #expect(file.contains(cue.timecode(format: format, frameRate: rate)))
                #expect(file.contains(cue.text))
            }
        }
        #expect(plan.request.segments == segments)
    }

    @Test("Output review replaces only the editor's generic line warnings with actual preset overflow")
    func reviewUsesEmittedLayout() async throws {
        let shortToken = String(repeating: "가", count: 29)
        let line = String(repeating: "a", count: 22) + " " + String(repeating: "b", count: 22)
        let input = [
            CaptionSegment(start: 3, end: 6, text: line),
            CaptionSegment(start: 0, end: 2, text: shortToken),
        ]
        let original = SubtitleQualityChecker.check(segments: input)
        #expect(original.filter { $0.kind == .longLine }.map(\.segmentIndex) == [0])
        let shorts = await request(input, preset: .shorts).prepare()
        let plan = try #require(shorts)
        #expect(plan.overflowCues == [0])
        #expect(plan.cues[0].text == shortToken)
        #expect(plan.cues[1].text == line.replacingOccurrences(of: " ", with: "\n"))
        #expect(plan.reviewIssues.filter { $0.kind == .longLine }.map(\.segmentIndex) == [1])
        #expect(plan.issueToEdit?.segmentIndex == 1)
        #expect(plan.reviewIssues.filter { $0.kind != .longLine } == original.filter { $0.kind != .longLine })
        #expect(plan.request.documentIssues == original)
        let general = await request(input).prepare()
        #expect(general?.overflowCues == [])
        let document = await request(input, format: .txt, preset: .shorts).prepare()
        #expect(document?.cues.last?.text == line)
        #expect(document?.overflowCues == [])
    }

    @Test("Speaker labels count towards each word's layout without duplicating source review rows")
    func wordLayoutIncludesLabels() async throws {
        let words = [
            CaptionWord(word: "One", tokens: [1], start: 0, end: 1, probability: 1),
            CaptionWord(word: " Two", tokens: [2], start: 1, end: 2, probability: 1),
        ]
        let name = String(repeating: "X", count: 28)
        let input = [CaptionSegment(start: 0, end: 2, text: "One Two", words: words)]
        let prepared = await request(input, preset: .shorts, words: true, speaker: name).prepare()
        let plan = try #require(prepared)
        #expect(plan.cues.map(\.text) == ["\(name):\nOne", "\(name):\nTwo"])
        #expect(plan.overflowCues == [0, 1])
        #expect(plan.reviewIssues.filter { $0.kind == .longLine }.map(\.segmentIndex) == [0])
        #expect(plan.request.segments[0].words == words)
    }

    @Test("Missing, stale, incomplete or unsafe words fall back to the complete edited segment")
    func noFabricatedWordTimings() async throws {
        let word = CaptionWord(word: "One", tokens: [1], start: 2, end: 3, probability: 1)
        let inputs: [[CaptionWord]?] = [
            nil, [], [word],
            [.init(word: "Old text", tokens: [1], start: 2, end: 4, probability: 1)],
            [word, .init(word: " Two", tokens: [2], start: 3, end: 3, probability: 1)],
            [word, .init(word: " Two", tokens: [2], start: 3, end: .infinity, probability: 1)],
        ]
        for words in inputs {
            let input = [CaptionSegment(start: 2, end: 4, text: "One Two", words: words)]
            let prepared = await request(input, words: true).prepare()
            let plan = try #require(prepared)
            #expect(plan.fallbackCues == [0])
            #expect(plan.cues.map(\.text) == ["One Two"])
            #expect(plan.segments[0].words == nil)
            #expect(plan.request.segments[0].words == words)
        }
    }

    @Test("The save panel goes to blocking timing before overlaps, and to overlaps before reading speed")
    func correctionPriority() async throws {
        let input = [
            CaptionSegment(start: 0, end: 0.2, text: "Fast"),
            CaptionSegment(start: 1, end: 2.5, text: "One"),
            CaptionSegment(start: 2, end: 3, text: "Two"),
        ]
        let warning = await request(input).prepare()
        #expect(warning?.issueToEdit?.kind == .overlappingTiming)
        #expect(warning?.issueToEdit?.segmentIndex == 1)
        let blocking = await request(input + [.init(start: 4, end: 4, text: "Invalid")]).prepare()
        #expect(blocking?.issueToEdit?.kind == .invalidTiming)
        #expect(blocking?.issueToEdit?.segmentIndex == 3)
    }

    @Test("An invalid caption blocks export even when another caption remains previewable")
    func invalidTimingStillBlocks() async throws {
        let input = [
            CaptionSegment(start: 1, end: 1, text: "Broken"),
            CaptionSegment(start: 2, end: 3, text: "Valid"),
        ]
        let prepared = await request(input).prepare()
        let plan = try #require(prepared)
        #expect(plan.hasInvalidTiming)
        #expect(plan.reviewIssues.filter { $0.severity == .error }.map(\.segmentIndex) == [0])
        #expect(plan.cues.map(\.text) == ["Valid"])
    }

    @Test("A second boundary must not collapse after rounding to the file's clock", arguments: [SubtitleFileType.srt, .vtt])
    func millisecondCarry(format: SubtitleFileType) async throws {
        let input = [
            CaptionSegment(start: 0.9998, end: 1.0001, text: "Too short"),
            CaptionSegment(start: 59.9998, end: 60.125, text: "At one minute"),
        ]
        let prepared = await request(input, format: format).prepare()
        let plan = try #require(prepared)
        #expect(plan.hasBlockingIssues)
        let file = try write(plan, frameRate: 30)
        let cues = try SubtitleImport.parse(file, webVTT: format == .vtt)
        #expect(cues.map(\.text) == ["At one minute"])
        #expect(cues.first?.start == 60)
    }

    @Test("Titles share snapped frame boundaries and overlapping titles have distinct connected lanes",
          arguments: [23.976, 29.97, 59.94])
    func connectedTitles(rate: Double) throws {
        let segments = [
            CaptionSegment(start: 1, end: 2, text: "First"),
            CaptionSegment(start: 1, end: 1.25, text: "Second"),
            CaptionSegment(start: 2, end: 3.9, text: "Adjacent"),
            CaptionSegment(start: 120, end: 121, text: "After a gap"),
        ]
        let result = Transcript(text: "", segments: segments, language: "en")
        let file = try write(result, format: .fcpxml, frameRate: rate)
        let document = try XMLDocument(xmlString: file)
        let gap = try #require(try document.nodes(forXPath: "//spine/gap").first as? XMLElement)
        let titles = try gap.nodes(forXPath: "title").compactMap { $0 as? XMLElement }
        try #require(titles.count == segments.count)
        #expect(titles[0].attribute(forName: "lane")?.stringValue != titles[1].attribute(forName: "lane")?.stringValue)
        func frames(_ node: XMLElement, _ key: String) throws -> Int {
            let raw = try #require(node.attribute(forName: key)?.stringValue)
            let parts = raw.dropLast().split(separator: "/").compactMap { Double($0) }
            let seconds = try #require(parts.first) / (parts.count == 2 ? parts[1] : 1)
            let position = seconds * (rate * 1001).rounded() / 1001
            #expect(abs(position - position.rounded()) < 0.000001)
            return Int(position.rounded())
        }
        let lastFrame = try frames(gap, "duration")
        for (index, title) in titles.enumerated() {
            let start = try frames(title, "offset")
            let end = start + (try frames(title, "duration"))
            #expect(abs(Double(start) - Double(segments[index].start) * rate) < 0.51)
            #expect(end <= lastFrame && end > start)
        }
        let end = try frames(titles[0], "offset") + frames(titles[0], "duration")
        #expect(try end == frames(titles[2], "offset"))
    }

    @Test("FCPXML never discards positive sub-frame words or emits a zero-duration title")
    func positiveSubframeTitles() async throws {
        let word = CaptionWord(word: "A&B", tokens: [0], start: 0, end: 0.005, probability: 1)
        let input = [CaptionSegment(start: 0, end: 0.005, text: "A&B", words: [word])]
        let prepared = await request(input, format: .fcpxml, words: true).prepare()
        let plan = try #require(prepared)
        for (rate, frame) in [(24.0, "1/24s"), (29.97, "1001/30000s"), (59.94, "1001/60000s")] {
            let file = try write(plan, frameRate: rate)
            let titles = try XMLDocument(xmlString: file).nodes(forXPath: "//title")
            let title = try #require(titles.first as? XMLElement)
            #expect(title.attribute(forName: "duration")?.stringValue == frame)
            #expect(try title.nodes(forXPath: "text/text-style").first?.stringValue == "A&B")
        }
    }
}

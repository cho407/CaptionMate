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

struct ExportTests {
    private func request(
        _ segments: [TranscriptionSegment], format: SubtitleFileType = .srt,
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
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let format = plan.request.format
        let file = root.appendingPathComponent("회의 100%20").appendingPathExtension(format.rawValue)
        let result = TranscriptionResult(
            text: plan.segments.map(\.text).joined(separator: " "), segments: plan.segments,
            language: "en", timings: .init()
        )
        switch ExportService.write(result, to: file, fileType: format, frameRate: frameRate) {
        case let .success(path):
            #expect(ExportService.outputURL(for: path).path == file.path)
            return try String(contentsOf: file, encoding: .utf8)
        case let .failure(error): throw error
        case .cancelled: throw CancellationError()
        }
    }

    @Test("Preview navigates precisely the captions emitted by the selected writer", arguments: SubtitleFileType.allCases)
    func previewMatchesFile(format: SubtitleFileType) async throws {
        let words = [
            WordTiming(word: " Hello", tokens: [1], start: 5.25, end: 6.25, probability: 1),
            WordTiming(word: " World", tokens: [2], start: 6.5, end: 7, probability: 1),
        ]
        let segments = [
            TranscriptionSegment(start: 5, end: 8, text: " Hello World ", words: words),
            TranscriptionSegment(start: 1.25, end: 6, text: "Earlier caption"),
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
            let decoded = try JSONDecoder().decode(TranscriptionResult.self, from: Data(file.utf8))
            #expect(decoded.segments.map(\.text) == plan.cues.map(\.text))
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
            TranscriptionSegment(start: 3, end: 6, text: line),
            TranscriptionSegment(start: 0, end: 2, text: shortToken),
        ]
        let original = SubtitleQualityChecker.check(segments: input)
        #expect(original.filter { $0.kind == .longLine }.map(\.segmentIndex) == [0])
        let shorts = await request(input, preset: .shorts).prepare()
        let plan = try #require(shorts)
        #expect(plan.overflowCues == [0])
        #expect(plan.cues[0].text == shortToken)
        #expect(plan.cues[1].text == line.replacingOccurrences(of: " ", with: "\n"))
        #expect(plan.reviewIssues.filter { $0.kind == .longLine }.map(\.segmentIndex) == [1])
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
            WordTiming(word: "One", tokens: [1], start: 0, end: 1, probability: 1),
            WordTiming(word: " Two", tokens: [2], start: 1, end: 2, probability: 1),
        ]
        let name = String(repeating: "X", count: 28)
        let input = [TranscriptionSegment(start: 0, end: 2, text: "One Two", words: words)]
        let prepared = await request(input, preset: .shorts, words: true, speaker: name).prepare()
        let plan = try #require(prepared)
        #expect(plan.cues.map(\.text) == ["\(name):\nOne", "\(name):\nTwo"])
        #expect(plan.overflowCues == [0, 1])
        #expect(plan.reviewIssues.filter { $0.kind == .longLine }.map(\.segmentIndex) == [0])
        #expect(plan.request.segments[0].words == words)
    }

    @Test("Missing, stale, incomplete or unsafe words fall back to the complete edited segment")
    func noFabricatedWordTimings() async throws {
        let word = WordTiming(word: "One", tokens: [1], start: 2, end: 3, probability: 1)
        let inputs: [[WordTiming]?] = [
            nil, [], [word],
            [.init(word: "Old text", tokens: [1], start: 2, end: 4, probability: 1)],
            [word, .init(word: " Two", tokens: [2], start: 3, end: 3, probability: 1)],
            [word, .init(word: " Two", tokens: [2], start: 3, end: .infinity, probability: 1)],
        ]
        for words in inputs {
            let input = [TranscriptionSegment(start: 2, end: 4, text: "One Two", words: words)]
            let prepared = await request(input, words: true).prepare()
            let plan = try #require(prepared)
            #expect(plan.fallbackCues == [0])
            #expect(plan.cues.map(\.text) == ["One Two"])
            #expect(plan.segments[0].words == nil)
            #expect(plan.request.segments[0].words == words)
        }
    }

    @Test("An invalid caption blocks export even when another caption remains previewable")
    func invalidTimingStillBlocks() async throws {
        let input = [
            TranscriptionSegment(start: 1, end: 1, text: "Broken"),
            TranscriptionSegment(start: 2, end: 3, text: "Valid"),
        ]
        let prepared = await request(input).prepare()
        let plan = try #require(prepared)
        #expect(plan.hasInvalidTiming)
        #expect(plan.reviewIssues.filter { $0.severity == .error }.map(\.segmentIndex) == [0])
        #expect(plan.cues.map(\.text) == ["Valid"])
    }

    @Test("FCPXML never discards positive sub-frame words or emits a zero-duration title")
    func positiveSubframeTitles() async throws {
        let word = WordTiming(word: "A&B", tokens: [0], start: 0, end: 0.005, probability: 1)
        let input = [TranscriptionSegment(start: 0, end: 0.005, text: "A&B", words: [word])]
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

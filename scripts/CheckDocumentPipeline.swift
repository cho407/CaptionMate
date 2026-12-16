// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

#if canImport(WhisperKit) || canImport(SpeakerKit) || canImport(ArgmaxCore)
#error("Run the document check outside the decoder and diarization SDK search paths.")
#endif
import CaptionMateKit
import Foundation

/// Restore a file written before the engine boundary, edit it and verify the user-visible files.
@main enum CheckDocumentPipeline {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let source = root.appendingPathComponent("meeting.wav")
        let legacy = """
        {"version":2,"audioFileName":"meeting.wav","language":"ko","segments":[
          {"start":0,"end":3,"text":"안녕 세상","speakerID":1,"words":[
            {"word":"안녕","tokens":[42],"start":0.1,"end":1.3,"probability":0.9},
            {"word":" 세상","tokens":[43],"start":1.5,"end":2.9,"probability":0.8}]}],
         "speakerNames":{"1":"진행자"},"exportSettings":{"selectedExportPreset":"general",
         "frameRate":30,"includeSpeakerLabelsInExport":true,"speakerDiarizationSpeakerCount":2}}
        """
        let url = CaptionMateSidecarService.sidecarURL(forMediaURL: source)
        try Data(legacy.utf8).write(to: url)
        let restored = try CaptionMateSidecarService.read(from: url)
        let old = restored.segments[0]
        let cue = CaptionSegment(start: old.start, end: old.end, text: old.text, words: old.words)
        guard var parts = cue.splitForSubtitleEditing(automatic: false), parts.count == 2,
              parts[0].words?.first?.tokens == [42], let speaker = old.speakerID,
              let name = restored.speakerNames[String(speaker)] else { throw CocoaError(.fileReadCorruptFile) }
        parts[1].text = "반가워요\nWelcome"
        parts[1].words = nil
        let edited = Transcript(text: parts.map(\.text).joined(separator: " "), segments: parts, language: restored.language)
        let speakers = Array(repeating: SpeakerSegmentAssignment(speakerID: speaker), count: parts.count)
        let snapshot = CaptionMateSidecar(
            result: edited, audioFileName: restored.audioFileName, speakerAssignments: speakers,
            speakerNames: [speaker: name], selectedExportPreset: .general, frameRate: 30,
            includeSpeakerLabelsInExport: true, speakerDiarizationSpeakerCount: 2
        )
        let store = CaptionMateProjectStore(rootURL: root)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let project = CaptionMateProject(id: "project", displayName: "Interview", createdAt: date, updatedAt: date,
                                         sourceAudioPath: nil, lastExportedAt: nil, sidecar: snapshot)
        try store.save(project)
        let loaded = try store.load(id: project.id)
        precondition(loaded == project)
        try CaptionMateSidecarService.write(loaded.sidecar, nextToMediaURL: source)
        let again = try CaptionMateSidecarService.read(from: url)
        precondition(again == snapshot && again.segments.last?.words == nil)
        for type in SubtitleFileType.allCases {
            let request = SubtitleExportRequest(
                segments: parts, assignments: speakers, speakerNames: [speaker: name], documentIssues: [],
                format: type, preset: .general, includeLabels: true, wordOutput: false
            )
            guard let plan = await request.prepare(), !plan.hasBlockingIssues else { throw CocoaError(.fileWriteUnknown) }
            let output = root.appendingPathComponent("meeting.\(type.rawValue)")
            let result = Transcript(text: edited.text, segments: plan.segments, language: edited.language)
            switch ExportService.write(result, to: output, fileType: type, frameRate: 30) {
            case .failure(let error): throw error
            case .cancelled: throw CancellationError()
            case .success: break
            }
            let text = try String(contentsOf: output, encoding: .utf8)
            precondition(text.contains("반가워요") && text.contains("Welcome") && text.contains("진행자"), type.rawValue)
            if type == .srt || type == .vtt {
                let cues = try SubtitleImport.read(output)
                precondition(cues.count == 2 && cues[1].text.contains("반가워요\nWelcome"))
            } else if type == .fcpxml {
                let titles = try XMLDocument(xmlString: text).nodes(forXPath: "//spine/gap/title")
                precondition(titles.count == 2)
            }
        }
        print("SDK-free: legacy restore, word split, editing, project save/reopen and all exports passed")
    }
}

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

/// Import only editable cue text and times. WebVTT styling and positioning are not document fields.
enum SubtitleImport {
    static func read(_ url: URL) throws -> [TranscriptionSegment] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = Int(CaptionMateSidecarService.maxReadableSidecarBytes)
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit,
              let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        return try parse(text, webVTT: url.pathExtension.lowercased() == "vtt")
    }

    static func parse(_ text: String, webVTT: Bool) throws -> [TranscriptionSegment] {
        let invalid = CocoaError(.fileReadCorruptFile)
        var lines = text.drop(while: { $0 == "\u{FEFF}" })
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)[...]
        if webVTT {
            guard let header = lines.popFirst(), header.split(whereSeparator: \.isWhitespace).first == "WEBVTT" else { throw invalid }
            while let line = lines.popFirst(), !line.allSatisfy(\.isWhitespace) {
                guard !line.contains("-->") else { throw invalid }
            }
        }
        var cues: [TranscriptionSegment] = []
        while !lines.isEmpty {
            try Task.checkCancellation()
            guard let first = lines.popFirst(), !first.allSatisfy(\.isWhitespace) else { continue }
            if webVTT, let token = first.split(whereSeparator: \.isWhitespace).first,
               token == "NOTE" || first == "STYLE" || first == "REGION" {
                while let line = lines.popFirst(), !line.allSatisfy(\.isWhitespace) {}
                continue
            }
            let timing: Substring
            if first.contains("-->") {
                timing = first
            } else {
                guard webVTT || Int(first.trimmingCharacters(in: .whitespaces)) != nil,
                      let next = lines.popFirst() else { throw invalid }
                timing = next
            }
            let fields = timing.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, fields[1] == "-->",
                  let start = seconds(fields[0]), let end = seconds(fields[2]), end > start else { throw invalid }
            var body: [Substring] = []
            while let line = lines.popFirst(), !line.allSatisfy(\.isWhitespace) {
                guard !line.contains("-->") else { throw invalid }
                body.append(line)
            }
            guard !body.isEmpty else { throw invalid }
            cues.append(TranscriptionSegment(id: cues.count, start: start, end: end, text: body.joined(separator: "\n")))
        }
        guard !cues.isEmpty else { throw invalid }
        return cues
    }

    private static func seconds(_ value: Substring) -> Float? {
        let parts = value.split(omittingEmptySubsequences: false) { $0 == "," || $0 == "." }
        guard parts.count == 2, parts[1].count == 3, parts[1].allSatisfy(\.isNumber),
              let millis = Int(parts[1]) else { return nil }
        let clock = parts[0].split(separator: ":", omittingEmptySubsequences: false)
        guard (2 ... 3).contains(clock.count), clock.allSatisfy({ $0.allSatisfy(\.isNumber) }),
              clock.suffix(2).allSatisfy({ $0.count == 2 }),
              let hours = clock.count == 3 ? Int(clock[0]) : 0, hours < 1000,
              let minutes = Int(clock[clock.count - 2]), minutes < 60,
              let seconds = Int(clock[clock.count - 1]), seconds < 60 else { return nil }
        return Float(hours * 3600 + minutes * 60 + seconds) + Float(millis) / 1000
    }
}

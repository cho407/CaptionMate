//
//  Copyright 2025 Harrison Cho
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
import Translation
import WhisperKit

/// A translation belongs to one snapshot. A failed or partial translation never changes the editor.
struct BilingualDraft {
    let document: TranscriptionResult
    let original: [TranscriptionSegment]
    private(set) var lines: [Int: String] = [:]

    init(document: TranscriptionResult, original: [TranscriptionSegment]) {
        self.document = document
        self.original = original
    }

    var isComplete: Bool {
        !lines.isEmpty && original.indices.allSatisfy { lines[$0] != nil || original[$0].text.allSatisfy(\.isWhitespace) }
    }

    mutating func add(_ translation: String, at index: Int) throws {
        let text = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard original.indices.contains(index), lines[index] == nil,
              !original[index].text.allSatisfy(\.isWhitespace), !text.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        lines[index] = text
    }

    func paired(with cues: [TranscriptionSegment]) throws -> Self {
        guard cues.count == original.count else { throw CocoaError(.fileReadCorruptFile) }
        var copy = self
        for (index, cue) in cues.enumerated() {
            // SRT and VTT truncate seconds to milliseconds. Never guess across shifted cues.
            guard abs(original[index].start - cue.start) <= 0.0011,
                  abs(original[index].end - cue.end) <= 0.0011 else { throw CocoaError(.fileReadCorruptFile) }
            try copy.add(cue.text, at: index)
        }
        return copy
    }

    @MainActor
    func translated(using session: TranslationSession, progress: (Int) -> Void) async throws -> Self {
        var result = self
        for first in stride(from: 0, to: result.original.count, by: 64) {
            try Task.checkCancellation()
            let range = first ..< min(first + 64, result.original.count)
            let batch = range.compactMap { index -> TranslationSession.Request? in
                let text = result.original[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : .init(sourceText: text, clientIdentifier: String(index))
            }
            if !batch.isEmpty {
                for response in try await session.translations(from: batch) {
                    guard let id = response.clientIdentifier, let index = Int(id), range.contains(index) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    try result.add(response.targetText, at: index)
                }
            }
            progress(range.upperBound)
        }
        try Task.checkCancellation()
        guard result.isComplete else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    func merged() -> [TranscriptionSegment]? {
        guard isComplete else { return nil }
        var segments = original
        for (index, line) in lines {
            let text = segments[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text != line, !text.hasSuffix("\n" + line) else { continue }
            segments[index].text = text + "\n" + line
            segments[index].words = nil
        }
        return segments
    }
}

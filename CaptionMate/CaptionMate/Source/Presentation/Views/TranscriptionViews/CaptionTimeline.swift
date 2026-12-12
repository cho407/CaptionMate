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

import SwiftUI
import WhisperKit

/// Keep real cue indices across out-of-order imports and simultaneous speakers.
struct CaptionTimeline {
    private struct Span {
        let index: Int
        let start: Float
        let end: Float
        var furthestEnd: Float
    }
    private let spans: [Span]

    init(_ segments: [TranscriptionSegment]) {
        var entries: [Span] = []
        entries.reserveCapacity(segments.count)
        var ordered = true
        for (index, cue) in segments.enumerated() where cue.start.isFinite && cue.end.isFinite && cue.end > cue.start {
            if let last = entries.last, last.start > cue.start { ordered = false }
            entries.append(Span(index: index, start: cue.start, end: cue.end, furthestEnd: cue.end))
        }
        if !ordered { entries.sort { $0.start < $1.start } }
        for index in entries.indices.dropFirst() {
            entries[index].furthestEnd = max(entries[index - 1].furthestEnd, entries[index].end)
        }
        spans = entries
    }

    func index(at seconds: TimeInterval) -> Int? {
        let time = Float(seconds)
        var low = 0
        var high = spans.count
        while low < high {
            let mid = low + (high - low) / 2
            if spans[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        while low > 0 && spans[low - 1].furthestEnd > time {
            low -= 1
            if spans[low].end > time { return spans[low].index }
        }
        return nil
    }

    static func adjacentIssue(in issues: [SubtitleQualityIssue], selectedID: String?,
                              focused: Int?, step: Int) -> SubtitleQualityIssue? {
        guard !issues.isEmpty else { return nil }
        if let selectedID, let index = issues.firstIndex(where: { $0.id == selectedID }) {
            return issues[(index + step + issues.count) % issues.count]
        }
        // The previous issue may have been fixed; keep navigating from its cue.
        if let focused {
            if step < 0 { return issues.last { $0.segmentIndex <= focused } ?? issues.last }
            return issues.first { $0.segmentIndex >= focused } ?? issues.first
        }
        return step < 0 ? issues.last : issues.first
    }

    static func tint(for speakerID: Int) -> Color {
        let color: Color = switch speakerID % 4 {
        case 0: .indigo
        case 1: .teal
        case 2: .purple
        default: .blue
        }
        return color.mix(with: .primary, by: 0.35)
    }
}

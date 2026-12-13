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

enum CaptionTimeline {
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

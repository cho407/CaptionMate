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

enum YouTubeStudioLink {
    /// Accept only a video share link. Never open the pasted URL or forward its query parameters.
    static func subtitlesURL(for input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = "https://"
        let address = text.prefix(scheme.count).lowercased() == scheme ? text.dropFirst(scheme.count) : text[...]
        guard let slash = address.firstIndex(of: "/") else { return nil }
        // Check the literal authority before URL parsing can normalize a spoofed or encoded host.
        let authority = address[..<slash]
        guard authority.utf8.allSatisfy({ $0 < 128 }),
              let parts = URLComponents(string: scheme + address, encodingInvalidCharacters: false) else { return nil }
        let path = parts.percentEncodedPath
        var watchID: String?
        for item in parts.percentEncodedQueryItems ?? [] where item.name.removingPercentEncoding == "v" {
            guard item.name == "v", watchID == nil, let value = item.value else { return nil }
            watchID = value
        }
        let id: String
        switch authority.lowercased() {
        case "youtu.be":
            guard watchID == nil else { return nil }
            id = String(path.dropFirst())
        case "youtube.com", "www.youtube.com", "m.youtube.com":
            if path == "/watch" {
                guard let watchID else { return nil }
                id = watchID
            } else {
                guard path.hasPrefix("/shorts/"), watchID == nil else { return nil }
                id = String(path.dropFirst("/shorts/".count))
            }
        default:
            return nil
        }
        guard id.utf8.count == 11, id.allSatisfy({
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
        }) else { return nil }
        return URL(string: "https://studio.youtube.com/video/\(id)/translations")
    }
}

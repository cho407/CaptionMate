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

struct CaptionDictionary {
    struct Change: Equatable {
        let index: Int
        let before: String
        let after: String
    }

    private struct Phrase {
        let words: [String]
        let replacement: String
    }

    private typealias Match = (end: String.Index, replacement: String)
    private var literals: [Character: [(key: String, value: String)]] = [:]
    private var phrases: [Character: [Phrase]] = [:]

    init(_ exact: [String: String], terms: [String: String] = [:]) {
        for entry in exact {
            if let first = entry.key.first { literals[first, default: []].append(entry) }
        }
        // On a tie, prefer fewer inferred spaces, then source spelling, never hash order.
        for (source, replacement) in terms.sorted(by: { $0.key < $1.key }) {
            guard !source.contains(where: \.isNewline) else { continue }
            let words = source.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let first = words.first?.first else { continue }
            phrases[first.foldedInitial, default: []].append(Phrase(words: words, replacement: replacement))
        }
        for index in phrases.values.indices {
            phrases.values[index].sort { $0.words.count < $1.words.count }
        }
    }

    func changes(in subtitles: some Sequence<String>) -> [Change] {
        subtitles.enumerated().compactMap { index, before in
            let after = corrected(before)
            return before == after ? nil : Change(index: index, before: before, after: after)
        }
    }

    /// Consume original text only. Both modes compete for the longest span at
    /// the leftmost position; a literal wins a tie, even inside a larger word.
    func corrected(_ text: String) -> String {
        guard !literals.isEmpty || !phrases.isEmpty else { return text }
        var output = ""
        var unchanged = text.startIndex
        var cursor = unchanged
        while cursor < text.endIndex {
            guard let match = match(in: text, at: cursor) else {
                text.formIndex(after: &cursor)
                continue
            }
            output += text[unchanged ..< cursor]
            output += match.replacement
            cursor = match.end
            unchanged = cursor
        }
        guard unchanged != text.startIndex else { return text }
        output += text[unchanged...]
        return output
    }

    private func match(in text: String, at start: String.Index) -> Match? {
        let first = text[start]
        var best: Match?
        if let candidates = literals[first] {
            for (source, replacement) in candidates {
                guard let range = text.range(of: source, options: [.anchored, .literal], range: start ..< text.endIndex),
                      range.upperBound > (best?.end ?? start), range.upperBound.samePosition(in: text) != nil else { continue }
                best = (range.upperBound, replacement)
            }
        }
        guard !phrases.isEmpty, !first.isWhitespace,
              start == text.startIndex || !text[text.index(before: start)].continuesTermOnLeft,
              let candidates = phrases[first.foldedInitial] else { return best }
        for phrase in candidates {
            guard let end = phraseEnd(phrase, in: text, at: start), end > (best?.end ?? start),
                  hasTermBoundary(in: text, at: end) else { continue }
            best = (end, phrase.replacement)
        }
        return best
    }

    /// Only breaks explicitly supplied in the rule are flexible. Each part is
    /// anchored; no pattern expansion or backtracking across whitespace runs.
    private func phraseEnd(_ phrase: Phrase, in text: String, at start: String.Index) -> String.Index? {
        var cursor = start
        for word in phrase.words {
            while cursor < text.endIndex, text[cursor].isWhitespace, !text[cursor].isNewline {
                text.formIndex(after: &cursor)
            }
            guard let range = text.range(of: word, options: [.anchored, .caseInsensitive], range: cursor ..< text.endIndex),
                  range.upperBound.samePosition(in: text) != nil else { return nil }
            cursor = range.upperBound
        }
        return cursor
    }

    private func hasTermBoundary(in text: String, at end: String.Index) -> Bool {
        guard end < text.endIndex else { return true }
        // A Korean postposition may follow a name, but the entire remaining
        // suffix must be known. Never treat an arbitrary Hangul run as a break.
        var boundary = end
        for _ in 0 ..< 3 {
            guard boundary < text.endIndex, text[boundary].isLetter else { break }
            text.formIndex(after: &boundary)
        }
        if boundary != end {
            switch text[end ..< boundary] {
            case "은", "는", "이", "가", "을", "를", "의", "도", "만", "와", "과", "에", "로", "으로",
                 "에서", "에게", "부터", "까지", "보다", "처럼", "에는", "에서는", "로는", "으로는":
                break
            default: return false
            }
        }
        guard boundary < text.endIndex else { return true }
        let next = text[boundary]
        if next == "." {
            let afterDot = text.index(after: boundary)
            return afterDot == text.endIndex || !text[afterDot].isTermCharacter
        }
        return !next.isTermCharacter
    }
}

private extension Character {
    // Case folding may expand a single letter (e.g. ß → ss).
    var foldedInitial: Character {
        guard isCased else { return self }
        if isASCII { return isUppercase ? Character(lowercased()) : self }
        return String(self).folding(options: .caseInsensitive, locale: nil).first ?? self
    }

    var isTermCharacter: Bool {
        isLetter || isNumber || self == "_" || self == "+" || self == "#"
    }

    var continuesTermOnLeft: Bool { isTermCharacter || self == "." }
}

/// Keep both modes in separate JSON maps. Editing terms must not migrate or
/// rewrite the original case-sensitive rules, including significant whitespace.
struct CaptionDictionaryRules: Equatable {
    enum Mode { case exact, term }

    struct Entry: Hashable {
        let mode: Mode
        let source: String
        let replacement: String

        var isValid: Bool {
            guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !replacement.isEmpty else {
                return false
            }
            // A same-spelling term still corrects capitalization and spacing.
            return mode == .term ? !source.contains(where: \.isNewline) : source != replacement
        }
    }

    let exact: Data
    let terms: Data

    func decoded(_ mode: Mode) -> [String: String] {
        let data = mode == .exact ? exact : terms
        guard !data.isEmpty else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    func updating(_ entry: Entry, deleting: Bool) -> Data? {
        var map = decoded(entry.mode)
        if deleting {
            map[entry.source] = nil
        } else if entry.mode == .term {
            let source = entry.source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            // Equivalent case and spacing variants are one editable rule.
            for key in map.keys where key.caseInsensitiveCompare(source) == .orderedSame {
                map[key] = nil
            }
            map[source] = entry.replacement
        } else {
            map[entry.source] = entry.replacement
        }
        return try? JSONEncoder().encode(map)
    }
}

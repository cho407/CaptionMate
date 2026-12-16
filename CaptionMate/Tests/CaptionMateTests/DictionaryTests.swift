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

struct DictionaryTests {
    @Test("Editing terms leaves legacy literal JSON, whitespace, case and replacement characters intact")
    func storage() throws {
        let legacy = Data(#"{"Cat":"$1"," c++ ":" (C) ","a.b":"dot"}"#.utf8)
        let saved = CaptionDictionaryRules(exact: legacy, terms: Data(#"{"open ai":"old"}"#.utf8))
        let term = CaptionDictionaryRules.Entry(mode: .term, source: " Open   AI ", replacement: "OpenAI")
        let terms = try #require(saved.updating(term, deleting: false))
        let updated = CaptionDictionaryRules(exact: legacy, terms: terms)
        #expect(updated.decoded(.term) == ["Open AI": "OpenAI"])
        let dictionary = CaptionDictionary(updated.decoded(.exact), terms: updated.decoded(.term))
        #expect(dictionary.corrected("Cats cats c++ c++! a.b axb openai") == "$1s cats (C) c++! dot axb OpenAI")
        let exact = CaptionDictionaryRules.Entry(mode: .exact, source: "Cat", replacement: "dog")
        let encoded = try #require(updated.updating(exact, deleting: false))
        #expect(try JSONDecoder().decode([String: String].self, from: encoded) == ["Cat": "dog", " c++ ": " (C) ", "a.b": "dot"])
        let removed = try #require(updated.updating(.init(mode: .term, source: "Open AI", replacement: "OpenAI"), deleting: true))
        #expect(try JSONDecoder().decode([String: String].self, from: removed).isEmpty)
    }

    @Test("Only explicit breaks can absorb horizontal spacing, never a bilingual line boundary")
    func phraseSpacing() {
        let dictionary = CaptionDictionary([:], terms: ["Open AI": "OpenAI", "SwiftUI": "SwiftUI", "bad\nrule": "wrong"])
        #expect(dictionary.corrected("openai / OPEN\t \u{a0}Ai / Open  AI / o pen AI") == "OpenAI / OpenAI / OpenAI / o pen AI")
        #expect(dictionary.corrected("SWIFTUI / swift ui / SwiftUI2") == "SwiftUI / swift ui / SwiftUI2")
        for lineBreak in ["\n", "\r", "\r\n", "\u{2028}", "\u{2029}"] {
            let bilingual = "open  \(lineBreak) AI\nbad\nrule"
            #expect(dictionary.corrected(bilingual) == bilingual)
        }
        #expect(CaptionDictionaryRules.Entry(mode: .term, source: "SwiftUI", replacement: "SwiftUI").isValid)
        #expect(!CaptionDictionaryRules.Entry(mode: .term, source: "bad\nrule", replacement: "wrong").isValid)
    }

    @Test("Technical tokens stay whole around operators, dotted identifiers and punctuation")
    func technicalTerms() {
        let dictionary = CaptionDictionary([:], terms: [
            "C": "cee", "C#": "sharp", "C++": "plus", ".NET": "dotnet", "NET": "network", "node.js": "Node.js", "JS": "script",
        ])
        #expect(dictionary.corrected("C (c#), c++/C#. .net! net. NODE.JS.") == "cee (sharp), plus/sharp. dotnet! network. Node.js.")
        let protected = "abc++ c++17 c#+ c### c#_id c.net .net6 net.io test.js node.jsx node.js.map _JS JS2"
        #expect(dictionary.corrected(protected) == protected)
        #expect(CaptionDictionary([:], terms: ["C": "cee", "NET": "network"]).corrected("C++ C# .NET") == "C++ C# .NET")
    }

    @Test("Korean postpositions survive, but partial particles, compounds and prefixes do not match")
    func koreanNames() {
        let dictionary = CaptionDictionary([:], terms: ["캡션 메이트": "CaptionMate", "gpt": "GPT"])
        #expect(dictionary.corrected("캡션메이트는 캡션  메이트에서 gPt를 gpt와 gpt에서는.") == "CaptionMate는 CaptionMate에서 GPT를 GPT와 GPT에서는.")
        let compounds = "새캡션메이트 캡션메이트앱 캡션메이트에서만 gpt이름 gpt가족 gpt는2 gpt가_id 한gpt"
        #expect(dictionary.corrected(compounds) == compounds)
    }

    @Test("Choose the longest original span, literals on ties, then the most specific term without cascading")
    func overlap() {
        let dictionary = CaptionDictionary(["Open": "X", "OPEN AI": "literal", "OpenAI": "next"], terms: [
            "open ai": "OpenAI", "openai": "joined", "Open AI Studio": "OPEN AI", "studio": "S",
        ])
        #expect(dictionary.corrected("Open  AI | OPEN AI | openai | OpenAI | Open AI Studio") == "OpenAI | literal | joined | next | OPEN AI")
        let ambiguous = CaptionDictionary([:], terms: ["open ai": "lower", "Open AI": "title"])
        #expect(ambiguous.corrected("OPEN AI") == "title")
    }

    @Test("Unicode case folds preserve accents and never split grapheme clusters")
    func unicode() {
        let dictionary = CaptionDictionary(["👩": "person"], terms: ["STRASSE": "Street", "café": "coffee", "SS": "double"])
        #expect(dictionary.corrected("Straße CAFE\u{301} cafe ß 👩‍👩‍👦‍👦") == "Street coffee cafe double 👩‍👩‍👦‍👦")
    }

    @Test("Preview and application agree; one Undo restores all changed cues and word timings") @MainActor
    func previewAndUndo() {
        let dictionary = CaptionDictionary(["sdk": "SDK"], terms: ["Open AI": "OpenAI"])
        let original = ["OPEN  AI", "OpenAI", "openai sdk"].enumerated().map { index, text in
            let start = Float(index)
            let word = WordTiming(word: text, tokens: [1], start: start, end: start + 1, probability: 1)
            return TranscriptionSegment(id: index, start: start, end: start + 1, text: text, words: [word])
        }
        let model = ContentViewModel()
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.subtitleUndoManager = undo
        model.transcriptionState.confirmedSegments = original
        model.transcriptionState.speakerAssignments = [nil, nil, .init(speakerID: 2)]
        let changes = dictionary.changes(in: model.transcriptionState.confirmedSegments.lazy.map(\.text))
        #expect(changes == [
            .init(index: 0, before: "OPEN  AI", after: "OpenAI"),
            .init(index: 2, before: "openai sdk", after: "OpenAI SDK"),
        ])
        #expect(model.transcriptionState.confirmedSegments == original)
        undo.beginUndoGrouping()
        model.applyDictionary(dictionary)
        undo.endUndoGrouping()
        var expected = original
        for change in changes {
            expected[change.index].text = change.after
            expected[change.index].words = nil
        }
        #expect(model.transcriptionState.confirmedSegments == expected)
        #expect(model.speakerAssignment(forSegmentAt: 2)?.speakerID == 2)
        undo.undo()
        #expect(!undo.canUndo)
        #expect(model.transcriptionState.confirmedSegments == original)
        undo.redo()
        #expect(model.transcriptionState.confirmedSegments == expected)
    }
}

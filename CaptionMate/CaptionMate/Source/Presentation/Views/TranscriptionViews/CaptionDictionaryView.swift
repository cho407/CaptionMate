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

/// Literal, case-sensitive replacements. Prefer the longest spelling at a given
/// position; output is never fed back into another rule.
struct CaptionDictionary {
    private let rules: [String: String]
    private let pattern: NSRegularExpression?

    init(_ rules: [String: String]) {
        self.rules = rules
        let alternatives = rules.keys.filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }
            .map(NSRegularExpression.escapedPattern(for:))
            .joined(separator: "|")
        pattern = alternatives.isEmpty ? nil : try? NSRegularExpression(pattern: alternatives)
    }

    func corrected(_ text: String) -> String {
        guard let pattern else { return text }
        var output = ""
        var next = text.startIndex
        pattern.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, _ in
            guard let match, let range = Range(match.range, in: text),
                  let replacement = self.rules[String(text[range])] else { return }
            output += text[next ..< range.lowerBound]
            output += replacement
            next = range.upperBound
        }
        guard next > text.startIndex else { return text }
        output += text[next...]
        return output
    }
}

struct CaptionDictionaryView: View {
    @ObservedObject var viewModel: ContentViewModel
    var manageOnly = false
    @Environment(\.dismiss) private var dismiss
    @AppStorage("captionCorrectionRules") private var storedRules = Data()
    @State private var rules: [String: String] = [:]
    @State private var source = ""
    @State private var replacement = ""
    @State private var changes: [(index: Int, text: String)] = []

    private func preview() {
        guard !manageOnly else { return }
        let dictionary = CaptionDictionary(rules)
        changes = viewModel.transcriptionState.confirmedSegments.enumerated().compactMap { index, cue in
            let result = dictionary.corrected(cue.text)
            return result == cue.text ? nil : (index, result)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Correction Dictionary", systemImage: "character.book.closed").font(.headline)
            Text("Saved on this Mac. Apply exact spelling changes to this transcript only. Changed subtitles lose word timings.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                TextField("Find", text: $source)
                Image(systemName: "arrow.right")
                TextField("Replace", text: $replacement)
                Button {
                    rules[source] = replacement
                    source = ""
                    replacement = ""
                } label: { Label("Save Rule", systemImage: "plus") }
                .disabled(source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          replacement.isEmpty || source == replacement || rules[source] == replacement)
            }
            List(rules.keys.sorted(), id: \.self) { key in
                HStack {
                    Button {
                        source = key
                        replacement = rules[key] ?? ""
                    } label: {
                        Text(verbatim: key + " → " + (rules[key] ?? ""))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button(role: .destructive) { rules[key] = nil } label: {
                        Label("Delete", systemImage: "trash").labelStyle(.iconOnly)
                    }
                }
                .buttonStyle(.borderless)
            }
            if !manageOnly {
                Text("Changed subtitles: \(changes.count)").font(.subheadline.weight(.medium))
                List(changes, id: \.index) { change in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Segment \(change.index + 1)").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: change.text)
                    }
                }
            }
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if !manageOnly {
                    Button("Apply Changes") {
                        viewModel.applyDictionary(CaptionDictionary(rules))
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(changes.isEmpty || viewModel.isSpeakerDiarizationBusy)
                }
            }
        }
        .padding(20)
        .frame(width: 540, height: 480)
        .onAppear { rules = (try? JSONDecoder().decode([String: String].self, from: storedRules)) ?? [:] }
        .onChange(of: rules) { _, updated in
            if let encoded = try? JSONEncoder().encode(updated) { storedRules = encoded }
            preview()
        }
        .onChange(of: viewModel.transcriptionState.confirmedSegments) { _, _ in preview() }
    }
}

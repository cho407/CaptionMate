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

struct CaptionDictionaryView: View {
    @ObservedObject var viewModel: ContentViewModel
    var manageOnly = false
    @Environment(\.dismiss) private var dismiss
    @AppStorage("captionCorrectionRules") private var storedRules = Data()
    @AppStorage("captionCorrectionTerms") private var storedTerms = Data()
    @State private var rules: [CaptionDictionaryRules.Entry] = []
    @State private var dictionary = CaptionDictionary([:])
    @State private var changes: [CaptionDictionary.Change] = []
    @State private var mode = CaptionDictionaryRules.Mode.exact
    @State private var source = ""
    @State private var replacement = ""

    private var storage: CaptionDictionaryRules {
        CaptionDictionaryRules(exact: storedRules, terms: storedTerms)
    }

    private func preview() {
        guard !manageOnly else { return }
        changes = dictionary.changes(in: viewModel.transcriptionState.confirmedSegments.lazy.map(\.text))
    }

    private func save(_ entry: CaptionDictionaryRules.Entry, deleting: Bool = false) {
        guard let data = storage.updating(entry, deleting: deleting) else { return }
        switch entry.mode {
        case .exact: storedRules = data
        case .term: storedTerms = data
        }
        if !deleting || (entry.mode == mode && entry.source == source) {
            source = ""
            replacement = ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label("Correction Dictionary", systemImage: "character.book.closed")
                    .font(.title3.weight(.semibold))
                Spacer()
                Text("Rules are saved on this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ruleEditor
            List(rules, id: \.self) { rule in
                ruleRow(rule)
            }
            .listStyle(.inset)
            .overlay {
                if rules.isEmpty {
                    Text("No saved rules").foregroundStyle(.secondary)
                }
            }
            if !manageOnly {
                previewSection
            }
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if !manageOnly {
                    Button("Apply Changes") {
                        viewModel.applyDictionary(dictionary)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(changes.isEmpty || viewModel.audioState.isTranscribing || viewModel.isSpeakerDiarizationBusy)
                }
            }
        }
        .padding(16)
        .frame(width: 584, height: manageOnly ? 372 : 552)
        .onChange(of: storage, initial: true) { _, saved in
            let exact = saved.decoded(.exact)
            let terms = saved.decoded(.term)
            rules = exact.map { .init(mode: .exact, source: $0.key, replacement: $0.value) }
                + terms.map { .init(mode: .term, source: $0.key, replacement: $0.value) }
            rules.sort { $0.source < $1.source }
            if !manageOnly {
                dictionary = CaptionDictionary(exact, terms: terms)
                preview()
            }
        }
        .onChange(of: viewModel.transcriptionState.confirmedSegments) { _, _ in preview() }
    }

    private var ruleEditor: some View {
        let draft = CaptionDictionaryRules.Entry(mode: mode, source: source, replacement: replacement)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Picker("Match type", selection: $mode) {
                    Text(CaptionDictionaryRules.Mode.exact.title).tag(CaptionDictionaryRules.Mode.exact)
                    Text(CaptionDictionaryRules.Mode.term.title).tag(CaptionDictionaryRules.Mode.term)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Group {
                    if mode == .exact {
                        Text("Case-sensitive, even inside words.")
                    } else {
                        Text("Whole terms, ignoring case. “Open AI” also matches “openai” and “OPEN  AI”.")
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                TextField("Find", text: $source)
                Image(systemName: "arrow.forward").foregroundStyle(.secondary)
                TextField("Replace", text: $replacement)
                Button { save(draft) } label: { Label("Save Rule", systemImage: "plus") }
                    .disabled(!draft.isValid || rules.contains(draft))
            }
        }
    }

    private func ruleRow(_ rule: CaptionDictionaryRules.Entry) -> some View {
        HStack(spacing: 12) {
            Button {
                mode = rule.mode
                source = rule.source
                replacement = rule.replacement
            } label: {
                HStack(spacing: 8) {
                    Text(verbatim: rule.source)
                    Image(systemName: "arrow.forward").foregroundStyle(.secondary)
                    Text(verbatim: rule.replacement).fontWeight(.medium)
                    Spacer()
                    Text(rule.mode.title)
                        .font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            Button(role: .destructive) { save(rule, deleting: true) } label: {
                Label("Delete", systemImage: "trash").labelStyle(.iconOnly)
            }
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 4)
    }

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Changed subtitles: \(changes.count)").font(.subheadline.weight(.semibold)).monospacedDigit()
                Spacer()
                if !changes.isEmpty {
                    Text("Changed subtitles lose word timings.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            List(changes, id: \.index) { change in
                VStack(alignment: .leading, spacing: 4) {
                    Text("Segment \(change.index + 1)").font(.caption.weight(.semibold))
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                        GridRow(alignment: .firstTextBaseline) {
                            Text("Before").font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: change.before).foregroundStyle(.secondary)
                        }
                        GridRow(alignment: .firstTextBaseline) {
                            Text("After").font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: change.after)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)
            .overlay {
                if changes.isEmpty { Text("No Matches").foregroundStyle(.secondary) }
            }
        }
    }
}

private extension CaptionDictionaryRules.Mode {
    var title: LocalizedStringKey { self == .exact ? "Exact" : "Term" }
}

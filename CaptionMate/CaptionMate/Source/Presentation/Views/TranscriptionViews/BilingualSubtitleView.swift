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

import SwiftUI
import Translation
import WhisperKit

struct BilingualSubtitleView: View {
    @ObservedObject var viewModel: ContentViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var draft: BilingualDraft
    @State private var languages: [Locale.Language] = []
    @State private var source: Locale.Language?
    @State private var target: Locale.Language?
    @State private var configuration: TranslationSession.Configuration?
    @State private var importing = false
    @State private var file: URL?
    @State private var error: LocalizedStringKey?
    @State private var completed = 0

    init(viewModel: ContentViewModel, document: TranscriptionResult) {
        self.viewModel = viewModel
        _draft = State(initialValue: BilingualDraft(document: document, original: viewModel.transcriptionState.confirmedSegments))
    }

    private var busy: Bool { file != nil || configuration != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Bilingual subtitles", systemImage: "character.bubble").font(.title3.weight(.semibold))
            if draft.isComplete {
                preview
                Text("Each translation goes below the original. Edited captions lose word timings.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                if !languages.isEmpty {
                    HStack {
                        Picker("Source Language", selection: $source) {
                            Text("Auto").tag(nil as Locale.Language?)
                            choices
                        }
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Picker("Target Language", selection: $target) { choices }
                    }
                    .disabled(busy)
                    Text("Apple Translation runs on this Mac. You may need to download languages.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if busy {
                    ProgressView(value: file == nil ? Double(completed) : nil, total: Double(draft.original.count))
                }
            }
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Divider()
            HStack {
                if draft.isComplete {
                    Button("Back") {
                        draft = BilingualDraft(document: draft.document, original: draft.original)
                        error = nil
                    }
                } else {
                    Button("Import translated SRT or VTT…") { importing = true }.disabled(busy)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if draft.isComplete {
                    Button("Apply Changes") {
                        if viewModel.applyTranslation(draft) { dismiss() }
                        else { error = "The preview changed. Review it again before applying." }
                    }
                    .keyboardShortcut(.defaultAction)
                } else if !languages.isEmpty {
                    Button("Translate") {
                        error = nil
                        completed = 0
                        configuration = .init(source: source, target: target)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || target == nil || source == target)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .task {
            let available = await LanguageAvailability().supportedLanguages
            guard !Task.isCancelled else { return }
            languages = available.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
            source = languages.first { $0.languageCode?.identifier == draft.document.language }
            let preferred = locale.language.languageCode
            target = languages.first { $0 != source && $0.languageCode == preferred } ??
                languages.first { $0 != source && $0.languageCode?.identifier == "en" } ?? languages.first { $0 != source }
        }
        .translationTask(configuration) { session in await translate(session) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [SubtitleFileType.srt.utType, SubtitleFileType.vtt.utType]) { result in
            error = nil
            do { file = try result.get() } catch { self.error = "Import Failed" }
        }
        .task(id: file) {
            guard let file else { return }
            defer { self.file = nil }
            do {
                let cues = try await CancellableAudioWork.run { try SubtitleImport.read(file) }
                draft = try draft.paired(with: cues)
            } catch {
                if !Task.isCancelled { self.error = "Choose an SRT or VTT with the same caption count and times." }
            }
        }
    }

    private var choices: some View {
        ForEach(languages, id: \.self) { language in
            Text(verbatim: name(language)).tag(Optional(language))
        }
    }

    private func name(_ language: Locale.Language) -> String {
        locale.localizedString(forIdentifier: language.minimalIdentifier) ?? language.minimalIdentifier
    }

    private var preview: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(draft.original.indices, id: \.self) { index in
                    if let line = draft.lines[index] {
                        let cue = draft.original[index]
                        Text(TimeInterval(cue.start).formatTimeRange(to: TimeInterval(cue.end)))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(verbatim: cue.text)
                        Text(verbatim: line).fontWeight(.medium)
                        Divider()
                    }
                }
            }
        }
        .frame(height: 240)
        .textSelection(.enabled)
    }

    private func translate(_ session: TranslationSession) async {
        defer { configuration = nil }
        do {
            draft = try await draft.translated(using: session) { completed = $0 }
        } catch {
            if !Task.isCancelled { self.error = "Translation failed. Check the language pair or import translated subtitles." }
        }
    }
}

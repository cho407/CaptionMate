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

//
//  BasicSettingsView.swift
//  CaptionMate
//
//  Created by 조형구 on 3/21/25.
//

import SwiftUI
import WhisperKit

enum TranscriptionLanguageSelection {
    static func resolvedValue(
        selectedLanguage: String,
        availableLanguages: [String]
    ) -> String? {
        if availableLanguages.contains(selectedLanguage) { return selectedLanguage }
        guard let code = Constants.languages[selectedLanguage] else { return nil }
        return availableLanguages.first { Constants.languages[$0] == code }
    }
}

struct BasicSettingsView: View {
    @ObservedObject var viewModel: ContentViewModel
    @ObservedObject private var modelState: ModelManagementState

    init(viewModel: ContentViewModel) {
        self.viewModel = viewModel
        modelState = viewModel.modelManagementState
    }

    private var languageSelection: Binding<String?> {
        Binding(
            get: {
                guard !viewModel.isAutoLanguageEnable else { return nil }
                return TranscriptionLanguageSelection.resolvedValue(
                    selectedLanguage: viewModel.selectedLanguage,
                    availableLanguages: modelState.availableLanguages
                )
            },
            set: { selectedLanguage in
                viewModel.objectWillChange.send()
                if let selectedLanguage {
                    viewModel.selectedLanguage = selectedLanguage
                }
                viewModel.isAutoLanguageEnable = selectedLanguage == nil
            }
        )
    }

    private var speakerDiarizationSelection: Binding<Bool> {
        Binding(
            get: { viewModel.enableSpeakerDiarization },
            set: { viewModel.setSpeakerDiarizationEnabled($0) }
        )
    }

    private var supportsLanguageSelection: Bool {
        modelState.modelState == .loaded && (viewModel.isNanoLoaded || viewModel.whisperKit?.modelVariant.isMultilingual == true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if viewModel.supportsTranslation {
                Picker("decoding_options", selection: Binding(
                    get: { viewModel.selectedTask },
                    set: { task in
                        viewModel.objectWillChange.send()
                        viewModel.selectedTask = task
                        if task == "translate" { viewModel.isAutoLanguageEnable = true }
                    }
                )) {
                    Text("Transcribe").tag("transcribe")
                    Text("Translate to English").tag("translate")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            if modelState.modelState == .loaded, viewModel.whisperKit?.modelVariant.isMultilingual == false {
                LabeledContent("Source Language") {
                    Text(verbatim: viewModel.transcriptionLanguageTitle(for: "english"))
                }
            } else {
                languagePicker
            }

            HStack(spacing: 8) {
                Toggle("Speaker Diarization", isOn: speakerDiarizationSelection)
                    .toggleStyle(.checkbox)
                    .disabled(!viewModel.canChangeSpeakerDiarization)
                    .accessibilityIdentifier("transcription.speakerDiarizationToggle")
                Spacer(minLength: 0)
                if !viewModel.isSpeakerDiarizationAvailable {
                    speakerModelLink
                }
            }
        }
    }

    private var languagePicker: some View {
        Picker("Source Language", selection: languageSelection) {
            Text("Auto").tag(nil as String?)
            Divider()
            ForEach(modelState.availableLanguages, id: \.self) { language in
                Text(verbatim: viewModel.transcriptionLanguageTitle(for: language))
                    .tag(Optional(language))
            }
        }
        .pickerStyle(.menu)
        .disabled(!supportsLanguageSelection || viewModel.selectedTask == "translate")
        .onChange(of: supportsLanguageSelection, initial: true) { _, ready in
            if ready, !viewModel.isAutoLanguageEnable, languageSelection.wrappedValue == nil {
                viewModel.isAutoLanguageEnable = true
            }
        }
        .accessibilityIdentifier("transcription.sourceLanguagePicker")
        .accessibilityValue(
            languageSelection.wrappedValue.map {
                Text(verbatim: viewModel.transcriptionLanguageTitle(for: $0))
            } ?? Text("Auto")
        )
    }

    private var speakerModelLink: some View {
        HStack(spacing: 8) {
            if modelState.isSpeakerDiarizationModelPreparing {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Speaker model is still preparing.")
            } else if modelState.speakerDiarizationModelNeedsRepair {
                Text("Needs repair")
                    .foregroundStyle(.secondary)
            } else {
                Text("Not downloaded")
                    .foregroundStyle(.secondary)
            }
            Button("Manage Models") {
                viewModel.uiState.isModelmanagerViewPresented = true
            }
            .accessibilityIdentifier("transcription.manageSpeakerModel")
        }
    }
}

#Preview {
    BasicSettingsView(viewModel: ContentViewModel())
}

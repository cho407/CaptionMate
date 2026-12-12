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
        availableLanguages.contains(selectedLanguage) ? selectedLanguage : nil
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
                TranscriptionLanguageSelection.resolvedValue(
                    selectedLanguage: viewModel.selectedLanguage,
                    availableLanguages: modelState.availableLanguages
                )
            },
            set: { selectedLanguage in
                guard let selectedLanguage else { return }
                viewModel.selectedLanguage = selectedLanguage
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
        viewModel.whisperKit?.modelVariant.isMultilingual ?? false
    }

    var body: some View {
        VStack(spacing: 16) {
            Picker("decoding_options", selection: $viewModel.selectedTask) {
                ForEach(DecodingTask.allCases, id: \.self) { task in
                    Text(task == .translate
                         ? LocalizedStringKey("Translate to English")
                         : LocalizedStringKey("Transcribe")).tag(task.description)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .onChange(of: viewModel.selectedTask) { _, newValue in
                if newValue == "translate" {
                    viewModel.isAutoLanguageEnable = true
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Toggle("Auto Language", isOn: $viewModel.isAutoLanguageEnable)
                        .disabled(!supportsLanguageSelection || viewModel.selectedTask == "translate")
                    languagePicker
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }

                GridRow {
                    Toggle("Speaker Diarization", isOn: speakerDiarizationSelection)
                        .disabled(!viewModel.canChangeSpeakerDiarization)
                        .accessibilityIdentifier("transcription.speakerDiarizationToggle")
                    speakerOptions
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .toggleStyle(.checkbox)
        }
    }

    private var languagePicker: some View {
        Picker("Source Language", selection: languageSelection) {
            if languageSelection.wrappedValue == nil {
                Text("Select language")
                    .tag(nil as String?)
            }
            ForEach(modelState.availableLanguages, id: \.self) { language in
                Text(verbatim: viewModel.transcriptionLanguageTitle(for: language))
                    .tag(Optional(language))
            }
        }
        .pickerStyle(.menu)
        .disabled(!supportsLanguageSelection || viewModel.isAutoLanguageEnable)
        .accessibilityIdentifier("transcription.sourceLanguagePicker")
        .accessibilityValue(
            languageSelection.wrappedValue.map {
                Text(verbatim: viewModel.transcriptionLanguageTitle(for: $0))
            } ?? Text("Select language")
        )
    }

    @ViewBuilder
    private var speakerOptions: some View {
        if viewModel.isSpeakerDiarizationAvailable {
            if viewModel.enableSpeakerDiarization {
                Picker("Speaker Count", selection: $viewModel.speakerDiarizationSpeakerCount) {
                    ForEach(0 ... 8, id: \.self) { count in
                        Text(viewModel.speakerCountOptionTitleKey(for: count)).tag(count)
                    }
                }
                .pickerStyle(.menu)
                .disabled(viewModel.isSpeakerDiarizationBusy)
                .accessibilityIdentifier("transcription.speakerCountPicker")
            }
        } else if modelState.isSpeakerDiarizationModelPreparing {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Speaker model is still preparing.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } else if modelState.speakerDiarizationModelNeedsRepair {
            Button("Repair speaker model") {
                viewModel.repairDefaultSpeakerDiarizationModel()
            }
        } else {
            Button("Download speaker model") {
                viewModel.prepareDefaultSpeakerDiarizationModelIfNeeded()
            }
        }
    }
}

#Preview {
    BasicSettingsView(viewModel: ContentViewModel())
}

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
//  ControlsView.swift
//  CaptionMate
//
//  Created by 조형구 on 3/21/25.
//

import SwiftUI

struct ControlsView: View {
    @ObservedObject var viewModel: ContentViewModel
    @ObservedObject private var modelState: ModelManagementState

    init(viewModel: ContentViewModel) {
        self.viewModel = viewModel
        modelState = viewModel.modelManagementState
    }

    private var isBusy: Bool {
        viewModel.isBatchTranscribing || viewModel.audioState.isTranscribing || viewModel.isTranscriptionBusy ||
            viewModel.isSpeakerDiarizationBusy || viewModel.isExporting
    }

    private var startHint: LocalizedStringKey? {
        if viewModel.isBatchTranscribing { return "Wait for the batch to finish or cancel it." }
        if isBusy { return "Wait for the current task to finish." }
        if viewModel.audioState.importedAudioURL == nil { return "Import audio or video to start." }
        if !viewModel.canChangeModel || modelState.modelState == .loading ||
            (modelState.modelState == .unloaded && (modelState.hasVisibleDownloadActivity || modelState.catalogLoadState.isLoading)) ||
            modelState.modelState == .prewarming || modelState.modelState == .downloading ||
            modelState.modelState == .unloading {
            return "Wait for the model to finish preparing."
        }
        if modelState.modelState != .loaded { return "Select a model or download one in Manage Models." }
        if viewModel.enableSpeakerDiarization && !viewModel.isSpeakerDiarizationAvailable {
            return "Open Manage Models to prepare the speaker model, or turn off speaker diarization."
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 8) {
            BasicSettingsView(viewModel: viewModel)
                .disabled(isBusy)

            Divider()
                .padding(.vertical, 8)

            let setup = viewModel.setupModel
            if let download = viewModel.setupDownload {
                HStack(spacing: 8) {
                    Text(verbatim: modelState.familyName(for: download))
                        .lineLimit(1)
                    if modelState.isQueued(model: download) {
                        Text("Queued for download")
                    } else {
                        ProgressView(value: Double(modelState.downloadProgressValue(for: download)))
                            .progressViewStyle(.linear)
                            .frame(maxWidth: 220)
                        Text(verbatim: modelState.formattedDownloadProgress(for: download))
                            .monospacedDigit()
                    }
                    Button("Cancel") { viewModel.cancelDownload(download) }
                        .disabled(modelState.isCancelling(model: download))
                        .accessibilityIdentifier("transcription.cancelSetupDownload")
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("transcription.setupProgress")
            } else if let setup {
                HStack(spacing: 6) {
                    if modelState.localModels.isEmpty {
                        Text("Recommended model")
                        Text(verbatim: modelState.downloadSummary(for: setup))
                            .layoutPriority(1)
                    } else {
                        Text(verbatim: modelState.familyName(for: setup))
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("transcription.setupSummary")
            } else if let startHint {
                Label(startHint, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    // A split view measures at zero width too. An unbounded hint can
                    // otherwise make the whole window taller than the screen.
                    .lineLimit(2)
                    .help(Text(startHint))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityIdentifier("transcription.startHint")
            }

            HStack(spacing: 16) {
                ViewThatFits(in: .horizontal) {
                    secondaryActions.fixedSize()
                    secondaryActions.labelStyle(.iconOnly)
                }
                Spacer(minLength: 0)
                Group {
                    if let setup {
                        let installed = modelState.localModels.contains(setup)
                        let retry = modelState.downloadErrors[setup] != nil
                        Button(installed ? LocalizedStringKey("Load Model") : (retry ? "Retry Download" : "Download Model")) {
                            // A stale local choice must never become an unconfirmed download.
                            guard viewModel.setupModel == setup, installed == modelState.localModels.contains(setup) else { return }
                            viewModel.selectModel(setup)
                        }
                        .accessibilityIdentifier("transcription.prepareModel")
                    } else {
                        Button("Start Transcription") {
                            guard let url = viewModel.audioState.importedAudioURL else { return }
                            viewModel.transcribeFile(path: url.path)
                            if viewModel.audioState.isTranscribing {
                                viewModel.uiState.isTranscribingView = true
                            }
                        }
                        .disabled(startHint != nil)
                        .keyboardShortcut(.return, modifiers: [.command])
                        .accessibilityIdentifier("Start Transcription")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .layoutPriority(1)
            }
            .disabled(isBusy)

            LocalProcessingNotice(viewModel: viewModel)
        }
        .frame(maxWidth: 960)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .sheet(isPresented: $viewModel.uiState.showAdvancedOptions) {
            SettingsView(viewModel: viewModel)
                .environment(\.locale, .init(identifier: viewModel.appLanguage))
        }
        .navigationDestination(isPresented: $viewModel.uiState.isTranscribingView) {
            TranscriptionView(viewModel: viewModel)
        }
    }

    private var secondaryActions: some View {
        HStack(spacing: 16) {
            if viewModel.audioState.importedAudioURL != nil {
                Button(action: viewModel.selectFile) {
                    Label("Import Files", systemImage: "folder")
                }
                .help("Import Files")
                .accessibilityIdentifier("Import File")
            }
            Button {
                guard viewModel.confirmDiscardingUnsavedChanges() else { return }
                viewModel.resetState()
            } label: {
                Label("Reset", systemImage: "arrow.counterclockwise")
            }
            .disabled(viewModel.audioState.importedAudioURL == nil && !viewModel.canSaveCurrentProject)
            .help("Reset")
            .accessibilityIdentifier("Reset")

            Button {
                viewModel.uiState.showAdvancedOptions = true
            } label: {
                Label("Settings", systemImage: "slider.horizontal.3")
            }
            .help("Settings")
            .accessibilityIdentifier("Settings")
        }
        .buttonStyle(.borderless)
    }
}

#Preview {
    ControlsView(viewModel: ContentViewModel())
}

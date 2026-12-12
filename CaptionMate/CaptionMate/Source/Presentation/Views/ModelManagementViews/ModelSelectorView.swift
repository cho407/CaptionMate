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
//  ModelSelectorView.swift
//  CaptionMate
//
//  Created by 조형구 on 3/21/25.
//

import SwiftUI
import WhisperKit

struct ModelSelectorView: View {
    @ObservedObject var viewModel: ContentViewModel
    @ObservedObject var modelState: ModelManagementState
    @Environment(\.colorScheme) private var colorScheme
    @State private var didCheckStartupModels = false

    init(viewModel: ContentViewModel) {
        self.viewModel = viewModel
        modelState = viewModel.modelManagementState
    }

    private var modelLoadStatus: Text? {
        let modelName = modelState.displayName(for: viewModel.selectedModel)
        switch modelState.modelState {
        case .loading:
            return Text("Loading \(modelName)")
        case .prewarming:
            return Text("Specializing \(modelName)")
        case .unloading:
            return Text("Unloading")
        case .downloading:
            return Text("Downloading \(modelName)")
        default:
            return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("Models", systemImage: "cpu")
                    .font(.headline)
                Spacer(minLength: 0)
                Text(modelState.modelState.captionMateLocalizedKey)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("modelSelector.status")
            }

            Menu {
                ForEach(modelState.availableModels, id: \.self) { model in
                    let isLocal = modelState.localModels.contains(model)
                    let isSelected = model == viewModel.selectedModel && modelState.hasVisibleModelSelection(for: model)
                    Button {
                        viewModel.selectModel(model)
                    } label: {
                        Label {
                            Text(verbatim: modelState.displayName(for: model))
                        } icon: {
                            Image(systemName: isLocal ? (isSelected ? "checkmark" : "internaldrive") : "arrow.down.circle")
                                .foregroundStyle(isSelected ? Color.accentColor : Color.modelSelectorText(for: colorScheme))
                        }
                    }
                    .disabled(modelState.isDownloading(model: model) || modelState.isQueued(model: model))
                }
            } label: {
                Group {
                    if modelState.hasVisibleModelSelection(for: viewModel.selectedModel) {
                        Text(verbatim: modelState.displayName(for: viewModel.selectedModel))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("Select model")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(!viewModel.canChangeModel || modelState.availableModels.isEmpty)
            .accessibilityIdentifier("modelSelector.selectedModel")

            if modelState.modelState == .unloaded, modelState.hasModelLoadError,
               let error = modelState.modelLoadError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .help(Text(error))
            } else if let status = modelLoadStatus {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    status
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("modelSelector.loadActivity")
            } else if modelState.availableModels.isEmpty && modelState.catalogLoadState.isLoading {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading model catalog")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                viewModel.uiState.isModelmanagerViewPresented = true
            } label: {
                Label("Manage Models", systemImage: "tray.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("modelSelector.manageModelsButton")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("modelSelector.container")
        .onChange(of: modelState.catalogLoadState, initial: true) { _, state in
            // The local scan completes before the remote catalog. Never interrupt import with an empty-model sheet.
            guard !didCheckStartupModels, state == .loadingRemote || state == .ready else { return }
            didCheckStartupModels = true
#if DEBUG
            guard !viewModel.shouldSkipModelSelectorAutoActionsForUITesting else { return }
#endif
            guard modelState.modelState == .unloaded, viewModel.canChangeModel,
                  let firstLocal = modelState.localModels.first else { return }
            let selected = viewModel.selectedModel
            viewModel.selectModel(modelState.localModels.contains(selected) ? selected : firstLocal)
        }
        .onChange(of: viewModel.selectedModel) { _, newModel in
            if viewModel.modelManagementState.localModels.contains(newModel) {
                viewModel.loadModel(newModel)
            }
        }
    }
}

#Preview {
    ModelSelectorView(viewModel: ContentViewModel())
}

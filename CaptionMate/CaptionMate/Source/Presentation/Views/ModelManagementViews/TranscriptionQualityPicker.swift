// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import SwiftUI

struct TranscriptionQualityPicker: View {
    @ObservedObject private var viewModel: ContentViewModel
    @ObservedObject private var state: ModelManagementState
    @State private var pendingDownload: String?

    init(viewModel: ContentViewModel) {
        self.viewModel = viewModel
        state = viewModel.modelManagementState
    }

    var body: some View {
        let choices = ModelCatalogService.qualityChoices(available: state.availableModels,
                                                        recommended: viewModel.recommendedModel,
                                                        translating: viewModel.selectedTask == "translate")
        let selected = viewModel.selectedModel
        Menu {
            ForEach(choices, id: \.model) { choice in
                option(choice.model, title: Text(LocalizedStringKey(choice.quality.rawValue)))
            }
            if !state.localModels.isEmpty {
                Menu("Installed Models") {
                    ForEach(state.localModels, id: \.self) { model in
                        option(model, title: Text(verbatim: state.displayName(for: model)))
                    }
                }
            }
        } label: {
            Group {
                if !state.hasVisibleModelSelection(for: selected) {
                    Text("Select model")
                } else if let choice = choices.first(where: { $0.model == selected }) {
                    Text(LocalizedStringKey(choice.quality.rawValue))
                } else {
                    Text(verbatim: state.displayName(for: selected))
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(!viewModel.canChangeModel || (choices.isEmpty && state.localModels.isEmpty))
        .accessibilityIdentifier("modelSelector.selectedModel")
        .alert("Download model?", isPresented: Binding(
            get: { pendingDownload != nil }, set: { if !$0 { pendingDownload = nil } }
        ), presenting: pendingDownload) { model in
            Button("Download") { viewModel.selectModel(model) }
            Button("Cancel", role: .cancel) {}
        } message: { model in
            Text(verbatim: "\(state.displayName(for: model)) · \(size(model))")
        }
    }

    private func size(_ model: String) -> String {
        ByteCountFormatter.string(fromByteCount: state.downloadDisplaySize(for: model), countStyle: .file)
    }

    private func option(_ model: String, title: Text) -> some View {
        let installed = state.localModels.contains(model)
        let selected = viewModel.currentLoadedModel == model && state.modelState == .loaded
        return Button {
            if installed { viewModel.selectModel(model) } else { pendingDownload = model }
        } label: {
            Label {
                if installed { title } else { title + Text(verbatim: " · \(size(model))") }
            } icon: {
                Image(systemName: selected ? "checkmark" : installed ? "internaldrive" : "arrow.down.circle")
            }
        }
        .disabled(selected || (!installed && !state.canStartDownload(model: model)))
    }
}

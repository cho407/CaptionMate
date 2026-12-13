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
//  ComputeUnitsView.swift
//  CaptionMate
//
//  Created by 조형구 on 3/21/25.
//

import CoreML
import SwiftUI
import WhisperKit

struct ComputeUnitsView: View {
    @ObservedObject var viewModel: ContentViewModel
    @ObservedObject var modelState: ModelManagementState

    init(viewModel: ContentViewModel) {
        self.viewModel = viewModel
        modelState = viewModel.modelManagementState
    }

    var body: some View {
        DisclosureGroup(isExpanded: $viewModel.uiState.showComputeUnits) {
            VStack(spacing: 12) {
                computePicker("Audio Encoder", selection: $viewModel.encoderComputeUnits)
                computePicker("Text Decoder", selection: $viewModel.decoderComputeUnits)
            }
            .padding(.top, 12)
            .disabled(!viewModel.canChangeModel)
        } label: {
            Button {
                viewModel.uiState.showComputeUnits.toggle()
            } label: {
                Text("Compute Units")
                    .font(.headline)
            }
            .buttonStyle(.plain)
        }
    }

    private func computePicker(_ label: LocalizedStringKey, selection: Binding<MLComputeUnits>) -> some View {
        LabeledContent {
            Picker(label, selection: Binding(
                get: { selection.wrappedValue },
                set: { units in
                    guard viewModel.canChangeModel, selection.wrappedValue != units else { return }
                    viewModel.objectWillChange.send()
                    selection.wrappedValue = units
                    if modelState.modelState == .loaded, modelState.localModels.contains(viewModel.selectedModel) {
                        viewModel.loadModel(viewModel.selectedModel)
                    }
                }
            )) {
                Text("CPU").tag(MLComputeUnits.cpuOnly)
                Text("GPU").tag(MLComputeUnits.cpuAndGPU)
                Text("Neural Engine").tag(MLComputeUnits.cpuAndNeuralEngine)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 160)
        } label: {
            Text(label)
        }
    }
}

#Preview {
    ComputeUnitsView(viewModel: ContentViewModel())
}

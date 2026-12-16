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
//  TranscriptionControlView.swift
//  CaptionMate
//
//  Created by 조형구 on 6/13/25.
//

import SwiftUI

struct TranscriptionControlView: View {
    @ObservedObject var viewModel: ContentViewModel

    @State private var showDiagnostics = false
    var body: some View {
        VStack {
            if showDiagnostics {
                HStack(spacing: 12) {
                    Text("\(viewModel.transcriptionState.effectiveRealTimeFactor, specifier: "%.3f") RTF")
                    Spacer()
                    Text("\(viewModel.transcriptionState.effectiveSpeedFactor, specifier: "%.1f") Speed Factor")
                        .lineLimit(1)
                    Spacer()
                    Text("\(viewModel.transcriptionState.tokensPerSecond, specifier: "%.0f") tok/s")
                    Spacer()
                    Text("First token: \(viewModel.transcriptionState.firstTokenTime - viewModel.transcriptionState.pipelineStart, specifier: "%.2f")s")
                }
                .font(.caption.monospacedDigit())
                .padding(.vertical, 4)
            }
            Divider()
            HStack {
                Button {
                    guard viewModel.confirmDiscardingUnsavedChanges() else { return }
                    withAnimation {
                        viewModel.resetState()
                    }
                } label: {
                    Label("Back", systemImage: "chevron.backward")
                }
                .lineLimit(1)
                .buttonStyle(.borderless)
                .disabled(viewModel.audioState.isTranscribing || viewModel.isTranscriptionBusy || viewModel.isExporting)
                .accessibilityIdentifier("transcription.backButton")

                if viewModel.transcriptionState.currentEncodingLoops > 0 {
                    Button {
                        showDiagnostics.toggle()
                    } label: {
                        Label("Decoder Diagnostics", systemImage: "speedometer").labelStyle(.iconOnly)
                    }
                    .help("Decoder Diagnostics")
                    .buttonStyle(.borderless)
                }

                Spacer()

                Button {
                    Task { await viewModel.exportTranscription(skipQualityReview: false) }
                } label: {
                    let label = Label("Output preview", systemImage: "doc.text.magnifyingglass")
                    ViewThatFits(in: .horizontal) {
                        label.fixedSize()
                        label.labelStyle(.iconOnly)
                    }
                }
                .disabled(!viewModel.canExportTranscription)
                .help("Output preview")
                .accessibilityIdentifier("transcription.exportPreviewButton")

                Button {
                    Task { await viewModel.exportTranscription() }
                } label: {
                    HStack {
                        if viewModel.isExporting {
                            ProgressView().controlSize(.small)
                        }
                        Label(
                            viewModel.isExporting ? "Exporting" : "Export Subtitle",
                            systemImage: "square.and.arrow.up"
                        )
                        .font(.headline)
                        .padding(8)
                    }
                }
                .environment(\.locale, .init(identifier: viewModel.appLanguage))
                .disabled(!viewModel.canExportTranscription)
                .accessibilityIdentifier("transcription.exportButton")
                .layoutPriority(1)
                .buttonStyle(.borderedProminent)
            }
            LocalProcessingNotice(viewModel: viewModel)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
    }
}

#Preview {
    TranscriptionControlView(viewModel: ContentViewModel())
}

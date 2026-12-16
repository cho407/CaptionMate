// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import SwiftUI

struct CueRevisionSheet: View {
    @ObservedObject var viewModel: ContentViewModel
    let revision: CueRevision

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Retranscribe Caption", systemImage: "waveform.badge.magnifyingglass")
                    .font(.headline)
                Spacer()
                Text(TimeInterval(revision.original.start).formatTimeRange(to: TimeInterval(revision.original.end)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    comparison("Current caption", text: revision.original.text)
                    Divider()
                    switch revision.outcome {
                    case .listening:
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Transcribing")
                        }
                    case .failed:
                        Label("Transcription Failed", systemImage: "exclamationmark.triangle")
                    case .noSpeech:
                        Text("No speech detected in this caption.")
                    case .unchanged:
                        Text("The text already matches.")
                    case let .proposed(cue):
                        comparison("Suggested caption", text: cue.text)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .frame(height: 142)
            HStack {
                Button { viewModel.playTranscriptionSegment(at: revision.index) } label: {
                    Label("Replay Segment", systemImage: "play.circle")
                }
                .disabled(!revision.isCurrent(in: viewModel))
                Spacer()
                Button("Cancel") { viewModel.cancelCueRevision() }
                    .keyboardShortcut(.cancelAction)
                if case .proposed = revision.outcome {
                    Button("Replace") { viewModel.applyCueRevision(revision) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!revision.isCurrent(in: viewModel) || viewModel.isTranscriptionBusy)
                        .accessibilityIdentifier("transcription.applyRevision")
                }
            }
        }
        .padding(20)
        .frame(width: 512)
        .onDisappear { if viewModel.audioState.isPlaying { viewModel.pauseImportedAudio() } }
    }

    private func comparison(_ heading: LocalizedStringKey, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(heading).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: text).font(.body)
        }
    }
}

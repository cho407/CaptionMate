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
import WhisperKit

struct TranscriptionReadBlock: Identifiable, Equatable {
    let id: Int
    let start: Float
    var end: Float
    var text: String
    let speakerID: Int?
    var lastIndex: Int

    static func grouped(
        segments: [TranscriptionSegment],
        speakerAssignments: [SpeakerSegmentAssignment?]
    ) -> [Self] {
        var blocks: [Self] = []
        blocks.reserveCapacity(segments.count)

        for (index, segment) in segments.enumerated() {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let speakerID = speakerAssignments.indices.contains(index)
                ? speakerAssignments[index]?.speakerID
                : nil

            if let lastIndex = blocks.indices.last,
               blocks[lastIndex].speakerID == speakerID,
               segment.start - blocks[lastIndex].end < 1.5,
               segment.end - blocks[lastIndex].start <= 20,
               blocks[lastIndex].text.count + text.count < 240 {
                blocks[lastIndex].end = max(blocks[lastIndex].end, segment.end)
                blocks[lastIndex].text += " \(text)"
                blocks[lastIndex].lastIndex = index
            } else {
                blocks.append(
                    Self(
                        id: index,
                        start: segment.start,
                        end: segment.end,
                        text: text,
                        speakerID: speakerID,
                        lastIndex: index
                    )
                )
            }
        }

        return blocks
    }
}

struct TranscriptionModeHeader: View {
    @ObservedObject var viewModel: ContentViewModel
    let currentIndex: Int?
    let find: () -> Void
    @Environment(\.undoManager) private var undoManager

    private var title: LocalizedStringKey {
        if viewModel.transcriptionState.speakerDiarization.isRunning {
            return viewModel.transcriptionState.speakerDiarization.titleKey
        }
        return viewModel.uiState.isSubtitleEditing
            ? "Edit Subtitles"
            : "Transcription Complete"
    }

    static func shouldShow(
        isTranscribing: Bool,
        isEditing: Bool,
        hasSegments: Bool
    ) -> Bool {
        !isTranscribing && (isEditing || hasSegments)
    }

    private var shouldShowHeader: Bool {
        Self.shouldShow(
            isTranscribing: viewModel.audioState.isTranscribing,
            isEditing: viewModel.uiState.isSubtitleEditing,
            hasSegments: !viewModel.transcriptionState.confirmedSegments.isEmpty
        )
    }

    var body: some View {
        if shouldShowHeader {
            HStack(spacing: 12) {
                Label(
                    title,
                    systemImage: viewModel.transcriptionState.speakerDiarization.isRunning
                        ? "person.2.wave.2"
                        : (viewModel.uiState.isSubtitleEditing ? "pencil.line" : "checkmark.circle.fill")
                )
                .font(.headline)
                .foregroundStyle(
                    viewModel.transcriptionState.speakerDiarization.isRunning ? Color.secondary :
                        (viewModel.uiState.isSubtitleEditing ? Color.primary : Color.green)
                )
                .lineLimit(1)
                .layoutPriority(1)
                if viewModel.canSaveCurrentProject {
                    Button { viewModel.saveCurrentProject() } label: {
                        let dirty = viewModel.hasUnsavedProjectChanges
                        let status = Label(dirty ? LocalizedStringKey("Unsaved changes") : "Project Saved",
                                           systemImage: dirty ? "square.and.arrow.down" : "checkmark.circle")
                        ViewThatFits(in: .horizontal) {
                            status.fixedSize()
                            status.labelStyle(.iconOnly)
                        }
                        .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(viewModel.projectLibraryState.isSaving)
                    .help("Save Project")
                }
                Spacer()
                Button(action: find) {
                    Label("Find", systemImage: "magnifyingglass").labelStyle(.iconOnly)
                }
                .keyboardShortcut("f", modifiers: .command)
                .help("Find")
                .disabled(viewModel.transcriptionState.confirmedSegments.isEmpty)

                if viewModel.uiState.isSubtitleEditing {
                    Button { undoManager?.undo() } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(undoManager?.canUndo != true || viewModel.isSpeakerDiarizationBusy)
                    .help("Undo")
                    .accessibilityIdentifier("transcription.undoButton")
                    Button { undoManager?.redo() } label: {
                        Label("Redo", systemImage: "arrow.uturn.forward")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(undoManager?.canRedo != true || viewModel.isSpeakerDiarizationBusy)
                    .help("Redo")
                    .accessibilityIdentifier("transcription.redoButton")
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            viewModel.applySubtitleEdits()
                        }
                    } label: {
                        Label("Finish Editing", systemImage: "checkmark")
                    }
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .keyboardShortcut(.return, modifiers: [.command])
                    .accessibilityIdentifier("transcription.applyEditsButton")
                } else {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            viewModel.beginSubtitleEditing()
                            viewModel.uiState.focusedSubtitleSegmentIndex = currentIndex
                        }
                    } label: {
                        Label("Edit Subtitles", systemImage: "pencil")
                    }
                    .buttonStyle(.bordered)
                    .fixedSize()
                    .accessibilityIdentifier("transcription.editButton")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial)
        }
    }
}

struct TranscriptionCompletedView: View {
    @ObservedObject var viewModel: ContentViewModel
    let currentIndex: Int?
    let followsPlayback: Bool
    @Environment(\.colorScheme) private var colorScheme

    @State private var blocks: [TranscriptionReadBlock] = []

    private func groupParagraphs() {
        blocks = TranscriptionReadBlock.grouped(
            segments: viewModel.transcriptionState.confirmedSegments,
            speakerAssignments: viewModel.transcriptionState.speakerAssignments
        )
    }

    var body: some View {
        let activeID = currentIndex.flatMap { index in
            blocks.last { $0.id <= index && index <= $0.lastIndex }?.id
        }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(blocks) { block in
                        paragraph(block, active: block.id == activeID)
                    }
                    if viewModel.enableDecoderPreview {
                        Text(viewModel.transcriptionState.currentText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
            }
            .background(Color.transcriptionBackground(for: colorScheme))
            .frame(maxWidth: .infinity)
            .defaultScrollAnchor(.top)
            .textSelection(.enabled)
            .accessibilityIdentifier("transcription.completedView")
            .onChange(of: followsPlayback ? activeID : nil, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .onChange(of: viewModel.transcriptionState.confirmedSegments, initial: true) { groupParagraphs() }
        .onChange(of: viewModel.transcriptionState.speakerAssignments) { groupParagraphs() }
    }

    private func paragraph(_ block: TranscriptionReadBlock, active: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { viewModel.playAudioRange(start: block.start, end: block.end) } label: {
                    Label("Replay Segment", systemImage: "play.circle").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(!viewModel.canPlayImportedAudio)
                .help("Replay Segment")
                .accessibilityIdentifier("transcription.replayBlock.\(block.id)")
                if let speakerID = block.speakerID {
                    speakerLabel(for: speakerID)
                        .accessibilityIdentifier("transcription.completedSpeaker.\(block.id)")
                } else if viewModel.hasSpeakerReviewContext {
                    Label("Unassigned Speaker", systemImage: "person.crop.circle.badge.questionmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if viewModel.enableTimestamps {
                    Text(TimeInterval(block.start).formatTimeRange(to: TimeInterval(block.end)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Text(attributedText(for: block))
                .font(.body)
                .lineSpacing(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.openURL, OpenURLAction { url in
                    guard url.scheme == "captionmate-cue", let index = Int(url.lastPathComponent) else { return .discarded }
                    viewModel.selectSubtitle(at: index)
                    return .handled
                })
                .accessibilityIdentifier("transcription.completedText.\(block.id)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(active ? Color.accentColor.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcription.completedBlock.\(block.id)")
    }

    private func attributedText(for block: TranscriptionReadBlock) -> AttributedString {
        let cues = viewModel.transcriptionState.confirmedSegments
        guard viewModel.canPlayImportedAudio, cues.indices.contains(block.lastIndex) else {
            return AttributedString(block.text)
        }
        var paragraph = AttributedString()
        for index in block.id ... block.lastIndex {
            let text = cues[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            var phrase = AttributedString(text)
            phrase.link = URL(string: "captionmate-cue://subtitle/\(index)")
            phrase.foregroundColor = index == currentIndex ? Color.accentColor : .primary
            if !paragraph.characters.isEmpty { paragraph.append(AttributedString(" ")) }
            paragraph.append(phrase)
        }
        return paragraph
    }

    @ViewBuilder
    private func speakerLabel(for speakerID: Int) -> some View {
        let customName = viewModel.speakerName(for: speakerID)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        Label {
            if customName.isEmpty {
                Text("Speaker \(speakerID + 1)")
            } else {
                Text(verbatim: customName)
            }
        } icon: {
            Image(systemName: "person.fill")
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(CaptionTimeline.tint(for: speakerID))
    }
}

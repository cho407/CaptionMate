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
//  TranscriptionView.swift
//  CaptionMate
//
//  Created by 조형구 on 3/21/25.
//

import AppKit
import SwiftUI
import CaptionMateKit

struct TranscriptionView: View {
    @ObservedObject var viewModel: ContentViewModel
    @Environment(\.undoManager) private var undoManager
    @State private var timeline: PlaybackIndex?
    @State private var playhead: Int?
    @State private var follow = true
    @State private var showSpeakers = false
    @State private var pendingTextFocus: Int?
    @State private var saveAfterReview = false
    @FocusState private var searchFocused: Bool
    @State private var showFind = false
    @State private var showMovie = true
    @State private var showDictionary = false

    private var segments: [CaptionSegment] { viewModel.transcriptionState.confirmedSegments }

    private var reviewing: Bool {
        viewModel.uiState.showSubtitleReview && !viewModel.uiState.subtitleReviewIsForExport
    }

    private var exportPresented: Binding<Bool> {
        Binding(
            get: { viewModel.uiState.showSubtitleReview && viewModel.uiState.subtitleReviewIsForExport },
            set: { if !$0 && viewModel.uiState.subtitleReviewIsForExport { viewModel.uiState.showSubtitleReview = false } }
        )
    }

    private func updatePlayhead(_ time: TimeInterval) {
        let index = viewModel.canPlayImportedAudio ? timeline?.index(at: time) : nil
        if playhead != index { playhead = index }
    }

    private func editCue(_ index: Int) {
        guard !viewModel.audioState.isTranscribing, segments.indices.contains(index) else { return }
        searchFocused = false
        follow = false
        pendingTextFocus = index
        viewModel.beginSubtitleEditing(at: index)
        if viewModel.repeatingSegment != nil || (viewModel.previewMovie != nil && !viewModel.audioState.isPlaying) {
            viewModel.selectSubtitle(at: index)
        }
    }

    private func cueStep(_ offset: Int) -> some View {
        let destination = (viewModel.uiState.focusedSubtitleSegmentIndex ?? 0) + offset
        let title: LocalizedStringKey = offset < 0 ? "Previous caption" : "Next caption"
        return Button {
            guard NSApp.keyWindow?.makeFirstResponder(nil) != false else { return }
            searchFocused = false
            follow = false
            pendingTextFocus = destination
            viewModel.selectSubtitle(at: destination)
        } label: {
            Label(title, systemImage: offset < 0 ? "chevron.up" : "chevron.down")
                .labelStyle(.iconOnly)
        }
        .help(Text(title))
        .disabled(!segments.indices.contains(destination))
        .keyboardShortcut(offset < 0 ? .leftArrow : .rightArrow, modifiers: [.option, .command])
        .accessibilityIdentifier(offset < 0 ? "transcription.previousCue" : "transcription.nextCue")
    }

    @ViewBuilder private var editingToolbar: some View {
        HStack(spacing: 8) {
            ControlGroup {
                cueStep(-1)
                cueStep(1)
            }
            .fixedSize()
            let index = viewModel.uiState.focusedSubtitleSegmentIndex ?? 0
            Text(verbatim: "\(index + 1) / \(segments.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if viewModel.canPlayImportedAudio {
                Button {
                    guard NSApp.keyWindow?.makeFirstResponder(nil) != false else { return }
                    viewModel.retranscribeCue(at: index)
                } label: {
                    let action = Label("Retranscribe Caption", systemImage: "waveform.badge.magnifyingglass")
                    ViewThatFits(in: .horizontal) {
                        action.fixedSize()
                        action.labelStyle(.iconOnly)
                    }
                }
                .disabled(!viewModel.canRetranscribeCue(at: index))
                .keyboardShortcut("r", modifiers: [.option, .command])
                .help(viewModel.engine == nil ? Text("Select a model or download one in Manage Models.") : Text("Retranscribe Caption"))
                .accessibilityIdentifier("transcription.retranscribeCue")
            }
            Button { showDictionary = true } label: {
                Label("Correction Dictionary", systemImage: "character.book.closed").labelStyle(.iconOnly)
            }
            .help("Correction Dictionary")
            .sheet(isPresented: $showDictionary) { CaptionDictionaryView(viewModel: viewModel) }
            if viewModel.enableSpeakerDiarization || viewModel.hasSpeakerReviewContext {
                Button { showSpeakers.toggle() } label: {
                    Label("Speakers", systemImage: "person.2")
                        .labelStyle(.iconOnly)
                }
                .help("Speakers")
                .accessibilityIdentifier("speakerEditor.container")
                .popover(isPresented: $showSpeakers) {
                    ScrollView { SpeakerNameEditorView(viewModel: viewModel) }
                        .frame(width: 500, height: 280)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
        if showFind {
            SubtitleSearchReplaceBar(viewModel: viewModel, searchFocused: $searchFocused) {
                showFind = false
                pendingTextFocus = viewModel.uiState.focusedSubtitleSegmentIndex ?? 0
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
        }
    }

    private var workspace: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 760
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                let sideBySide = geometry.size.width >= 840
                let workspace = sideBySide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                workspace {
                    if showMovie, !reviewing, let movie = viewModel.previewMovie, !segments.isEmpty {
                        MoviePreview(
                            source: movie, clock: viewModel.audioPlaybackState,
                            rate: viewModel.audioState.isPlaying ? viewModel.playbackRates[viewModel.currentPlaybackRateIndex] : 0,
                            caption: playhead.flatMap { segments.indices.contains($0) ? segments[$0].text : nil }
                        )
                        .id(ObjectIdentifier(movie))
                        .frame(width: sideBySide ? min(600, geometry.size.width * 0.42) : nil,
                               height: sideBySide ? nil : min(220, geometry.size.height * 0.4))
                    }
                    if segments.isEmpty && !viewModel.audioState.isTranscribing &&
                        (viewModel.uiState.isSubtitleEditing || viewModel.transcriptionResult != nil) {
                        ContentUnavailableView("No subtitles are ready.", systemImage: "captions.bubble")
                    } else if viewModel.uiState.isSubtitleEditing {
                        SubtitleEditor(
                            viewModel: viewModel, playhead: playhead, follow: $follow,
                            pendingTextFocus: $pendingTextFocus, edit: editCue
                        )
                    } else {
                        TranscriptionCompletedView(
                            viewModel: viewModel, currentIndex: playhead, followsPlayback: follow, edit: editCue
                        )
                    }
                }
                if reviewing {
                    Divider()
                    SubtitleReviewPanel(viewModel: viewModel, forExport: false, saveAfterReview: $saveAfterReview)
                        .frame(width: wide ? 272 : nil, height: wide ? nil : min(196, geometry.size.height * 0.5))
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            TranscriptionModeHeader(viewModel: viewModel) {
                let selected = viewModel.uiState.focusedSubtitleSegmentIndex.flatMap {
                    segments.indices.contains($0) ? $0 : nil
                }
                editCue((follow ? playhead : selected) ?? playhead ?? 0)
            } find: {
                showFind = true
                pendingTextFocus = nil
                follow = false
                if !viewModel.uiState.isSubtitleEditing { viewModel.beginSubtitleEditing() }
                Task { @MainActor in
                    await Task.yield()
                    guard pendingTextFocus == nil, viewModel.uiState.isSubtitleEditing else { return }
                    searchFocused = true
                }
            }
            if !viewModel.audioState.isTranscribing {
                if viewModel.transcriptionState.speakerDiarization.isRunning ||
                    viewModel.transcriptionState.speakerDiarization.errorMessage != nil {
                    SpeakerDiarizationStatusView(viewModel: viewModel)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                }
                if viewModel.hasSpeakerReviewContext || !viewModel.uiState.subtitleQualityIssues.isEmpty {
                    SubtitleQualitySummaryView(viewModel: viewModel)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                }
            }

            if viewModel.uiState.isSubtitleEditing && !segments.isEmpty {
                editingToolbar
            }

            workspace
            if !viewModel.audioState.isTranscribing && !segments.isEmpty {
                TranscriptionPlaybackBar(viewModel: viewModel, currentIndex: playhead, follow: $follow,
                                         showMovie: $showMovie, reviewing: reviewing)
            }

            if let progress = viewModel.transcriptionProgress, viewModel.isTranscriptionProgressVisible {
                HStack {
                    ProgressView(progress)
                        .progressViewStyle(.linear)
                        .labelsHidden()
                        .padding(.leading)

                    Button {
                        viewModel.cancelTranscription()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.red)
                    }
                    .buttonStyle(BorderlessButtonStyle())
                    .padding(.trailing)
                }
            }
            TranscriptionControlView(viewModel: viewModel)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcription.view")
        .onAppear { viewModel.subtitleUndoManager = undoManager }
        .onChange(of: undoManager) { _, manager in viewModel.subtitleUndoManager = manager }
        .onChange(of: segments, initial: true) { previous, cues in
            // Text edits don't change which caption is playing. Never rebuild the index while typing.
            if timeline != nil, previous.elementsEqual(cues, by: { $0.start == $1.start && $0.end == $1.end }) {
                return
            }
            timeline = PlaybackIndex(cues)
            updatePlayhead(viewModel.audioPlaybackState.currentPlayerTime)
        }
        .onReceive(viewModel.audioPlaybackState.$currentPlayerTime) { time in
            updatePlayhead(time)
        }
        .onChange(of: viewModel.canPlayImportedAudio) { _, _ in
            updatePlayhead(viewModel.audioPlaybackState.currentPlayerTime)
        }
        .onChange(of: viewModel.uiState.isSubtitleEditing) { _, editing in
            if !editing { showFind = false }
        }
        .sheet(isPresented: Binding(
            get: { viewModel.cueRevision != nil },
            set: { if !$0 { viewModel.cancelCueRevision() } }
        )) {
            if let revision = viewModel.cueRevision {
                CueRevisionSheet(viewModel: viewModel, revision: revision)
            }
        }
        .sheet(isPresented: exportPresented, onDismiss: {
            guard saveAfterReview else {
                viewModel.clearExportPreview()
                return
            }
            saveAfterReview = false
            Task { await viewModel.exportTranscription() }
        }) {
            SubtitleReviewPanel(viewModel: viewModel, forExport: true, saveAfterReview: $saveAfterReview)
                .frame(width: 800, height: 552)
                .environment(\.locale, .init(identifier: viewModel.appLanguage))
        }
        .confirmationDialog(
            "Replace manual speaker corrections?",
            isPresented: $viewModel.uiState.showSpeakerReanalysisConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reanalyze and Replace", role: .destructive) {
                viewModel.reanalyzeSpeakersForCurrentAudio(replacingManualCorrections: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Reanalysis replaces speaker assignments. Previous labels can be restored before further edits.")
        }
    }

}

private struct SubtitleEditor: View {
    @ObservedObject var viewModel: ContentViewModel
    let playhead: Int?
    @Binding var follow: Bool
    @Binding var pendingTextFocus: Int?
    let edit: (Int) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(viewModel.transcriptionState.confirmedSegments.indices, id: \.self) { index in
                        SubtitleEditorRow(
                            viewModel: viewModel,
                            index: index,
                            selected: (viewModel.uiState.focusedSubtitleSegmentIndex ?? 0) == index,
                            playing: playhead == index,
                            follow: $follow,
                            pendingTextFocus: $pendingTextFocus,
                            edit: edit
                        )
                        .id(index)
                        Divider()
                    }
                }
                .padding(.horizontal, 12)
            }
            .background(Color.transcriptionBackground(for: colorScheme))
            .accessibilityIdentifier("transcription.editorView")
            .onChange(of: viewModel.uiState.focusedSubtitleSegmentIndex, initial: true) { _, index in
                if let index { proxy.scrollTo(index) }
            }
            .onChange(of: follow ? playhead : nil) { _, index in
                if let index { proxy.scrollTo(index, anchor: .center) }
            }
        }
    }
}

private struct SubtitleEditorRow: View {
    @ObservedObject var viewModel: ContentViewModel
    let index: Int
    let selected: Bool
    let playing: Bool
    @Binding var follow: Bool
    @Binding var pendingTextFocus: Int?
    let edit: (Int) -> Void

    var body: some View {
        if viewModel.transcriptionState.confirmedSegments.indices.contains(index) {
            let segment = viewModel.transcriptionState.confirmedSegments[index]
            let issues = viewModel.qualityIssues(forSegmentAt: index)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Button { viewModel.playTranscriptionSegment(at: index) } label: {
                        Label("Replay Segment", systemImage: playing ? "waveform.circle.fill" : "play.circle")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(!viewModel.canPlayImportedAudio)
                    .help("Replay Segment")
                    .accessibilityIdentifier("transcription.replaySegment.\(index)")
                    if viewModel.enableTimestamps {
                        Button { viewModel.selectSubtitle(at: index) } label: {
                            Text(TimeInterval(segment.start).formatTimeRange(to: TimeInterval(segment.end)))
                                .font(.caption.monospacedDigit())
                        }
                    }
                    if viewModel.enableSpeakerDiarization || viewModel.hasSpeakerReviewContext {
                        if selected {
                            SpeakerAssignmentMenu(viewModel: viewModel, index: index)
                        } else if let speaker = viewModel.speakerAssignment(forSegmentAt: index) {
                            let name = viewModel.speakerName(for: speaker.speakerID)
                            Group {
                                if name.isEmpty { Text("Speaker \(speaker.speakerID + 1)") }
                                else { Text(verbatim: name) }
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(CaptionTimeline.tint(for: speaker.speakerID))
                            .lineLimit(1)
                        } else {
                            Text("Unassigned Speaker").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    ForEach(issues.prefix(3)) { issue in SubtitleIssueBadge(issue: issue) }
                    if selected { SubtitleSegmentToolButtons(viewModel: viewModel, index: index) }
                }
                .buttonStyle(.borderless)
                if selected {
                    SubtitleCueEditor(
                        viewModel: viewModel, index: index, text: segment.text,
                        pendingFocus: $pendingTextFocus, follow: $follow
                    )
                    .frame(height: segment.text.contains("\n") ? 72 : 52)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 4))

                    HStack(spacing: 8) {
                        if viewModel.enableTimestamps {
                            SubtitleTimingFieldsView(viewModel: viewModel, index: index)
                        } else {
                            Spacer(minLength: 0)
                        }
                        SubtitleStructureButtons(viewModel: viewModel, index: index)
                    }
                } else {
                    Button { edit(index) } label: {
                        (segment.text.isEmpty ? Text("Empty subtitle") : Text(verbatim: segment.text))
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("transcription.selectSegment.\(index)")
                }
            }
            .padding(8)
            .background(playing ? Color.accentColor.opacity(0.10) : .clear)
            .overlay(alignment: .leading) {
                if selected { Rectangle().fill(Color.accentColor).frame(width: 2) }
            }
        }
    }
}

/// Keep one native text input client for the selected cue. In particular, playback
/// and review updates must not replace the IME's marked text or move the caret.
private struct SubtitleCueEditor: NSViewRepresentable {
    let viewModel: ContentViewModel
    let index: Int
    let text: String
    @Binding var pendingFocus: Int?
    @Binding var follow: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let field = scroll.documentView as! NSTextView
        scroll.drawsBackground = false
        field.drawsBackground = false
        field.isRichText = false
        field.allowsUndo = false // The project undo manager also restores word timings.
        field.font = .preferredFont(forTextStyle: .body, options: [:])
        field.textColor = .textColor
        field.string = text
        field.setAccessibilityIdentifier("transcription.segmentText.\(index)")
        field.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let field = scroll.documentView as! NSTextView
        let coordinator = context.coordinator
        coordinator.editor = self
        if coordinator.lastText != text {
            // An external change (Undo, split, replacement) supersedes this input session.
            field.delegate = nil
            if field.hasMarkedText() { field.inputContext?.discardMarkedText() }
            coordinator.composing = false
            coordinator.lastText = text
            field.string = text
            field.delegate = coordinator
        }
        guard pendingFocus == index else { return }
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window, pendingFocus == index else { return }
            pendingFocus = nil
            window.makeFirstResponder(field)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var editor: SubtitleCueEditor
        var lastText: String
        var composing = false

        init(_ editor: SubtitleCueEditor) {
            self.editor = editor
            lastText = editor.text
        }

        func textDidBeginEditing(_ notification: Notification) {
            if editor.follow { editor.follow = false }
        }

        func textDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextView else { return }
            let value = field.string
            guard value != lastText else {
                if !field.hasMarkedText() { composing = false }
                return
            }
            // A retiring field can finish composing after a deletion or a project switch.
            let model = editor.viewModel
            let index = editor.index
            guard model.uiState.isSubtitleEditing,
                  (model.uiState.focusedSubtitleSegmentIndex ?? 0) == index,
                  model.transcriptionState.confirmedSegments.indices.contains(index),
                  model.transcriptionState.confirmedSegments[index].text == lastText else { return }
            let continuing = composing
            composing = field.hasMarkedText()
            lastText = value
            model.updateTranscriptionSegmentText(at: index, text: value, continuingComposition: continuing)
        }

        func textDidEndEditing(_ notification: Notification) {
            textDidChange(notification)
            composing = false
        }
    }
}

private struct SubtitleQualitySummaryView: View {
    @ObservedObject var viewModel: ContentViewModel

    var body: some View {
        let errors = viewModel.uiState.subtitleQualityIssues
            .filter { $0.severity == .error }.count
        let warnings = viewModel.uiState.subtitleQualityIssues
            .filter { $0.severity == .warning }.count
        let infos = viewModel.uiState.subtitleQualityIssues
            .filter { $0.severity == .info }.count

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: summaryIconName(errors: errors, warnings: warnings))
                    .foregroundStyle(summaryColor(errors: errors, warnings: warnings))
                Text(summaryText(errors: errors, warnings: warnings, infos: infos))
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Button {
                    if viewModel.uiState.showSubtitleReview {
                        viewModel.uiState.showSubtitleReview = false
                    } else {
                        viewModel.openSubtitleReview(filter: viewModel.uiState.subtitleIssueFilter)
                    }
                } label: {
                    Label("Review", systemImage: "list.bullet.rectangle")
                }
                .buttonStyle(.borderless)
                .disabled(viewModel.isSpeakerDiarizationBusy)
            }
            if viewModel.hasSpeakerReviewContext {
                HStack(alignment: .top, spacing: 12) {
                    if viewModel.transcriptionState.speakerAnalysis != nil {
                        Text("Detected groups: \(viewModel.transcriptionState.speakerDiarization.detectedSpeakerCount)")
                    } else {
                        Text("Speakers")
                    }
                    Button {
                        viewModel.openSubtitleReview(filter: .unassignedSpeakers)
                    } label: {
                        Text("Unassigned: \(viewModel.unassignedSpeakerSegmentCount)")
                    }
                    .disabled(viewModel.unassignedSpeakerSegmentCount == 0 || viewModel.isSpeakerDiarizationBusy)
                    Button {
                        viewModel.openSubtitleReview(filter: .mixedSpeakers)
                    } label: {
                        Text("Mixed candidates: \(viewModel.mixedSpeakerSegmentCount)")
                    }
                    .disabled(viewModel.mixedSpeakerSegmentCount == 0 || viewModel.isSpeakerDiarizationBusy)
                }
                .buttonStyle(.borderless)
                .font(.caption.monospacedDigit())
                if viewModel.transcriptionState.speakerAnalysis != nil {
                    Text("Automatic speaker labels need listening review.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("subtitleQuality.summary")
    }

    private func summaryIconName(errors: Int, warnings: Int) -> String {
        if errors > 0 { return "xmark.octagon.fill" }
        if warnings > 0 { return "exclamationmark.triangle.fill" }
        return "info.circle.fill"
    }

    private func summaryColor(errors: Int, warnings: Int) -> Color {
        if errors > 0 { return .red }
        if warnings > 0 { return .orange }
        return .blue
    }

    private func summaryText(errors: Int, warnings: Int, infos: Int) -> LocalizedStringKey {
        if errors > 0 {
            return "\(errors) errors · \(warnings) warnings"
        }
        if warnings > 0 {
            return "\(warnings) warnings"
        }
        if infos == 0 { return "No formatting issues" }
        return "\(infos) notes"
    }
}

private struct SubtitleIssueBadge: View {
    let issue: SubtitleQualityIssue

    private var color: Color {
        switch issue.severity {
        case .error:
            return .red
        case .warning:
            return .orange
        case .info:
            return .blue
        }
    }

    private var symbolName: String {
        switch issue.severity {
        case .error:
            return "xmark.octagon.fill"
        case .warning:
            return "exclamationmark.triangle.fill"
        case .info:
            return "info.circle.fill"
        }
    }

    var body: some View {
        Image(systemName: symbolName)
            .foregroundStyle(color)
            .font(.caption)
            .help("\(issue.message): \(issue.suggestion)")
    }
}

private struct SubtitleStructureButtons: View {
    @ObservedObject var viewModel: ContentViewModel
    let index: Int

    var body: some View {
        ViewThatFits(in: .horizontal) {
            buttons.fixedSize()
            buttons.labelStyle(.iconOnly).fixedSize()
        }
        .controlSize(.small)
        .buttonStyle(.borderless)
    }

    private var buttons: some View {
        HStack(spacing: 12) {
            Button {
                NSApp.keyWindow?.makeFirstResponder(nil)
                viewModel.splitTranscriptionSegment(at: index)
            } label: {
                Label("Split", systemImage: "scissors")
            }
            .help("Split")
            .accessibilityIdentifier("transcription.splitSegment.\(index)")
            Button {
                NSApp.keyWindow?.makeFirstResponder(nil)
                viewModel.mergeTranscriptionSegment(at: index, withNext: false)
            } label: {
                Label("Merge Previous", systemImage: "arrow.up.to.line")
            }
            .disabled(index == 0)
            .help("Merge Previous")
            .accessibilityIdentifier("transcription.mergePrevious.\(index)")
            Button {
                NSApp.keyWindow?.makeFirstResponder(nil)
                viewModel.mergeTranscriptionSegment(at: index, withNext: true)
            } label: {
                Label("Merge Next", systemImage: "arrow.down.to.line")
            }
            .disabled(index >= viewModel.transcriptionState.confirmedSegments.count - 1)
            .help("Merge Next")
            .accessibilityIdentifier("transcription.mergeNext.\(index)")
            Button(role: .destructive) {
                NSApp.keyWindow?.makeFirstResponder(nil)
                viewModel.deleteTranscriptionSegment(at: index)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .help("Delete")
            .accessibilityIdentifier("transcription.deleteSegment.\(index)")
        }
    }
}

private struct SubtitleSegmentToolButtons: View {
    @ObservedObject var viewModel: ContentViewModel
    let index: Int

    var body: some View {
        Menu {
            Button("Nudge Earlier") {
                viewModel.nudgeTranscriptionSegment(at: index, by: -0.1)
            }
            Button("Nudge Later") {
                viewModel.nudgeTranscriptionSegment(at: index, by: 0.1)
            }
            Menu("Adjust Timing") {
                Button("Start -0.1s") {
                    viewModel.adjustTranscriptionSegmentStart(at: index, by: -0.1)
                }
                Button("Start +0.1s") {
                    viewModel.adjustTranscriptionSegmentStart(at: index, by: 0.1)
                }
                Divider()
                Button("End -0.1s") {
                    viewModel.adjustTranscriptionSegmentEnd(at: index, by: -0.1)
                }
                Button("End +0.1s") {
                    viewModel.adjustTranscriptionSegmentEnd(at: index, by: 0.1)
                }
            }
            Divider()
            Button("Split at Speaker Changes") {
                viewModel.splitAtSpeakerChanges(at: index)
            }
            .disabled(!viewModel.canSplitAtSpeakerChanges(at: index) || viewModel.isSpeakerDiarizationBusy)
            .help("Requires matching word timings and a detected speaker change.")
            .accessibilityIdentifier("transcription.splitSpeakerChanges.\(index)")
        } label: {
            Label("Edit Subtitles", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityIdentifier("transcription.segmentTools.\(index)")
    }
}

private struct SubtitleTimingFieldsView: View {
    @ObservedObject var viewModel: ContentViewModel
    let index: Int

    var body: some View {
        HStack(spacing: 8) {
            Label("Timing", systemImage: "clock")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Start", value: Binding(
                get: {
                    guard viewModel.transcriptionState.confirmedSegments.indices.contains(index)
                    else { return 0 }
                    return Double(viewModel.transcriptionState.confirmedSegments[index].start)
                },
                set: { value in
                    viewModel.setTranscriptionSegmentStart(at: index, to: Float(value))
                }
            ), format: .number.precision(.fractionLength(2)))
            .textFieldStyle(.roundedBorder)
            .frame(width: 74)
            .help("Start Time")

            Text("to")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("End", value: Binding(
                get: {
                    guard viewModel.transcriptionState.confirmedSegments.indices.contains(index)
                    else { return 0 }
                    return Double(viewModel.transcriptionState.confirmedSegments[index].end)
                },
                set: { value in
                    viewModel.setTranscriptionSegmentEnd(at: index, to: Float(value))
                }
            ), format: .number.precision(.fractionLength(2)))
            .textFieldStyle(.roundedBorder)
            .frame(width: 74)
            .help("End Time")

            Spacer()
        }
        .controlSize(.small)
    }
}

private struct SubtitleSearchReplaceBar: View {
    @ObservedObject var viewModel: ContentViewModel
    let searchFocused: FocusState<Bool>.Binding
    let close: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            TextField("Find", text: Binding(
                get: { viewModel.uiState.subtitleSearchText },
                set: { viewModel.uiState.subtitleSearchText = $0 }
            ))
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 72)
            .focused(searchFocused)
            .onSubmit { viewModel.focusNextSubtitleSearchMatch() }

            TextField("Replace", text: Binding(
                get: { viewModel.uiState.subtitleReplaceText },
                set: { viewModel.uiState.subtitleReplaceText = $0 }
            ))
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 72)
            .onSubmit { viewModel.replaceNextSubtitleMatch() }

            Text("\(viewModel.subtitleSearchMatchCount())")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .trailing)

            Button {
                viewModel.focusNextSubtitleSearchMatch()
            } label: {
                Image(systemName: "arrow.down.circle")
            }
            .help("Next Match")
            .accessibilityLabel(Text("Next Match"))
            .keyboardShortcut("g", modifiers: .command)

            Button {
                viewModel.replaceNextSubtitleMatch()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
            .help("Replace Next")
            .accessibilityLabel(Text("Replace Next"))

            Button {
                viewModel.replaceAllSubtitleMatches()
            } label: {
                Label("Replace All", systemImage: "arrow.triangle.2.circlepath.circle").labelStyle(.iconOnly)
            }
            .help("Replace All")
            Button(action: close) {
                Label("Close", systemImage: "xmark").labelStyle(.iconOnly)
            }
            .help("Close")
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("transcription.closeFind")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct SpeakerDiarizationStatusView: View {
    @ObservedObject var viewModel: ContentViewModel

    var body: some View {
        let state = viewModel.transcriptionState.speakerDiarization
        HStack(spacing: 8) {
            if state.isRunning {
                ProgressView().controlSize(.small)
                Label(state.titleKey, systemImage: "person.2.wave.2")
                    .font(.caption.weight(.medium))
                Button {
                    viewModel.cancelSpeakerDiarization()
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .help("Cancel")
                .accessibilityLabel(Text("Cancel"))
                .disabled(state.isCancelling)
            } else if let errorMessage = state.errorMessage {
                Label(LocalizedStringKey(errorMessage), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("speakerDiarization.status")
    }
}

private struct SpeakerNameEditorView: View {
    @ObservedObject var viewModel: ContentViewModel

    private var speakerIDs: [Int] {
        viewModel.availableSpeakerIDs()
    }

    private var columns: [GridItem] {
        [
            GridItem(.adaptive(minimum: 170), spacing: 8),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Speakers", systemImage: "person.2.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Next Analysis")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Next Analysis", selection: $viewModel.speakerDiarizationSpeakerCount) {
                    ForEach(0 ... 8, id: \.self) { count in
                        Text(viewModel.speakerCountOptionTitleKey(for: count)).tag(count)
                    }
                }
                .frame(width: 96)
                .disabled(viewModel.transcriptionState.speakerDiarization.isRunning ||
                    !viewModel.isSpeakerDiarizationAvailable)
                .accessibilityLabel(Text("Next Analysis Speaker Count"))
                .accessibilityIdentifier("speakerEditor.speakerCountPicker")
                .labelsHidden()
                .help("Changes apply only when you reanalyze.")
                Button {
                    viewModel.reanalyzeSpeakersForCurrentAudio()
                } label: {
                    Label("Reanalyze", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(viewModel.transcriptionState.speakerDiarization.isRunning ||
                    viewModel.audioState.importedAudioURL == nil ||
                    !viewModel.isSpeakerDiarizationAvailable)
                .help("Run speaker analysis again")
                .accessibilityIdentifier("speakerEditor.reanalyzeButton")
            }
            if viewModel.canRestorePreviousSpeakerAnalysis {
                Button("Restore Previous Speaker Labels") {
                    viewModel.restorePreviousSpeakerAnalysis()
                }
                .controlSize(.small)
                .accessibilityIdentifier("speakerEditor.restorePrevious")
            }
            Text("Rename speakers used in subtitles and exports.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !speakerIDs.isEmpty {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                    ForEach(speakerIDs, id: \.self) { speakerID in
                        HStack(spacing: 6) {
                            Button {
                                viewModel.playRepresentativeSpeaker(speakerID)
                            } label: {
                                Image(systemName: "play.circle")
                            }
                            .buttonStyle(.borderless)
                            .disabled(!viewModel.canPlayImportedAudio ||
                                viewModel.representativeSpeakerRange(for: speakerID) == nil)
                            .help("Play a representative speaker range")
                            .accessibilityLabel(Text("Play a representative speaker range"))
                            .accessibilityIdentifier("speakerEditor.playSample.\(speakerID)")
                            Text("Speaker \(speakerID + 1)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 70, alignment: .leading)
                            TextField(
                                LocalizedStringKey("Speaker \(speakerID + 1)"),
                                text: Binding(
                                    get: { viewModel.speakerName(for: speakerID) },
                                    set: { viewModel.setSpeakerName($0, for: speakerID) }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text("Name for \(viewModel.defaultSpeakerName(for: speakerID))"))
                            .accessibilityIdentifier("speakerEditor.nameField.\(speakerID)")
                            .disabled(viewModel.isSpeakerDiarizationBusy)
                        }
                    }
                }
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct SpeakerAssignmentMenu: View {
    @ObservedObject var viewModel: ContentViewModel
    let index: Int

    private var assignment: SpeakerSegmentAssignment? {
        viewModel.speakerAssignment(forSegmentAt: index)
    }

    private func speakerNameText(for speakerID: Int) -> Text {
        let customName = viewModel.speakerName(for: speakerID)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard customName.isEmpty else { return Text(verbatim: customName) }
        return Text("Speaker \(speakerID + 1)")
    }

    private var selectedSpeakerText: Text {
        guard let assignment else { return Text("Unassigned Speaker") }
        return speakerNameText(for: assignment.speakerID)
    }

    private var selectedSpeakerAccessibilityName: String {
        guard let assignment else { return "Unassigned Speaker" }
        return viewModel.speakerDisplayName(for: assignment.speakerID)
    }

    var body: some View {
        Menu {
            Button {
                viewModel.setSpeakerAssignment(at: index, speakerID: nil)
            } label: {
                Label("No Speaker", systemImage: assignment == nil ? "checkmark" : "person.slash")
            }

            ForEach(viewModel.availableSpeakerIDs(), id: \.self) { speakerID in
                Button {
                    viewModel.setSpeakerAssignment(at: index, speakerID: speakerID)
                } label: {
                    Label {
                        speakerNameText(for: speakerID)
                    } icon: {
                        Image(systemName: assignment?.speakerID == speakerID ? "checkmark" : "person")
                    }
                }
            }
        } label: {
            Label {
                selectedSpeakerText
            } icon: {
                Image(systemName: "person.wave.2.fill")
            }
                .font(.caption.weight(.semibold))
                .foregroundStyle(assignment == nil ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 160, alignment: .leading)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .help("Assign Speaker")
        .accessibilityLabel(
            Text("Speaker assignment for segment \(index + 1): \(selectedSpeakerAccessibilityName)")
        )
        .accessibilityHint(Text("Choose the speaker name used for this subtitle and export."))
        .accessibilityIdentifier("speakerAssignmentMenu.segment.\(index)")
    }
}

private struct SubtitleReviewPanel: View {
    @ObservedObject var viewModel: ContentViewModel
    let forExport: Bool
    @Binding var saveAfterReview: Bool
    @State private var selectedID: String?

    private func focus(_ issue: SubtitleQualityIssue) {
        selectedID = issue.id
        viewModel.focusSubtitleIssue(issue)
    }

    var body: some View {
        let allIssues = forExport ? viewModel.exportReviewIssues : viewModel.uiState.subtitleQualityIssues
        let hasBlockingIssues = allIssues.contains { $0.severity == .error }
        let issues = allIssues.filter(viewModel.uiState.subtitleIssueFilter.matches)
            .sorted { $0.segmentIndex < $1.segmentIndex }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(forExport ? LocalizedStringKey("Review Before Export") : "Subtitle review",
                      systemImage: "checklist")
                    .font(.headline)
                    .accessibilityIdentifier("subtitleReview.sheet")
                Spacer()
                if !forExport {
                    Button { viewModel.uiState.showSubtitleReview = false } label: {
                        Label("Close", systemImage: "xmark").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                }
            }
            if forExport {
                ScrollView { ExportOptionsView(viewModel: viewModel) }
                    .frame(maxHeight: 264)
            }
            HStack(spacing: 4) {
                Picker("Subtitle Review Filter", selection: $viewModel.uiState.subtitleIssueFilter) {
                    ForEach(SubtitleIssueFilter.allCases) { filter in
                        Text(filter.titleKey).tag(filter)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
                .accessibilityIdentifier("subtitleReview.filterPicker")
                if !forExport {
                    ForEach([-1, 1], id: \.self) { step in
                        Button {
                            if let target = CaptionTimeline.adjacentIssue(
                                in: issues, selectedID: selectedID,
                                focused: viewModel.uiState.focusedSubtitleSegmentIndex, step: step
                            ) { focus(target) }
                        } label: {
                            Label(step < 0 ? LocalizedStringKey("Previous Issue") : "Next Issue",
                                  systemImage: step < 0 ? "chevron.up" : "chevron.down")
                                .labelStyle(.iconOnly)
                        }
                        .disabled(issues.isEmpty)
                        .keyboardShortcut(step < 0 ? .upArrow : .downArrow, modifiers: [.command, .option])
                    }
                }
            }
            if issues.isEmpty {
                Label("No issues in this filter", systemImage: "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("subtitleReview.emptyFilter")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(issues) { issue in
                                issueRow(issue)
                                    .padding(.horizontal, 4)
                                    .background(selectedID == issue.id ? Color.accentColor.opacity(0.12) : .clear)
                                    .id(issue.id)
                                Divider()
                            }
                        }
                    }
                    .onChange(of: selectedID) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
            HStack {
                if forExport {
                    Button("Cancel", role: .cancel) { viewModel.uiState.showSubtitleReview = false }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("subtitleReview.cancelButton")
                }
                QuickFixButton(viewModel: viewModel)
                    .disabled(forExport && viewModel.currentExportPreview == nil)
                Spacer()
                if forExport {
                    if hasBlockingIssues {
                        Text("Fix errors before export")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("subtitleReview.blockingMessage")
                    }
                    Button("Export Subtitle") {
                        saveAfterReview = true
                        viewModel.uiState.showSubtitleReview = false
                    }
                    .disabled(viewModel.exportPreviewBlocksExport)
                    .accessibilityIdentifier("subtitleReview.exportAnywayButton")
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(forExport ? 16 : 8)
        .onChange(of: viewModel.uiState.subtitleIssueFilter) { _, _ in selectedID = nil }
    }

    private func issueRow(_ issue: SubtitleQualityIssue) -> some View {
        HStack(alignment: .top, spacing: 8) {
            SubtitleIssueBadge(issue: issue)
            Button { focus(issue) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Segment \(issue.segmentIndex + 1)").font(.caption).foregroundStyle(.secondary)
                    if viewModel.transcriptionState.confirmedSegments.indices.contains(issue.segmentIndex) {
                        let cue = viewModel.transcriptionState.confirmedSegments[issue.segmentIndex]
                        if abs(cue.start) <= Float(Int32.max), abs(cue.end) <= Float(Int32.max) {
                            Text(TimeInterval(cue.start).formatTimeRange(to: TimeInterval(cue.end)))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    Text(LocalizedStringKey(issue.message)).font(.subheadline.weight(.medium))
                    Text(LocalizedStringKey(issue.suggestion)).font(.caption).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .help("Go to Segment")
            .accessibilityIdentifier("subtitleReview.goToSegment.\(issue.segmentIndex)")
            Button { viewModel.playTranscriptionSegment(at: issue.segmentIndex) } label: {
                Label("Replay Segment", systemImage: "play.circle").labelStyle(.iconOnly)
            }
            .disabled(!viewModel.canPlayImportedAudio)
            .help("Replay Segment")
            .accessibilityIdentifier("subtitleReview.replay.\(issue.segmentIndex)")
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 4)
        .accessibilityIdentifier("subtitleReview.issue.segment.\(issue.segmentIndex).\(issue.kind)")
    }
}

#Preview {
    TranscriptionView(viewModel: ContentViewModel())
}

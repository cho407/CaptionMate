//
//  Copyright 2026 Harrison Cho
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

struct QuickFixButton: View {
    @ObservedObject var viewModel: ContentViewModel
    @State private var preview: SubtitleQuickFixPlan?
    @State private var previewChanged = false

    private var busy: Bool {
        viewModel.audioState.isTranscribing || viewModel.isSpeakerDiarizationBusy
    }

    var body: some View {
        Button {
            previewChanged = false
            preview = viewModel.previewSubtitleQuickFixes(scope: .currentFilter)
        } label: {
            Label("Quick Fix", systemImage: "wand.and.stars")
        }
        .disabled(busy || viewModel.transcriptionState.confirmedSegments.isEmpty)
        .accessibilityIdentifier("subtitleReview.quickFixButton")
        .sheet(isPresented: Binding(
            get: { preview != nil },
            set: { if !$0 { preview = nil } }
        )) {
            if let plan = preview {
                previewSheet(plan)
                    .environment(\.locale, Locale(identifier: viewModel.appLanguage))
            }
        }
    }

    private func previewSheet(_ plan: SubtitleQuickFixPlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Quick Fix", systemImage: "wand.and.stars")
                .font(.title3.weight(.semibold))
            Picker("Quick Fix scope", selection: Binding(
                get: { plan.scope },
                set: { scope in
                    previewChanged = false
                    preview = viewModel.previewSubtitleQuickFixes(scope: scope)
                }
            )) {
                Text("Current filter").tag(SubtitleQuickFixPlan.Scope.currentFilter)
                Text("All subtitles").tag(SubtitleQuickFixPlan.Scope.all)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("subtitleReview.quickFixScope")
            if let filter = plan.source.filter {
                LabeledContent("Subtitle Review Filter") { Text(filter.titleKey) }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if previewChanged {
                Label("The preview changed. Review it again before applying.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if plan.changes.isEmpty {
                VStack(spacing: 8) {
                    Text("No Quick Fixes Available").font(.headline)
                    Text("Open the listed segment to adjust it manually.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("subtitleReview.quickFixEmpty")
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Affected segments") { Text(plan.changes.count, format: .number) }
                        .font(.headline)
                    ForEach(SubtitleQuickFixPlan.Kind.allCases, id: \.self) { kind in
                        if let count = plan.counts[kind] {
                            LabeledContent(kind.titleKey) { Text(count, format: .number) }
                        }
                    }
                    if plan.lostWordTimings > 0 {
                        wordTimingWarning(plan.lostWordTimings)
                    }
                }
                .monospacedDigit()
                .accessibilityIdentifier("subtitleReview.quickFixCounts")
                List(plan.changes) { change in
                    changeRow(change, original: plan.source.segments[change.originalIndex])
                }
                .listStyle(.inset)
                .id(plan.scope)
                .accessibilityIdentifier("subtitleReview.quickFixChanges")
            }
            Divider()
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", role: .cancel) { preview = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("subtitleReview.quickFixCancel")
                Button("Apply Changes") {
                    if viewModel.applySubtitleReviewQuickFixes(plan) {
                        preview = nil
                    } else {
                        previewChanged = true
                        preview = viewModel.previewSubtitleQuickFixes(scope: plan.scope)
                    }
                }
                .disabled(plan.changes.isEmpty || busy)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("subtitleReview.quickFixApply")
            }
        }
        .padding(16)
        .frame(width: 536, height: 544)
    }

    private func changeRow(
        _ change: SubtitleQuickFixPlan.Change,
        original: TranscriptionSegment
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Segment \(change.originalIndex + 1)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    ForEach(change.kinds, id: \.self) { kind in Text(kind.titleKey) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow(alignment: .top) {
                    Text("Before").font(.caption).foregroundStyle(.secondary)
                    cue(original)
                }
                if !change.replacements.isEmpty {
                    GridRow(alignment: .top) {
                        Text("After").font(.caption).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(change.replacements.indices, id: \.self) { index in
                                cue(change.replacements[index])
                            }
                        }
                    }
                }
            }
            if change.lostWordTimings > 0 {
                wordTimingWarning(change.lostWordTimings)
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("subtitleReview.quickFixSegment.\(change.originalIndex)")
    }

    private func cue(_ segment: TranscriptionSegment) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: TimeInterval(segment.start).formatTimeRange(to: TimeInterval(segment.end)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .environment(\.layoutDirection, .leftToRight)
            if segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Empty subtitle").foregroundStyle(.secondary)
            } else {
                Text(verbatim: segment.text).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func wordTimingWarning(_ count: Int) -> some View {
        LabeledContent {
            Text(count, format: .number).monospacedDigit()
        } label: {
            Label("Word timings to remove", systemImage: "exclamationmark.triangle.fill")
        }
        .foregroundStyle(.orange)
    }
}

private extension SubtitleQuickFixPlan.Kind {
    var titleKey: LocalizedStringKey {
        switch self {
        case .trimWhitespace: return "Trim whitespace"
        case .removeEmpty: return "Remove empty subtitles"
        case .repairTiming: return "Repair invalid timing"
        case .shortenOverlap: return "Shorten overlaps"
        case .split: return "Split"
        }
    }
}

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

struct ExportOptionsView: View {
    @ObservedObject var viewModel: ContentViewModel
    @Environment(\.locale) private var locale
    @State private var frameRateDraft: String?
    @State private var position = 0
    @State private var selectedSource: Int?

    var body: some View {
        let request = viewModel.exportRequest
        let preview = viewModel.currentExportPreview
        GroupBox {
            HStack(alignment: .top, spacing: 16) {
                options(hasSpeakers: preview?.hasAssignedSpeakers == true)
                    .frame(width: 320)
                Divider()
                previewPanel(preview)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
        }
        .task(id: request) {
            await viewModel.prepareExportPreview(for: request)
            guard !Task.isCancelled, let plan = viewModel.currentExportPreview, !plan.cues.isEmpty else { return }
            // Retain the same source caption when switching between segments and individual words.
            let index = min(position, plan.cues.count - 1)
            if let selectedSource, plan.cues[index].source != selectedSource,
               let match = plan.cues.firstIndex(where: { $0.source == selectedSource }) {
                select(match, in: plan)
            } else {
                select(index, in: plan)
            }
        }
        .onDisappear { viewModel.clearExportPreview() }
    }

    private func options(hasSpeakers: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("File Format") {
                Picker("File Format", selection: $viewModel.selectedExportFileType) {
                    ForEach(SubtitleFileType.allCases, id: \.self) { format in
                        Text(verbatim: format.rawValue.uppercased()).tag(format)
                    }
                }
                .labelsHidden()
                .frame(width: 176)
                .accessibilityIdentifier("subtitleReview.formatPicker")
                .onChange(of: viewModel.selectedExportFileType) { _, _ in resetFrameRateDraft() }
            }
            if viewModel.selectedExportFileType.supportsCaptionLayout {
                LabeledContent("Export Preset") {
                    Picker("Export Preset", selection: Binding(
                        get: { viewModel.selectedExportPreset },
                        set: {
                            resetFrameRateDraft()
                            viewModel.selectedExportPreset = $0
                            viewModel.applySelectedExportPreset(showMessage: false)
                        }
                    )) {
                        ForEach(SubtitleExportPreset.allCases) { preset in
                            Text(preset.displayNameKey).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 176)
                    .accessibilityIdentifier("subtitleReview.presetPicker")
                }
                let preset = viewModel.selectedExportPreset
                Text("Up to \(preset.maxLineLength) characters per line · \(preset.maxLines) lines")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("subtitleReview.presetLimits")
                LabeledContent("Caption unit") {
                    Picker("Caption unit", selection: $viewModel.enableWordTimestamp) {
                        Text("Segments").tag(false)
                        Text("Words").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 176)
                    .accessibilityIdentifier("subtitleReview.captionUnitPicker")
                }
            }
            if viewModel.selectedExportFileType == .fcpxml {
                LabeledContent("Frame Rate (fps)") {
                    TextField("Frame Rate (fps)", text: frameRateText)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 96)
                        .accessibilityIdentifier("subtitleReview.frameRateField")
                }
            }
            Toggle("Export Speaker Labels", isOn: $viewModel.includeSpeakerLabelsInExport)
                .disabled(!hasSpeakers)
                .accessibilityIdentifier("transcription.exportSpeakerLabelsToggle")
            Toggle("Show in Finder after export", isOn: $viewModel.revealExportInFinder)
                .accessibilityIdentifier("subtitleReview.revealInFinder")
        }
    }

    /// Never persist a partial or invalid edit, or silently export with the old valid rate.
    private var frameRateText: Binding<String> {
        let style = FloatingPointFormatStyle<Double>.number.locale(locale)
            .grouping(.never).precision(.fractionLength(0 ... 3))
        return Binding {
            frameRateDraft ?? viewModel.frameRate.formatted(style)
        } set: { text in
            frameRateDraft = text
            let parts = text.components(separatedBy: locale.decimalSeparator ?? ".")
            guard parts.count <= 2, parts.allSatisfy({ $0.allSatisfy(\.isWholeNumber) }),
                  parts.count == 1 || parts[1].count <= 3,
                  let value = try? Double(text, format: style, lenient: false),
                  WriteFCPXML.accepts(frameRate: value) else {
                viewModel.exportFrameRateInputIsInvalid = true
                return
            }
            viewModel.exportFrameRateInputIsInvalid = false
            viewModel.frameRate = value
        }
    }

    private func resetFrameRateDraft() {
        frameRateDraft = nil
        viewModel.exportFrameRateInputIsInvalid = false
    }

    @ViewBuilder
    private func previewPanel(_ preview: SubtitleExportPlan?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Output preview")
                    .font(.headline)
                Spacer(minLength: 0)
                if let preview, !preview.overflowCues.isEmpty {
                    Button {
                        jump(to: preview.overflowCues, in: preview)
                    } label: {
                        Label("Over limit: \(preview.overflowCues.count)", systemImage: "exclamationmark.triangle")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.orange)
                    .help("Next caption over the limit")
                    .accessibilityIdentifier("subtitleReview.layoutWarning")
                } else if let preview, preview.request.format.supportsCaptionLayout,
                          !preview.cues.isEmpty, !preview.hasInvalidTiming, viewModel.exportFrameRateIsValid {
                    Label("Fits preset", systemImage: "checkmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !viewModel.exportFrameRateIsValid {
                Text("Frame rate must be between 1 and 240.")
                    .foregroundStyle(.red)
            } else if let preview {
                if preview.cues.isEmpty {
                    Text(preview.hasInvalidTiming ? LocalizedStringKey("Invalid timing") : LocalizedStringKey("All segments are empty."))
                        .foregroundStyle(.secondary)
                } else {
                    let index = min(position, preview.cues.count - 1)
                    ExportCueView(cue: preview.cues[index], format: preview.request.format, frameRate: viewModel.frameRate)
                        .equatable()
                    navigation(in: preview, at: index)
                    if !preview.fallbackCues.isEmpty {
                        Button {
                            jump(to: preview.fallbackCues, in: preview)
                        } label: {
                            Label("Segments kept intact without word timings: \(preview.fallbackCues.count)",
                                  systemImage: "exclamationmark.triangle")
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .accessibilityIdentifier("subtitleReview.wordFallback")
                    }
                }
            } else {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 112)
            }
        }
    }

    private func navigation(in plan: SubtitleExportPlan, at index: Int) -> some View {
        HStack(spacing: 8) {
            Button { select(index - 1, in: plan) } label: {
                Label("Previous caption", systemImage: "chevron.backward")
            }
            .disabled(index == 0)
            .help("Previous caption")
            .accessibilityIdentifier("subtitleReview.previousCue")
            Text(verbatim: "\(index + 1) / \(plan.cues.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Button { select(index + 1, in: plan) } label: {
                Label("Next caption", systemImage: "chevron.forward")
            }
            .disabled(index == plan.cues.count - 1)
            .help("Next caption")
            .accessibilityIdentifier("subtitleReview.nextCue")
            if plan.cues.count > 1 {
                Slider(value: Binding(
                    get: { Double(index) }, set: { select(Int($0.rounded()), in: plan) }
                ), in: 0 ... Double(plan.cues.count - 1))
                .accessibilityLabel(Text("Output preview"))
                .accessibilityIdentifier("subtitleReview.cueSlider")
            }
        }
        .labelStyle(.iconOnly)
        .controlSize(.small)
    }

    private func jump(to indices: [Int], in plan: SubtitleExportPlan) {
        if let target = indices.first(where: { $0 > position }) ?? indices.first {
            select(target, in: plan)
        }
    }

    private func select(_ index: Int, in plan: SubtitleExportPlan) {
        guard plan.cues.indices.contains(index) else { return }
        position = index
        selectedSource = plan.cues[index].source
    }
}

private struct ExportCueView: View, Equatable {
    let cue: SubtitleExportPlan.Cue
    let format: SubtitleFileType
    let frameRate: Double

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(verbatim: cue.timecode(format: format, frameRate: frameRate))
                    .font(.system(.caption, design: .monospaced))
                    .environment(\.layoutDirection, .leftToRight)
                    .accessibilityIdentifier("subtitleReview.previewTime")
                Spacer(minLength: 0)
                Text("Segment \(cue.source + 1)")
                    .font(.caption.monospacedDigit())
            }
            .foregroundStyle(.secondary)
            // Only writer-inserted newlines should look like subtitle line breaks.
            ScrollView([.horizontal, .vertical]) {
                Text(verbatim: cue.text)
                    .font(.body.weight(.semibold))
                    .lineSpacing(4)
                    .multilineTextAlignment(.center)
                    .fixedSize()
                    .textSelection(.enabled)
                    .accessibilityIdentifier("subtitleReview.previewText")
            }
            .defaultScrollAnchor(.center, for: .alignment)
            .frame(height: 80)
            .id(cue.source)
        }
        .padding(8)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(cue.exceedsLayout ? Color.orange : Color(nsColor: .separatorColor))
        }
    }
}

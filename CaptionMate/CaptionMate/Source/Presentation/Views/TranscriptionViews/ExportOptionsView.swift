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

import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension NSWindow {
    // SwiftUI can signal dismissal before AppKit detaches the previous sheet.
    func waitForSheetDismissal() async {
        guard attachedSheet != nil else { return }
        for await _ in NotificationCenter.default.notifications(named: NSWindow.didEndSheetNotification, object: self) {
            break
        }
    }
}

@MainActor
final class SubtitleSavePanel: NSObject, NSOpenSavePanelDelegate {
    private let viewModel: ContentViewModel
    private let panel = NSSavePanel()
    private let bundle: Bundle

    init(viewModel: ContentViewModel) {
        self.viewModel = viewModel
        let language = viewModel.appLanguage == "en-US" ? "en" : viewModel.appLanguage
        bundle = Bundle.main.path(forResource: language, ofType: "lproj")
            .flatMap(Bundle.init(path:)) ?? .main
        super.init()
    }

    func destination(defaultFileName: String) async -> URL? {
        let format = viewModel.exportOptions.format
        panel.title = text("Export Subtitle")
        panel.prompt = text("Save")
        panel.showsTagField = false
        panel.showsContentTypes = false
        panel.allowsOtherFileTypes = false
        panel.canSelectHiddenExtension = false
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [format.utType]
        let name = defaultFileName.isEmpty ? text("Export Subtitle") : defaultFileName
        panel.nameFieldStringValue = ExportService.fileName(name, for: format)
        panel.delegate = self

        let content = ExportOptionsView(viewModel: viewModel, formatChanged: { [weak panel] format in
            // The filename field is configuration-only. AppKit updates its extension for the new type.
            let type = format.utType
            panel?.allowedContentTypes = [type]
            panel?.currentContentType = type
        }, editIssue: { [weak panel, weak viewModel] issue in
            panel?.cancel(nil)
            viewModel?.focusSubtitleIssue(issue)
        })
        .environment(\.locale, Locale(identifier: viewModel.appLanguage))
        .environment(\.layoutDirection, viewModel.appLanguage == "ar" ? .rightToLeft : .leftToRight)
        .preferredColorScheme(viewModel.appTheme.colorScheme)
        .frame(width: 392)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak panel] height in
            // NSSavePanel tracks its accessory's frame, not SwiftUI's intrinsic content size.
            guard let view = panel?.accessoryView, view.frame.height != height else { return }
            view.setFrameSize(NSSize(width: view.frame.width, height: height))
        }
        let accessory = NSHostingView(rootView: content)
        accessory.setFrameSize(accessory.fittingSize)
        panel.accessoryView = accessory
        defer {
            panel.accessoryView = nil
            panel.delegate = nil
        }

        let response: NSApplication.ModalResponse
        if let window = NSApp.mainWindow {
            await window.waitForSheetDismissal()
            guard window.isVisible else { return nil }
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }
        return response == .OK ? panel.url : nil
    }

    // Normalize the extension before AppKit asks about replacing an existing file, never afterwards.
    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed: Bool) -> String? {
        confirmed ? ExportService.fileName(filename, for: viewModel.exportOptions.format) : filename
    }

    func panel(_ sender: Any, validate url: URL) throws {
        let options = viewModel.exportOptions
        guard options.frameRateIsValid else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: text("Frame rate must be between 1 and 240."),
            ])
        }
        do {
            try ExportService.validateDestination(url, format: options.format)
        } catch {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [
                NSLocalizedDescriptionKey: text("Choose a different file name."),
            ])
        }
    }

    private func text(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: key, table: "Localizable")
    }
}

struct ExportOptionsView: View {
    @ObservedObject var viewModel: ContentViewModel
    var formatChanged: ((SubtitleFileType) -> Void)?
    var editIssue: ((SubtitleQualityIssue) -> Void)?
    @Environment(\.locale) private var locale
    @State private var frameRateDraft: String?
    @State private var position = 0
    @State private var selectedSource: Int?

    var body: some View {
        let request = viewModel.exportRequest
        let preview = viewModel.currentExportPreview
        Group {
            if formatChanged != nil {
                VStack(alignment: .leading, spacing: 8) {
                    formatPicker
                    frameRateField
                    DisclosureGroup("More options") {
                        options.padding(.top, 4)
                    }
                    .accessibilityIdentifier("transcription.exportOptionsDisclosure")
                    saveStatus(preview)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 8)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("transcription.exportAccessory")
            } else {
                GroupBox {
                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 8) {
                            formatPicker
                            frameRateField
                            options
                        }
                        .frame(width: 320)
                        Divider()
                        previewPanel(preview)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(8)
                }
            }
        }
        .task(id: request) {
            await viewModel.prepareExportPreview(for: request)
            guard formatChanged == nil, !Task.isCancelled,
                  let plan = viewModel.currentExportPreview, !plan.cues.isEmpty else { return }
            // Retain the same source caption when switching between segments and individual words.
            let index = min(position, plan.cues.count - 1)
            if let selectedSource, plan.cues[index].source != selectedSource,
               let match = plan.cues.firstIndex(where: { $0.source == selectedSource }) {
                select(match, in: plan)
            } else {
                select(index, in: plan)
            }
        }
    }

    private var formatPicker: some View {
        LabeledContent("File Format") {
            Picker("File Format", selection: Binding(
                get: { viewModel.exportOptions.format },
                set: { format in
                    guard viewModel.exportOptions.format != format else { return }
                    frameRateDraft = nil
                    viewModel.exportOptions.chooseFormat(format)
                    formatChanged?(format)
                }
            )) {
                ForEach(SubtitleFileType.allCases, id: \.self) { format in
                    Text(verbatim: format.rawValue.uppercased()).tag(format)
                }
            }
            .labelsHidden()
            .frame(width: 176)
            .accessibilityIdentifier("subtitleReview.formatPicker")
        }
    }

    @ViewBuilder
    private var frameRateField: some View {
        if viewModel.exportOptions.format == .fcpxml {
            LabeledContent("Frame Rate (fps)") {
                TextField("Frame Rate (fps)", text: Binding(
                    get: {
                        frameRateDraft ?? viewModel.exportOptions.frameRate.formatted(
                            SubtitleExportOptions.rateStyle(locale: locale)
                        )
                    },
                    set: { text in
                        frameRateDraft = text
                        viewModel.exportOptions.editFrameRate(text, locale: locale)
                    }
                ))
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 96)
                .accessibilityIdentifier("subtitleReview.frameRateField")
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            if viewModel.exportOptions.format.supportsCaptionLayout {
                LabeledContent("Export Preset") {
                    Picker("Export Preset", selection: Binding(
                        get: { viewModel.exportOptions.visiblePreset },
                        set: { preset in
                            guard preset != viewModel.exportOptions.visiblePreset else { return }
                            frameRateDraft = nil
                            viewModel.exportOptions.visiblePreset = preset
                        }
                    )) {
                        ForEach(SubtitleExportOptions.visiblePresets) { preset in
                            Text(preset.displayNameKey).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 176)
                    .accessibilityIdentifier("subtitleReview.presetPicker")
                }
                let preset = viewModel.exportOptions.preset
                Text("Up to \(preset.maxLineLength) characters per line · \(preset.maxLines) lines")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("subtitleReview.presetLimits")
                if viewModel.exportPreview?.hasWordTimings == true {
                    LabeledContent("Caption unit") {
                        Picker("Caption unit", selection: $viewModel.exportOptions.wordOutput) {
                            Text("Sentences").tag(false)
                            Text("Words").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 176)
                        .accessibilityIdentifier("subtitleReview.captionUnitPicker")
                    }
                }
            }
            if viewModel.exportPreview?.hasAssignedSpeakers == true {
                Toggle("Export Speaker Labels", isOn: $viewModel.exportOptions.includeLabels)
                    .accessibilityIdentifier("transcription.exportSpeakerLabelsToggle")
            }
            if viewModel.exportOptions.format == .fcpxml, SubtitleExportOptions.finalCutURL != nil {
                Toggle("Open in Final Cut Pro after export", isOn: $viewModel.exportOptions.openInFinalCut)
                    .accessibilityIdentifier("subtitleReview.openFinalCut")
            }
            Toggle("Show in Finder after export", isOn: $viewModel.exportOptions.revealInFinder)
                .accessibilityIdentifier("subtitleReview.revealInFinder")
            if formatChanged != nil {
                Text("Recovery files ending in .captionmate.json are saved beside exported subtitles. Delete them separately in Finder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func saveStatus(_ preview: SubtitleExportPlan?) -> some View {
        if !viewModel.exportOptions.frameRateIsValid {
            Label("Frame rate must be between 1 and 240.", systemImage: "exclamationmark.circle")
                .foregroundStyle(.red)
        } else if let preview {
            let primaryIssue = preview.issueToEdit
            if let issue = primaryIssue, let editIssue {
                HStack(alignment: .firstTextBaseline) {
                    Label(LocalizedStringKey(issue.message), systemImage: issue.severity == .error
                          ? "exclamationmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(issue.severity == .error ? Color.red : .orange)
                    Spacer(minLength: 4)
                    Button("Go to Segment \(issue.segmentIndex + 1)") { editIssue(issue) }
                        .buttonStyle(.link)
                        .help(Text(LocalizedStringKey(issue.suggestion)))
                        .accessibilityIdentifier("transcription.fixExportIssue")
                }
            }
            if preview.cues.isEmpty && !preview.hasBlockingIssues {
                Text("All segments are empty.").foregroundStyle(.secondary)
            } else {
                if preview.documentWarningCount > 1 || (preview.documentWarningCount > 0 && primaryIssue?.kind == .longLine) {
                    Label("\(preview.documentWarningCount) warnings", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                if !preview.overflowCues.isEmpty {
                    Label("Over limit: \(preview.overflowCues.count)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("subtitleReview.layoutWarning")
                }
                if preview.hasWordTimings && !preview.fallbackCues.isEmpty {
                    Label("Segments kept intact without word timings: \(preview.fallbackCues.count)",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("subtitleReview.wordFallback")
                }
            }
        }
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
                          !preview.cues.isEmpty, !preview.hasInvalidTiming, viewModel.exportOptions.frameRateIsValid {
                    Label("Fits preset", systemImage: "checkmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !viewModel.exportOptions.frameRateIsValid {
                Text("Frame rate must be between 1 and 240.")
                    .foregroundStyle(.red)
            } else if let preview {
                if preview.cues.isEmpty {
                    Text(preview.hasInvalidTiming ? LocalizedStringKey("Invalid timing") : LocalizedStringKey("All segments are empty."))
                        .foregroundStyle(.secondary)
                } else {
                    let index = min(position, preview.cues.count - 1)
                    ExportCueView(cue: preview.cues[index], format: preview.request.format,
                                  frameRate: viewModel.exportOptions.frameRate)
                        .equatable()
                    navigation(in: preview, at: index)
                    if preview.hasWordTimings && !preview.fallbackCues.isEmpty {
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

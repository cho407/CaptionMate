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
import UniformTypeIdentifiers

struct TranscriptionPlaybackBar: View {
    @ObservedObject var viewModel: ContentViewModel
    @ObservedObject private var playbackState: AudioPlaybackState

    let currentIndex: Int?
    @Binding var follow: Bool
    @Binding var showMovie: Bool
    let reviewing: Bool
    @State private var reconnecting = false

    init(viewModel: ContentViewModel, currentIndex: Int?, follow: Binding<Bool>,
         showMovie: Binding<Bool>, reviewing: Bool) {
        self.viewModel = viewModel
        playbackState = viewModel.audioPlaybackState
        self.currentIndex = currentIndex
        _follow = follow
        _showMovie = showMovie
        self.reviewing = reviewing
    }

    private var selectedIndex: Int? {
        let focused = viewModel.uiState.focusedSubtitleSegmentIndex
        return viewModel.uiState.isSubtitleEditing ? (focused ?? 0) : (currentIndex ?? focused)
    }

    private var selectedRange: Range<Double>? {
        let cues = viewModel.transcriptionState.confirmedSegments
        guard let index = selectedIndex, cues.indices.contains(index) else { return nil }
        let cue = cues[index]
        guard cue.start.isFinite, cue.end.isFinite, cue.end > cue.start else { return nil }
        return Double(cue.start) ..< Double(cue.end)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !viewModel.audioState.waveformSamples.isEmpty, viewModel.audioState.totalDuration > 0 {
                CaptionWaveform(samples: viewModel.audioState.waveformSamples)
                    .equatable()
                    .overlay {
                        GeometryReader { geometry in
                            let width = geometry.size.width
                            let duration = viewModel.audioState.totalDuration
                            let scale = width / duration
                            if let range = viewModel.repeatingSegment ?? selectedRange {
                                Rectangle().fill(Color.accentColor.opacity(0.2))
                                    .frame(width: max(2, (range.upperBound - range.lowerBound) * scale))
                                    .offset(x: range.lowerBound * scale)
                            }
                            Rectangle().fill(Color.accentColor)
                                .frame(width: 2)
                                .offset(x: playbackState.currentPlayerTime * scale)
                            Color.clear.contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                                    if width > 0 { viewModel.seekToPosition(drag.location.x / scale) }
                                })
                        }
                    }
                    .environment(\.layoutDirection, .leftToRight)
                    .frame(height: 32)
                    .clipped()
                    .accessibilityHidden(true)
            }
            HStack(spacing: 12) {
                Button { viewModel.skipBackward() } label: {
                    Label("Skip Back 5 Seconds", systemImage: "gobackward.5")
                        .labelStyle(.iconOnly)
                }
                Button {
                    if viewModel.audioState.isPlaying {
                        viewModel.pauseImportedAudio()
                    } else {
                        viewModel.playImportedAudio()
                    }
                } label: {
                    Label(
                        viewModel.audioState.isPlaying ? LocalizedStringKey("Pause") : LocalizedStringKey("Play"),
                        systemImage: viewModel.audioState.isPlaying ? "pause.fill" : "play.fill"
                    )
                    .labelStyle(.iconOnly)
                    .frame(width: 18)
                }
                .accessibilityIdentifier("transcription.playPauseButton")
                .keyboardShortcut("p", modifiers: [.command, .option])
                Button { viewModel.skipForward() } label: {
                    Label("Skip Forward 5 Seconds", systemImage: "goforward.5")
                        .labelStyle(.iconOnly)
                }
                Button {
                    if let index = selectedIndex { viewModel.toggleSegmentRepeat(at: index) }
                    else { viewModel.pauseImportedAudio() }
                } label: {
                    Label("Loop Segment", systemImage: "repeat.1").labelStyle(.iconOnly)
                }
                .foregroundStyle(viewModel.repeatingSegment == nil ? Color.primary : .accentColor)
                .disabled(selectedRange == nil && viewModel.repeatingSegment == nil)
                .help("Loop Segment")
                .keyboardShortcut("l", modifiers: [.command, .option])
                .accessibilityIdentifier("transcription.repeatCue")
                .accessibilityAddTraits(viewModel.repeatingSegment == nil ? [] : .isSelected)
                Toggle(isOn: $follow) {
                    Label("Follow Playback", systemImage: "scope").labelStyle(.iconOnly)
                }
                .toggleStyle(.button)
                .help("Follow Playback")
                if viewModel.previewMovie != nil && !reviewing {
                    Toggle(isOn: $showMovie) {
                        Label("Video Preview", systemImage: "video").labelStyle(.iconOnly)
                    }
                    .toggleStyle(.button)
                    .help("Video Preview")
                    .accessibilityIdentifier("transcription.toggleVideo")
                }
                Slider(
                    value: Binding(
                        get: { min(playbackState.currentPlayerTime, max(0, viewModel.audioState.totalDuration)) },
                        set: { viewModel.seekToPosition($0) }
                    ),
                    in: 0 ... max(viewModel.audioState.totalDuration, 0.01)
                )
                .accessibilityLabel(Text("Playback Position"))
                .accessibilityIdentifier("transcription.playbackPosition")
                Text(verbatim: "\(timeText(playbackState.currentPlayerTime)) / \(timeText(viewModel.audioState.totalDuration))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("transcription.playbackTime")
                Menu {
                    ForEach(viewModel.playbackRates.indices, id: \.self) { index in
                        Button(String(format: "%.2fx", viewModel.playbackRates[index])) {
                            viewModel.selectPlaybackRate(at: index)
                        }
                    }
                } label: {
                    Text(verbatim: viewModel.currentPlaybackRateText())
                        .monospacedDigit()
                }
                .fixedSize()
                .accessibilityLabel(Text("Playback Speed: "))
            }
            .buttonStyle(.borderless)
            .disabled(!viewModel.canPlayImportedAudio)
            if !viewModel.canPlayImportedAudio {
                HStack {
                    Text("Original audio is missing. You can still edit and export subtitles.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let id = viewModel.projectLibraryState.activeProjectID {
                        Button("Reconnect Audio") { reconnecting = true }
                            .controlSize(.small)
                            .fileImporter(isPresented: $reconnecting, allowedContentTypes: [.audio, .movie]) { result in
                                if case let .success(url) = result, id == viewModel.projectLibraryState.activeProjectID {
                                    viewModel.relinkProjectAudio(id: id, to: url, needsSecurityScopedAccess: true)
                                }
                            }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcription.playbackBar")
    }

    private func timeText(_ seconds: Double) -> String {
        let seconds = Int(max(0, seconds.isFinite ? seconds : 0))
        if seconds >= 3600 {
            return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

private struct CaptionWaveform: View, Equatable {
    let samples: [Float]

    var body: some View {
        Canvas { context, size in
            let count = max(1, Int(size.width / 3))
            var path = Path()
            for bar in 0 ..< count {
                let low = bar * samples.count / count
                let high = max(low + 1, (bar + 1) * samples.count / count)
                let peak = samples[low ..< high].max() ?? 0
                let amplitude = max(1, min(1, CGFloat(peak).squareRoot()) * size.height / 2)
                let x = CGFloat(bar) * 3 + 1
                path.move(to: CGPoint(x: x, y: size.height / 2 - amplitude))
                path.addLine(to: CGPoint(x: x, y: size.height / 2 + amplitude))
            }
            context.stroke(path, with: .color(.secondary.opacity(0.65)), lineWidth: 2)
        }
    }
}

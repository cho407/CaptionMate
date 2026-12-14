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
//  AudioPlaceholderView.swift
//  CaptionMate
//
//  Created by 조형구 on 4/16/25.
//

import SwiftUI

struct AudioPlaceholderView: View {
    let isTargeted: Bool
    let openFiles: () -> Void
    let openStudio: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        let highlighted = isEnabled && (isHovering || isTargeted)
        let outline = RoundedRectangle(cornerRadius: 12)
        VStack(spacing: 16) {
            VStack(spacing: 8) {
                Image(systemName: "waveform.badge.plus")
                    .font(.largeTitle)
                    .foregroundStyle(highlighted ? Color.accentColor : .secondary)
                Text("Audio, Video or Subtitles")
                    .font(.title2.weight(.semibold))
                Text("Drop audio or video files, or one SRT or VTT file.")
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .allowsHitTesting(false)
            HStack(spacing: 12) {
                Button(action: openFiles) {
                    HStack(spacing: 8) {
                        Text("Import Files")
                            .font(.headline)
                        Text(verbatim: "⌘O")
                            .font(.callout)
                    }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Import Files")
                .accessibilityHint("Drop audio or video files, or one SRT or VTT file.")
                .accessibilityIdentifier("Import File")

                Button(action: openStudio) {
                    Label("YouTube Link…", systemImage: "link")
                }
                .buttonStyle(.bordered)
                .help("Import from YouTube Studio…")
                .accessibilityIdentifier("studio.importButton")
            }
            .controlSize(.large)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            outline.fill(Color(nsColor: .controlBackgroundColor))
                .contentShape(Rectangle())
                .onTapGesture(perform: openFiles)
                .accessibilityHidden(true)
        }
        .overlay {
            outline.strokeBorder(
                highlighted ? Color.accentColor : Color(nsColor: .separatorColor),
                style: StrokeStyle(lineWidth: isTargeted ? 2 : 1, dash: isTargeted ? [] : [8, 4])
            )
            .allowsHitTesting(false)
        }
        .onHover { isHovering = $0 }
        .padding(16)
    }
}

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
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 8) {
                Image(systemName: "waveform.badge.plus")
                    .font(.largeTitle)
                    .foregroundStyle(isTargeted ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                Text("Audio or Video")
                    .font(.title2.weight(.semibold))
                Text("Drop one or more files here.")
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .allowsHitTesting(false)

            Button(action: openFiles) {
                HStack(spacing: 8) {
                    Text("Import Files")
                    Text(verbatim: "⌘O")
                        .font(.callout)
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityIdentifier("Import File")
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .controlBackgroundColor))
                .contentShape(Rectangle())
                .onTapGesture {
                    if isEnabled { openFiles() }
                }
                .accessibilityHidden(true)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(
                    isTargeted ? Color.accentColor : Color(nsColor: .separatorColor),
                    style: StrokeStyle(lineWidth: isTargeted ? 2 : 1, dash: isTargeted ? [] : [8, 4])
                )
                .allowsHitTesting(false)
        }
        .padding(16)
    }
}
